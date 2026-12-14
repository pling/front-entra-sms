<#
.SYNOPSIS
    Installs, maintains, or turns off Front as the SMS provider for Microsoft Entra ID.
.DESCRIPTION
    Run in Azure Cloud Shell (PowerShell) as a Global Administrator who is also Owner of the
    target subscription:

        & ([scriptblock]::Create((irm https://raw.githubusercontent.com/pling/front-entra-sms/main/front/Install-FrontSms.ps1)))

    A first run deploys the Azure Function with Front defaults (Norway East, Flex Consumption),
    stores the Front Service ID and gateway password in the new Key Vault, and switches the
    Entra ID SMS policy to Front after a final confirmation. Later runs find the existing
    installation and offer new credentials, turning Front on or off, and certificate renewal.
.PARAMETER Action
    Install, Credentials, Enable, Renew, or Disable. When omitted, a new tenant gets Install
    and a tenant with an existing installation gets a menu.
.PARAMETER OutputDirectory
    Folder for deployment summaries and public certificates. SMS policy backups go to the
    installation's Key Vault, and to this folder only when no Key Vault is found.
.PARAMETER SetupDirectory
    Local setup directory of a checkout of this repository. Used only to test unpublished
    changes; customers never need it.
#>
[CmdletBinding()]
param(
    [ValidateSet('Install', 'Credentials', 'Enable', 'Renew', 'Disable')]
    [string] $Action,
    [string] $OutputDirectory = (Join-Path $HOME 'front-entra-sms'),
    [string] $SetupDirectory
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$FrontSourceRepository = 'pling/front-entra-sms'
$FrontSourceRevision = '54ca30bdf93ea9867c1d9aa514cc6c7a8c6ad5e9'
$FrontPackageUrl = 'https://github.com/pling/front-entra-sms/releases/download/epp-packages-1-1-javascript/released-package.zip'
$FrontApplicationName = 'Front SMS for Entra ID'
$FrontResourcePrefix = 'front'
$FrontLocation = 'norwayeast'
$FrontServicePlan = 'FC1'
$FrontServiceIdSecretName = 'front-service-id'
$FrontPasswordSecretName = 'front-gateway-password'
$FrontEndpointPath = '/api/SendOtp'
$SmsPolicyUri = 'https://graph.microsoft.com/beta/policies/authenticationMethodsPolicy/authenticationMethodConfigurations/sms'
$SmsPolicyScope = 'https://graph.microsoft.com/Policy.ReadWrite.AuthenticationMethod'
$SmsPolicyODataType = '#microsoft.graph.smsAuthenticationMethodConfiguration'
$GraphClientId = '14d82eec-204b-4c2f-b7e8-296a70dab67e'
$SignInRedirectUri = 'http://localhost:53535'
$SignInStateByteCount = 12
$PkceVerifierByteCount = 48
$ExpiredSignInCodeError = 70008
$PolicyPropagationMinutes = 10
$PolicyPropagationMaxMinutes = 60
$PolicyPropagationText = "usually within about $PolicyPropagationMinutes minutes, but it can take up to $PolicyPropagationMaxMinutes minutes"
$PolicyBackupPrefix = 'sms-policy-before'
$MicrosoftSmsRetirementNotice = 'Microsoft sends SMS codes itself only until 1 February 2027 (1 July 2027 for Global Administrators and external users). After that, users get no SMS codes while Front is off.'
$TrialAccountNotice = 'A Front trial account has only a few test messages. If many users in this tenant sign in with SMS codes, order a regular account or ask Front for more test messages first.'
$MinimumPowerShellMajorVersion = 7

function Write-FrontStep([string] $Text) {
    Write-Host "`n$Text" -ForegroundColor Cyan
}

function Confirm-Front([string] $Question) {
    while ($true) {
        $answer = (Read-Host "$Question [Y/N]").Trim()
        if ($answer -imatch '^(y|yes)$') { return $true }
        if ($answer -imatch '^(n|no)$') { return $false }
        Write-Warning 'Answer Y or N.'
    }
}

function Invoke-FrontAz {
    $output = az @args --only-show-errors
    if ($LASTEXITCODE) { throw "Azure CLI failed: az $($args[0]) $($args[1])" }
    return $output
}

function Assert-FrontShell {
    if ($PSVersionTable.PSVersion.Major -lt $MinimumPowerShellMajorVersion) {
        throw 'Run this script in Azure Cloud Shell with PowerShell selected.'
    }
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
        throw 'Azure CLI was not found. Run this script in Azure Cloud Shell (PowerShell).'
    }
}

function Get-FrontAzureContext {
    $account = Invoke-FrontAz account show --output json | ConvertFrom-Json
    $subscriptions = @(Invoke-FrontAz account list --query "[?state=='Enabled' && tenantId=='$($account.tenantId)'].id" --output json |
        ConvertFrom-Json)
    return [pscustomobject]@{ TenantId = $account.tenantId; SubscriptionIds = $subscriptions }
}

function Find-FrontFunctionApp([string] $SubscriptionId, [string] $ApplicationId) {
    $sites = @(Invoke-FrontAz resource list --subscription $SubscriptionId --tag "eppApplicationId=$ApplicationId" `
        --query "[?type=='Microsoft.Web/sites'].{id:id, resourceGroup:resourceGroup}" --output json | ConvertFrom-Json)
    if ($sites.Count) { return $sites[0] }
    return $null
}

function Get-FrontInstallation($AzureContext, [string] $ApplicationId) {
    foreach ($subscriptionId in $AzureContext.SubscriptionIds) {
        $site = Find-FrontFunctionApp $subscriptionId $ApplicationId
        if (-not $site) { continue }
        $hostName = Invoke-FrontAz resource show --ids $site.id --query properties.defaultHostName --output tsv
        $vaultName = Invoke-FrontAz resource list --subscription $subscriptionId --resource-group $site.resourceGroup `
            --resource-type Microsoft.KeyVault/vaults --query '[0].name' --output tsv
        return [pscustomobject]@{
            TenantId = $AzureContext.TenantId; SubscriptionId = $subscriptionId; ApplicationId = $ApplicationId
            KeyVaultName = $vaultName; EndpointUrl = if ($hostName) { "https://$hostName$FrontEndpointPath" } else { $null }
        }
    }
    return [pscustomobject]@{
        TenantId = $AzureContext.TenantId; SubscriptionId = $null; ApplicationId = $ApplicationId
        KeyVaultName = $null; EndpointUrl = $null
    }
}

function ConvertFrom-FrontDeployment($Deployment) {
    return [pscustomobject]@{
        TenantId = $Deployment.tenantId; SubscriptionId = $Deployment.subscriptionId; ApplicationId = $Deployment.applicationId
        KeyVaultName = $Deployment.resources.keyVault; EndpointUrl = $Deployment.endpointUrl
    }
}

function Select-FrontNumber([string] $Prompt, [string[]] $Choices) {
    for ($index = 0; $index -lt $Choices.Count; $index++) { Write-Host "  [$($index + 1)] $($Choices[$index])" }
    Write-Host '  [0] Cancel'
    while ($true) {
        $answer = (Read-Host $Prompt).Trim()
        if ($answer -match '^\d+$' -and [int]$answer -le $Choices.Count) { return [int]$answer }
        Write-Warning "Choose a number from 0 to $($Choices.Count)."
    }
}

function Get-FrontApplicationIds {
    return @(Invoke-FrontAz ad app list --display-name $FrontApplicationName --query '[].appId' --output json | ConvertFrom-Json)
}

function Select-FrontApplicationId([string[]] $ApplicationIds) {
    if ($ApplicationIds.Count -eq 1) { return $ApplicationIds[0] }
    Write-Host "`nThis tenant has more than one application named '$FrontApplicationName'."
    $choice = Select-FrontNumber 'Application' $ApplicationIds
    if (-not $choice) { return $null }
    return $ApplicationIds[$choice - 1]
}

function Select-FrontAction {
    Write-Host "`nFront SMS for Entra ID is already installed in this tenant. What do you want to do?"
    $actions = @('Credentials', 'Enable', 'Renew', 'Disable')
    $choice = Select-FrontNumber 'Choose' @(
        'Enter a new Front Service ID and gateway password'
        'Turn Front on in Entra ID'
        'Renew the encryption certificate'
        'Turn Front off in Entra ID'
    )
    if (-not $choice) { return $null }
    return $actions[$choice - 1]
}

function Get-FrontSetupArguments($AzureContext, [string] $SubscriptionId) {
    $arguments = @{
        TenantId = $AzureContext.TenantId
        Provider = 'front'
        Language = 'javascript'
        Location = $FrontLocation
        ServicePlan = $FrontServicePlan
        ResourcePrefix = $FrontResourcePrefix
        PackagePath = $FrontPackageUrl
        OutputDirectory = $OutputDirectory
        InstallPrerequisites = $true
        OmitCustomerHandoff = $true
        PassThru = $true
    }
    if ($SubscriptionId) { $arguments.SubscriptionId = $SubscriptionId }
    elseif ($AzureContext.SubscriptionIds.Count -eq 1) { $arguments.SubscriptionId = $AzureContext.SubscriptionIds[0] }
    return $arguments
}

function Invoke-FrontSetup([hashtable] $Arguments) {
    return @(Invoke-FrontSetupScript $Arguments) | Where-Object { $_ -and $_.PSObject.Properties['endpointUrl'] } | Select-Object -Last 1
}

function Invoke-FrontSetupScript([hashtable] $Arguments) {
    if ($SetupDirectory) {
        $module = Import-Module (Join-Path $SetupDirectory 'support/Epp.Setup.psm1') -Force -PassThru
        try {
            return Invoke-EppSetup @Arguments -SourceRepository $FrontSourceRepository -AssetDirectory $SetupDirectory `
                -SourceBaseUri "https://raw.githubusercontent.com/$FrontSourceRepository/$FrontSourceRevision/setup"
        }
        finally { Remove-Module $module -Force }
    }
    $launcher = Join-Path ([IO.Path]::GetTempPath()) "front-setup-$([Guid]::NewGuid().ToString('N')).ps1"
    try {
        Invoke-WebRequest -Uri "https://raw.githubusercontent.com/$FrontSourceRepository/$FrontSourceRevision/setup/Setup-Epp.ps1" `
            -OutFile $launcher -TimeoutSec 60 -MaximumRedirection 0
        return & $launcher @Arguments -SourceRepository $FrontSourceRepository -SourceRef $FrontSourceRevision
    }
    finally { Remove-Item -LiteralPath $launcher -Force -ErrorAction SilentlyContinue }
}

function Read-FrontServiceId {
    while ($true) {
        $serviceId = (Read-Host 'Front Service ID').Trim()
        if ($serviceId -match '^\d+$') { return $serviceId }
        Write-Warning 'The Service ID is a number, shown on the SMS Gateway page in Pling.'
    }
}

function Read-FrontPassword {
    while ($true) {
        $password = Read-Host 'Front gateway password' -MaskInput
        $confirmation = Read-Host 'Repeat the gateway password' -MaskInput
        if (-not $password) { Write-Warning 'The password cannot be empty.'; continue }
        if ($password -cne $confirmation) { Write-Warning 'The passwords did not match. Try again.'; continue }
        return $password
    }
}

function Set-FrontSecret($Installation, [string] $Name, [string] $Value) {
    $file = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($file, $Value)
        $null = Invoke-FrontAz keyvault secret set --subscription $Installation.SubscriptionId --vault-name $Installation.KeyVaultName `
            --name $Name --file $file --encoding utf-8 --output none
    }
    finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
}

function Set-FrontCredentials($Installation) {
    Write-FrontStep 'Front credentials'
    Write-Host 'Enter the Service ID and gateway password from the SMS Gateway page in Pling.'
    Write-Host "They are stored only in your Key Vault '$($Installation.KeyVaultName)'."
    $serviceId = Read-FrontServiceId
    $password = Read-FrontPassword
    Set-FrontSecret $Installation $FrontServiceIdSecretName $serviceId
    Set-FrontSecret $Installation $FrontPasswordSecretName $password
    Write-Host 'Service ID and password saved. The Azure Function uses them from the next SMS code.' -ForegroundColor Green
}

function ConvertTo-FrontBase64Url([byte[]] $Bytes) {
    return [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function New-FrontRandomText([int] $ByteCount) {
    return ConvertTo-FrontBase64Url ([Security.Cryptography.RandomNumberGenerator]::GetBytes($ByteCount))
}

function Get-FrontCodeChallenge([string] $Verifier) {
    return ConvertTo-FrontBase64Url ([Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($Verifier)))
}

function Get-FrontSignInUrl([string] $TenantId, [string] $State, [string] $Verifier) {
    $query = [ordered]@{
        client_id = $GraphClientId; response_type = 'code'; redirect_uri = $SignInRedirectUri; scope = $SmsPolicyScope
        state = $State; code_challenge = (Get-FrontCodeChallenge $Verifier); code_challenge_method = 'S256'; prompt = 'select_account'
    }
    $pairs = $query.GetEnumerator() | ForEach-Object { "$($_.Key)=$([Uri]::EscapeDataString($_.Value))" }
    return "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/authorize?$($pairs -join '&')"
}

function Get-FrontAddressValue([string] $Address, [string] $Name) {
    if ($Address -notmatch "[?&#]$Name=([^&#\s]+)") { return $null }
    return [Uri]::UnescapeDataString($Matches[1].Replace('+', ' '))
}

function Read-FrontSignInCode([string] $State) {
    while ($true) {
        $address = (Read-Host 'Address of the page' -MaskInput).Trim()
        if (-not $address) { throw 'No address was entered, so Entra ID was not changed. Run the command again to sign in.' }
        $failure = Get-FrontAddressValue $address 'error_description'
        if ($failure) { throw "Sign-in failed: $failure" }
        $code = Get-FrontAddressValue $address 'code'
        if ($code -and (Get-FrontAddressValue $address 'state') -ceq $State) { return $code }
        Write-Warning "That is not the address of the page you ended on after this sign-in. It starts with $SignInRedirectUri/?code="
    }
}

function Request-FrontGraphToken([string] $TenantId, [string] $Code, [string] $Verifier) {
    return Invoke-RestMethod -Method POST -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" -SkipHttpErrorCheck -Body @{
        grant_type = 'authorization_code'; client_id = $GraphClientId; code = $Code; redirect_uri = $SignInRedirectUri
        code_verifier = $Verifier; scope = $SmsPolicyScope
    }
}

function Test-FrontSignInCodeExpired($Response) {
    return $Response.PSObject.Properties['error_codes'] -and $Response.error_codes -contains $ExpiredSignInCodeError
}

function Get-FrontGraphToken([string] $TenantId, [string] $State, [string] $Verifier) {
    while ($true) {
        $response = Request-FrontGraphToken $TenantId (Read-FrontSignInCode $State) $Verifier
        if ($response.PSObject.Properties['access_token']) { return $response.access_token }
        if (-not (Test-FrontSignInCodeExpired $response)) { throw "Sign-in failed: $($response.error_description)" }
        Write-Warning 'That address was more than a minute old. Open the sign-in address above once more and paste the new address.'
    }
}

function Connect-FrontGraph([string] $TenantId) {
    Write-FrontStep 'Sign in to change the Entra ID SMS policy'
    $state = New-FrontRandomText $SignInStateByteCount
    $verifier = New-FrontRandomText $PkceVerifierByteCount
    Write-Host '1. Open this address in a new browser tab (hold Ctrl and click it) and sign in with the same administrator account:'
    Write-Host "`n$(Get-FrontSignInUrl $TenantId $state $verifier)`n" -ForegroundColor Yellow
    Write-Host '2. If Microsoft asks for permission, accept it. The browser then shows an error page saying it cannot reach localhost.'
    Write-Host '   That is expected. Nothing is installed on your computer.'
    Write-Host '3. Within a minute, copy the whole address of that page from the address bar, paste it here, and press Enter.'
    Write-Host '   It is shown as asterisks.'
    $script:GraphToken = Get-FrontGraphToken $TenantId $state $verifier
    Write-Host 'Signed in.' -ForegroundColor Green
}

function Invoke-FrontGraph([string] $Method, [hashtable] $Body) {
    $request = @{ Method = $Method; Uri = $SmsPolicyUri; Headers = @{ Authorization = "Bearer $script:GraphToken" } }
    if ($Body) { $request.Body = $Body | ConvertTo-Json -Depth 5; $request.ContentType = 'application/json' }
    return Invoke-RestMethod @request
}

function Get-FrontSmsPolicy {
    return Invoke-FrontGraph GET
}

function Save-FrontPolicyBackupToKeyVault($Installation, [string] $Name, [string] $Json) {
    if (-not $Installation.KeyVaultName) { return $false }
    try { Set-FrontSecret $Installation $Name $Json }
    catch { return $false }
    Write-Host "Current SMS policy saved in Key Vault '$($Installation.KeyVaultName)' as secret '$Name'."
    return $true
}

function Save-FrontPolicyBackup($Installation, $Policy) {
    $name = "$PolicyBackupPrefix-$([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))"
    $json = $Policy | ConvertTo-Json -Depth 10
    if (Save-FrontPolicyBackupToKeyVault $Installation $name $json) { return }
    New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
    $path = Join-Path $OutputDirectory "$name.json"
    $json | Set-Content -LiteralPath $path -Encoding utf8NoBOM
    Write-Warning "The SMS policy copy could not be stored in Key Vault. It was saved to $path. Download it before you close Cloud Shell."
}

function Set-FrontSmsPolicy([hashtable] $Settings) {
    $null = Invoke-FrontGraph PATCH (@{ '@odata.type' = $SmsPolicyODataType } + $Settings)
}

function Get-FrontProviderBody($Installation) {
    return @{
        state = 'enabled'
        telecomProviderSettings = @{
            url = $Installation.EndpointUrl
            appId = $Installation.ApplicationId
            isEvaluationModeEnabled = $false
            migrationPercentage = 100
        }
    }
}

function Get-FrontProviderSettings($Policy) {
    $settings = $Policy.PSObject.Properties['telecomProviderSettings']
    if ($settings) { return $settings.Value }
    return $null
}

function Test-FrontPolicyHasProvider($Policy) {
    return [bool](Get-FrontProviderSettings $Policy)
}

function Get-FrontProviderValue($Policy, [string] $Name) {
    $settings = Get-FrontProviderSettings $Policy
    if (-not $settings) { return $null }
    if ($settings -is [Collections.IDictionary]) { return $settings[$Name] }
    $property = $settings.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

function Test-FrontPolicyUsesApplication($Policy, [string] $ApplicationId) {
    return (Get-FrontProviderValue $Policy 'appId') -ceq $ApplicationId
}

function Test-FrontPolicyUsesInstallation($Policy, $Installation) {
    return (Test-FrontPolicyUsesApplication $Policy $Installation.ApplicationId) -and
        (Get-FrontProviderValue $Policy 'url') -ceq $Installation.EndpointUrl
}

function Write-FrontEnableWarnings($Policy, $Installation) {
    if ($Policy.state -ne 'enabled') {
        Write-Warning 'SMS sign-in is turned off in this tenant. Continuing turns it on for the users and groups already listed in the SMS policy.'
    }
    if ((Test-FrontPolicyHasProvider $Policy) -and -not (Test-FrontPolicyUsesInstallation $Policy $Installation)) {
        Write-Warning "This replaces the SMS provider currently set in Entra ID: $(Get-FrontProviderValue $Policy 'url')"
    }
    Write-Warning $TrialAccountNotice
}

function Enable-FrontInEntra($Installation) {
    Connect-FrontGraph $Installation.TenantId
    try {
        $before = Get-FrontSmsPolicy
        Save-FrontPolicyBackup $Installation $before
        Write-FrontEnableWarnings $before $Installation
        Write-Host "`nSMS codes for the users in the Entra ID SMS policy will be sent by Front through $($Installation.EndpointUrl)."
        if (-not (Confirm-Front 'Send Entra ID SMS codes through Front now?')) {
            Write-Host 'Entra ID was not changed. Run the command again when you are ready.' -ForegroundColor Yellow
            return $false
        }
        Set-FrontSmsPolicy (Get-FrontProviderBody $Installation)
        if (-not (Test-FrontPolicyUsesInstallation (Get-FrontSmsPolicy) $Installation)) {
            throw 'Entra ID accepted the change, but the SMS policy does not show Front yet. Run the command again in a few minutes.'
        }
        Write-Host 'Entra ID now sends SMS codes through Front.' -ForegroundColor Green
        return $true
    }
    finally { $script:GraphToken = $null }
}

function Test-FrontCanDisable($Policy, $Installation) {
    if (-not (Test-FrontPolicyHasProvider $Policy)) {
        Write-Host 'Front is already off in Entra ID. Nothing was changed.' -ForegroundColor Yellow
        return $false
    }
    if (-not (Test-FrontPolicyUsesApplication $Policy $Installation.ApplicationId)) {
        Write-Warning "Entra ID uses another SMS provider, not this Front installation: $(Get-FrontProviderValue $Policy 'url'). Nothing was changed."
        return $false
    }
    return $true
}

function Disable-FrontInEntra($Installation) {
    Connect-FrontGraph $Installation.TenantId
    try {
        $before = Get-FrontSmsPolicy
        if (-not (Test-FrontCanDisable $before $Installation)) { return }
        Save-FrontPolicyBackup $Installation $before
        Write-Warning $MicrosoftSmsRetirementNotice
        if (-not (Confirm-Front 'Turn Front off in Entra ID?')) {
            Write-Host 'Entra ID was not changed.' -ForegroundColor Yellow
            return
        }
        Set-FrontSmsPolicy @{ telecomProviderSettings = $null }
        if (Test-FrontPolicyHasProvider (Get-FrontSmsPolicy)) {
            throw 'Entra ID accepted the change, but the SMS policy still shows a provider. Run the command again in a few minutes.'
        }
        Write-Host "Front is turned off. The change takes effect $PolicyPropagationText." -ForegroundColor Green
        Write-Host 'The Azure resources are kept, so you can turn Front on again by running the command.'
    }
    finally { $script:GraphToken = $null }
}

function Show-FrontNextSteps {
    Write-FrontStep 'Done'
    Write-Host "The change takes effect $PolicyPropagationText. Then sign in with a test user who has SMS as a sign-in method."
    Write-Host 'The code arrives from Front. Run the same command again to change the password, renew the certificate, or turn Front off.'
}

function Assert-FrontInstallationFound($Installation) {
    if (-not $Installation.EndpointUrl -or -not $Installation.KeyVaultName) {
        throw "The application '$FrontApplicationName' exists, but its Azure resources were not found in the subscriptions you can see. Choose Renew to deploy them again."
    }
}

function Install-Front($AzureContext) {
    $arguments = Get-FrontSetupArguments $AzureContext
    $arguments.NewApplicationDisplayName = $FrontApplicationName
    $deployment = Invoke-FrontSetup $arguments
    if (-not $deployment) { return }
    $installation = ConvertFrom-FrontDeployment $deployment
    Set-FrontCredentials $installation
    if (Enable-FrontInEntra $installation) { Show-FrontNextSteps }
}

function Update-FrontCertificate($AzureContext, $Installation) {
    $arguments = Get-FrontSetupArguments $AzureContext $Installation.SubscriptionId
    $arguments.ApplicationId = $Installation.ApplicationId
    $arguments.CertificateAction = 'Replace'
    Write-Host "`nThe new certificate takes effect $PolicyPropagationText. SMS codes can fail in that period, so renew outside working hours."
    $deployment = Invoke-FrontSetup $arguments
    if (-not $deployment) { return }
    Write-Host 'The Service ID, password, and Entra ID settings are unchanged.' -ForegroundColor Green
    Show-FrontNextSteps
}

function Invoke-FrontMaintenance($AzureContext, [string] $ApplicationId, [string] $SelectedAction) {
    $installation = Get-FrontInstallation $AzureContext $ApplicationId
    switch ($SelectedAction) {
        'Credentials' { Assert-FrontInstallationFound $installation; Set-FrontCredentials $installation }
        'Enable' { Assert-FrontInstallationFound $installation; if (Enable-FrontInEntra $installation) { Show-FrontNextSteps } }
        'Renew' { Update-FrontCertificate $AzureContext $installation }
        'Disable' { Disable-FrontInEntra $installation }
    }
}

function Invoke-Front {
    Assert-FrontShell
    Write-Host 'Front SMS for Microsoft Entra ID' -ForegroundColor Cyan
    $azureContext = Get-FrontAzureContext
    $applicationIds = @(Get-FrontApplicationIds)
    if (-not $applicationIds.Count) {
        if ($Action -and $Action -ne 'Install') { throw "No application named '$FrontApplicationName' was found. Run the command without -Action to install." }
        Install-Front $azureContext
        return
    }
    if ($Action -eq 'Install') { throw "Front is already installed (application '$FrontApplicationName'). Run the command without -Action to see the options." }
    $applicationId = Select-FrontApplicationId $applicationIds
    $selectedAction = if (-not $applicationId) { $null } elseif ($Action) { $Action } else { Select-FrontAction }
    if (-not $selectedAction) {
        Write-Host 'Cancelled. Nothing was changed.' -ForegroundColor Yellow
        return
    }
    Invoke-FrontMaintenance $azureContext $applicationId $selectedAction
}

Invoke-Front
