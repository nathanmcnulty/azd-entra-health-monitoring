// ARM assigns the system identity on PUT. The final workflow cannot reference
// its own runtime principalId in its parameters. Keep this first PUT inert.
param workflowName string
param location string
param tags object

resource lifecycle 'Microsoft.Logic/workflows@2019-05-01' = {
  name: workflowName
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    state: 'Disabled'
    definition: {
      '$schema': 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
      contentVersion: '1.0.0.0'
      triggers: {
        Recurrence: {
          type: 'Recurrence'
          recurrence: {
            frequency: 'Day'
            interval: 1
          }
        }
      }
      actions: {
        Await_identity_binding: {
          type: 'Terminate'
          inputs: {
            runStatus: 'Cancelled'
          }
        }
      }
      outputs: {}
    }
  }
}

output principalId string = lifecycle.identity.principalId
output tenantId string = lifecycle.identity.tenantId
