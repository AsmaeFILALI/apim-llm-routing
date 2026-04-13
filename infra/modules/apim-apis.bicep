// ============================================================
// Module: apim-apis.bicep
// Creates APIM APIs, operations, named values, and policies
// for the Public API and the internal LLM Gateway API.
// ============================================================

@description('Name of the existing APIM service')
param apimServiceName string

@description('Backend hostname for the App Service (e.g. app-llm-gateway.azurewebsites.net)')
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
// API 2 — Internal LLM Gateway
// ============================
resource llmGatewayApi 'Microsoft.ApiManagement/service/apis@2024-05-01' = {
  parent: apimService
  name: 'llm-gateway-api'
  properties: {
    displayName: 'LLM Gateway API'
    path: 'llm'
    protocols: ['https']
    subscriptionRequired: true
    subscriptionKeyParameterNames: {
      header: 'Ocp-Apim-Subscription-Key'
      query: 'subscription-key'
    }
  }
}

resource llmChatOp 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = {
  parent: llmGatewayApi
  name: 'post-llm-chat'
  properties: {
    displayName: 'LLM Chat Completion'
    method: 'POST'
    urlTemplate: '/chat'
    description: 'Route chat completion to the correct model-family backend pool.'
  }
}

// LLM Gateway API-level policy: passthrough only (no routing logic here).
// The routing policy is applied at the OPERATION level below to prevent
// the body from being consumed twice (API-level + operation-level).
resource llmGatewayApiPolicy 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = {
  parent: llmGatewayApi
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: '<policies><inbound><base /></inbound><backend><base /></backend><outbound><base /></outbound><on-error><base /></on-error></policies>'
  }
}

// LLM Gateway operation-level policy: routing, body transformation, auth, retry.
// Uses format 'xml' (not 'rawxml') to avoid double-encoding of XML entities
// in C# policy expressions.
resource llmChatOpPolicy 'Microsoft.ApiManagement/service/apis/operations/policies@2024-05-01' = {
  parent: llmChatOp
  name: 'policy'
  properties: {
    format: 'xml'
    value: loadTextContent('../../policies/llm-gateway-policy.xml')
  }
}

// ============================
// Product (groups both APIs for a single subscription key in PoC)
// ============================
resource product 'Microsoft.ApiManagement/service/products@2024-05-01' = {
  parent: apimService
  name: 'llm-gateway-product'
  properties: {
    displayName: 'LLM Gateway Product'
    description: 'Bundles the Public Chat API and the LLM Gateway for the PoC.'
    subscriptionRequired: true
    approvalRequired: false
    state: 'published'
  }
}

resource productPublicLink 'Microsoft.ApiManagement/service/products/apis@2024-05-01' = {
  parent: product
  name: publicApi.name
}

resource productLlmLink 'Microsoft.ApiManagement/service/products/apis@2024-05-01' = {
  parent: product
  name: llmGatewayApi.name
}

// ---------- Outputs ----------
output publicApiId string = publicApi.id
output llmGatewayApiId string = llmGatewayApi.id
output productId string = product.id
