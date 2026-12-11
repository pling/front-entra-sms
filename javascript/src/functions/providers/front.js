'use strict';

const { OUTCOME, ProviderResult, classifyFailure } = require('../providerResult');

const SMS_CHANNEL = 'sms';
const OTP_MESSAGE_TYPE = 'otp';
const E164_PHONE_NUMBER = /^\+[1-9][0-9]{1,14}$/;
const STANDALONE_SIX_DIGIT_GROUP = /(?<![0-9])[0-9]{6}(?![0-9])/g;
const MAX_REFERENCE_LENGTH = 100;
const ERROR_CODE_ACCEPTED = 0;
const ERROR_CODE_RECIPIENT_BLOCKED = 21;
const CATEGORY_BLOCKED = 'blocked';
const CATEGORY_REJECTED = 'rejected';
const REJECTED_REQUEST_HTTP_STATUS = 400;
const UNKNOWN_STATUS_CODE = 'UNKNOWN';

function selectPasscode(delivery) {
    if (typeof delivery.otp === 'string' && delivery.otp !== '') return delivery.otp;
    const candidates = typeof delivery.message === 'string'
        ? delivery.message.match(STANDALONE_SIX_DIGIT_GROUP) || []
        : [];
    if (candidates.length !== 1) throw new Error('passcode cannot be identified');
    return candidates[0];
}

function selectReference(delivery) {
    const reference = typeof delivery.correlationId === 'string' && delivery.correlationId
        ? delivery.correlationId : String(delivery.messageId || '');
    return reference.slice(0, MAX_REFERENCE_LENGTH);
}

function buildMessage(delivery, credential) {
    const message = {
        serviceid: credential.identity,
        password: credential.secret,
        phoneno: delivery.phoneNumber,
        type: OTP_MESSAGE_TYPE,
        code: selectPasscode(delivery),
        ref: selectReference(delivery),
    };
    if (typeof delivery.locale === 'string' && delivery.locale.trim()) message.locale = delivery.locale.trim();
    return message;
}

function readPayload(response) {
    return response.json && typeof response.json === 'object' && !Array.isArray(response.json)
        ? response.json : {};
}

function outcomeForRejection(payload) {
    if (payload.category === CATEGORY_BLOCKED) return OUTCOME.BLOCK;
    if (payload.category === CATEGORY_REJECTED) return OUTCOME.FAIL;
    return payload.errorcode === ERROR_CODE_RECIPIENT_BLOCKED ? OUTCOME.BLOCK : OUTCOME.FAIL;
}

function outcomeForPayload(payload) {
    return payload.errorcode === ERROR_CODE_ACCEPTED ? OUTCOME.CONTINUE : outcomeForRejection(payload);
}

function readMessageId(payload) {
    return Number.isInteger(payload.id) && payload.id > 0 ? String(payload.id) : null;
}

const provider = Object.freeze({
    name: 'front',
    authenticationMode: 'apiKey',
    credentialSpec: Object.freeze({
        mode: 'apiKey',
        identityKeyVaultSecretName: 'front-service-id',
        keyVaultSecretName: 'front-gateway-password',
    }),

    createRequest({ channel, endpoint, delivery, credential }) {
        if (channel !== SMS_CHANNEL) throw new Error('unsupported channel');
        if (typeof delivery.phoneNumber !== 'string' || !E164_PHONE_NUMBER.test(delivery.phoneNumber)) {
            throw new Error('invalid recipient');
        }
        return {
            url: endpoint,
            method: 'POST',
            headers: {
                'Content-Type': 'application/json',
                Accept: 'application/json',
            },
            body: JSON.stringify(buildMessage(delivery, credential)),
        };
    },

    interpretResponse(response) {
        const payload = readPayload(response);
        const recognized = Number.isInteger(payload.errorcode);
        const outcome = response.ok && recognized ? outcomeForPayload(payload) : OUTCOME.FAIL;
        const rejectedByFront = response.ok && recognized && outcome === OUTCOME.FAIL;
        return new ProviderResult({
            outcome,
            statusRecognized: recognized,
            providerHttpStatus: response.providerHttpStatus,
            providerMessageId: readMessageId(payload),
            providerStatusCode: recognized ? String(payload.errorcode) : UNKNOWN_STATUS_CODE,
            providerStatusDescription: typeof payload.description === 'string' ? payload.description : null,
            failureReason: classifyFailure({
                providerHttpStatus: response.providerHttpStatus,
                outcome,
                statusRecognized: recognized,
                validJson: response.validJson,
            }),
            httpStatus: rejectedByFront ? REJECTED_REQUEST_HTTP_STATUS : undefined,
        });
    },
});

module.exports = provider;
