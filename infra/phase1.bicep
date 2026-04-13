// ============================================================
// phase1.bicep — LLM Gateway Phase 1 Deployment
// Scope: APIM public endpoint → FastAPI on App Service
// ============================================================
//
// Resources deployed:
//   - Log Analytics workspace
//   - Application Insights
//   - App Service Plan (Linux)
//   - App Service Web App (Python 3.11 / FastAPI)
//   - API Management (Developer SKU)
//   - Public Chat API (/api/chat)
//   - APIM Product + subscription
//
// NOT deployed (later phases):
//   - Azure OpenAI resources / deployments
//   - LLM Gateway API
//   - Backend pools
//   - Role assignments
// ============================================================

targetScope = 'resourceGroup'

// ========================== Parameters ========================== //

@description('Base name used across all resources (lowercase, no special chars)')
param baseName string = 'llm-gateway'

@description('Azure region')
param location string = resourceGroup().location

@description('App Service Plan SKU')
param appServicePlanSku string = 'B1'

@description('APIM SKU — Developer recommended for PoC')
param apimSku string = 'Developer'

@description('APIM publisher e-mail')
param apimPublisherEmail string

@description('APIM publisher name')
param apimPublisherName string = 'LLM Gateway Team'

// ========================== Modules ========================== //

// 1. Monitoring (Log Analytics + App Insights)
module monitoring 'modules/monitoring.bicep' = {
  name: 'phase1-monitoring'
  params: {
    baseName: baseName
    location: location
  }
}

// 2. App Service (Plan + Web App with stub mode enabled)
module appService 'modules/app-service.bicep' = {
  name: 'phase1-app-service'
  params: {
    baseName: baseName
    location: location
    planSkuName: appServicePlanSku
    appInsightsConnectionString: monitoring.outputs.appInsightsConnectionString
    apimGatewayBaseUrl: 'https://apim-${baseName}.azure-api.net'
    apimSubscriptionKey: ''
    logAnalyticsWorkspaceId: monitoring.outputs.logAnalyticsId
    stubMode: true  // Phase 1: backend returns echo response, no LLM Gateway call
  }
}

// 3. APIM service
module apim 'modules/apim.bicep' = {
  name: 'phase1-apim'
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

// 4. Public Chat API only (no LLM Gateway, no backend pools)
module apimApis 'modules/apim-apis-phase1.bicep' = {
  name: 'phase1-apim-apis'
  params: {
    apimServiceName: apim.outputs.apimServiceName
    appServiceHostname: appService.outputs.webAppDefaultHostname
  }
}

// ========================== Outputs ========================== //

output appServiceName string = appService.outputs.webAppName
output appServiceHostname string = appService.outputs.webAppDefaultHostname
output appServicePrincipalId string = appService.outputs.webAppPrincipalId
output apimServiceName string = apim.outputs.apimServiceName
output apimGatewayUrl string = apim.outputs.apimGatewayUrl
output appInsightsConnectionString string = monitoring.outputs.appInsightsConnectionString
