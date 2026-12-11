'use strict';

const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const Module = require('node:module');
const { CompactEncrypt } = require('jose');
const { ManagedIdentityCredential } = require('@azure/identity');
const { SecretClient } = require('@azure/keyvault-secrets');
const { OtpDelivery } = require('../src/functions/delivery');
const { OUTCOME } = require('../src/functions/providerResult');
const { selectProvider } = require('../src/functions/providers');
const { CredentialTokenService, credentialTokenService } = require('../src/functions/credentials');
const profile = require('../../setup/providers/front.json');
const catalog = require('../../setup/providers/catalog.json');

const front = selectProvider('front');
const FRONT_ENDPOINT = profile.deployment.routes.eu.smsEndpoint;
const SERVICE_ID = 'PRIVATE-SERVICE-ID';
const PASSWORD = 'PRIVATE-PASSWORD';
const credential = { mode: 'apiKey', identity: SERVICE_ID, secret: PASSWORD };
const delivery = new OtpDelivery({
    phoneNumber: '+4791234567',
    message: 'Use verification code 001234 for Contoso authentication.',
    otp: '001234',
    channel: 'sms',
    messageId: 'message-id',
    correlationId: 'correlation-id',
    locale: 'nb-NO',
});
const requestInput = { channel: 'sms', endpoint: FRONT_ENDPOINT, delivery, credential, env: {} };
const frontResponse = (json, providerHttpStatus = 200, validJson = true) => ({
    json,
    providerHttpStatus,
    ok: providerHttpStatus >= 200 && providerHttpStatus < 300,
    validJson,
    elapsedMs: 1,
});
const requestBody = (overrides = {}) => JSON.parse(front.createRequest({
    ...requestInput,
    delivery: new OtpDelivery({ ...delivery, ...overrides }),
}).body);

test('Front is registered with API-key authentication matching its setup profile', () => {
    assert.equal(selectProvider(' FRONT ').name, 'front');
    assert.equal(front.authenticationMode, profile.deployment.authentication.mode);
    assert.deepEqual(front.credentialSpec, profile.deployment.authentication);
    assert.deepEqual(catalog.providers.find((entry) => entry.id === 'front'),
        { id: 'front', displayName: 'Front', file: 'front.json' });
});

test('Front sends the passcode as a separate field and never forwards the Entra message text', () => {
    for (const region of profile.deployment.supportedEndpointRegions) {
        const endpoint = profile.deployment.routes[region].smsEndpoint;
        const request = front.createRequest({ ...requestInput, endpoint });
        assert.equal(request.url, endpoint);
        assert.equal(request.method, 'POST');
        assert.deepEqual(request.headers, { 'Content-Type': 'application/json', Accept: 'application/json' });
        assert.deepEqual(JSON.parse(request.body), {
            serviceid: SERVICE_ID,
            password: PASSWORD,
            phoneno: '+4791234567',
            type: 'otp',
            code: '001234',
            ref: 'correlation-id',
            locale: 'nb-NO',
        });
    }
});

test('Front forwards the Entra locale when present and omits the field otherwise', () => {
    assert.equal(requestBody({ locale: '  en-US  ' }).locale, 'en-US');
    for (const locale of [undefined, null, '', '   ', 47]) {
        assert.equal('locale' in requestBody({ locale }), false, String(locale));
    }
});

test('Front keeps leading zeros and prefers the explicit OTP over digits in the message', () => {
    assert.equal(requestBody({ otp: '000000' }).code, '000000');
    assert.equal(requestBody({ otp: '654321', message: 'Code 111111 or 222222' }).code, '654321');
});

test('Front falls back to the message only when it holds exactly one standalone six-digit group', () => {
    for (const otp of [undefined, null, '']) {
        assert.equal(requestBody({ otp }).code, '001234');
        assert.equal(requestBody({ otp, message: 'Ref 1234567, code 918273, call +4791234567.' }).code, '918273');
        for (const message of ['No code here.', 'Code 111111 or 222222.', 'Ref 1234567 only.', 'Code 12345.']) {
            assert.throws(() => requestBody({ otp, message }), /passcode cannot be identified/, message);
        }
    }
});

test('Front rejects voice and malformed recipients before any request is built', () => {
    assert.throws(() => front.createRequest({ ...requestInput, channel: 'voice' }), /unsupported channel/);
    for (const phoneNumber of ['4791234567', '+0791234567', '+47 912 34 567', '', null]) {
        assert.throws(() => requestBody({ phoneNumber }), /invalid recipient/, String(phoneNumber));
    }
});

test('Front reference falls back to the message ID and stays within the gateway limit of 100 characters', () => {
    assert.equal(requestBody({ correlationId: '' }).ref, 'message-id');
    assert.equal(requestBody({ correlationId: 'c'.repeat(150) }).ref, 'c'.repeat(100));
});

test('Front error code 0 is accepted, 21 is a block and every other code is a rejected request', () => {
    for (const [errorcode, outcome, httpStatus, failureReason] of [
        [0, OUTCOME.CONTINUE, 200, null],
        [21, OUTCOME.BLOCK, 422, 'provider_blocked'],
        [1, OUTCOME.FAIL, 400, 'provider_rejected'],
        [7, OUTCOME.FAIL, 400, 'provider_rejected'],
        [13, OUTCOME.FAIL, 400, 'provider_rejected'],
        [17, OUTCOME.FAIL, 400, 'provider_rejected'],
        [29, OUTCOME.FAIL, 400, 'provider_rejected'],
    ]) {
        const result = front.interpretResponse(frontResponse({
            id: errorcode === 0 ? 987654321 : 0, errorcode, description: 'PRIVATE-DESCRIPTION',
        }));
        assert.deepEqual([result.outcome, result.httpStatus, result.failureReason, result.providerStatusCode,
            result.statusRecognized, result.providerMessageId],
        [outcome, httpStatus, failureReason, String(errorcode), true, errorcode === 0 ? '987654321' : null],
        `errorcode ${errorcode}`);
    }
});

test('an optional category from Front decides between block and rejection for any non-zero error code', () => {
    for (const [errorcode, category, outcome, httpStatus] of [
        [42, 'blocked', OUTCOME.BLOCK, 422],
        [13, 'blocked', OUTCOME.BLOCK, 422],
        [21, 'rejected', OUTCOME.FAIL, 400],
        [42, 'rejected', OUTCOME.FAIL, 400],
    ]) {
        const result = front.interpretResponse(frontResponse({ id: 0, errorcode, category }));
        assert.deepEqual([result.outcome, result.httpStatus, result.providerStatusCode],
            [outcome, httpStatus, String(errorcode)], `${errorcode} ${category}`);
    }
});

test('a missing or unknown category falls back to the built-in rule that only error code 21 is a block', () => {
    for (const category of [undefined, null, '', 'BLOCKED', 'throttled', 'accepted', 1, true, {}]) {
        for (const [errorcode, outcome, httpStatus] of [[21, OUTCOME.BLOCK, 422], [13, OUTCOME.FAIL, 400]]) {
            const result = front.interpretResponse(frontResponse({ id: 0, errorcode, category }));
            assert.deepEqual([result.outcome, result.httpStatus], [outcome, httpStatus],
                `${errorcode} ${JSON.stringify(category)}`);
        }
    }
});

test('a category can never turn a non-zero error code into an accepted message, nor undo error code 0', () => {
    const claimedAccepted = front.interpretResponse(frontResponse({ id: 5, errorcode: 13, category: 'accepted' }));
    assert.deepEqual([claimedAccepted.outcome, claimedAccepted.httpStatus], [OUTCOME.FAIL, 400]);
    for (const category of ['accepted', 'blocked', 'rejected']) {
        const accepted = front.interpretResponse(frontResponse({ id: 5, errorcode: 0, category }));
        assert.deepEqual([accepted.outcome, accepted.httpStatus], [OUTCOME.CONTINUE, 200], category);
    }
    const withoutErrorCode = front.interpretResponse(frontResponse({ category: 'blocked' }));
    assert.deepEqual([withoutErrorCode.outcome, withoutErrorCode.httpStatus], [OUTCOME.FAIL, 502]);
});

test('Front responses without an integer error code are never treated as accepted', () => {
    for (const json of [{}, { errorcode: '0' }, { errorcode: null }, { id: 1 }, [], null, 'OK', [{ errorcode: 0 }]]) {
        const result = front.interpretResponse(frontResponse(json));
        assert.deepEqual([result.outcome, result.httpStatus, result.failureReason, result.providerStatusCode],
            [OUTCOME.FAIL, 502, 'unrecognized_provider_status', 'UNKNOWN'], JSON.stringify(json));
    }
});

test('Front HTTP failures are not accepted even when the body reports error code 0', () => {
    for (const [providerHttpStatus, httpStatus] of [[500, 502], [503, 502], [404, 400], [429, 429]]) {
        const result = front.interpretResponse(frontResponse({ id: 1, errorcode: 0 }, providerHttpStatus));
        assert.deepEqual([result.outcome, result.httpStatus, result.failureReason],
            [OUTCOME.FAIL, httpStatus, 'provider_http_error'], String(providerHttpStatus));
    }
    const invalidJson = front.interpretResponse(frontResponse(null, 200, false));
    assert.deepEqual([invalidJson.outcome, invalidJson.httpStatus, invalidJson.failureReason],
        [OUTCOME.FAIL, 502, 'invalid_provider_json']);
});

const { publicKey, privateKey } = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 });
let handler;
const originalLoad = Module._load;
const registration = mock.method(Module, '_load', function (name, ...args) {
    if (name === '@azure/functions') {
        return {
            app: {
                hook: { appStart: () => {}, appTerminate: () => {} },
                http: (_name, options) => { handler = options.handler; },
            },
        };
    }
    return originalLoad.call(this, name, ...args);
});
try {
    require('../src/functions/SendOtp');
} finally {
    registration.mock.restore();
}

const handlerEnvironment = {
    EPP_DECRYPTION_KEY_PEM: privateKey.export({ type: 'pkcs8', format: 'pem' }),
    KEY_VAULT_URL: 'https://unit-test.vault.azure.net',
    EPP_PROVIDER_NAME: 'front',
    EPP_PROVIDER_SMS_ENDPOINT: FRONT_ENDPOINT,
    EPP_PROVIDER_VOICE_ENDPOINT: profile.deployment.routes.eu.voiceEndpoint,
    EPP_PROVIDER_AUTH_MODE: 'apiKey',
    EPP_PROVIDER_TIMEOUT_MS: String(profile.deployment.routes.eu.timeoutMilliseconds),
};
const entraDelivery = {
    nonce: 'PRIVATE-NONCE',
    phoneNumber: '+4791234567',
    message: 'PRIVATE-MESSAGE 918273.',
    otp: '918273',
    locale: 'nb-NO',
};
let savedEnvironment;
let service;
let fetchMock;
let getSecret;
let records;

beforeEach(() => {
    savedEnvironment = Object.fromEntries(Object.keys(handlerEnvironment).map((key) => [key, process.env[key]]));
    Object.assign(process.env, handlerEnvironment);
    service = new CredentialTokenService();
    mock.method(credentialTokenService, 'getCredentials', (...args) => service.getCredentials(...args));
    mock.method(credentialTokenService, 'close', () => service.close());
    mock.method(ManagedIdentityCredential.prototype, 'getToken', async () => ({
        token: 'PRIVATE-MANAGED-IDENTITY-TOKEN',
        expiresOnTimestamp: Date.now() + 3600000,
    }));
    getSecret = mock.method(SecretClient.prototype, 'getSecret', async (name) => ({
        value: name === front.credentialSpec.identityKeyVaultSecretName ? SERVICE_ID : PASSWORD,
    }));
    fetchMock = mock.method(global, 'fetch', async () => ({
        ok: true,
        status: 200,
        text: async () => JSON.stringify({ id: 987654321, errorcode: 0, description: 'OK' }),
    }));
});

afterEach(() => {
    service.close();
    mock.restoreAll();
    for (const [key, value] of Object.entries(savedEnvironment)) {
        if (value === undefined) delete process.env[key];
        else process.env[key] = value;
    }
});

async function envelope(overrides = {}, deliveryContext = entraDelivery) {
    const encryptedDeliveryContext = await new CompactEncrypt(Buffer.from(JSON.stringify(deliveryContext)))
        .setProtectedHeader({ alg: 'RSA-OAEP-256', enc: 'A256GCM', kid: 'PRIVATE-KID' })
        .encrypt(publicKey);
    return {
        type: 'microsoft.mfa.otpDeliver.v1',
        channel: 1,
        mode: 1,
        ttlSeconds: 60,
        correlationId: 'correlation-id',
        encryptedDeliveryContext,
        ...overrides,
    };
}

async function invoke(body) {
    records = [];
    const capture = (value) => records.push(JSON.parse(value));
    const result = await handler({
        headers: { get: () => null },
        text: async () => JSON.stringify(body),
    }, { invocationId: 'function-invocation-id', log: capture, warn: capture, error: capture });
    assert.doesNotMatch(JSON.stringify(records), /PRIVATE|918273|4791234567/);
    return result;
}

function frontReplies(status, json) {
    fetchMock.mock.mockImplementation(async () => ({
        ok: status >= 200 && status < 300,
        status,
        text: async () => JSON.stringify(json),
    }));
}

function sentToFront() {
    assert.equal(fetchMock.mock.callCount(), 1);
    const [url, options] = fetchMock.mock.calls[0].arguments;
    return { url, method: options.method, body: JSON.parse(options.body) };
}

test('live SMS through the handler: Key Vault credentials and the decrypted passcode reach Front once', async () => {
    const result = await invoke(await envelope());
    assert.equal(result.status, 200);
    assert.deepEqual(result.jsonBody,
        { nonce: entraDelivery.nonce, correlationId: 'correlation-id', providerStatus: 'accepted' });
    assert.deepEqual(getSecret.mock.calls.map((call) => call.arguments[0]).sort(),
        ['front-gateway-password', 'front-service-id']);
    assert.deepEqual(sentToFront(), {
        url: FRONT_ENDPOINT,
        method: 'POST',
        body: {
            serviceid: SERVICE_ID,
            password: PASSWORD,
            phoneno: '+4791234567',
            type: 'otp',
            code: '918273',
            ref: 'correlation-id',
            locale: 'nb-NO',
        },
    });
});

test('live SMS through the handler: a payload without the otp field uses the single code in the message', async () => {
    const { otp, ...withoutOtp } = entraDelivery;
    assert.equal(otp, '918273');
    const result = await invoke(await envelope({}, withoutOtp));
    assert.equal(result.status, 200);
    assert.equal(sentToFront().body.code, '918273');
});

test('an ambiguous message without the otp field fails closed and sends nothing to Front', async () => {
    const result = await invoke(await envelope({}, {
        ...entraDelivery, otp: null, message: 'PRIVATE-MESSAGE 918273 or 918274.',
    }));
    assert.equal(result.status, 502);
    assert.equal(result.jsonBody.error, 'provider_delivery_failed');
    assert.equal(result.jsonBody.nonce, undefined);
    assert.equal(fetchMock.mock.callCount(), 0);
});

test('a voice request is refused without calling Front', async () => {
    const result = await invoke(await envelope({ channel: 2 }));
    assert.equal(result.status, 502);
    assert.equal(result.jsonBody.error, 'provider_delivery_failed');
    assert.equal(fetchMock.mock.callCount(), 0);
});

test('evaluation mode answers without reading Key Vault or calling Front', async () => {
    const result = await invoke(await envelope({ mode: 2 }));
    assert.equal(result.status, 200);
    assert.deepEqual([getSecret.mock.callCount(), fetchMock.mock.callCount()], [0, 0]);
});

test('Front answers HTTP 200 for rejections, so the endpoint status follows the error code', async () => {
    for (const [providerStatus, json, status, error] of [
        [200, { id: 0, errorcode: 21, description: 'PRIVATE-DESCRIPTION' }, 422, 'provider_blocked'],
        [200, { id: 0, errorcode: 13, description: 'PRIVATE-DESCRIPTION' }, 400, 'provider_delivery_failed'],
        [200, { id: 0, errorcode: 1, description: 'PRIVATE-DESCRIPTION' }, 400, 'provider_delivery_failed'],
        [200, { id: 0, errorcode: 42, category: 'blocked', description: 'PRIVATE-DESCRIPTION' }, 422, 'provider_blocked'],
        [200, { id: 0, errorcode: 21, category: 'rejected', description: 'PRIVATE-DESCRIPTION' }, 400, 'provider_delivery_failed'],
        [500, { id: 0, errorcode: 500, description: 'PRIVATE-DESCRIPTION' }, 502, 'provider_delivery_failed'],
        [200, { status: 'PRIVATE-UNEXPECTED' }, 502, 'provider_delivery_failed'],
    ]) {
        frontReplies(providerStatus, json);
        const result = await invoke(await envelope());
        assert.deepEqual([result.status, result.jsonBody.error, result.jsonBody.nonce],
            [status, error, undefined], JSON.stringify(json));
    }
});

test('missing or disabled Key Vault credentials stop the request before Front is called', async () => {
    for (const unavailable of [
        async () => { throw new Error('PRIVATE-KEY-VAULT-FAILURE'); },
        async () => ({ value: '' }),
        async (name) => ({ value: 'PRIVATE-VALUE', properties: { enabled: name !== 'front-gateway-password' } }),
    ]) {
        getSecret.mock.mockImplementation(unavailable);
        const result = await invoke(await envelope());
        assert.deepEqual([result.status, result.jsonBody.error, result.jsonBody.nonce],
            [502, 'provider_delivery_failed', undefined]);
        assert.equal(fetchMock.mock.callCount(), 0);
    }
});

test('a network failure towards Front becomes 502 after a single attempt', async () => {
    fetchMock.mock.mockImplementation(async () => { throw new Error('PRIVATE-NETWORK-FAILURE'); });
    const result = await invoke(await envelope());
    assert.deepEqual([result.status, result.jsonBody.error, result.jsonBody.nonce],
        [502, 'provider_delivery_failed', undefined]);
    assert.equal(fetchMock.mock.callCount(), 1);
});

test('a Front response slower than the configured timeout becomes 504', async () => {
    process.env.EPP_PROVIDER_TIMEOUT_MS = '20';
    fetchMock.mock.mockImplementation((_url, { signal }) => new Promise((_resolve, reject) => {
        signal.addEventListener('abort', () => reject(signal.reason), { once: true });
    }));
    const result = await invoke(await envelope());
    assert.equal(result.status, 504);
    assert.equal(result.jsonBody.error, 'provider_delivery_failed');
});
