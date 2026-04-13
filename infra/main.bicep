// ============================================================
// main.bicep — Internal LLM Gateway PoC
// Resource-group scoped deployment
// ============================================================
//
// NOTE on model availability:
//   GPT-4 (gpt-4.1), GPT-4o availability varies by region and
//   subscription.  Validate model availability in the target
//   region before deploying.  The template is fully parameterised
//   so model names and versions can be adjusted without
//   modifying any Bicep code.
// ============================================================

targetScope = 'resourceGroup'

// ========================== Parameters ========================== //

@description('Base name used across all resources (keep short, lowercase, no special chars)')
param baseName string = 'llm-gateway'

@description('Primary Azure region for all resources')
param location string = resourceGroup().location

// --- App Service ---
@description('App Service Plan SKU')
param appServicePlanSku string = 'B1'

// --- APIM ---
@description('APIM SKU — Developer recommended for PoC')
param apimSku string = 'Developer'

@description('APIM publisher e-mail')
param apimPublisherEmail string

@description('APIM publisher name')
param apimPublisherName string = 'LLM Gateway Team'

// --- APIM subscription key for backend → LLM Gateway calls ---
@description('Subscription key the backend uses to call the internal LLM Gateway API (set post-deployment)')
@secure()
param apimSubscriptionKey string = ''

// --- Phase control ---
@description('Enable stub mode (Phase 1). Set to false for Phase 2+ to forward to LLM Gateway.')
param stubMode bool = false

// --- Azure OpenAI ---
@description('Array of Azure OpenAI resource + deployment definitions')
param openaiResources array

// --- APIM Backends (pre-computed from openaiResources) ---
@description('Flat list of APIM backend definitions, one per Azure OpenAI deployment')
param apimBackendDefinitions array
/*
  Expected shape:
  {
    name:        'gpt4-deployment-01'
    url:         'https://aoai-primary.openai.azure.com/openai/deployments/gpt4-deployment-01/chat/completions'
    modelFamily: 'gpt-4'
    description: 'gpt-4 — gpt4-deployment-01 on aoai-primary'
  }
*/

@description('APIM backend pool definitions with member names')
param apimPoolDefinitions array
/*
  Expected shape:
  {
    name:        'gpt4-pool'
    description: 'GPT-4 round-robin pool'
    members:     ['gpt4-deployment-01', 'gpt4-deployment-02']
  }
*/

// ========================== Modules ========================== //

// 1. Monitoring (Log Analytics + App Insights)
module monitoring 'modules/monitoring.bicep' = {
  name: 'deploy-monitoring'
  params: {
    baseName: baseName
    location: location
  }
}

// 2. App Service (Plan + Web App)
module appService 'modules/app-service.bicep' = {
  name: 'deploy-app-service'
  params: {
    baseName: baseName
    location: location
    planSkuName: appServicePlanSku
    appInsightsConnectionString: monitoring.outputs.appInsightsConnectionString
    apimGatewayBaseUrl: 'https://apim-${baseName}.azure-api.net'
    apimSubscriptionKey: apimSubscriptionKey
    logAnalyticsWorkspaceId: monitoring.outputs.logAnalyticsId
    stubMode: stubMode
  }
}

// 3. Azure OpenAI resources + deployments (one module call per resource)
module openai 'modules/openai.bicep' = [
  for (res, idx) in openaiResources: {
    name: 'deploy-openai-${idx}'
    params: {
      resourceName: res.name
      location: res.location
      skuName: res.skuName
      deployments: res.deployments
    }
  }
]

// 4. APIM service
module apim 'modules/apim.bicep' = {
  name: 'deploy-apim'
  params: {
    baseName: baseName
    location: location
    skuName: apimSku
    publisherEmail: apimPublisherEmail
    publisherName: apimPublisherName
    logAnalyticsWorkspaceId: monitoring.outputs.logAnalyticsId
    appInsightsId: monitoring.outputs.appInsightsId
    appInsightsInstrumentationKey: monitoring.outputs.appInsightsInstrumentationKey
  }
}

// 5. APIM backends + pools (definitions passed as explicit parameters)
module apimBackends 'modules/apim-backends.bicep' = {
  name: 'deploy-apim-backends'
  params: {
    apimServiceName: apim.outputs.apimServiceName
    backends: apimBackendDefinitions
    backendPools: apimPoolDefinitions
  }
}

// 6. APIM APIs + policies
module apimApis 'modules/apim-apis.bicep' = {
  name: 'deploy-apim-apis'
  params: {
    apimServiceName: apim.outputs.apimServiceName
    appServiceHostname: appService.outputs.webAppDefaultHostname
  }
  dependsOn: [apimBackends] // policies reference backend pool names
}

// 7. Role assignments — App Service MI ➜ Azure OpenAI
// The App Service acquires a JWT for https://cognitiveservices.azure.com
// and sends it through APIM to Azure OpenAI. APIM forwards the token as-is.
module identity 'modules/identity.bicep' = {
  name: 'deploy-identity'
  params: {
    appServicePrincipalId: appService.outputs.webAppPrincipalId
    openaiAccountResourceIds: [for (res, idx) in openaiResources: openai[idx].outputs.accountId]
  }
}

// ========================== Outputs ========================== //

output appServiceHostname string = appService.outputs.webAppDefaultHostname
output apimGatewayUrl string = apim.outputs.apimGatewayUrl
output apimServiceName string = apim.outputs.apimServiceName
output openaiEndpoints array = [for (res, idx) in openaiResources: {
  name: res.name
  endpoint: openai[idx].outputs.accountEndpoint
}]
