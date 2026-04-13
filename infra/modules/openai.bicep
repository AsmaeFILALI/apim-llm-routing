// ============================================================
// Module: openai.bicep
// Creates a SINGLE Azure OpenAI account + its model deployments
// ============================================================
//
// Design decision — MULTIPLE RESOURCES:
//   Using separate Azure OpenAI resources allows each backend pool
//   member to have a distinct base URL, which maps cleanly to APIM
//   backend entities.  It also avoids per-resource TPM limits
//   becoming a bottleneck and enables multi-region resilience.
//
//   Trade-off: more resources to manage; single-resource is simpler
//   but all deployments share one endpoint and one rate-limit pool.
//
//   This module is called once per resource from main.bicep.
// ============================================================

@description('Azure OpenAI resource name')
param resourceName string

@description('Azure region')
param location string

@description('SKU name (e.g. S0)')
param skuName string = 'S0'

@description('Array of deployment definitions for this resource')
param deployments array
/*
  Expected shape per element:
  {
    name: 'gpt4-deployment-01'
    modelName: 'gpt-4.1'
    modelVersion: '2025-04-14'
    skuName: 'Standard'
    skuCapacity: 10
  }
*/

// ---------- Azure OpenAI Account ----------
resource openaiAccount 'Microsoft.CognitiveServices/accounts@2024-10-01' = {
  name: resourceName
  location: location
  kind: 'OpenAI'
  sku: {
    name: skuName
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    customSubDomainName: resourceName
    publicNetworkAccess: 'Enabled'
  }
}

// ---------- Model Deployments ----------
resource modelDeployments 'Microsoft.CognitiveServices/accounts/deployments@2024-10-01' = [
  for dep in deployments: {
    parent: openaiAccount
    name: dep.name
    sku: {
      name: dep.skuName
      capacity: dep.skuCapacity
    }
    properties: {
      model: {
        format: 'OpenAI'
        name: dep.modelName
        version: dep.modelVersion
      }
    }
  }
]

// ---------- Outputs ----------
output accountEndpoint string = openaiAccount.properties.endpoint
output accountPrincipalId string = openaiAccount.identity.principalId
output accountId string = openaiAccount.id
