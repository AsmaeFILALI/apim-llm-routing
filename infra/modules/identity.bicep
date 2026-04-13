// ============================================================
// Module: identity.bicep
// Role assignments for Azure OpenAI access.
//
// Authentication model (JWT forwarding):
//   The App Service backend acquires a token for
//   https://cognitiveservices.azure.com using its own managed
//   identity. The token is sent to APIM, which forwards it
//   to Azure OpenAI. Therefore the App Service MI (not the
//   APIM MI) needs the "Cognitive Services OpenAI User" role.
// ============================================================

@description('Principal ID of the App Service managed identity (acquires the JWT for Azure OpenAI)')
param appServicePrincipalId string

@description('Array of Azure OpenAI account resource IDs to grant access to')
param openaiAccountResourceIds array

// Cognitive Services OpenAI User built-in role
var cognitiveServicesOpenAIUserRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '5e0bd9bd-7b93-4f28-af87-19fc36ad61bd'
)

// App Service MI ➜ Azure OpenAI (the identity behind the forwarded JWT)
resource appServiceRoleAssignments 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for (accountId, idx) in openaiAccountResourceIds: {
    name: guid(accountId, appServicePrincipalId, cognitiveServicesOpenAIUserRoleId)
    scope: resourceGroup()
    properties: {
      principalId: appServicePrincipalId
      roleDefinitionId: cognitiveServicesOpenAIUserRoleId
      principalType: 'ServicePrincipal'
    }
  }
]
