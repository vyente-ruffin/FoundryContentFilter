// Main orchestrator — deploys free + paid environments side by side
targetScope = 'subscription'

@description('Location for all resources')
param location string = 'eastus'

@description('Email for alert notifications')
param alertEmail string

// Free tier environment
resource rgFree 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: 'rg-safety-bicep-free'
  location: location
}

module openaiFree 'modules/openai.bicep' = {
  scope: rgFree
  name: 'openai-free'
  params: {
    prefix: 'safety-free'
    location: location
  }
}

module apimFree 'modules/apim.bicep' = {
  scope: rgFree
  name: 'apim-free'
  params: {
    prefix: 'safety-free'
    location: location
    apimSku: 'Consumption'
    openaiEndpoint: openaiFree.outputs.openaiEndpoint
    appInsightsConnectionString: monitoringFree.outputs.appInsightsConnectionString
    appInsightsId: monitoringFree.outputs.appInsightsId
    openaiId: openaiFree.outputs.openaiId
    publisherEmail: alertEmail
    actionGroupId: monitoringFree.outputs.actionGroupId
  }
}

module monitoringFree 'modules/monitoring.bicep' = {
  scope: rgFree
  name: 'monitoring-free'
  params: {
    prefix: 'safety-free'
    location: location
    alertEmail: alertEmail
  }
}

// Paid tier environment
resource rgPaid 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: 'rg-safety-bicep-paid'
  location: location
}

module openaiPaid 'modules/openai.bicep' = {
  scope: rgPaid
  name: 'openai-paid'
  params: {
    prefix: 'safety-paid'
    location: location
  }
}

module apimPaid 'modules/apim.bicep' = {
  scope: rgPaid
  name: 'apim-paid'
  params: {
    prefix: 'safety-paid'
    location: location
    apimSku: 'Developer'
    openaiEndpoint: openaiPaid.outputs.openaiEndpoint
    appInsightsConnectionString: monitoringPaid.outputs.appInsightsConnectionString
    appInsightsId: monitoringPaid.outputs.appInsightsId
    openaiId: openaiPaid.outputs.openaiId
    publisherEmail: alertEmail
    actionGroupId: monitoringPaid.outputs.actionGroupId
  }
}

module monitoringPaid 'modules/monitoring.bicep' = {
  scope: rgPaid
  name: 'monitoring-paid'
  params: {
    prefix: 'safety-paid'
    location: location
    alertEmail: alertEmail
  }
}

// Outputs
output freeApimUrl string = apimFree.outputs.apimGatewayUrl
output paidApimUrl string = apimPaid.outputs.apimGatewayUrl
output freeOpenaiEndpoint string = openaiFree.outputs.openaiEndpoint
output paidOpenaiEndpoint string = openaiPaid.outputs.openaiEndpoint
