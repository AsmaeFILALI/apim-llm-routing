// ============================================================
// Module: app-service.bicep
// Creates App Service Plan + Linux Web App for FastAPI backend
// ============================================================

@description('Base name used for resource naming')
param baseName string

@description('Azure region')
param location string = resourceGroup().location

@description('App Service Plan SKU name')
param planSkuName string = 'B1'

@description('Application Insights connection string')
param appInsightsConnectionString string

@description('APIM gateway base URL')
param apimGatewayBaseUrl string

@description('APIM subscription key (stored as app setting)')
@secure()
param apimSubscriptionKey string = ''

@description('Log Analytics workspace ID for diagnostics')
param logAnalyticsWorkspaceId string

@description('Enable stub mode — Phase 1 returns echo responses without calling LLM Gateway')
param stubMode bool = true

// ---------- App Service Plan ----------
resource appServicePlan 'Microsoft.Web/serverfarms@2023-12-01' = {
  name: 'plan-${baseName}'
  location: location
  kind: 'linux'
  sku: {
    name: planSkuName
  }
  properties: {
    reserved: true // required for Linux
  }
}

// ---------- Web App ----------
resource webApp 'Microsoft.Web/sites@2023-12-01' = {
  name: 'app-${baseName}'
  location: location
  kind: 'app,linux'
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    serverFarmId: appServicePlan.id
    httpsOnly: true
    siteConfig: {
      linuxFxVersion: 'PYTHON|3.11'
      appCommandLine: 'gunicorn -w 4 -k uvicorn.workers.UvicornWorker app.main:app'
      alwaysOn: true
      ftpsState: 'Disabled'
      minTlsVersion: '1.2'
      appSettings: [
        { name: 'APP_NAME', value: 'llm-gateway-router' }
        { name: 'APP_VERSION', value: '0.1.0' }
        { name: 'LOG_LEVEL', value: 'INFO' }
        { name: 'STUB_MODE', value: string(stubMode) }
        { name: 'APIM_GATEWAY_BASE_URL', value: apimGatewayBaseUrl }
        { name: 'APIM_LLM_CHAT_PATH', value: '/llm/chat' }
        { name: 'APIM_SUBSCRIPTION_KEY', value: apimSubscriptionKey }
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: appInsightsConnectionString }
        { name: 'SCM_DO_BUILD_DURING_DEPLOYMENT', value: 'true' }
      ]
    }
  }
}

// ---------- Diagnostic Settings ----------
resource webAppDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  scope: webApp
  name: 'diag-${baseName}-webapp'
  properties: {
    workspaceId: logAnalyticsWorkspaceId
    logs: [
      { category: 'AppServiceHTTPLogs', enabled: true }
      { category: 'AppServiceConsoleLogs', enabled: true }
      { category: 'AppServiceAppLogs', enabled: true }
    ]
    metrics: [
      { category: 'AllMetrics', enabled: true }
    ]
  }
}

// ---------- Outputs ----------
output webAppName string = webApp.name
output webAppDefaultHostname string = webApp.properties.defaultHostName
output webAppPrincipalId string = webApp.identity.principalId
output appServicePlanId string = appServicePlan.id
