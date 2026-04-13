// ============================================================
// Module: apim-apis-phase1.bicep
// Phase 1 — Public Chat API only (no LLM Gateway, no pools)
// ============================================================

@description('Name of the existing APIM service')
param apimServiceName string

@description('Backend hostname for the App Service')
param appServiceHostname string

// ---------- Reference existing APIM ----------
resource apimService 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimServiceName
}

// ============================
// Named Values
// ============================
resource nvAppServiceBackend 'Microsoft.ApiManagement/service/namedValues@2024-05-01' = {
  parent: apimService
  name: 'app-service-backend-url'
  properties: {
    displayName: 'app-service-backend-url'
    value: 'https://${appServiceHostname}'
    secret: false
  }
}

// ============================
// API 1 — Public Chat API
// ============================
resource publicApi 'Microsoft.ApiManagement/service/apis@2024-05-01' = {
  parent: apimService
  name: 'public-chat-api'
  properties: {
    displayName: 'Public Chat API'
    path: 'api'
    protocols: ['https']
    subscriptionRequired: true
    subscriptionKeyParameterNames: {
      header: 'Ocp-Apim-Subscription-Key'
      query: 'subscription-key'
    }
    serviceUrl: 'https://${appServiceHostname}'
  }
}

resource publicChatOp 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = {
  parent: publicApi
  name: 'post-chat'
  properties: {
    displayName: 'Chat Completion'
    method: 'POST'
    urlTemplate: '/chat'
    description: 'Forward a chat completion request to the backend.'
  }
}

resource publicApiPolicy 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = {
  parent: publicApi
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: loadTextContent('../../policies/public-api-policy.xml')
  }
}

// ============================
// Product — Phase 1 (Public API only)
// ============================
resource product 'Microsoft.ApiManagement/service/products@2024-05-01' = {
  parent: apimService
  name: 'llm-gateway-product'
  properties: {
    displayName: 'LLM Gateway Product'
    description: 'Phase 1 — Public Chat API for validating APIM → App Service path.'
    subscriptionRequired: true
    approvalRequired: false
    state: 'published'
  }
}

resource productPublicLink 'Microsoft.ApiManagement/service/products/apis@2024-05-01' = {
  parent: product
  name: publicApi.name
}

// ---------- Outputs ----------
output publicApiId string = publicApi.id
output productId string = product.id
