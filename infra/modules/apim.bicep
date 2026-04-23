// APIM + API + Operation + App Insights Logger + Diagnostics
@description('Resource name prefix')
param prefix string

@description('Location')
param location string

@description('APIM SKU: Consumption (free) or Developer (~$50/mo)')
@allowed(['Consumption', 'Developer'])
param apimSku string

@description('Azure OpenAI endpoint')
param openaiEndpoint string

@description('App Insights connection string')
param appInsightsConnectionString string

@description('App Insights resource ID')
param appInsightsId string

@description('Azure OpenAI resource ID (for role assignment — APIM MI needs Cognitive Services User)')
param openaiId string

@description('Publisher email for APIM')
param publisherEmail string

resource apim 'Microsoft.ApiManagement/service@2022-08-01' = {
  name: '${prefix}-apim'
  location: location
  sku: {
    name: apimSku
    capacity: apimSku == 'Consumption' ? 0 : 1
  }
  identity: { type: 'SystemAssigned' }
  properties: {
    publisherName: 'ContentSafetyDemo'
    publisherEmail: publisherEmail
  }
}

resource api 'Microsoft.ApiManagement/service/apis@2022-08-01' = {
  parent: apim
  name: 'openai'
  properties: {
    displayName: 'Azure OpenAI'
    path: 'openai'
    serviceUrl: '${openaiEndpoint}openai'
    protocols: ['https']
    subscriptionRequired: false
  }
}

resource chatOperation 'Microsoft.ApiManagement/service/apis/operations@2022-08-01' = {
  parent: api
  name: 'chat-completions'
  properties: {
    displayName: 'Chat Completions'
    method: 'POST'
    urlTemplate: '/deployments/{deployment-id}/chat/completions'
    templateParameters: [
      { name: 'deployment-id', type: 'string', required: true }
    ]
  }
}

// API-level policy: authenticate to Azure OpenAI with APIM's system-assigned managed identity.
// Loaded from apim-policy.xml in repo root.
resource apiPolicy 'Microsoft.ApiManagement/service/apis/policies@2022-08-01' = {
  parent: api
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: loadTextContent('../../apim-policy.xml')
  }
}

// Role assignment: grant APIM's MI "Cognitive Services User" on the OpenAI resource
// so authentication-managed-identity can acquire tokens for data-plane calls.
// Role ID: a97b65f3-24c7-4388-baec-2e87135dc908 = Cognitive Services User
resource openaiExisting 'Microsoft.CognitiveServices/accounts@2024-06-01-preview' existing = {
  name: last(split(openaiId, '/'))
}

resource openaiRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(openaiId, apim.id, 'a97b65f3-24c7-4388-baec-2e87135dc908')
  scope: openaiExisting
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'a97b65f3-24c7-4388-baec-2e87135dc908')
    principalId: apim.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource appInsightsLogger 'Microsoft.ApiManagement/service/loggers@2022-08-01' = {
  parent: apim
  name: 'appinsights-logger'
  properties: {
    loggerType: 'applicationInsights'
    description: 'App Insights logger for content filter monitoring'
    credentials: {
      connectionString: appInsightsConnectionString
    }
    resourceId: appInsightsId
  }
}

// Diagnostics with body logging — only works on Developer tier
// Consumption tier gets metrics only (no request/response bodies)
resource apiDiagnostics 'Microsoft.ApiManagement/service/apis/diagnostics@2022-08-01' = {
  parent: api
  name: 'applicationinsights'
  properties: {
    loggerId: appInsightsLogger.id
    alwaysLog: 'allErrors'
    sampling: {
      samplingType: 'fixed'
      percentage: 100
    }
    frontend: {
      request: {
        body: { bytes: 8192 }
        headers: ['X-Caller-UPN']
      }
      response: { body: { bytes: 8192 } }
    }
    backend: {
      request: {
        body: { bytes: 8192 }
        headers: ['X-Caller-UPN']
      }
      response: { body: { bytes: 8192 } }
    }
  }
}

output apimGatewayUrl string = apim.properties.gatewayUrl
output apimName string = apim.name
output apimId string = apim.id

// Alert rule — lives here to avoid circular dependency with monitoring module
@description('Action group ID for alerts')
param actionGroupId string

resource metricAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: '${prefix}-content-blocked'
  location: 'global'
  properties: {
    description: 'Alert when content filter blocks more than 3 requests in 5 minutes'
    severity: 2
    enabled: true
    scopes: [apim.id]
    evaluationFrequency: 'PT1M'
    windowSize: 'PT5M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          name: 'FailedRequests'
          metricName: 'FailedRequests'
          metricNamespace: 'Microsoft.ApiManagement/service'
          operator: 'GreaterThan'
          threshold: 3
          timeAggregation: 'Total'
          criterionType: 'StaticThresholdCriterion'
        }
      ]
    }
    actions: [
      { actionGroupId: actionGroupId }
    ]
  }
}
