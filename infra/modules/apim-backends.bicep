// ============================================================
// Module: apim-backends.bicep
// Creates individual APIM backends + backend pools per model
// family for round-robin load balancing.
// ============================================================

@description('Name of the existing APIM service')
param apimServiceName string

@description('Flat list of backend definitions')
param backends array
/*
  Expected shape per element:
  {
    name:        'gpt4-backend-01'
    url:         'https://aoai-primary.openai.azure.com/openai/deployments/gpt4-deployment-01/chat/completions'
    modelFamily: 'gpt-4'
    description: 'GPT-4 deployment 01 on aoai-primary'
  }
*/

@description('Backend pool definitions')
param backendPools array
/*
  Expected shape per element:
  {
    name:        'gpt4-pool'
    description: 'GPT-4 round-robin pool'
    members:     ['gpt4-backend-01', 'gpt4-backend-02']
  }
*/

// ---------- Reference existing APIM ----------
resource apimService 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimServiceName
}

// ---------- Individual Backends ----------
resource backendResources 'Microsoft.ApiManagement/service/backends@2024-05-01' = [
  for backend in backends: {
    parent: apimService
    name: backend.name
    properties: {
      url: backend.url
      protocol: 'http'
      description: backend.description
      type: 'Single'
      tls: {
        validateCertificateChain: true
        validateCertificateName: true
      }
    }
  }
]

// ---------- Backend Pools (round-robin via equal weight + priority) ----------
resource poolResources 'Microsoft.ApiManagement/service/backends@2024-05-01' = [
  for pool in backendPools: {
    parent: apimService
    name: pool.name
    properties: {
      description: pool.description
      type: 'Pool'
      pool: {
        services: [
          for memberName in pool.members: {
            id: resourceId(
              'Microsoft.ApiManagement/service/backends',
              apimServiceName,
              memberName
            )
            priority: 1
            weight: 1
          }
        ]
      }
    }
    dependsOn: [backendResources]
  }
]

// ---------- Outputs ----------
output poolNames array = [for pool in backendPools: pool.name]
