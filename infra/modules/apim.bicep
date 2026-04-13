// ============================================================
// Module: apim.bicep
// Creates APIM service instance
// ============================================================

@description('Base name used for resource naming')
param baseName string

@description('Azure region')
param location string = resourceGroup().location

@description('APIM SKU name — use Developer for PoC')
param skuName string = 'Developer'

@description('APIM publisher e-mail')
param publisherEmail string

@description('APIM publisher name')
param publisherName string

@description('Log Analytics workspace resource ID')
param logAnalyticsWorkspaceId string

@description('Application Insights resource ID')
param appInsightsId string

@description('Application Insights instrumentation key')
param appInsightsInstrumentationKey string

// ---------- APIM Service ----------
resource apimService 'Microsoft.ApiManagement/service@2024-05-01' = {
  name: 'apim-${baseName}'
  location: location
  sku: {
    name: skuName
    capacity: (skuName == 'Consumption') ? 0 : 1
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    publisherEmail: publisherEmail
    publisherName: publisherName
  }
}

// ---------- APIM Logger (App Insights) ----------
resource apimLogger 'Microsoft.ApiManagement/service/loggers@2024-05-01' = {
  parent: apimService
  name: 'appinsights-logger'
  properties: {
    loggerType: 'applicationInsights'
    resourceId: appInsightsId
    credentials: {
      instrumentationKey: appInsightsInstrumentationKey
    }
  }
}

// ---------- Diagnostic Settings ----------
resource apimDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  scope: apimService
  name: 'diag-${baseName}-apim'
  properties: {
    workspaceId: logAnalyticsWorkspaceId
    logs: [
      { category: 'GatewayLogs', enabled: true }
    ]
    metrics: [
      { category: 'AllMetrics', enabled: true }
    ]
  }
}

// ---------- Outputs ----------
output apimServiceId string = apimService.id
output apimServiceName string = apimService.name
output apimGatewayUrl string = apimService.properties.gatewayUrl
output apimPrincipalId string = apimService.identity.principalId
output apimLoggerId string = apimLogger.id
