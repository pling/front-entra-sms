# Front SMS for Microsoft Entra ID

[English](#english) | [Norsk](#norsk)

## English

Microsoft stops delivering SMS codes for multifactor authentication in Entra ID through its own
SMS service on 1 February 2027 (1 July 2027 for Global Administrators and external users).
Organisations that want to keep SMS codes must connect their own SMS provider ([Microsoft's announcement](https://learn.microsoft.com/entra/identity/authentication/concept-sms-voice-retirement)).

This repository lets Entra ID send the codes through Front Information AS, a Norwegian SMS provider,
using Microsoft's Bring Your Own Telephony (BYOT). A small Azure Function is installed in the organisation's own Azure subscription with a single
command in Azure Cloud Shell.

**Guide:** <https://fro.no/entra-id-sms-guide/>

### About the code

- This is a fork of Microsoft's sample
  [ExternalPhoneProvider-AzureFunction-Sample](https://github.com/Azure-Samples/ExternalPhoneProvider-AzureFunction-Sample).
  Microsoft's description is in [docs/MICROSOFT-SAMPLE-README.md](docs/MICROSOFT-SAMPLE-README.md),
  the technical reference in [TECHNICAL.md](TECHNICAL.md).
- Front has added an adapter for the Front SMS gateway
  ([javascript/src/functions/providers/front.js](javascript/src/functions/providers/front.js)) and an
  install script ([front/Install-FrontSms.ps1](front/Install-FrontSms.ps1)).
- Everything runs in the organisation's own Azure subscription. Front has no access to it or to
  Entra ID. The Front Service ID and gateway password are stored in the organisation's own Key Vault.
- For each code, the function sends the mobile number, the code and a reference to Front. Front
  writes and sends the SMS.

Questions: kontakt@fro.no, +47 22 20 24 00. Licence: [MIT](LICENSE).

## Norsk

Microsoft slutter å levere SMS-koder for flerfaktorautentisering i Entra ID gjennom sin egen
SMS-tjeneste 1. februar 2027 (1. juli 2027 for globale administratorer og eksterne brukere).
Virksomheter som vil beholde SMS-kode, må koble til en egen SMS-leverandør ([Microsofts kunngjøring](https://learn.microsoft.com/entra/identity/authentication/concept-sms-voice-retirement)).

Med dette repoet sender Entra ID kodene via Front Information AS, en norsk SMS-leverandør, med
Microsofts Bring Your Own Telephony (BYOT). En liten
Azure Function installeres i virksomhetens eget Azure-abonnement med én kommando i Azure Cloud Shell.

**Veiledning:** <https://fro.no/entra-id-sms/>

### Om koden

- Dette er en fork av Microsofts eksempel
  [ExternalPhoneProvider-AzureFunction-Sample](https://github.com/Azure-Samples/ExternalPhoneProvider-AzureFunction-Sample).
  Microsofts beskrivelse ligger i [docs/MICROSOFT-SAMPLE-README.md](docs/MICROSOFT-SAMPLE-README.md),
  den tekniske beskrivelsen i [TECHNICAL.md](TECHNICAL.md).
- Front har lagt til en kobling mot Fronts SMS Gateway
  ([javascript/src/functions/providers/front.js](javascript/src/functions/providers/front.js)) og et
  installasjonsskript ([front/Install-FrontSms.ps1](front/Install-FrontSms.ps1)).
- Alt kjører i virksomhetens eget Azure-abonnement. Front har ikke tilgang til det eller til
  Entra ID. Service ID og gateway-passord hos Front ligger i virksomhetens eget Key Vault.
- For hver kode sender Azure Function-en mobilnummeret, koden og en referanse til Front. Front lager
  og sender SMS-en.

Spørsmål: kontakt@fro.no, 22 20 24 00. Lisens: [MIT](LICENSE).
