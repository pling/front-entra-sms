#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:InstallScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'Install-FrontSms.ps1'
$script:Directory = Join-Path ([IO.Path]::GetTempPath()) "front-install-tests-$([Guid]::NewGuid().ToString('N'))"
$script:SetupDirectory = Join-Path $script:Directory 'setup'
$script:OutputDirectory = Join-Path $script:Directory 'output'
$global:FrontTenant = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
$global:FrontSubscription = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
$global:FrontAppId = '11111111-1111-1111-1111-111111111111'
$global:FrontSecondAppId = '22222222-2222-2222-2222-222222222222'
$global:FrontVaultName = 'front-epp-kv-12345678'
$global:FrontHostName = 'front-epp-func-12345678.azurewebsites.net'
$global:FrontEndpointUrl = "https://$global:FrontHostName/api/SendOtp"
$global:FrontServiceId = '14930'
$global:FrontPassword = 'Unit-Test-Password-1'
$global:FrontAuthorizationCode = '1.AXoA-unit_test.code'
$global:FrontPolicyScope = 'https://graph.microsoft.com/Policy.ReadWrite.AuthenticationMethod'

function Assert($Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-Throws([scriptblock] $Action, [string] $Pattern) {
    try { $null = & $Action }
    catch {
        Assert ($_.Exception.Message -match $Pattern) "Unexpected failure: $($_.Exception.Message)"
        return
    }
    throw "Expected failure matching '$Pattern'."
}

function Reset-TestState([string[]] $Answers = @(), [string[]] $ApplicationIds = @()) {
    $global:FrontTest = @{
        Answers = [Collections.Generic.Queue[string]]::new([string[]]$Answers)
        ApplicationIds = $ApplicationIds
        AzCalls = [Collections.Generic.List[string]]::new()
        SecretValues = @{}
        SetupCalls = [Collections.Generic.List[hashtable]]::new()
        Patches = [Collections.Generic.List[string]]::new()
        Policy = [pscustomobject]@{ state = 'enabled'; telecomProviderSettings = $null }
        GraphConnections = 0
        SignInUrl = ''
        SignInAddresses = [Collections.Generic.Queue[string]]::new()
        TokenError = ''
        ExpiredCodes = 0
        PolicyIgnoresPatch = $false
        BackupWriteFails = $false
    }
}

function Invoke-Install([hashtable] $Parameters = @{}) {
    & $script:InstallScript -SetupDirectory $script:SetupDirectory -OutputDirectory $script:OutputDirectory @Parameters 3>$null 6>$null
}

function global:az {
    $line = $args -join ' '
    $global:FrontTest.AzCalls.Add($line)
    $global:LASTEXITCODE = 0
    switch -Regex ($line) {
        '^account show' { return (@{ tenantId = $global:FrontTenant } | ConvertTo-Json) }
        '^account list' { return (ConvertTo-Json @($global:FrontSubscription)) }
        '^ad app list' { return (ConvertTo-Json @($global:FrontTest.ApplicationIds)) }
        '^resource list .*--tag' { return (ConvertTo-Json @(@{ id = '/subscriptions/x/resourceGroups/front-epp-rg-12345678/providers/Microsoft.Web/sites/front-epp-func-12345678'; resourceGroup = 'front-epp-rg-12345678' })) }
        '^resource list .*Microsoft\.KeyVault/vaults' { return $global:FrontVaultName }
        '^resource show .*properties\.defaultHostName' { return $global:FrontHostName }
        '^keyvault secret set' {
            $name = $args[[array]::IndexOf($args, '--name') + 1]
            if ($global:FrontTest.BackupWriteFails -and $name -like 'sms-policy-before-*') { $global:LASTEXITCODE = 1; return }
            $global:FrontTest.SecretValues[$name] = [IO.File]::ReadAllText($args[[array]::IndexOf($args, '--file') + 1])
            return
        }
        default { throw "Unexpected az call: $line" }
    }
}

function Get-SignInQuery {
    $query = @{}
    foreach ($pair in ([Uri]$global:FrontTest.SignInUrl).Query.TrimStart('?').Split('&')) {
        $name, $value = $pair.Split('=', 2)
        $query[$name] = [Uri]::UnescapeDataString($value)
    }
    return $query
}

function Get-RedirectAddress([string] $State) {
    return "http://localhost:53535/?code=$global:FrontAuthorizationCode&state=$State&session_state=cccccccc-cccc-cccc-cccc-cccccccccccc"
}

function Get-SignInAddress {
    if ($global:FrontTest.SignInAddresses.Count) { return $global:FrontTest.SignInAddresses.Dequeue() }
    return Get-RedirectAddress (Get-SignInQuery).state
}

function Assert-VerifierMatchesChallenge([string] $Verifier) {
    $hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($Verifier))
    $challenge = [Convert]::ToBase64String($hash).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    Assert ($challenge -ceq (Get-SignInQuery).code_challenge) 'Redeem the code with the verifier whose hash was sent in the sign-in address.'
}

function global:Write-Host {
    $address = $args | Where-Object { $_ -is [string] -and $_ -like '*oauth2/v2.0/authorize?*' } | Select-Object -First 1
    if ($address) { $global:FrontTest.SignInUrl = $address.Trim() }
    Microsoft.PowerShell.Utility\Write-Host @args
}

function global:Read-Host([string] $Prompt, [switch] $MaskInput) {
    if ($Prompt -like 'Address*') { return Get-SignInAddress }
    if (-not $global:FrontTest.Answers.Count) { throw "Unexpected prompt: $Prompt" }
    return $global:FrontTest.Answers.Dequeue()
}

function global:Invoke-RestMethod([string] $Method, [string] $Uri, $Body, [hashtable] $Headers, [string] $ContentType, [switch] $SkipHttpErrorCheck) {
    if ($Uri -like '*/oauth2/v2.0/token') {
        $global:FrontTest.GraphConnections++
        Assert ($Uri -like "*/$global:FrontTenant/*" -and $Body.grant_type -ceq 'authorization_code' -and $Body.code -ceq $global:FrontAuthorizationCode) 'Redeem the pasted code in the signed-in tenant.'
        Assert ($Body.scope -ceq $global:FrontPolicyScope -and $Body.redirect_uri -ceq (Get-SignInQuery).redirect_uri) 'Request only the SMS policy permission, with the redirect address used at sign-in.'
        Assert-VerifierMatchesChallenge $Body.code_verifier
        if ($global:FrontTest.ExpiredCodes -gt 0) {
            $global:FrontTest.ExpiredCodes--
            return [pscustomobject]@{ error = 'invalid_grant'; error_description = 'expired'; error_codes = @(70008) }
        }
        if ($global:FrontTest.TokenError) { return [pscustomobject]@{ error = $global:FrontTest.TokenError; error_description = 'declined' } }
        return [pscustomobject]@{ access_token = 'graph-token' }
    }
    Assert ($Headers.Authorization -ceq 'Bearer graph-token') 'Call Graph with the token from the sign-in.'
    if ($Method -eq 'PATCH') {
        Assert (($Body | ConvertFrom-Json).'@odata.type' -ceq '#microsoft.graph.smsAuthenticationMethodConfiguration') 'Graph ignores SMS provider settings without the configuration type, so every PATCH must name it.'
        $global:FrontTest.Patches.Add($Body)
        if (-not $global:FrontTest.PolicyIgnoresPatch) {
            $global:FrontTest.Policy.telecomProviderSettings = ($Body | ConvertFrom-Json).telecomProviderSettings
        }
        return
    }
    return $global:FrontTest.Policy
}

function New-FakeSetupModule {
    New-Item -ItemType Directory -Path (Join-Path $script:SetupDirectory 'support') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $script:SetupDirectory 'support/Epp.Setup.psm1') -Value @'
function Invoke-EppSetup {
    param(
        [string] $TenantId, [string] $SubscriptionId, [string] $ApplicationId, [string] $NewApplicationDisplayName,
        [string] $Provider, [string] $Language, [string] $Location, [string] $ServicePlan, [string] $ResourcePrefix,
        [string] $PackagePath, [string] $OutputDirectory, [string] $CertificateAction,
        [string] $SourceRepository, [string] $AssetDirectory, [string] $SourceBaseUri,
        [switch] $InstallPrerequisites, [switch] $OmitCustomerHandoff, [switch] $PassThru
    )
    $global:FrontTest.SetupCalls.Add(@{} + $PSBoundParameters)
    Write-Output 'unrelated pipeline output'
    $applicationId = if ($ApplicationId) { $ApplicationId } else { '11111111-1111-1111-1111-111111111111' }
    return [pscustomobject]@{
        tenantId = $TenantId; subscriptionId = $SubscriptionId; applicationId = $applicationId
        resources = [ordered]@{ keyVault = 'front-epp-kv-12345678' }
        endpointUrl = 'https://front-epp-func-12345678.azurewebsites.net/api/SendOtp'
    }
}
'@
}

function Get-PolicyBackups {
    return @($global:FrontTest.SecretValues.Keys | Where-Object { $_ -like 'sms-policy-before-*' })
}

function Get-StoredCredentialCount {
    return @($global:FrontTest.SecretValues.Keys | Where-Object { $_ -in 'front-service-id', 'front-gateway-password' }).Count
}

function Assert-NoSecretOnCommandLine {
    Assert (-not ($global:FrontTest.AzCalls | Where-Object { $_.Contains($global:FrontPassword) })) 'Never pass the gateway password on the Azure CLI command line.'
}

try {
    New-FakeSetupModule

    Reset-TestState @('abc', $global:FrontServiceId, $global:FrontPassword, 'different', '', '', $global:FrontPassword, $global:FrontPassword, 'maybe', 'y')
    Invoke-Install
    $setup = $global:FrontTest.SetupCalls[0]
    Assert ($global:FrontTest.SetupCalls.Count -eq 1) 'Run the setup once for a new tenant.'
    Assert ($setup.NewApplicationDisplayName -ceq 'Front SMS for Entra ID' -and -not $setup.ContainsKey('ApplicationId')) 'Create the Front application without the application picker.'
    Assert ($setup.Location -ceq 'norwayeast' -and $setup.ServicePlan -ceq 'FC1' -and $setup.ResourcePrefix -ceq 'front' -and $setup.Provider -ceq 'front') 'Use the Front defaults.'
    Assert ($setup.TenantId -ceq $global:FrontTenant -and $setup.SubscriptionId -ceq $global:FrontSubscription) 'Preselect the only enabled subscription in the signed-in tenant.'
    Assert ($setup.InstallPrerequisites -and $setup.PassThru -and $setup.OmitCustomerHandoff) 'Install prerequisites, skip the manual handoff text, and return the deployment summary.'
    Assert ($setup.SourceBaseUri -cmatch '^https://raw\.githubusercontent\.com/pling/front-entra-sms/[0-9a-f]{40}/setup$') 'Pin the setup assets to one commit of the Front fork.'
    Assert ($global:FrontTest.SecretValues['front-service-id'] -ceq $global:FrontServiceId) 'Store the validated Service ID after rejecting a non-numeric value.'
    Assert ($global:FrontTest.SecretValues['front-gateway-password'] -ceq $global:FrontPassword) 'Store the password exactly, after rejecting a mismatch and an empty value.'
    Assert-NoSecretOnCommandLine
    $patch = $global:FrontTest.Patches[0] | ConvertFrom-Json
    Assert ($global:FrontTest.Patches.Count -eq 1 -and $patch.state -ceq 'enabled') 'Switch the SMS policy once after confirmation.'
    Assert ($patch.telecomProviderSettings.url -ceq $global:FrontEndpointUrl -and $patch.telecomProviderSettings.appId -ceq $global:FrontAppId) 'Point Entra ID at the deployed Function and application.'
    Assert (-not $patch.telecomProviderSettings.isEvaluationModeEnabled -and $patch.telecomProviderSettings.migrationPercentage -eq 100) 'Send every SMS code through Front, not an evaluation share.'
    $backup = @(Get-PolicyBackups)[0]
    Assert ($backup -and ($global:FrontTest.SecretValues[$backup] | ConvertFrom-Json).state -ceq 'enabled') 'Back up the full SMS policy in Key Vault, because Cloud Shell deletes local files when the session ends.'
    Assert ($global:FrontTest.Answers.Count -eq 0) 'Consume every expected answer.'
    $signIn = Get-SignInQuery
    Assert ($global:FrontTest.SignInUrl -like "https://login.microsoftonline.com/$global:FrontTenant/oauth2/v2.0/authorize?*" -and $signIn.response_type -ceq 'code') 'Sign in with an authorization code in the browser, because security defaults and Conditional Access commonly block device-code sign-in.'
    Assert ($signIn.scope -ceq $global:FrontPolicyScope -and $signIn.code_challenge_method -ceq 'S256' -and $signIn.redirect_uri -cmatch '^http://localhost:\d+$') 'Ask only for the SMS policy permission and return to a localhost address that needs no web server.'

    Reset-TestState @($global:FrontServiceId, $global:FrontPassword, $global:FrontPassword, 'n')
    Invoke-Install
    Assert ($global:FrontTest.Patches.Count -eq 0 -and (Get-StoredCredentialCount) -eq 2) 'Declining keeps the stored credentials but leaves Entra ID unchanged.'

    Reset-TestState @($global:FrontServiceId, $global:FrontPassword, $global:FrontPassword, 'y')
    $global:FrontTest.PolicyIgnoresPatch = $true
    Assert-Throws { Invoke-Install } 'does not show Front yet'

    Reset-TestState @('3') @($global:FrontAppId)
    Invoke-Install
    $renewal = $global:FrontTest.SetupCalls[0]
    Assert ($renewal.ApplicationId -ceq $global:FrontAppId -and $renewal.CertificateAction -ceq 'Replace') 'Renew the found installation by replacing its certificate.'
    Assert (-not $renewal.ContainsKey('NewApplicationDisplayName') -and $renewal.SubscriptionId -ceq $global:FrontSubscription) 'Renew in the subscription where the installation was found, without creating an application.'
    Assert ($global:FrontTest.Patches.Count -eq 0 -and $global:FrontTest.SecretValues.Count -eq 0) 'Renewal leaves credentials and Entra ID unchanged.'

    Reset-TestState @('1', $global:FrontServiceId, $global:FrontPassword, $global:FrontPassword) @($global:FrontAppId)
    Invoke-Install
    Assert ($global:FrontTest.SetupCalls.Count -eq 0 -and (Get-StoredCredentialCount) -eq 2) 'Replace credentials in the found Key Vault without redeploying.'
    Assert ($global:FrontTest.AzCalls | Where-Object { $_ -like "keyvault secret set*--vault-name $global:FrontVaultName*" }) 'Write to the Key Vault of the found installation.'
    Assert-NoSecretOnCommandLine

    Reset-TestState @('2', 'y') @($global:FrontAppId)
    Invoke-Install
    $enable = $global:FrontTest.Patches[0] | ConvertFrom-Json
    Assert ($enable.telecomProviderSettings.url -ceq $global:FrontEndpointUrl) 'Turn Front on using the endpoint host name reported by Azure.'

    Reset-TestState @('2', 'y') @($global:FrontAppId)
    $global:FrontTest.Policy.telecomProviderSettings = [pscustomobject]@{ url = 'https://other.example/api/SendOtp'; appId = $global:FrontSecondAppId }
    Invoke-Install
    Assert ($global:FrontTest.Patches.Count -eq 1 -and @(Get-PolicyBackups).Count -eq 1) 'Turning Front on may replace another provider, but only after backing up its settings.'

    Reset-TestState @('4', 'y') @($global:FrontAppId)
    $global:FrontTest.Policy.telecomProviderSettings = @{ url = $global:FrontEndpointUrl; appId = $global:FrontAppId }
    Invoke-Install
    Assert ($global:FrontTest.Patches.Count -eq 1 -and $null -eq ($global:FrontTest.Patches[0] | ConvertFrom-Json).telecomProviderSettings) 'Turning Front off clears the provider settings.'
    Assert (@(Get-PolicyBackups).Count -eq 1) 'Back up the SMS policy before turning Front off.'

    Reset-TestState @('4', 'y') @($global:FrontAppId)
    $global:FrontTest.Policy.telecomProviderSettings = @{ url = $global:FrontEndpointUrl; appId = $global:FrontAppId }
    $global:FrontTest.BackupWriteFails = $true
    Invoke-Install
    Assert ($global:FrontTest.Patches.Count -eq 1 -and @(Get-ChildItem -LiteralPath $script:OutputDirectory -Filter 'sms-policy-before-*.json').Count -eq 1) 'An administrator without Key Vault write access can still turn Front off; the policy copy then goes to a local file.'

    Reset-TestState @('4') @($global:FrontAppId)
    $global:FrontTest.Policy.telecomProviderSettings = [pscustomobject]@{ url = 'https://other.example'; unknownShape = $true }
    Invoke-Install
    Assert ($global:FrontTest.Patches.Count -eq 0) 'Provider settings without an application id belong to someone else and are left alone.'

    Reset-TestState @('4') @($global:FrontAppId)
    $global:FrontTest.Policy.telecomProviderSettings = [pscustomobject]@{ url = 'https://other.example/api/SendOtp'; appId = $global:FrontSecondAppId }
    Invoke-Install
    Assert ($global:FrontTest.Patches.Count -eq 0) 'Turning Front off must never remove a provider that belongs to someone else.'

    Reset-TestState @('4') @($global:FrontAppId)
    Invoke-Install
    Assert ($global:FrontTest.Patches.Count -eq 0 -and @(Get-PolicyBackups).Count -eq 0) 'Turning Front off when no provider is set changes nothing and asks nothing.'

    Reset-TestState @('4', 'y') @($global:FrontAppId)
    $global:FrontTest.Policy.telecomProviderSettings = @{ url = $global:FrontEndpointUrl; appId = $global:FrontAppId }
    $global:FrontTest.PolicyIgnoresPatch = $true
    Assert-Throws { Invoke-Install } 'still shows a provider'

    Reset-TestState @('2') @($global:FrontAppId)
    $global:FrontTest.TokenError = 'access_denied'
    Assert-Throws { Invoke-Install } 'Sign-in failed'
    Assert ($global:FrontTest.Patches.Count -eq 0) 'A declined sign-in leaves Entra ID unchanged.'

    Reset-TestState @('2', 'y') @($global:FrontAppId)
    $global:FrontTest.SignInAddresses.Enqueue('https://portal.azure.com/#home')
    $global:FrontTest.SignInAddresses.Enqueue((Get-RedirectAddress 'state-of-an-earlier-attempt'))
    Invoke-Install
    Assert ($global:FrontTest.SignInAddresses.Count -eq 0 -and $global:FrontTest.GraphConnections -eq 1 -and $global:FrontTest.Patches.Count -eq 1) 'A wrong address or one from an earlier attempt is asked for again instead of being redeemed.'

    Reset-TestState @('2') @($global:FrontAppId)
    $global:FrontTest.SignInAddresses.Enqueue('localhost:53535/?error=access_denied&error_description=The+user+declined+the+permission.&state=x')
    Assert-Throws { Invoke-Install } 'Sign-in failed: The user declined the permission\.'
    Assert ($global:FrontTest.GraphConnections -eq 0 -and $global:FrontTest.Patches.Count -eq 0) 'A refusal reported in the pasted address stops before any token request.'

    Reset-TestState @('2', 'y') @($global:FrontAppId)
    $global:FrontTest.ExpiredCodes = 1
    Invoke-Install
    Assert ($global:FrontTest.GraphConnections -eq 2 -and $global:FrontTest.Patches.Count -eq 1) 'Microsoft accepts the pasted code for about a minute only, so a slower paste asks for a fresh address instead of ending the run.'

    Reset-TestState @('2') @($global:FrontAppId)
    $global:FrontTest.SignInAddresses.Enqueue('')
    Assert-Throws { Invoke-Install } 'No address was entered'
    Assert ($global:FrontTest.Patches.Count -eq 0) 'An administrator who cannot finish the sign-in gets out with Enter, and Entra ID stays unchanged.'

    Reset-TestState @('0') @($global:FrontAppId)
    Invoke-Install
    Assert ($global:FrontTest.SetupCalls.Count -eq 0 -and $global:FrontTest.Patches.Count -eq 0 -and $global:FrontTest.GraphConnections -eq 0) 'Cancel at the menu without changes.'

    Reset-TestState @('0') @($global:FrontAppId, $global:FrontSecondAppId)
    Invoke-Install
    Assert ($global:FrontTest.SetupCalls.Count -eq 0 -and $global:FrontTest.SecretValues.Count -eq 0) 'Cancelling the choice between two installations must not start a new installation.'

    Reset-TestState @('2', '3') @($global:FrontAppId, $global:FrontSecondAppId)
    Invoke-Install
    Assert ($global:FrontTest.SetupCalls[0].ApplicationId -ceq $global:FrontSecondAppId) 'Renew the installation the administrator picked.'

    Reset-TestState @() @($global:FrontAppId)
    Assert-Throws { Invoke-Install @{ Action = 'Install' } } 'already installed'
    Reset-TestState @()
    Assert-Throws { Invoke-Install @{ Action = 'Renew' } } 'No application named'

    Write-Host 'Front install script: new installation, credential validation, policy switch and backup, renewal, credentials, turning on and off, and cancellation checks passed.'
}
finally {
    Remove-Item -LiteralPath $script:Directory -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path Function:\az, Function:\Read-Host, Function:\Write-Host, Function:\Invoke-RestMethod -ErrorAction SilentlyContinue
    Remove-Variable -Name FrontTest, FrontTenant, FrontSubscription, FrontAppId, FrontSecondAppId, FrontVaultName, FrontHostName, FrontEndpointUrl, FrontServiceId, FrontPassword, FrontAuthorizationCode, FrontPolicyScope -Scope Global -ErrorAction SilentlyContinue
}
