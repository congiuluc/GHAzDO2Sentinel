# Configurazione manuale con Azure CLI

Questa guida descrive come creare e configurare **manualmente, risorsa per risorsa con Azure CLI**, le risorse che `infra/main.bicep` crea automaticamente. I passaggi nel portale Azure, Microsoft Sentinel/Defender e Azure DevOps sono un'alternativa, non un'aggiunta ai comandi CLI: scegli un percorso per ogni risorsa, senza crearla due volte. I comandi CLI successivi presuppongono che quelli precedenti abbiano inizializzato le variabili: se cambi percorso, recupera prima i nomi e gli ID delle risorse già create.

Per eseguire il percorso guidato, pubblico o con rete dati privata dedicata, usa il [notebook Jupyter](MANUAL_SETUP.ipynb). Non eseguire automaticamente tutte le celle: verifica i valori e le risorse prima di ogni operazione. La rete hub & spoke e i service hook diretti sono trattati separatamente in questa guida.

> I menu del portale possono cambiare; le impostazioni indicate rimangono il riferimento. La procedura comporta costi e modifica risorse Azure e, se configurati, service hook Azure DevOps. Verifica gli ambiti e le autorizzazioni prima di procedere.

## Indice

0. [Prerequisiti e valori da annotare](#0-prerequisiti-e-valori-da-annotare)
1. [Alternativa rapida: modello personalizzato dal portale](#1-alternativa-rapida-modello-personalizzato-dal-portale)
2. [Gruppo di risorse](#2-gruppo-di-risorse)
3. [Identità gestita assegnata dall'utente](#3-identità-gestita-assegnata-dallutente)
4. [Storage account](#4-storage-account)
5. [Application Insights](#5-application-insights)
6. [Service Bus: namespace, coda, SAS e RBAC](#6-service-bus-namespace-coda-sas-e-rbac)
7. [Key Vault](#7-key-vault)
8. [Workspace Sentinel: DCE, tabella personalizzata e DCR](#8-workspace-sentinel-dce-tabella-personalizzata-e-dcr)
9. [Function App Flex Consumption](#9-function-app-flex-consumption)
10. [Pubblicazione del codice della Function](#10-pubblicazione-del-codice-della-function)
11. [Workbook Sentinel](#11-workbook-sentinel)
12. [Regola di analisi Sentinel (facoltativa)](#12-regola-di-analisi-sentinel-facoltativa)
13. [Service hook Azure DevOps](#13-service-hook-azure-devops)
14. [Verifica end-to-end](#14-verifica-end-to-end)
15. [Rete privata hub & spoke (facoltativa)](#15-rete-privata-hub--spoke-facoltativa)
16. [Riepilogo delle assegnazioni di ruolo](#16-riepilogo-delle-assegnazioni-di-ruolo)

---

## 0. Prerequisiti e valori da annotare

### Prerequisiti

- Workspace Log Analytics esistente con **Microsoft Sentinel abilitato**.
- Organizzazione Azure DevOps Services con **Advanced Security** attivo sui repository.
- Permessi Azure:
  - sul gruppo di risorse applicativo: creazione risorse e assegnazione ruoli (ad esempio **Owner**, oppure **Contributor** + **Role Based Access Control Administrator**/**User Access Administrator**);
  - sul gruppo di risorse del workspace: creazione di DCE, DCR, tabelle, workbook e regole Sentinel, più assegnazione ruoli sulla DCR (ad esempio **Contributor** + **Microsoft Sentinel Contributor** + **Role Based Access Control Administrator**).
- Permessi Azure DevOps: **Project Administrator** (o permessi *Edit/View subscriptions* sui service hook).
- Per la pubblicazione del codice: .NET 10 SDK; per le alternative grafiche anche Visual Studio Code con estensione **Azure Functions**, oppure Visual Studio.

### Scheda dei valori

Compila questa tabella durante la procedura: i valori servono nei passaggi successivi.

| Valore | Esempio | Dove si ottiene |
| --- | --- | --- |
| Tenant Microsoft Entra | GUID | Microsoft Entra ID > Overview > Tenant ID |
| Sottoscrizione applicativa | `xxxxxxxx-...` | Passaggio 2 |
| Gruppo di risorse applicativo | `rg-ghas-sentinel-prod` | Passaggio 2 |
| Area applicativa | `West Europe` | Passaggio 2 (deve supportare Flex Consumption) |
| Sottoscrizione / gruppo di risorse / nome / area del workspace | `rg-sentinel`, `law-sentinel`, `West Europe` | Workspace esistente |
| Nome identità gestita | `id-ghas-prod` | Passaggio 3 |
| Client ID dell'identità | GUID | Passaggio 3, **Overview** |
| Nome storage account | `stghasprod001` | Passaggio 4 |
| Nome Application Insights | `appi-ghas-prod` | Passaggio 5 |
| Namespace Service Bus | `sb-ghas-prod` | Passaggio 6 |
| Nome coda | `ghas` (obbligatorio in minuscolo, coerente con la Function e gli script) | Passaggio 6 |
| Nome Key Vault | `kv-ghas-prod` | Passaggio 7 |
| URI Logs Ingestion della DCR (oppure della DCE) | `https://...ingest.monitor.azure.com` | Passaggio 8 |
| Immutable ID della DCR | `dcr-xxxxxxxx...` | Passaggio 8 |
| Nome stream della DCR | `Custom-GHASAlerts_CL` | Passaggio 8 |
| Nome Function App | `func-ghas-prod` | Passaggio 9 |

> I nomi di storage account, Service Bus, Key Vault e Function App devono essere **univoci a livello globale**.


### Preparazione Azure CLI

Esegui prima i comandi di ogni sezione nell'ordine indicato. I passaggi nel portale sono riportati come alternativa. Requisiti:

- **PowerShell 7.4 o successivo**: i comandi usano l'operatore ternario e arrestano l'esecuzione se un comando nativo fallisce;
- Azure CLI aggiornata (`az upgrade`) ed estensione `log-analytics` per la verifica del passaggio 14;
- esegui i comandi dalla radice del repository e nella stessa sessione, perché i passaggi successivi riusano le variabili.
- Verifica di lavorare sul tenant e sulle sottoscrizioni corretti. I comandi creano o aggiornano risorse reali: non riutilizzare nomi di risorse esistenti senza averne valutato l'impatto.
- Le assegnazioni RBAC possono richiedere diversi minuti per propagarsi. Non ripetere una creazione fallita senza prima verificare cosa è già stato creato.

Per la query facoltativa del passaggio 14, installa l'estensione una volta con `az extension add --name log-analytics`; per controllare se è già presente usa `az extension list -o table`.

Variabili comuni, da impostare una volta per sessione:

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$tenantId   = '<tenant-id>'
$networkMode = 'Public' # Public or Private
$appSub     = '<application-subscription-id>'
$rg         = 'rg-ghas-sentinel-prod'
$location   = 'westeurope'
$wsSub      = '<workspace-subscription-id>'
$wsRg       = 'rg-sentinel'
$wsName     = 'law-sentinel'
$wsLocation = 'westeurope'
$idName     = 'id-ghas-prod'
$st         = 'stghasprod001'
$appi       = 'appi-ghas-prod'
$sb         = 'sb-ghas-prod'
$queue      = 'ghas'
$kv         = 'kv-ghas-prod'
$dcrName    = 'dcr-ghas-prod'
$func       = 'func-ghas-prod'
$stream     = 'Custom-GHASAlerts_CL'
$workbookName = '<stable-workbook-guid>'
$ruleName     = '<stable-rule-guid>'

if ($networkMode -notin @('Public', 'Private')) { throw 'Set networkMode to Public or Private.' }
$dataNetworkAccess = if ($networkMode -eq 'Private') { 'Disabled' } else { 'Enabled' }
$dataNetworkDefault = if ($networkMode -eq 'Private') { 'Deny' } else { 'Allow' }
$privateDataNetwork = if ($networkMode -eq 'Private') { 'true' } else { 'false' }
az login --tenant $tenantId
az account set --subscription $appSub
$wsId = az monitor log-analytics workspace show --subscription $wsSub -g $wsRg -n $wsName --query id -o tsv
az monitor log-analytics workspace show --subscription $wsSub -g $wsRg -n $wsName --query '{id:id,location:location}' -o json
```

Imposta `$tenantId` sul tenant che ha accesso alle sottoscrizioni applicativa e del workspace. Genera due GUID una sola volta con `[guid]::NewGuid().Guid` e conservali per aggiornare le stesse risorse. Verifica che il workspace sia già abilitato a Sentinel e che `$wsLocation` corrisponda alla sua area. Non salvare PAT, chiavi Function o stringhe SAS nel notebook.

Scegli `Public` solo se le policy consentono l'accesso pubblico a storage e Key Vault. `Private` crea una rete dati dedicata: quattro private endpoint, zone DNS e VNet `10.74.0.0/24`, con costi aggiuntivi. Verifica che l'intervallo non sia in conflitto con reti collegate e che il provider `Microsoft.App` sia registrato. Service Bus, Monitor e il webhook autenticato restano pubblici; le operazioni dirette sui dati di storage e Key Vault richiedono un client connesso alla rete privata. Per un hub & spoke esistente usa invece il [passaggio 15](#15-rete-privata-hub--spoke-facoltativa).

---

## 1. Alternativa rapida: modello personalizzato dal portale

Questa sezione è **facoltativa e non fa parte dell'installazione manuale risorsa per risorsa**. Se usi il modello con CLI o portale, non eseguire i passaggi di creazione 3–9 e 11–12: la distribuzione crea risorse con nomi generati, diversi dalle variabili di esempio. Usa i valori degli output per pubblicazione, hook e verifica; crea prima il gruppo del passaggio 2.

### Azure CLI

Usa direttamente `infra/main.bicep`, senza dover rigenerare `main.json`. Crea prima il gruppo di risorse ([passaggio 2](#2-gruppo-di-risorse)).

```powershell
az deployment group create -g $rg --template-file infra/main.bicep `
  --parameters environmentName=prod workspaceSubscriptionId=$wsSub workspaceResourceGroup=$wsRg `
               workspaceName=$wsName workspaceRegion=$wsLocation enableAnalyticsRule=true `
               serviceHookDeliveryMode=Webhook privateDataNetwork=$privateDataNetwork `
  --query properties.outputs
```

Per una rete hub & spoke esistente, copia invece `infra/private-network.example.bicepparam`, compila i valori e usa `az deployment group create -g $rg --parameters <file>.bicepparam`. Annota gli output e imposta `$func`, `$sb`, `$queue` e `$kv` sui nomi restituiti prima dei passaggi [10](#10-pubblicazione-del-codice-della-function), [13](#13-service-hook-azure-devops) e [14](#14-verifica-end-to-end).

### Alternativa nel portale

1. Rigenera `infra/main.json` dal Bicep corrente: in Visual Studio Code, con l'estensione **Bicep**, fai clic destro su `infra/main.bicep` > **Build ARM Template**. Il file `infra/main.json` presente nel repository potrebbe non essere allineato al Bicep.
2. Nel portale Azure cerca **Deploy a custom template** (Distribuisci un modello personalizzato) > **Build your own template in the editor** > **Load file** > seleziona `infra/main.json` > **Save**.
3. Seleziona sottoscrizione e gruppo di risorse applicativo, quindi compila i parametri: `environmentName`, `workspaceSubscriptionId`, `workspaceResourceGroup`, `workspaceName`, `workspaceRegion`, `enableAnalyticsRule` (`true` o `false`). Lascia `privateNetwork` vuoto e imposta `privateDataNetwork` su `false` per la rete pubblica o `true` per la rete dati privata dedicata. Lascia `serviceHookDeliveryMode` su `Webhook` (predefinito) oppure imposta `ServiceBus` per usare i service hook Azure Service Bus diretti alla coda (§13.2–13.3); solo in quest'ultimo caso `serviceBusSasEnabled` abilita SAS e il criterio `sendOnly`.
4. **Review + create** > **Create**. Al termine, apri la distribuzione > **Outputs** per leggere i nomi delle risorse.

Il resto di questa guida descrive la procedura completamente manuale, risorsa per risorsa.

---

## 2. Gruppo di risorse

### Azure CLI

```powershell
az group create -n $rg -l $location --tags workload=ghas-sentinel
```

### Alternativa nel portale

1. Portale Azure > **Resource groups** > **+ Create**.
2. Seleziona la **sottoscrizione applicativa**, inserisci il nome e scegli un'**area che supporta Flex Consumption**. Preferibilmente usa la stessa area del workspace.
3. Facoltativo: aggiungi tag (ad esempio `workload=ghas-sentinel`).
4. **Review + create** > **Create**.

---

## 3. Identità gestita assegnata dall'utente

### Azure CLI

```powershell
az identity create -g $rg -n $idName -l $location --output none
$idId          = az identity show -g $rg -n $idName --query id -o tsv
$idClientId    = az identity show -g $rg -n $idName --query clientId -o tsv
$idPrincipalId = az identity show -g $rg -n $idName --query principalId -o tsv
```

### Alternativa nel portale

La Function usa questa identità per storage, Service Bus e Logs Ingestion API. Non vengono usate chiavi.

1. Portale > **Managed Identities** > **+ Create**.
2. Sottoscrizione, gruppo di risorse e area applicativi; nome, ad esempio `id-ghas-prod`.
3. **Review + create** > **Create**.
4. Apri l'identità > **Overview** e annota **Client ID** e **Object (principal) ID**.

---

## 4. Storage account

### Azure CLI

Le chiavi condivise restano disabilitate; la Function usa l'identità gestita. Il contenitore viene creato tramite il piano di controllo (`container-rm`), quindi non serve un ruolo dati per l'utente.

```powershell
az storage account create -g $rg -n $st -l $location --kind StorageV2 --sku Standard_LRS `
  --access-tier Hot --https-only true --min-tls-version TLS1_2 `
  --allow-blob-public-access false --allow-shared-key-access false --public-network-access $dataNetworkAccess --default-action $dataNetworkDefault --bypass None
$stId = az storage account show -g $rg -n $st --query id -o tsv
$actualStorageAccess = az storage account show -g $rg -n $st --query publicNetworkAccess -o tsv
if ($actualStorageAccess -ne $dataNetworkAccess) { throw "Storage network access is $actualStorageAccess, expected $dataNetworkAccess. Check Azure Policy and choose a compatible network mode." }

az storage container-rm create -g $rg --storage-account $st -n function-packages --public-access off

foreach ($role in 'Storage Blob Data Owner', 'Storage Blob Data Contributor',
                  'Storage Queue Data Contributor', 'Storage Table Data Contributor') {
  az role assignment create --assignee-object-id $idPrincipalId --assignee-principal-type ServicePrincipal `
    --role $role --scope $stId --output none
}
```

### Alternativa nel portale

Lo storage ospita lo stato dell'host Functions e il contenitore dei pacchetti di distribuzione.

### 4.1 Creazione

Portale > **Storage accounts** > **+ Create**:

| Scheda | Impostazione | Valore |
| --- | --- | --- |
| Basics | Primary service | Azure Blob Storage or Azure Data Lake Storage Gen 2 (o lascia il valore predefinito) |
| Basics | Performance | Standard |
| Basics | Redundancy | Locally-redundant storage (LRS) |
| Advanced | Require secure transfer | Abilitato |
| Advanced | Allow enabling anonymous access on individual containers | **Disabilitato** |
| Advanced | Enable storage account key access | **Abilitato temporaneamente** (vedi nota) |
| Advanced | Default to Microsoft Entra authorization in the Azure portal | Abilitato |
| Advanced | Minimum TLS version | Version 1.2 |
| Advanced | Access tier | Hot |
| Networking | Network access | Enable public access from all networks (per la distribuzione pubblica) |

> **Nota sulle chiavi:** il modello Bicep disabilita l'accesso con chiave condivisa. Il wizard del portale per la Function App, però, configura inizialmente `AzureWebJobsStorage` con una stringa di connessione. Lascia temporaneamente abilitato l'accesso con chiave e disabilitalo al [passaggio 9.6](#96-disabilitazione-dellaccesso-con-chiave-allo-storage), dopo il passaggio alle identità gestite.

### 4.2 Contenitore dei pacchetti

1. Apri lo storage account > **Data storage** > **Containers** > **+ Container**.
2. Nome: `function-packages`; livello di accesso anonimo: **Private (no anonymous access)**.
3. **Create**.

> Per gestire i contenitori con l'autenticazione Microsoft Entra, il tuo utente deve avere almeno **Storage Blob Data Contributor** sullo storage account.

### 4.3 Ruoli per l'identità gestita

Storage account > **Access control (IAM)** > **+ Add** > **Add role assignment**. Ripeti per ognuno dei ruoli seguenti, selezionando **Managed identity** > **User-assigned managed identity** > l'identità del passaggio 3:

- **Storage Blob Data Owner**
- **Storage Blob Data Contributor**
- **Storage Queue Data Contributor**
- **Storage Table Data Contributor**

---

## 5. Application Insights

### Azure CLI

```powershell
az monitor app-insights component create -g $rg --app $appi -l $location `
  --kind web --application-type web --workspace $wsId
```

### Alternativa nel portale

1. Portale > **Application Insights** > **+ Create**.
2. Gruppo di risorse e area applicativi; nome, ad esempio `appi-ghas-prod`.
3. **Resource mode**: Workspace-based; **Log Analytics Workspace**: seleziona il **workspace Sentinel** (anche se si trova in un'altra sottoscrizione).
4. **Review + create** > **Create**.

---

## 6. Service Bus: namespace, coda, SAS e RBAC

### Azure CLI

```powershell
# Webhook mode: local SAS authentication is disabled.
az servicebus namespace create -g $rg -n $sb -l $location --sku Standard `
  --min-tls 1.2 --disable-local-auth true --public-network-access Enabled

az servicebus queue create -g $rg --namespace-name $sb -n $queue `
  --max-delivery-count 10 --default-message-time-to-live P14D --lock-duration PT5M `
  --enable-dead-lettering-on-message-expiration true `
  --enable-duplicate-detection true --duplicate-detection-history-time-window PT10M

$queueId = az servicebus queue show -g $rg --namespace-name $sb -n $queue --query id -o tsv
az role assignment create --assignee-object-id $idPrincipalId --assignee-principal-type ServicePrincipal `
  --role 'Azure Service Bus Data Receiver' --scope $queueId --output none
az role assignment create --assignee-object-id $idPrincipalId --assignee-principal-type ServicePrincipal `
  --role 'Azure Service Bus Data Sender' --scope $queueId --output none

$sbId = az servicebus namespace show -g $rg -n $sb --query id -o tsv
$diagnosticsFile = [IO.Path]::GetTempFileName()
try {
  @{ properties = @{ workspaceId = $wsId
     logs = @(@{ categoryGroup = 'allLogs'; enabled = $true })
     metrics = @(@{ category = 'AllMetrics'; enabled = $true }) } } |
    ConvertTo-Json -Depth 6 | Set-Content -Path $diagnosticsFile -Encoding utf8
  az rest --method put --url "https://management.azure.com${sbId}/providers/Microsoft.Insights/diagnosticSettings/servicebus-to-sentinel?api-version=2021-05-01-preview" `
    --body "@$diagnosticsFile" --output none
} finally {
  Remove-Item -LiteralPath $diagnosticsFile -Force
}
```

Solo per gli hook diretti SAS abilita la local authentication sul namespace e crea il criterio `sendOnly` sulla coda prima del passaggio 13.3:

```powershell
az servicebus namespace update -g $rg -n $sb --disable-local-auth false
az servicebus queue authorization-rule create -g $rg --namespace-name $sb --queue-name $queue `
  -n sendOnly --rights Send
```

### Alternativa nel portale

### 6.1 Namespace

Portale > **Service Bus** > **+ Create**:

| Scheda | Impostazione | Valore |
| --- | --- | --- |
| Basics | Pricing tier | **Standard** (Premium solo per la rete privata, vedi [passaggio 15](#15-rete-privata-hub--spoke-facoltativa)) |
| Advanced | Minimum TLS version | 1.2 |
| Advanced | Local Authentication | **Disabled** con il webhook predefinito; **Enabled** solo per i service hook Azure Service Bus in modalità SAS |
| Networking | Connectivity method | Public access |

**Review + create** > **Create**.

### 6.2 Coda

Namespace > **Entities** > **Queues** > **+ Queue**:

| Impostazione | Valore |
| --- | --- |
| Name | `ghas` |
| Max delivery count | `10` |
| Message time to live | `14` giorni |
| Lock duration | `5` minuti |
| Enable dead lettering on message expiration | Abilitato |
| Enable duplicate detection | Abilitato, finestra di `10` minuti |
| Enable sessions / partitioning | Disabilitato |

> Il rilevamento dei duplicati può essere impostato **solo alla creazione** della coda.

### 6.3 Criterio SAS di sola invio (solo service hook Azure Service Bus con SAS)

Salta questo passaggio se usi il webhook predefinito (§13.1).

1. Apri la coda `ghas` > **Settings** > **Shared access policies** > **+ Add**.
2. Nome: `sendOnly`; seleziona **solo Send**; **Create**.
3. Apri `sendOnly` e copia la **Primary Connection String** solo quando serve nel [passaggio 13](#13-service-hook-azure-devops). Rimuovi il suffisso `;EntityPath=ghas` prima di usarla nel service hook.

### 6.4 Ruolo di ricezione per la Function

Coda `ghas` > **Access control (IAM)** > **+ Add** > **Add role assignment** > **Azure Service Bus Data Receiver** > **Managed identity** > l'identità del passaggio 3 > **Review + assign**.

Ripeti l'assegnazione con **Azure Service Bus Data Sender** sulla stessa coda: la nuova Function HTTP riceve il webhook e accoda l'evento usando questa identità. Il ruolo Receiver continua a servire alla Function di elaborazione.

### 6.5 Impostazione di diagnostica

1. Namespace > **Monitoring** > **Diagnostic settings** > **+ Add diagnostic setting**.
2. Nome: `servicebus-to-sentinel`.
3. Seleziona il gruppo di categorie **allLogs** e la categoria **AllMetrics**.
4. **Destination details** > **Send to Log Analytics workspace** > workspace Sentinel.
5. **Save**.

---

## 7. Key Vault

### Azure CLI

```powershell
az keyvault create -g $rg -n $kv -l $location --sku standard --enable-rbac-authorization true `
  --retention-days 7 --public-network-access $dataNetworkAccess --default-action $dataNetworkDefault --bypass None
$kvId = az keyvault show -n $kv --query id -o tsv
$actualVaultAccess = az keyvault show -n $kv --query properties.publicNetworkAccess -o tsv
if ($actualVaultAccess -ne $dataNetworkAccess) { throw "Key Vault network access is $actualVaultAccess, expected $dataNetworkAccess. Check Azure Policy and choose a compatible network mode." }
```

Prima del passaggio 9 configura la rete dati dedicata se hai scelto `Private`:

```powershell
$functionNetworkArgs = @()
if ($networkMode -eq 'Private') {
  $providerState = az provider show --namespace Microsoft.App --query registrationState -o tsv
  if ($providerState -ne 'Registered') { throw 'Register Microsoft.App in the application subscription before deploying the private network.' }
  $network = az deployment group create -g $rg --template-file infra\private-data-network.bicep `
    --parameters location=$location storageResourceId=$stId keyVaultResourceId=$kvId --query properties.outputs -o json | ConvertFrom-Json
  if (-not $network.virtualNetworkId.value -or -not $network.integrationSubnetId.value) { throw 'Private network deployment did not return the required IDs.' }
  $functionNetworkArgs = @('--vnet', $network.virtualNetworkId.value, '--subnet', $network.integrationSubnetId.value)
}
```

Il template riusa i moduli Bicep di rete del progetto. Attendi che gli endpoint siano approvati e DNS propagato prima della pubblicazione; controlla la connettività effettiva se la distribuzione fallisce. Non usare questa rete dedicata insieme ai parametri hub & spoke del passaggio 15.

Solo se l'utente interattivo deve salvare segreti, assegna il ruolo dati seguente. Per identità non interattive assegna il ruolo all'identità effettiva:

```powershell
$me = az ad signed-in-user show --query id -o tsv
az role assignment create --assignee-object-id $me --assignee-principal-type User `
  --role 'Key Vault Secrets Officer' --scope $kvId --output none
```

Per salvare la stringa SAS senza stamparla, usa lo script del [passaggio 13](#13-service-hook-azure-devops) con `-KeyVaultName`, oppure:

```powershell
$sas = (az servicebus queue authorization-rule keys list -g $rg --namespace-name $sb --queue-name $queue `
  -n sendOnly --query primaryConnectionString -o tsv) -replace ';EntityPath=[^;]*', ''
az keyvault secret set --vault-name $kv -n ghas-service-hook-send --value $sas --output none
Remove-Variable sas
```

### Alternativa nel portale

Usato facoltativamente per conservare la stringa di connessione SAS dei service hook.

1. Portale > **Key vaults** > **+ Create**.
2. **Basics**: gruppo di risorse e area applicativi; **Pricing tier**: Standard; **Days to retain deleted vaults**: `7`; **Purge protection**: disabilitata per la distribuzione pubblica (abilitata per quella privata; non può essere disabilitata in seguito).
3. **Access configuration** > **Permission model**: **Azure role-based access control**.
4. **Networking**: accesso pubblico da tutte le reti (distribuzione pubblica).
5. **Review + create** > **Create**.
6. Per salvare segreti, assegna al tuo utente **Key Vault Secrets Officer** sul vault (**Access control (IAM)**).

Per salvare la stringa SAS: Key Vault > **Objects** > **Secrets** > **+ Generate/Import** > nome `ghas-service-hook-send` > valore: stringa di connessione senza `EntityPath` > **Create**. Non condividere né incollare questo valore in file o ticket.

---

## 8. Workspace Sentinel: DCE, tabella personalizzata e DCR

### Azure CLI

A differenza del portale, la CLI non richiede una DCE nella distribuzione pubblica: la DCR viene creata con `kind: Direct` e usa il proprio endpoint di ingestione, come in `infra/workspace.bicep`. DCR e altre risorse Sentinel usano `az rest` con le stesse versioni API del Bicep, quindi non servono estensioni aggiuntive.

```powershell
$columns = [ordered]@{
  TimeGenerated = 'datetime'; EventId = 'string'; EventType = 'string'; EventAction = 'string'
  OrganizationUrl = 'string'; ProjectId = 'string'; ProjectName = 'string'; RepositoryName = 'string'
  RepositoryUrl = 'string'; GitRef = 'string'; AlertId = 'long'; AlertType = 'string'
  Severity = 'string'; Title = 'string'; State = 'string'; ToolName = 'string'
  RuleId = 'string'; RuleName = 'string'; RuleHelp = 'string'
  IntroducedDate = 'datetime'; FirstSeenDate = 'datetime'; LastSeenDate = 'datetime'; FixedDate = 'datetime'
  DismissalType = 'string'; DismissalMessage = 'string'; StateChangedBy = 'string'; AlertUrl = 'string'
  PhysicalLocations = 'dynamic'; LogicalLocations = 'dynamic'; Tools = 'dynamic'; RawEvent = 'dynamic'
}

# Custom table GHASAlerts_CL
$tableColumns = $columns.GetEnumerator() | ForEach-Object {
  '{0}={1}' -f $_.Key, ($_.Value -eq 'datetime' ? 'dateTime' : $_.Value)
}
az monitor log-analytics workspace table create --subscription $wsSub -g $wsRg --workspace-name $wsName `
  -n GHASAlerts_CL --columns @tableColumns --output none

# Direct DCR without a DCE
$dcrId = "/subscriptions/$wsSub/resourceGroups/$wsRg/providers/Microsoft.Insights/dataCollectionRules/$dcrName"
$dcrUrl = "https://management.azure.com${dcrId}?api-version=2023-03-11"
$streamColumns = @($columns.GetEnumerator() | ForEach-Object { @{ name = $_.Key; type = $_.Value } })
$dcrFile = [IO.Path]::GetTempFileName()
@{
  location   = $wsLocation
  kind       = 'Direct'
  properties = @{
    streamDeclarations = @{ $stream = @{ columns = $streamColumns } }
    destinations       = @{ logAnalytics = @(@{ name = 'sentinelWorkspace'; workspaceResourceId = $wsId }) }
    dataFlows          = @(@{
      streams = @($stream); destinations = @('sentinelWorkspace')
      outputStream = $stream; transformKql = 'source'
    })
  }
} | ConvertTo-Json -Depth 10 | Set-Content -Path $dcrFile -Encoding utf8
try {
  az rest --method put --url $dcrUrl --body "@$dcrFile" --output none
} finally {
  Remove-Item -LiteralPath $dcrFile -Force
}

$dcrImmutableId    = az rest --method get --url $dcrUrl --query properties.immutableId -o tsv
$ingestionEndpoint = az rest --method get --url $dcrUrl --query properties.endpoints.logsIngestion -o tsv

az role assignment create --assignee-object-id $idPrincipalId --assignee-principal-type ServicePrincipal `
  --role 'Monitoring Metrics Publisher' --scope $dcrId --output none
```

### Alternativa nel portale

Queste risorse vanno create nel **gruppo di risorse e nell'area del workspace**. Il percorso CLI pubblico usa l'endpoint diretto della DCR; la procedura alternativa del portale qui sotto usa una DCE. Per la rete privata segui le varianti del passaggio 15 prima di creare la DCR.

### 8.1 Data Collection Endpoint (DCE)

1. Portale > **Monitor** > **Settings** > **Data Collection Endpoints** > **+ Create**.
2. Nome, ad esempio `dce-ghas-prod`; sottoscrizione e gruppo di risorse del workspace; **area uguale al workspace**.
3. **Review + create** > **Create**.
4. Apri la DCE > **Overview** e annota **Logs Ingestion** (URI).

### 8.2 Tabella `GHASAlerts_CL` e DCR

1. Portale > **Log Analytics workspaces** > workspace Sentinel > **Settings** > **Tables** > **+ Create** > **New custom log (DCR-based)**.
2. **Table name**: `GHASAlerts` (il portale aggiunge automaticamente `_CL`).
3. **Data collection rule**: **Create a new data collection rule**; sottoscrizione e gruppo di risorse del workspace; nome, ad esempio `dcr-ghas-prod`.
4. **Data collection endpoint**: la DCE del passaggio 8.1. **Next**.
5. **Browse for files** > seleziona [`sentinel/ghas-table-sample.json`](../sentinel/ghas-table-sample.json) dal repository. Il file contiene solo dati fittizi che servono a definire lo schema; non vengono inseriti nella tabella.
6. Seleziona **Transformation editor**, incolla la trasformazione seguente, **Run** e poi **Apply**:

   ```kusto
   source
   | extend
       TimeGenerated = todatetime(TimeGenerated),
       AlertId = tolong(AlertId),
       IntroducedDate = todatetime(IntroducedDate),
       FirstSeenDate = todatetime(FirstSeenDate),
       LastSeenDate = todatetime(LastSeenDate),
       FixedDate = todatetime(FixedDate),
       PhysicalLocations = todynamic(PhysicalLocations),
       LogicalLocations = todynamic(LogicalLocations),
       Tools = todynamic(Tools),
       RawEvent = todynamic(RawEvent)
   | project
       TimeGenerated, EventId, EventType, EventAction, OrganizationUrl,
       ProjectId, ProjectName, RepositoryName, RepositoryUrl, GitRef,
       AlertId, AlertType, Severity, Title, State, ToolName,
       RuleId, RuleName, RuleHelp,
       IntroducedDate, FirstSeenDate, LastSeenDate, FixedDate,
       DismissalType, DismissalMessage, StateChangedBy, AlertUrl,
       PhysicalLocations, LogicalLocations, Tools, RawEvent
   ```

7. Verifica lo schema risultante. I tipi devono essere:

   | Colonne | Tipo |
   | --- | --- |
   | `TimeGenerated`, `IntroducedDate`, `FirstSeenDate`, `LastSeenDate`, `FixedDate` | datetime |
   | `AlertId` | long |
   | `PhysicalLocations`, `LogicalLocations`, `Tools`, `RawEvent` | dynamic |
   | Tutte le altre | string |

8. **Next** > **Create**.

### 8.3 Valori della DCR

1. Portale > **Monitor** > **Data Collection Rules** > la DCR creata > **Overview** > **JSON View**.
2. Annota:
   - `immutableId` (inizia con `dcr-`);
   - il nome dello stream in `streamDeclarations` (atteso `Custom-GHASAlerts_CL`). Se il nome è diverso, usa quello mostrato nel JSON.
3. Verifica che `dataCollectionEndpointId` punti alla DCE del passaggio 8.1.

### 8.4 Autorizzazione all'invio dei log

DCR > **Access control (IAM)** > **+ Add** > **Add role assignment** > **Monitoring Metrics Publisher** > **Managed identity** > l'identità del passaggio 3 > **Review + assign**.

> La propagazione dell'assegnazione può richiedere fino a 30 minuti. Nel frattempo, la Function potrebbe ricevere errori `403`; i messaggi vengono ritentati da Service Bus.

---

## 9. Function App Flex Consumption

### Azure CLI

Il piano Flex Consumption viene creato automaticamente da `--flexconsumption-location`. Attendi la propagazione dei ruoli storage prima di creare la Function. Verifica che la regione supporti `dotnet-isolated` versione `10.0` con `az functionapp list-flexconsumption-runtimes --location $location --runtime dotnet-isolated`.

```powershell
az functionapp create -g $rg -n $func --flexconsumption-location $location `
  --runtime dotnet-isolated --runtime-version 10.0 --instance-memory 2048 --maximum-instance-count 40 `
  --storage-account $st --app-insights $appi --assign-identity $idId --https-only true `
  --deployment-storage-name $st --deployment-storage-container-name function-packages `
  --deployment-storage-auth-type UserAssignedIdentity --deployment-storage-auth-value $idId @functionNetworkArgs

az functionapp config appsettings set -g $rg -n $func --output none --settings `
  "AzureWebJobsStorage__accountName=$st" `
  'AzureWebJobsStorage__credential=managedidentity' `
  "AzureWebJobsStorage__clientId=$idClientId" `
  'AzureCredentialMode=ManagedIdentity' `
  "ManagedIdentityClientId=$idClientId" `
  "QueueName=$queue" `
  "ServiceBusConnection__fullyQualifiedNamespace=$sb.servicebus.windows.net" `
  'ServiceBusConnection__credential=managedidentity' `
  "ServiceBusConnection__clientId=$idClientId" `
  "LogsIngestion__Endpoint=$ingestionEndpoint" `
  "LogsIngestion__DcrImmutableId=$dcrImmutableId" `
  "LogsIngestion__StreamName=$stream" `
  'Privacy__IncludeLocations=false' `
  'Privacy__IncludeRawEvent=false'

$settings = az functionapp config appsettings list -g $rg -n $func -o json | ConvertFrom-Json
$keySettings = @($settings | Where-Object name -in @('AzureWebJobsStorage', 'DEPLOYMENT_STORAGE_CONNECTION_STRING') | ForEach-Object name)
if ($keySettings.Count) {
  az functionapp config appsettings delete -g $rg -n $func --setting-names @keySettings --output none
}

az functionapp config set -g $rg -n $func --min-tls-version 1.2 --output none

```

`APPLICATIONINSIGHTS_CONNECTION_STRING` viene impostata da `--app-insights`. Per modificare la scalabilità in seguito: `az functionapp scale config set -g $rg -n $func --maximum-instance-count 40 --instance-memory 2048`.

Pubblica il codice (§10), verifica avvio e ruoli e controlla che l'accesso con chiave sia ancora disabilitato:

```powershell
if ((az storage account show -g $rg -n $st --query allowSharedKeyAccess -o tsv) -ne 'false') { throw 'Storage shared-key access must remain disabled.' }
```

### Alternativa nel portale

### 9.1 Creazione

Portale > **Create a resource** > **Function App** > **Create** > **Flex Consumption** > **Select**:

| Scheda | Impostazione | Valore |
| --- | --- | --- |
| Basics | Resource group / Region | Applicativi |
| Basics | Function App name | ad esempio `func-ghas-prod` |
| Basics | Runtime stack / Version | **.NET** / **10 (isolated worker model)** |
| Basics | Instance size | **2048 MB** |
| Storage | Storage account | storage account del passaggio 4 |
| Networking | Enable public access | **On**, anche con backend privati: Azure DevOps deve raggiungere il webhook HTTPS autenticato |
| Monitoring | Enable Application Insights | Sì, seleziona la risorsa del passaggio 5 |
| Authentication (se presente) | Host storage / Deployment storage | **Managed identity** > identità assegnata dall'utente del passaggio 3 |
| Authentication (se presente) | Application Insights | **Connection string**/**Secrets**, come nel modello Bicep. Se scegli l'identità gestita, mantieni l'impostazione `APPLICATIONINSIGHTS_AUTHENTICATION_STRING` creata dal wizard e verifica che l'identità abbia **Monitoring Metrics Publisher** su Application Insights |
| Deployment | Continuous deployment | Disabilitato |

**Review + create** > **Create**.

> Se il wizard propone di creare un nuovo storage account o una nuova istanza di Application Insights, seleziona quelli già creati.

### 9.2 Identità gestita

Function App > **Settings** > **Identity** > **User assigned** > **+ Add** > identità del passaggio 3 > **Add**.

### 9.3 Archiviazione dei pacchetti di distribuzione

Function App > **Settings** > **Deployment settings**:

1. **Application package location**: storage account del passaggio 4, contenitore `function-packages`.
2. **Storage authentication**: **User assigned identity** > identità del passaggio 3.
3. **Save**.

### 9.4 Scalabilità

Function App > **Settings** > **Scale and concurrency**: **Maximum instance count** `40`; **Instance memory** `2048 MB`; **Save**.

### 9.5 Variabili d'ambiente

Function App > **Settings** > **Environment variables** > **App settings**. Aggiungi o aggiorna i valori seguenti, quindi **Apply** > **Confirm**:

| Nome | Valore |
| --- | --- |
| `AzureWebJobsStorage__accountName` | `<nome storage account>` |
| `AzureWebJobsStorage__credential` | `managedidentity` |
| `AzureWebJobsStorage__clientId` | `<client ID identità>` |
| `AzureCredentialMode` | `ManagedIdentity` |
| `ManagedIdentityClientId` | `<client ID identità>` |
| `QueueName` | `ghas` |
| `ServiceBusConnection__fullyQualifiedNamespace` | `<namespace>.servicebus.windows.net` |
| `ServiceBusConnection__credential` | `managedidentity` |
| `ServiceBusConnection__clientId` | `<client ID identità>` |
| `LogsIngestion__Endpoint` | `<URI Logs Ingestion della DCE>` |
| `LogsIngestion__DcrImmutableId` | `<immutableId della DCR>` |
| `LogsIngestion__StreamName` | `Custom-GHASAlerts_CL` (o il nome letto nel passaggio 8.3) |
| `APPLICATIONINSIGHTS_CONNECTION_STRING` | Valore già impostato dal wizard (da Application Insights > **Overview** > **Connection String**) |
| `Privacy__IncludeLocations` | `false` |
| `Privacy__IncludeRawEvent` | `false` |

Rimuovi quindi, se presenti, le impostazioni basate su chiave:

- `AzureWebJobsStorage` (stringa di connessione);
- `DEPLOYMENT_STORAGE_CONNECTION_STRING`.

> Non aggiungere `FUNCTIONS_WORKER_RUNTIME`, `FUNCTIONS_EXTENSION_VERSION` o `WEBSITE_RUN_FROM_PACKAGE`: in Flex Consumption runtime e versione sono configurati dalla piattaforma e il pacchetto viene letto dal contenitore di distribuzione.

### 9.6 Disabilitazione dell'accesso con chiave allo storage

Dopo aver pubblicato il codice (§10), salvato le impostazioni e verificato che la Function App si avvii senza errori:

1. Storage account > **Settings** > **Configuration**.
2. **Allow storage account key access**: **Disabled** > **Save**.

### 9.7 Impostazioni di sicurezza generali

Function App > **Settings** > **Configuration** > **General settings**: **HTTPS Only** attivato e **Minimum Inbound TLS Version** `1.2` > **Save**.

---

## 10. Pubblicazione del codice della Function

Il progetto è `src/Ghas.Sentinel.Function`. Il codice C# compilato non può essere modificato o pubblicato dall'editor del portale.

### Azure CLI (zip deploy)


Richiede .NET SDK 10 e Azure CLI aggiornata. L'utente deve avere almeno **Website Contributor** sulla Function App.

```powershell
$packageDir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().Guid)
$packageZip = "$packageDir.zip"
try {
  dotnet publish src\Ghas.Sentinel.Function\Ghas_Sentinel_Function.csproj -c Release -o $packageDir
  Compress-Archive -Path "$packageDir\*" -DestinationPath $packageZip
  az functionapp deployment source config-zip -g $rg -n $func --src $packageZip
} finally {
  if (Test-Path -LiteralPath $packageZip) { Remove-Item -LiteralPath $packageZip -Force }
  if (Test-Path -LiteralPath $packageDir) { Remove-Item -LiteralPath $packageDir -Recurse -Force }
}
```

Note:

- Lo zip deve contenere il **contenuto** della cartella `publish` (incluso `host.json` alla radice), non la cartella stessa.
- Su Flex Consumption il pacchetto viene caricato nel contenitore `function-packages` configurato in **Deployment settings** con l'identità gestita, quindi funziona anche con l'accesso tramite chiave condivisa disabilitato.
- In alternativa, con Azure Functions Core Tools: `func azure functionapp publish <function-app>` eseguito da `src\Ghas.Sentinel.Function`.
- La configurazione webhook richiede accesso HTTPS pubblico alla Function; non disabilitare `publicNetworkAccess` (§15). Se l'organizzazione richiede ingresso completamente privato, il webhook necessita di un relay esterno, non incluso in questo progetto.

### Alternativa con gli strumenti grafici

### Alternativa: Visual Studio Code

1. Apri la cartella del repository in VS Code e accedi ad Azure dall'estensione **Azure Resources**.
2. Visualizza **Command Palette** > **Azure Functions: Deploy to Function App...**.
3. Seleziona il progetto `src/Ghas.Sentinel.Function`, la sottoscrizione e la Function App del passaggio 9.
4. Conferma la distribuzione e attendi il messaggio di completamento.

### Alternativa: Visual Studio

1. Fai clic destro sul progetto `Ghas.Sentinel.Function` > **Publish**.
2. **Azure** > **Azure Function App (Linux)** > seleziona la Function App esistente.
3. **Finish** > **Publish**.

### Verifica con Azure CLI

Per verificare le funzioni:

```powershell
az functionapp function list -g $rg -n $func --query '[].name' -o tsv
```

### Verifica nel portale

Function App > **Overview** > scheda **Functions**: devono essere presenti `ReceiveGhasAlert` (HTTP) e `ProcessGhasAlert` (Service Bus). In **Monitoring** > **Log stream** non devono comparire errori di avvio o autorizzazione. Crea una chiave dedicata per `ReceiveGhasAlert` e non usare chiavi host/master.

---

## 11. Workbook Sentinel

### Azure CLI

Riusa lo stesso GUID per aggiornare il workbook senza crearne un duplicato.

```powershell
$workbookUrl = "https://management.azure.com/subscriptions/$wsSub/resourceGroups/$wsRg/providers/Microsoft.Insights/workbooks/${workbookName}?api-version=2022-04-01"
$workbookFile = [IO.Path]::GetTempFileName()
@{
  location   = $wsLocation
  kind       = 'shared'
  properties = @{
    displayName    = 'GitHub Advanced Security alerts'
    description    = 'GHAS alert triage with optional ingestion and queue health panels.'
    category       = 'sentinel'
    serializedData = Get-Content sentinel/ghas-workbook.json -Raw
    sourceId       = $wsId
    version        = '1.0'
  }
} | ConvertTo-Json -Depth 5 | Set-Content -Path $workbookFile -Encoding utf8
try {
  az rest --method put --url $workbookUrl --body "@$workbookFile" --output none
} finally {
  Remove-Item -LiteralPath $workbookFile -Force
}
```

### Alternativa nel portale

1. Apri Microsoft Sentinel (portale Azure oppure portale Microsoft Defender) > workspace Sentinel > **Workbooks** > **+ New** / **+ Add workbook**.
2. Seleziona **Edit** > icona **Advanced Editor** (`</>`) > **Gallery Template**.
3. Sostituisci tutto il contenuto con quello di [`sentinel/ghas-workbook.json`](../sentinel/ghas-workbook.json) > **Apply**.
4. **Done editing** > **Save** (icona disco):
   - **Title**: `GitHub Advanced Security alerts`; **Save to**: **Shared reports**;
   - sottoscrizione e gruppo di risorse del workspace;
   - **Location**: area del workspace.
5. **Apply**.

---

## 12. Regola di analisi Sentinel (facoltativa)

### Azure CLI

Riusa lo stesso GUID per aggiornare la regola senza crearne un duplicato.

```powershell
$ruleUrl = "https://management.azure.com${wsId}/providers/Microsoft.SecurityInsights/alertRules/${ruleName}?api-version=2023-02-01"
$ruleFile = [IO.Path]::GetTempFileName()
@{
  kind       = 'Scheduled'
  properties = @{
    displayName           = 'GHAS active secret alert'
    description           = 'Creates a Sentinel incident when GHAS reports a newly created or backfilled active secret alert.'
    severity              = 'High'
    enabled               = $true
    query                 = Get-Content sentinel/analytics-rule.kql -Raw
    queryFrequency        = 'PT1H'
    queryPeriod           = 'PT1H'
    triggerOperator       = 'GreaterThan'
    triggerThreshold      = 0
    suppressionEnabled    = $false
    suppressionDuration   = 'PT5H'
    tactics               = @('CredentialAccess')
    techniques            = @('T1552')
    incidentConfiguration = @{ createIncident = $true }
    eventGroupingSettings = @{ aggregationKind = 'AlertPerResult' }
  }
} | ConvertTo-Json -Depth 5 | Set-Content -Path $ruleFile -Encoding utf8
try {
  az rest --method put --url $ruleUrl --body "@$ruleFile" --output none
} finally {
  Remove-Item -LiteralPath $ruleFile -Force
}
```

### Alternativa nel portale

Crea un incidente quando viene creato o importato un alert di tipo *secret* ancora attivo.

1. Microsoft Sentinel > **Configuration** > **Analytics** > **+ Create** > **Scheduled query rule**.
2. **General**:

   | Impostazione | Valore |
   | --- | --- |
   | Name | `GHAS active secret alert` |
   | Description | `Creates a Sentinel incident when GHAS reports a newly created or backfilled active secret alert.` |
   | Tactics and techniques | **Credential Access** > **T1552** |
   | Severity | High |
   | Status | Enabled |

3. **Set rule logic**:
   - **Rule query**: incolla il contenuto di [`sentinel/analytics-rule.kql`](../sentinel/analytics-rule.kql);
   - **Run query every**: `1` ora; **Lookup data from the last**: `1` ora;
   - **Generate alert when number of query results**: **Is greater than** `0`;
   - **Event grouping**: **Trigger an alert for each event**;
   - **Suppression**: Off.
4. **Incident settings**: **Create incidents from alerts triggered by this analytics rule**: Enabled; **Alert grouping**: Disabled.
5. **Automated response**: nessuna, salvo requisiti specifici.
6. **Review + create** > **Save**.

---

## 13. Service hook Azure DevOps

Crea **tre sottoscrizioni** per ciascun progetto, una per ogni evento Advanced Security.

Il percorso predefinito è **Azure DevOps > webhook HTTPS > ReceiveGhasAlert > coda ghas > ProcessGhasAlert > Sentinel**. Le due Function sono nella stessa Function App. In alternativa, puoi usare i service hook **Azure Service Bus** che inviano direttamente alla coda (§13.2–13.3): distribuisci l'infrastruttura con `serviceHookDeliveryMode=ServiceBus` (`azd env set SERVICE_HOOK_DELIVERY_MODE ServiceBus`) e non attivarli contemporaneamente al webhook per gli stessi eventi.

| Evento nella UI | Event ID |
| --- | --- |
| Advanced security alert created | `ms.vss-alerts.alert-created-event` |
| Advanced security alert state changed | `ms.vss-alerts.alert-state-changed-event` |
| Advanced security alert updated | `ms.vss-alerts.alert-updated-event` |

Per le notifiche compatte senza `repositoryUrl` e `gitRef`, la Function ricostruisce l'URL del repository da `organizationName`, `teamProjectName` e `repositoryName`, e ricava il riferimento Git da `branchName`. I campi assenti, come titolo o informazioni sul tool, rimangono vuoti: la Function non li recupera separatamente.

La Function elabora fino a 100 messaggi Service Bus per invocazione; ogni messaggio può contenere un evento o un array JSON non vuoto di eventi. Un messaggio non valido viene ritentato senza bloccare gli altri; se un elemento dell'array non è valido, nessun elemento di quel messaggio viene inviato. Se l'invio di una parte dell'array fallisce, l'intero messaggio viene ritentato e gli elementi già ricevuti possono essere duplicati. I lock dei batch non vengono rinnovati automaticamente: l'elaborazione deve terminare entro la durata del lock della coda.

Microsoft annuncia anche un evento per l'aggiornamento della validità dei secret, ma il suo ID e il payload del service hook non sono stati verificati. Non è ancora configurato dallo script né supportato come aggiornamento di validità.

### Azure CLI e script


Lo script `scripts/New-GhasServiceHooks.ps1` supporta `Webhook` (predefinito se `-AuthenticationMode` è omesso), `Sas` e `ServiceConnection`. Controlla tutti e tre gli eventi prima di creare sottoscrizioni e si ferma se trova percorsi duplicati/concorrenti, credenziali o impostazioni differenti. Il comando seguente crea la chiave dedicata `azure-devops` solo se non esiste, altrimenti la riusa senza ruotarla. Richiede un PAT con permessi di gestione dei service hook; eseguilo in un terminale privato, non nel notebook.

```powershell
try {
  $keys = az functionapp function keys list -g $rg -n $func --function-name ReceiveGhasAlert -o json | ConvertFrom-Json -AsHashtable
  if (-not $keys.ContainsKey('azure-devops')) {
    az functionapp function keys set -g $rg -n $func --function-name ReceiveGhasAlert `
      --key-name azure-devops --output none
    $keys = az functionapp function keys list -g $rg -n $func --function-name ReceiveGhasAlert -o json | ConvertFrom-Json -AsHashtable
  }
  if ([string]::IsNullOrWhiteSpace($keys['azure-devops'])) { throw 'Function key is missing.' }
  $env:AZDO_ACCESS_TOKEN = Read-Host 'PAT Azure DevOps' -MaskInput
  $env:GHAS_WEBHOOK_FUNCTION_KEY = $keys['azure-devops']
  .\scripts\New-GhasServiceHooks.ps1 -OrganizationUrl 'https://dev.azure.com/<organization>' `
    -ProjectId '<project-id>' `
    -WebhookUrl "https://$func.azurewebsites.net/api/ghas/events"
} finally {
  Remove-Item Env:AZDO_ACCESS_TOKEN, Env:GHAS_WEBHOOK_FUNCTION_KEY -ErrorAction SilentlyContinue
  Remove-Variable keys -ErrorAction SilentlyContinue
}
```

Il parametro `WebhookUrl` non deve contenere query string: lo script aggiunge `?code=...` usando la chiave d'ambiente e non la stampa. Tratta l'URL salvato nella sottoscrizione come un segreto e limita l'accesso amministrativo.

Per usare invece i service hook Azure Service Bus (infrastruttura con `serviceHookDeliveryMode=ServiceBus`):

```powershell
try {
  $env:AZDO_ACCESS_TOKEN = Read-Host 'PAT Azure DevOps' -MaskInput
  # Direct SAS mode (optionally stores the connection string in Key Vault)
  .\scripts\New-GhasServiceHooks.ps1 -OrganizationUrl 'https://dev.azure.com/<organizzazione>' `
    -ProjectId '<id-progetto>' -NamespaceName $sb -QueueName $queue `
    -ResourceGroup $rg -AuthenticationMode Sas -KeyVaultName $kv
} finally {
  Remove-Item Env:AZDO_ACCESS_TOKEN -ErrorAction SilentlyContinue
}
```

Per la modalità diretta con service connection (§13.2), crea la service connection dalla UI di Azure DevOps, assegna il ruolo al suo service principal e avvia lo script con `-AuthenticationMode ServiceConnection -ServiceConnectionId '<id-service-connection>'`:

```powershell
az role assignment create --assignee '<app-id-service-principal>' `
  --role 'Azure Service Bus Data Sender' --scope $queueId --output none
```

Ripeti lo script per ogni progetto Azure DevOps.

### Alternativa nel portale

### 13.1 Webhook HTTP (predefinito)

1. Pubblica il codice aggiornato e assegna all'identità gestita **Data Sender** e **Data Receiver** sulla coda (§6.4).
2. Function App > **Functions** > **ReceiveGhasAlert** > **Function keys** > crea una chiave dedicata `azure-devops`. Usa una chiave della singola Function, non una chiave host o master.
3. Per ogni evento: Azure DevOps > **Project settings** > **Service hooks** > **Create subscription** > **Web Hooks** > seleziona l'evento Advanced Security; mantieni i filtri desiderati.
4. Azione **Post via HTTP**; URL `https://<function-app>.azurewebsites.net/api/ghas/events?code=<chiave>`.
5. **Resource details to send: All**, **Messages to send: None**, **Detailed messages to send: None**. Non disabilitare la verifica dei certificati.
6. Salva e verifica un evento reale in **History**. Il test manuale è in §14.1.

Il webhook accetta un singolo envelope JSON di uno dei tre eventi, fino a **192 KiB**. Restituisce `202 Accepted` solo dopo l'invio in coda, non dopo l'ingestione in Sentinel. `400` indica payload non valido, `401` chiave mancante/errata, `413` payload troppo grande, `415` Content-Type non JSON, `503` errore transitorio di invio. Le chiamate al broker hanno timeout SDK di 10 secondi e nessun retry interno; controlla i retry e lo stato di probation in Azure DevOps, che non garantisce replay illimitato.

L'ID evento diventa il `MessageId`, così la coda può sopprimere duplicati entro la finestra configurata di 10 minuti. Continua a deduplicare per `EventId` nelle query. Il JSON originale rimane in coda: le impostazioni privacy limitano i record Sentinel, non i dati di trasporto. Non registrare body, chiavi o URL con credenziali nei log.

**Migrazione:** verifica prima il webhook, poi sostituisci esplicitamente le sottoscrizioni dirette durante un cutover controllato. Lo script non sovrascrive né elimina sottoscrizioni e blocca percorsi concorrenti/destinazioni differenti. Conserva la configurazione precedente in modo sicuro per rollback; il backfill recupera gli alert attivi, non le transizioni storiche perse. Per ruotare la chiave, creane una seconda, aggiorna le tre sottoscrizioni, verifica le consegne e solo dopo revoca la precedente.

### 13.2 Alternativa Azure Service Bus: service connection invece della SAS

Con `serviceHookDeliveryMode=ServiceBus` imposta anche `serviceBusSasEnabled=false` (`azd env set SERVICEBUS_SAS_ENABLED false`) se non vuoi usare una chiave SAS:

1. Azure DevOps > **Project settings** > **Service connections** > **New service connection** > **Azure Resource Manager** > **Workload identity federation (automatic)** oppure **(manual)**.
2. Completa la creazione e annota il service principal associato (**Manage App registration**/**Manage service connection roles**).
3. Nel portale Azure, sulla coda `ghas` > **Access control (IAM)** > assegna **Azure Service Bus Data Sender** al service principal.

### 13.3 Alternativa Azure Service Bus: sottoscrizioni dirette alla coda

Per ciascuno dei tre eventi:

1. Azure DevOps > progetto > **Project settings** > **General** > **Service hooks** > **+ Create subscription**.
2. Servizio: **Azure Service Bus** > **Next**.
3. **Trigger**: seleziona l'evento. Filtri **Repository**, **Branch**, **Alert type**, **Severity** e **State**: lascia **[Any]**, salvo esigenze specifiche > **Next**.
4. **Action**: **Send a message to a Service Bus Queue**.
5. Autenticazione:
   - **SAS**: incolla la stringa di connessione del criterio `sendOnly` **senza** `;EntityPath=ghas`;
   - **Service connection**: seleziona la service connection del passaggio 13.2 e inserisci l'host `sb://<namespace>.servicebus.windows.net`.
6. **Queue name**: `ghas`.
7. Seleziona **Send as non-serialized string** (obbligatorio: la Function si aspetta JSON non serializzato da .NET).
8. Lascia i valori predefiniti per i dettagli della risorsa e dei messaggi.
9. **Finish**. Evita **Test** in produzione: un payload di test non valido viene ritentato e può finire nella coda dei messaggi non recapitabili.

> Non creare sottoscrizioni duplicate per lo stesso evento e la stessa coda, altrimenti in Sentinel arriveranno eventi duplicati.

### 13.4 Audit periodico dei service hook (sola lettura)

Il repository include `pipelines/audit-ghas-sentinel.yml` e `scripts/Test-GhasServiceHooks.ps1` per verificare la copertura di tutti i progetti visibili nell'organizzazione:

1. Copia entrambi i file in un repository Azure Repos mantenendo i percorsi, quindi crea una pipeline YAML. La pipeline non ha trigger CI/PR e va avviata manualmente; la pianificazione periodica è facoltativa.
2. Crea la variabile segreta `GhasAuditPat`. L'identità deve poter enumerare **tutti** i progetti, leggere lo stato di abilitazione Advanced Security e visualizzare le sottoscrizioni dei service hook in ciascun progetto. Servono gli scope di lettura Project and Team (`vso.project`), Code (`vso.code`), Advanced Security (`vso.advsec`) e Service Hooks (`vso.hooks`), oltre ai permessi effettivi nei progetti. La pipeline non usa un'identità Azure né modifica risorse.
3. Esegui la pipeline indicando `webhookUrl` (endpoint `/api/ghas/events` **senza** query string) oppure, per i service hook Azure Service Bus, `namespaceName` e `queueName`. Puoi indicare entrambi per confrontare entrambe le destinazioni. Almeno una destinazione è richiesta. `failOnFindings` è `true` per impostazione predefinita; usa `false` solo per una segnalazione non bloccante.
4. Scarica l'artefatto `ghas-hook-audit`. Contiene progetto/repository, copertura per evento, ID delle sottoscrizioni e errori, senza esportare chiavi o stringhe SAS.

Lo script considera i repository con Code Security o Secret Protection attivi e verifica i tre eventi, hook abilitati, destinazione corretta e assenza di filtri che limitano la copertura. Hook di progetto e hook specifici del repository possono coprire lo stesso evento. Errori API/permessi fanno fallire la pipeline anche con `failOnFindings=false`; progetti non visibili al token non possono essere inclusi, quindi conferma separatamente che l'identità abbia visibilità organizzativa completa. L'audit verifica la configurazione, **non** la validità della chiave Function, la consegna HTTP, RBAC/connettività Service Bus o l'ingestione Sentinel. Dopo aver analizzato il report, correggi gli hook manualmente o con lo script idempotente `New-GhasServiceHooks.ps1`; l'audit non crea, aggiorna o elimina sottoscrizioni.

### 13.5 Creazione automatica dei service hook per i progetti con GHAS

`pipelines/create-ghas-service-hooks.yml` usa `scripts/Sync-GhasServiceHooks.ps1` e `scripts/New-GhasServiceHooks.ps1`. Per ogni progetto con almeno un repository con Code Security o Secret Protection attivi, crea i tre service hook mancanti.

1. Copia i tre script e la pipeline mantenendo i percorsi, poi crea la pipeline YAML (solo avvio manuale).
2. Crea la variabile segreta `GhasHookPat`. Servono gli stessi permessi dell'audit, più Service Hooks: Read & write (`vso.hooks_write`).
3. Modalità **Webhook** (predefinita): indica `webhookUrl` senza `?code=` e crea la variabile segreta `GhasWebhookFunctionKey`. Modalità **ServiceBus**: indica `namespaceName`, `queueName` e `serviceConnectionId`.
4. `dryRun` è `true` per impostazione predefinita, quindi la prima esecuzione produce solo il report. Rilancia con `dryRun=false` per creare gli hook. Il parametro facoltativo `projects` limita l'esecuzione a nomi o ID separati da virgola.

I progetti già conformi vengono saltati. Le sottoscrizioni in conflitto (route, destinazione o credenziale diverse, oppure hook disabilitato) risultano `Failed` e non vengono modificate. La pipeline fallisce al termine se almeno un progetto non è stato configurato. L'artefatto `ghas-hook-sync` contiene il report JSON senza credenziali. Esegui poi l'audit (§13.4) per confermare la copertura.

---

## 14. Verifica end-to-end

### Azure CLI

```powershell
# Active and dead-letter messages
az servicebus queue show -g $rg --namespace-name $sb -n $queue --query countDetails

# Sentinel data (requires the log-analytics extension)
$wsCustomerId = az monitor log-analytics workspace show --subscription $wsSub -g $wsRg -n $wsName --query customerId -o tsv
az monitor log-analytics query -w $wsCustomerId -o table --analytics-query `
  'GHASAlerts_CL | where TimeGenerated > ago(1h) | summarize arg_max(TimeGenerated, *) by EventId | project TimeGenerated, EventAction, AlertType, Severity, State, RepositoryName, Title'
```

### Alternativa nel portale

1. Genera o modifica un alert Advanced Security di prova (ad esempio, cambia lo stato di un alert esistente non critico).
2. Azure DevOps > **Service hooks** > colonna **State**/**History** della sottoscrizione: l'ultima consegna deve risultare **Succeeded**.
3. Service Bus > coda `ghas` > **Overview**: i messaggi attivi tornano a `0` e i **Dead-letter messages** restano a `0`.
4. Function App > **ReceiveGhasAlert** e **ProcessGhasAlert** > **Invocations** oppure Application Insights > **Transaction search**: ricezione HTTP `202` e successiva elaborazione riuscita. Il solo `202` non conferma l'ingestione.
5. Workspace Sentinel > **Logs**:

   ```kusto
   GHASAlerts_CL
   | where TimeGenerated > ago(1h)
   | summarize arg_max(TimeGenerated, *) by EventId
   | project TimeGenerated, EventAction, AlertType, Severity, State, RepositoryName, Title
   ```

   Il primo inserimento può richiedere alcuni minuti.
6. Apri il workbook **GitHub Advanced Security alerts** e verifica i dati.

### Problemi comuni

| Sintomo | Verifica |
| --- | --- |
| Webhook in errore `401`/`403` | Chiave della Function `ReceiveGhasAlert`, URL corretto, accesso pubblico e restrizioni di rete |
| Webhook `400`/`413`/`415` | Envelope valido, dettagli risorsa All, body entro 192 KiB e Content-Type JSON |
| Webhook `503`/`5xx` | Ruolo **Data Sender** dell'identità Function, configurazione e connettività Service Bus; controlla History prima del reinvio |
| Hook Azure Service Bus in errore `401`/`403` | Infrastruttura con `serviceHookDeliveryMode=ServiceBus`, stringa SAS senza `EntityPath`, diritto **Send**, oppure ruolo **Data Sender** della service connection |
| Messaggi fermi in coda | Funzione pubblicata, impostazioni `ServiceBusConnection__*`, ruolo **Data Receiver** dell'identità |
| Errori `403` dalla Logs Ingestion API | Ruolo **Monitoring Metrics Publisher** sulla DCR e tempo di propagazione |
| Errori `404`/stream non trovato | `LogsIngestion__DcrImmutableId`, `LogsIngestion__StreamName` e endpoint di ingestione della DCR o della DCE scelta |
| Avvio host fallito | Ruoli sullo storage e impostazioni `AzureWebJobsStorage__*` |
| Messaggi in dead-letter | Application Insights > **Failures** per il motivo; correggi la causa e reinvia i messaggi |

### 14.1 Test HTTP: invio di un messaggio simulando il service hook

Puoi verificare la catena webhook > Function HTTP > Service Bus > Function di elaborazione > Sentinel senza generare un alert reale. Invia all'endpoint HTTP lo stesso payload JSON che spedirebbe il service hook. I record di test contengono dati fittizi: puoi riconoscerli dal prefisso `manual-test-` nell'`EventId`.

Richiede il nome della Function App in `$func` e la chiave dedicata di `ReceiveGhasAlert`. Il chiamante non necessita di un ruolo Service Bus: l'invio è effettuato dall'identità gestita della Function.

```powershell
$eventId = "manual-test-$([guid]::NewGuid())"
$alertId = Get-Random -Minimum 900000 -Maximum 999999
$body = @{
  id                 = $eventId
  eventType          = 'ms.vss-alerts.alert-created-event'
  createdDate        = (Get-Date).ToUniversalTime().ToString('o')
  resourceContainers = @{
    account = @{ baseUrl = 'https://dev.azure.com/contoso' }
    project = @{ id = '00000000-0000-0000-0000-000000000001' }
  }
  resource           = @{
    alertId       = $alertId
    alertType     = 'secret'
    severity      = 'high'
    state         = 'active'
    title         = 'TEST - simulated secret scanning alert'
    repositoryUrl = 'https://dev.azure.com/contoso/Security/_git/app'
    gitRef        = 'refs/heads/main'
    tools         = @(@{ name = 'secret-scanner'; rules = @(@{ opaqueId = 'test-rule'; friendlyName = 'Test rule' }) })
  }
} | ConvertTo-Json -Depth 10

$uri = "https://$func.azurewebsites.net/api/ghas/events"
$key = Read-Host 'Chiave ReceiveGhasAlert' -MaskInput
try {
  Invoke-RestMethod -Method Post -Uri $uri -Body $body -Headers @{
    'x-functions-key' = $key
  } -ContentType 'application/json' -StatusCodeVariable httpStatus
} finally {
  Remove-Variable key
}
$httpStatus # atteso: 202
```

La risposta `202 Accepted` non restituisce contenuto. Conferma l'accodamento, non ancora l'ingestione.

- **`MessageId` stabile:** la Function usa l'`id` dell'evento. La coda sopprime duplicati per 10 minuti. Lo script di test genera un ID nuovo a ogni esecuzione; un retry dello stesso evento deve riusare l'ID originale.
- **Altri eventi:** per simulare un cambio di stato, usa `eventType = 'ms.vss-alerts.alert-state-changed-event'` e `state = 'dismissed'` (o `fixed`) con lo stesso `alertId`.
- **File `.http`:** in alternativa usa [`tests/http/send-test-alert.http`](../tests/http/send-test-alert.http) con REST Client o Visual Studio. Imposta `@webhookBaseUrl` e `@functionKey`, quindi esegui "Alert created", "Alert state changed" o "Alert updated". L'ultimo esempio rimane riservato ai producer diretti Service Bus e supporta un array, che il webhook non accetta. Non salvare chiavi nel file versionato.

Dopo alcuni minuti controlla il risultato:

```kusto
GHASAlerts_CL
| where EventId startswith "manual-test-"
| project TimeGenerated, EventId, EventAction, AlertId, Severity, State, RepositoryName
```

Se il messaggio finisce in dead-letter, consulta la tabella **Problemi comuni** qui sopra. A test concluso, i record fittizi restano nella tabella fino alla scadenza della retention; filtrali con `EventId !startswith "manual-test-"` nelle query, se necessario.

> In modalità hub-spoke (§15) il webhook resta pubblico e autenticato. La Function raggiunge il Service Bus privato tramite integrazione VNet. Il backfill usa l'endpoint HTTPS della Function per impostazione predefinita; solo la modalità compatibile `GHAS_INGESTION_MODE=ServiceBus` e gli invii diretti richiedono connettività alla coda.

Per l'importazione iniziale degli alert attivi già esistenti usa il [notebook di backfill](BACKFILL.ipynb) oppure vedi la sezione **Backfill active alerts** del [README](../README.md#backfill-active-alerts): richiede l'esecuzione di un'utilità .NET e non è disponibile solo tramite interfaccia grafica. L'utilità legge le impostazioni da `appsettings.json` (solo valori non segreti), `appsettings.{DOTNET_ENVIRONMENT}.json` opzionale, user secrets .NET, variabili d'ambiente e argomenti `--NOME valore`; le fonti successive prevalgono. Conserva `AZDO_ACCESS_TOKEN` e `GHAS_FUNCTION_KEY` negli user secrets o nelle variabili d'ambiente. L'utilità considera solo i repository abilitati con Code Security o Secret Protection attivi (API di enablement Advanced Security, scope `vso.code` e `vso.advsec`), salta i repository disabilitati, ritenta le risposte 408/429/5xx rispettando `Retry-After` e si interrompe in modo pulito con Ctrl+C. La coda predefinita è `ghas`.

---

## 15. Rete privata hub & spoke (facoltativa)

Applica questa sezione solo se l'hub & spoke esiste già (VNet, subnet, zone DNS private, collegamenti DNS e Azure Monitor Private Link Scope). Leggi prima i requisiti nel [README](../README.md#optional-private-hub--spoke-integration). Esegui la pubblicazione del codice da un host connesso alla rete privata.

### Azure CLI

Applica le varianti seguenti **al posto** dei comandi corrispondenti, rispettando quest'ordine: risorse dati → endpoint privati dei dati → DCE e AMPLS → Function App → endpoint privato `sites`.

```powershell
$peSubnetId   = '<id-subnet-endpoint-privati>'
$funcSubnetId = '<id-subnet-integrazione-delegata-a-Microsoft.App/environments>'
$amplsId      = '<id-AMPLS>'
$zones = @{
  blob = '<id-zona-privatelink.blob.core.windows.net>'
  queue = '<id-zona-privatelink.queue.core.windows.net>'
  table = '<id-zona-privatelink.table.core.windows.net>'
  namespace = '<id-zona-privatelink.servicebus.windows.net>'
  vault = '<id-zona-privatelink.vaultcore.azure.net>'
  sites = '<id-zona-privatelink.azurewebsites.net>'
}
```

Variazioni nei comandi di creazione:

| Passaggio | Parametri da usare |
| --- | --- |
| 4. Storage | `--public-network-access Disabled --default-action Deny --bypass None` |
| 5. Application Insights | aggiungi `--ingestion-access Disabled --query-access Disabled` |
| 6. Service Bus | `--sku Premium --capacity 1 --public-network-access Disabled` (`Enabled` solo per l'eccezione dei service hook, vedi 15.5) |
| 7. Key Vault | aggiungi `--enable-purge-protection true`; usa `--public-network-access Disabled --default-action Deny` |
| 9. Function App | aggiungi `--subnet $funcSubnetId` ad `az functionapp create` |

Endpoint privati di storage, Service Bus e Key Vault:

```powershell
function New-GhasPrivateEndpoint($name, $targetId, $groupId) {
  az network private-endpoint create -g $rg -n $name -l $location --subnet $peSubnetId `
    --private-connection-resource-id $targetId --group-id $groupId --connection-name $name --output none
  az network private-endpoint dns-zone-group create -g $rg --endpoint-name $name -n default `
    --private-dns-zone $zones[$groupId] --zone-name $groupId --output none
}

New-GhasPrivateEndpoint 'pe-storage-blob'  $stId 'blob'
New-GhasPrivateEndpoint 'pe-storage-queue' $stId 'queue'
New-GhasPrivateEndpoint 'pe-storage-table' $stId 'table'
New-GhasPrivateEndpoint 'pe-servicebus'    $sbId 'namespace'
New-GhasPrivateEndpoint 'pe-keyvault'      $kvId 'vault'
```

DCE privata (da creare prima della DCR del passaggio 8) e collegamento all'AMPLS:

```powershell
$dceId  = "/subscriptions/$wsSub/resourceGroups/$wsRg/providers/Microsoft.Insights/dataCollectionEndpoints/dce-ghas-prod"
$dceUrl = "https://management.azure.com${dceId}?api-version=2023-03-11"
$dceFile = [IO.Path]::GetTempFileName()
try {
  @{ location = $wsLocation; properties = @{ networkAcls = @{ publicNetworkAccess = 'Disabled' } } } |
    ConvertTo-Json -Depth 5 | Set-Content -Path $dceFile -Encoding utf8
  az rest --method put --url $dceUrl --body "@$dceFile" --output none
} finally {
  Remove-Item -LiteralPath $dceFile -Force
}

$amplsParts = $amplsId -split '/'
$appiId = az monitor app-insights component show -g $rg --app $appi --query id -o tsv
az monitor private-link-scope scoped-resource create --subscription $amplsParts[2] -g $amplsParts[4] `
  --scope-name $amplsParts[8] -n ghas-dce --linked-resource $dceId --output none
az monitor private-link-scope scoped-resource create --subscription $amplsParts[2] -g $amplsParts[4] `
  --scope-name $amplsParts[8] -n ghas-appi --linked-resource $appiId --output none
```

Nel passaggio 8 aggiungi `dataCollectionEndpointId = $dceId` all'interno di `properties` della DCR. Leggi poi l'endpoint dalla DCE, non dalla DCR:

```powershell
$ingestionEndpoint = az rest --method get --url $dceUrl --query properties.logsIngestion.endpoint -o tsv
```

Dopo il passaggio 9, crea l'endpoint privato della Function App mantenendo l'accesso pubblico per il webhook:

```powershell
$funcId = az functionapp show -g $rg -n $func --query id -o tsv
New-GhasPrivateEndpoint 'pe-function' $funcId 'sites'
az resource update --ids $funcId --set properties.publicNetworkAccess=Enabled --output none
```

### Alternativa nel portale

### 15.1 Differenze rispetto alla distribuzione pubblica

| Risorsa | Modifica |
| --- | --- |
| Service Bus | Tier **Premium**, 1 messaging unit, da scegliere alla creazione (non si può passare da Standard a Premium) |
| Key Vault | **Purge protection** abilitata |
| Storage, Service Bus, Key Vault | **Networking** > **Public network access**: Disabled (per Service Bus l'eccezione è necessaria solo per gli hook diretti precedenti) |
| Function App | Accesso pubblico HTTPS abilitato per il webhook con chiave dedicata; backend raggiunti tramite integrazione VNet |
| Application Insights | **Network Isolation**: ingestione e query pubbliche disabilitate |
| DCE | **Network Isolation** > accesso pubblico disabilitato |

### 15.2 Endpoint privati

Per ogni risorsa: **Networking** > **Private endpoint connections** > **+ Private endpoint**, subnet degli endpoint privati, integrazione con la **zona DNS privata esistente**.

| Risorsa | Sub-resource | Zona DNS privata |
| --- | --- | --- |
| Storage | `blob` | `privatelink.blob.core.windows.net` |
| Storage | `queue` | `privatelink.queue.core.windows.net` |
| Storage | `table` | `privatelink.table.core.windows.net` |
| Service Bus | `namespace` | `privatelink.servicebus.windows.net` |
| Key Vault | `vault` | `privatelink.vaultcore.azure.net` |
| Function App | `sites` | `privatelink.azurewebsites.net` |

### 15.3 Function App

1. **Settings** > **Networking** > **Outbound traffic configuration** > **Virtual network integration** > **Add virtual network integration** > subnet di integrazione delegata a `Microsoft.App/environments` > **Connect**.
2. **Networking** > **Inbound traffic configuration** > **Public network access**: Enabled. L'endpoint privato `sites` può coesistere, ma Azure DevOps Services usa l'ingresso pubblico autenticato. Questo mantiene anche raggiungibile l'endpoint SCM per la pubblicazione. Questa è una configurazione ibrida, non completamente privata; per una Function completamente privata serve un relay d'ingresso esterno, non incluso.

### 15.4 Azure Monitor Private Link Scope

AMPLS esistente > **Configure** > **Azure Monitor Resources** > **+ Add** > aggiungi la **DCE** e **Application Insights**. Il workspace Sentinel deve essere già collegato all'AMPLS. Non modificare le impostazioni di rete condivise del workspace senza valutare l'impatto sugli altri utilizzatori.

### 15.5 Service hook

I service hook di Azure DevOps Services **non possono raggiungere endpoint esclusivamente privati**. Nel nuovo percorso chiamano la Function pubblica autenticata, che inoltra alla coda privata; lascia `allowPublicServiceBusAccess: false`. Solo per i service hook diretti precedenti abilita anche l'accesso pubblico del namespace Service Bus. Una Function completamente privata richiede un relay d'ingresso esterno, non incluso.

---

## 16. Riepilogo delle assegnazioni di ruolo

| Identità | Ruolo | Ambito |
| --- | --- | --- |
| Identità gestita Function | Storage Blob Data Owner | Storage account |
| Identità gestita Function | Storage Blob Data Contributor | Storage account |
| Identità gestita Function | Storage Queue Data Contributor | Storage account |
| Identità gestita Function | Storage Table Data Contributor | Storage account |
| Identità gestita Function | Azure Service Bus Data Receiver | Coda `ghas` |
| Identità gestita Function | Azure Service Bus Data Sender | Coda `ghas` |
| Identità gestita Function | Monitoring Metrics Publisher | DCR |
| Service principal della service connection (facoltativo) | Azure Service Bus Data Sender | Coda `ghas` |
| Utente o identità del backfill (solo modalità compatibile `ServiceBus`) | Azure Service Bus Data Sender | Coda `ghas` |
| Operatore che salva segreti (facoltativo) | Key Vault Secrets Officer | Key Vault |

## Documentazione Microsoft

- [Creazione e gestione di Function App Flex Consumption](https://learn.microsoft.com/azure/azure-functions/flex-consumption-how-to)
- [Distribuzione di pacchetti per Azure Functions](https://learn.microsoft.com/azure/azure-functions/deployment-zip-push)
- [Creazione di tabelle personalizzate e DCR](https://learn.microsoft.com/azure/azure-monitor/logs/create-custom-table)
- [API Logs Ingestion ed endpoint](https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview)
- [Workbook Microsoft Sentinel](https://learn.microsoft.com/azure/sentinel/isv/sentinel-workbook-creation)
