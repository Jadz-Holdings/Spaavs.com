// Front end on Azure: Static Web Apps behind Azure Front Door with a WAF.
// One template for both companies; deploy once per resource group.
//   SPAAVS:    parameters.spaavs.json
//   FloqMedia: parameters.floqmedia.json (adds Blob images and the Firebase Auth proxy)
targetScope = 'resourceGroup'

@description('Short name used in resource names, e.g. spaavs or floqmedia.')
@minLength(3)
@maxLength(12)
param name string

@description('Region for the Static Web App control plane and the storage account. Content is served globally by Front Door.')
@allowed(['eastus2', 'centralus', 'westus2', 'westeurope', 'eastasia'])
param location string = 'eastus2'

@description('Region for data at rest on Azure (Front Door/WAF logs, which hold client IPs, and the images storage account). Default keeps logs in the EU for GDPR.')
param dataLocation string = 'westeurope'

@description('Log retention in days. Keep short: logs hold client IP addresses.')
@minValue(30)
@maxValue(730)
param logRetentionDays int = 30

@description('Tag each response with the visitor\'s data region (eu, me, sa, na) from their IP country, as header X-Data-Region and cookie data_region, so the app can pick the matching regional backend. The IP itself is not stored.')
param enableGeoRegionTag bool = false

@description('Hostname of the Static Web Apps "beta" environment. When set, requests with cookie release_ring=beta are routed there, uncached. Empty to skip.')
param betaHostname string = ''

@description('Static Web Apps plan. Standard is needed for apps over 250 MB and to lock the app to Front Door.')
@allowed(['Free', 'Standard'])
param staticWebAppSku string = 'Standard'

@description('Front Door tier. Premium adds the managed OWASP rule set and bot protection.')
@allowed(['Standard_AzureFrontDoor', 'Premium_AzureFrontDoor'])
param frontDoorSku string = 'Standard_AzureFrontDoor'

@description('Custom hostnames to attach. Leave empty for the first deployment, then redeploy with them at DNS cutover.')
param customDomains array = []

@description('Requests per minute from one client IP before the WAF blocks it.')
param rateLimitPerMinute int = 1000

@description('Block every method except GET, HEAD and OPTIONS. Safe when all form posts and API calls go to other hosts.')
param readOnlyMethods bool = true

@description('Create a public-read Blob container served at /images/* (for large image libraries).')
param enableImagesStorage bool = false

@description('Firebase Auth host to proxy at /__/auth/*, e.g. myproject.firebaseapp.com. Empty to skip.')
param firebaseAuthHost string = ''

@description('Create Azure DNS zones for these apex domains (when nameservers move to Azure).')
param dnsZones array = []

@description('Resource tags.')
param tags object = {}

// Resource names. Defaults follow the Microsoft CAF abbreviations; override each one to match your naming convention.
@description('Static Web App name.')
param staticWebAppName string = 'swa-${name}-web'
@description('Front Door profile name.')
param frontDoorName string = 'afd-${name}-web'
@description('Front Door endpoint name (becomes <name>-<hash>.z01.azurefd.net).')
param frontDoorEndpointName string = 'ep-${name}-web'
@description('WAF policy name. Letters and digits only, must start with a letter.')
param wafPolicyName string = 'waf${toLower(replace(name, '-', ''))}web'
@description('Storage account name for images. 3-24 lowercase letters and digits, globally unique.')
param storageAccountName string = take('st${toLower(replace(name, '-', ''))}${uniqueString(resourceGroup().id)}', 24)
@description('Log Analytics workspace name.')
param logWorkspaceName string = 'log-${name}-web'

var isPremium = frontDoorSku == 'Premium_AzureFrontDoor'
var useAuthProxy = !empty(firebaseAuthHost)
var useBetaRing = !empty(betaHostname)
var customDomainRefs = [for (d, i) in customDomains: { id: resourceId('Microsoft.Cdn/profiles/customDomains', afd.name, replace(d, '.', '-')) }]

resource swa 'Microsoft.Web/staticSites@2023-12-01' = {
  name: staticWebAppName
  location: location
  tags: tags
  sku: { name: staticWebAppSku, tier: staticWebAppSku }
  properties: {
    allowConfigFileUpdates: true
    stagingEnvironmentPolicy: 'Enabled'
  }
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = if (enableImagesStorage) {
  name: storageAccountName
  location: dataLocation
  tags: tags
  kind: 'StorageV2'
  sku: { name: 'Standard_ZRS' }
  properties: {
    accessTier: 'Hot'
    allowBlobPublicAccess: true
    allowSharedKeyAccess: true
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = if (enableImagesStorage) {
  parent: storage
  name: 'default'
}

resource imagesContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = if (enableImagesStorage) {
  parent: blobService
  name: 'images'
  properties: { publicAccess: 'Blob' }
}

resource afd 'Microsoft.Cdn/profiles@2024-02-01' = {
  name: frontDoorName
  location: 'global'
  tags: tags
  sku: { name: frontDoorSku }
  properties: { originResponseTimeoutSeconds: 60 }
}

resource endpoint 'Microsoft.Cdn/profiles/afdEndpoints@2024-02-01' = {
  parent: afd
  name: frontDoorEndpointName
  location: 'global'
  properties: { enabledState: 'Enabled' }
}

var probe = { probePath: '/', probeRequestType: 'HEAD', probeProtocol: 'Https', probeIntervalInSeconds: 120 }
var lb = { sampleSize: 4, successfulSamplesRequired: 3, additionalLatencyInMilliseconds: 50 }

resource ogSwa 'Microsoft.Cdn/profiles/originGroups@2024-02-01' = {
  parent: afd
  name: 'og-swa'
  properties: { loadBalancingSettings: lb, healthProbeSettings: probe }
}

resource originSwa 'Microsoft.Cdn/profiles/originGroups/origins@2024-02-01' = {
  parent: ogSwa
  name: 'swa'
  properties: {
    hostName: swa.properties.defaultHostname
    originHostHeader: swa.properties.defaultHostname
    httpsPort: 443
    priority: 1
    weight: 1000
    enforceCertificateNameCheck: true
  }
}

resource ogImages 'Microsoft.Cdn/profiles/originGroups@2024-02-01' = if (enableImagesStorage) {
  parent: afd
  name: 'og-images'
  properties: { loadBalancingSettings: lb }
}

resource originImages 'Microsoft.Cdn/profiles/originGroups/origins@2024-02-01' = if (enableImagesStorage) {
  parent: ogImages
  name: 'blob'
  properties: {
    hostName: enableImagesStorage ? replace(replace(storage!.properties.primaryEndpoints.blob, 'https://', ''), '/', '') : 'unused.invalid'
    originHostHeader: enableImagesStorage ? replace(replace(storage!.properties.primaryEndpoints.blob, 'https://', ''), '/', '') : 'unused.invalid'
    httpsPort: 443
    priority: 1
    weight: 1000
    enforceCertificateNameCheck: true
  }
}

resource ogAuth 'Microsoft.Cdn/profiles/originGroups@2024-02-01' = if (useAuthProxy) {
  parent: afd
  name: 'og-firebase-auth'
  properties: { loadBalancingSettings: lb }
}

resource originAuth 'Microsoft.Cdn/profiles/originGroups/origins@2024-02-01' = if (useAuthProxy) {
  parent: ogAuth
  name: 'firebaseapp'
  properties: {
    hostName: useAuthProxy ? firebaseAuthHost : 'unused.invalid'
    originHostHeader: useAuthProxy ? firebaseAuthHost : 'unused.invalid'
    httpsPort: 443
    priority: 1
    weight: 1000
    enforceCertificateNameCheck: true
  }
}

resource domains 'Microsoft.Cdn/profiles/customDomains@2024-02-01' = [for d in customDomains: {
  parent: afd
  name: replace(d, '.', '-')
  properties: {
    hostName: d
    tlsSettings: { certificateType: 'ManagedCertificate', minimumTlsVersion: 'TLS12' }
  }
}]


// Data-region tagging. Country lists: EU/EEA/UK/CH -> eu, Middle East -> me, South America -> sa, everything else gets no header (the app treats that as na).
var regionCountries = {
  eu: ['AT', 'BE', 'BG', 'HR', 'CY', 'CZ', 'DK', 'EE', 'FI', 'FR', 'DE', 'GR', 'HU', 'IE', 'IT', 'LV', 'LT', 'LU', 'MT', 'NL', 'PL', 'PT', 'RO', 'SK', 'SI', 'ES', 'SE', 'IS', 'LI', 'NO', 'GB', 'CH']
  me: ['AE', 'SA', 'QA', 'BH', 'KW', 'OM', 'JO', 'IL', 'LB', 'IQ', 'EG']
  sa: ['BR', 'AR', 'CL', 'CO', 'PE', 'UY', 'PY', 'BO', 'EC', 'VE', 'GY', 'SR']
}
var geoChunks = flatten(map(items(regionCountries), r => map(range(0, (length(r.value) + 9) / 10), i => {
  region: r.key
  countries: take(skip(r.value, i * 10), 10)
  idx: i
})))

resource geoRuleSet 'Microsoft.Cdn/profiles/ruleSets@2024-02-01' = if (enableGeoRegionTag) {
  parent: afd
  name: 'dataregion'
}

@batchSize(1)
resource geoRules 'Microsoft.Cdn/profiles/ruleSets/rules@2024-02-01' = [for (c, i) in geoChunks: if (enableGeoRegionTag) {
  parent: geoRuleSet
  name: '${c.region}${c.idx}'
  properties: {
    order: i + 1
    conditions: [
      {
        name: 'RemoteAddress'
        parameters: { typeName: 'DeliveryRuleRemoteAddressConditionParameters', operator: 'GeoMatch', negateCondition: false, matchValues: c.countries }
      }
    ]
    actions: [
      { name: 'ModifyResponseHeader', parameters: { typeName: 'DeliveryRuleHeaderActionParameters', headerAction: 'Overwrite', headerName: 'X-Data-Region', value: c.region } }
      { name: 'ModifyResponseHeader', parameters: { typeName: 'DeliveryRuleHeaderActionParameters', headerAction: 'Append', headerName: 'Set-Cookie', value: 'data_region=${c.region}; Path=/; Max-Age=86400; Secure; SameSite=Lax' } }
    ]
    matchProcessingBehavior: 'Stop'
  }
}]

// Beta ring: patrons holding the beta cookie get the beta build. Caching is off for them
// (no cacheConfiguration in the override) so beta and prod pages never mix in the cache.
resource ogBeta 'Microsoft.Cdn/profiles/originGroups@2024-02-01' = if (useBetaRing) {
  parent: afd
  name: 'og-swa-beta'
  properties: { loadBalancingSettings: lb, healthProbeSettings: probe }
}

resource originBeta 'Microsoft.Cdn/profiles/originGroups/origins@2024-02-01' = if (useBetaRing) {
  parent: ogBeta
  name: 'swa-beta'
  properties: {
    hostName: useBetaRing ? betaHostname : 'unused.invalid'
    originHostHeader: useBetaRing ? betaHostname : 'unused.invalid'
    httpsPort: 443
    priority: 1
    weight: 1000
    enforceCertificateNameCheck: true
  }
}

resource ringRuleSet 'Microsoft.Cdn/profiles/ruleSets@2024-02-01' = if (useBetaRing) {
  parent: afd
  name: 'releasering'
}

resource ringRule 'Microsoft.Cdn/profiles/ruleSets/rules@2024-02-01' = if (useBetaRing) {
  parent: ringRuleSet
  name: 'betacookie'
  dependsOn: [originBeta]
  properties: {
    order: 1
    conditions: [
      {
        name: 'Cookies'
        parameters: { typeName: 'DeliveryRuleCookiesConditionParameters', selector: 'release_ring', operator: 'Equal', negateCondition: false, matchValues: ['beta'], transforms: ['Lowercase'] }
      }
    ]
    actions: [
      {
        name: 'RouteConfigurationOverride'
        parameters: {
          typeName: 'DeliveryRuleRouteConfigurationOverrideActionParameters'
          originGroupOverride: { originGroup: { id: ogBeta.id }, forwardingProtocol: 'HttpsOnly' }
        }
      }
    ]
    matchProcessingBehavior: 'Continue'
  }
}

var compression = {
  isCompressionEnabled: true
  contentTypesToCompress: ['text/html', 'text/css', 'text/plain', 'text/javascript', 'application/javascript', 'application/json', 'application/manifest+json', 'image/svg+xml']
}

resource routeAuth 'Microsoft.Cdn/profiles/afdEndpoints/routes@2024-02-01' = if (useAuthProxy) {
  parent: endpoint
  name: 'firebase-auth'
  dependsOn: [originAuth, domains]
  properties: {
    originGroup: { id: ogAuth.id }
    customDomains: customDomainRefs
    supportedProtocols: ['Https']
    httpsRedirect: 'Disabled'
    forwardingProtocol: 'HttpsOnly'
    patternsToMatch: ['/__/auth/*', '/__/firebase/*']
    linkToDefaultDomain: 'Enabled'
    // No cacheConfiguration: auth responses are never cached.
  }
}

resource routeImages 'Microsoft.Cdn/profiles/afdEndpoints/routes@2024-02-01' = if (enableImagesStorage) {
  parent: endpoint
  name: 'images'
  dependsOn: [originImages, domains, routeAuth]
  properties: {
    originGroup: { id: ogImages.id }
    originPath: '/images'
    customDomains: customDomainRefs
    supportedProtocols: ['Http', 'Https']
    httpsRedirect: 'Enabled'
    forwardingProtocol: 'HttpsOnly'
    patternsToMatch: ['/images/*']
    linkToDefaultDomain: 'Enabled'
    cacheConfiguration: { queryStringCachingBehavior: 'IgnoreQueryString', compressionSettings: compression }
  }
}

resource routeDefault 'Microsoft.Cdn/profiles/afdEndpoints/routes@2024-02-01' = {
  parent: endpoint
  name: 'default'
  dependsOn: [originSwa, domains, routeAuth, routeImages, geoRules, ringRule]
  properties: {
    originGroup: { id: ogSwa.id }
    ruleSets: concat(useBetaRing ? [{ id: ringRuleSet.id }] : [], enableGeoRegionTag ? [{ id: geoRuleSet.id }] : [])
    customDomains: customDomainRefs
    supportedProtocols: ['Http', 'Https']
    httpsRedirect: 'Enabled'
    forwardingProtocol: 'HttpsOnly'
    patternsToMatch: ['/*']
    linkToDefaultDomain: 'Enabled'
    cacheConfiguration: { queryStringCachingBehavior: 'UseQueryString', compressionSettings: compression }
  }
}

var rateRule = {
  name: 'RateLimitPerIp'
  priority: 100
  enabledState: 'Enabled'
  ruleType: 'RateLimitRule'
  rateLimitDurationInMinutes: 1
  rateLimitThreshold: rateLimitPerMinute
  action: 'Block'
  matchConditions: [
    { matchVariable: 'RemoteAddr', operator: 'IPMatch', negateCondition: true, matchValue: ['127.0.0.1'] }
  ]
}
var methodRule = {
  name: 'ReadOnlyMethods'
  priority: 200
  enabledState: 'Enabled'
  ruleType: 'MatchRule'
  action: 'Block'
  matchConditions: [
    { matchVariable: 'RequestMethod', operator: 'Equal', negateCondition: true, matchValue: ['GET', 'HEAD', 'OPTIONS'] }
  ]
}

resource waf 'Microsoft.Network/FrontDoorWebApplicationFirewallPolicies@2024-02-01' = {
  name: wafPolicyName
  location: 'global'
  tags: tags
  sku: { name: frontDoorSku }
  properties: {
    policySettings: { enabledState: 'Enabled', mode: 'Prevention', requestBodyCheck: 'Enabled' }
    customRules: { rules: readOnlyMethods ? [rateRule, methodRule] : [rateRule] }
    managedRules: {
      managedRuleSets: isPremium ? [
        { ruleSetType: 'Microsoft_DefaultRuleSet', ruleSetVersion: '2.1', ruleSetAction: 'Block' }
        { ruleSetType: 'Microsoft_BotManagerRuleSet', ruleSetVersion: '1.1' }
      ] : []
    }
  }
}

resource securityPolicy 'Microsoft.Cdn/profiles/securityPolicies@2024-02-01' = {
  parent: afd
  name: 'waf'
  dependsOn: [domains]
  properties: {
    parameters: {
      type: 'WebApplicationFirewall'
      wafPolicy: { id: waf.id }
      associations: [
        {
          domains: concat([{ id: endpoint.id }], customDomainRefs)
          patternsToMatch: ['/*']
        }
      ]
    }
  }
}

resource zones 'Microsoft.Network/dnsZones@2018-05-01' = [for z in dnsZones: {
  name: z
  location: 'global'
  tags: tags
}]

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: logWorkspaceName
  location: dataLocation
  tags: tags
  properties: { sku: { name: 'PerGB2018' }, retentionInDays: logRetentionDays }
}

resource afdDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'to-log-analytics'
  scope: afd
  properties: {
    workspaceId: workspace.id
    logs: [
      { categoryGroup: 'allLogs', enabled: true }
    ]
    metrics: [
      { category: 'AllMetrics', enabled: true }
    ]
  }
}

output staticWebAppName string = swa.name
output staticWebAppHostname string = swa.properties.defaultHostname
output frontDoorEndpointHostname string = endpoint.properties.hostName
output frontDoorId string = afd.properties.frontDoorId
output imagesStorageAccount string = enableImagesStorage ? storage.name : ''
output customDomainValidation array = [for (d, i) in customDomains: {
  hostName: d
  txtRecordName: '_dnsauth.${d}'
  txtRecordValue: domains[i].properties.validationProperties.validationToken
  cnameTarget: endpoint.properties.hostName
}]
output dnsZoneNameServers array = [for (z, i) in dnsZones: {
  zone: z
  nameServers: zones[i].properties.nameServers
}]
