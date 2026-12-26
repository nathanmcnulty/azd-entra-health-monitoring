BeforeAll {
    $infra = Join-Path (Split-Path $PSScriptRoot -Parent) 'infra'
    $receiver = Get-Content -LiteralPath (Join-Path $infra 'workflow-definition.json') -Raw | ConvertFrom-Json -AsHashtable
    $lifecycle = Get-Content -LiteralPath (Join-Path $infra 'lifecycle-workflow-definition.v3.json') -Raw | ConvertFrom-Json -AsHashtable
    $validation = $receiver.actions.Check_for_validation_token
    $processing = $validation.else.actions
    $loop = $processing.Check_for_notifications.actions.For_each_notification
    $notification = $loop.actions.Check_notification
    $existing = $lifecycle.actions.Check_existing_subscription
    $detail = $existing.else.actions
    $renewal = $detail.Check_expiring_soon.actions
}

Describe 'Native notification evidence boundaries' {
    It 'returns only the validation response on the challenge branch' {
        $receiver.actions.Has_validation_token.inputs | Should -BeExactly "@and(not(equals(triggerOutputs()?['queries']?['validationToken'], null)), not(equals(triggerOutputs()?['queries']?['validationToken'], '')))"
        $validation.expression | Should -BeExactly "@equals(outputs('Has_validation_token'), true)"
        @($validation.actions.Keys) | Should -Be @('Return_validation_token')
        $reply = $validation.actions.Return_validation_token
        $reply.type | Should -Be 'Response'
        $reply.inputs.statusCode | Should -Be 200
        $reply.inputs.headers.'Content-Type' | Should -Be 'text/plain'
        $reply.inputs.body | Should -BeExactly "@decodeUriComponent(triggerOutputs()?['queries']?['validationToken'])"
        $processing.Acknowledge_notification.type | Should -Be 'Response'
        $processing.Acknowledge_notification.inputs.statusCode | Should -Be 202
        $processing.Select_notifications.runAfter.Acknowledge_notification | Should -Be @('Succeeded')
        $processing.Verify_internal_message.runAfter.Acknowledge_notification | Should -Be @('Succeeded')
    }

    It 'gates alert lookup and the post after acknowledgement' {
        $select = $processing.Select_notifications.inputs.select
        $select.valid | Should -BeExactly "@and(equals(item()?['clientState'], parameters('GraphSubscriptionClientState')), equals(toLower(coalesce(item()?['changeType'], '')), 'created'), not(empty(coalesce(item()?['resourceData']?['id'], last(split(coalesce(item()?['resource'], ''), '/'))))))"
        $loop.foreach | Should -BeExactly "@union(body('Select_notifications'), body('Select_notifications'))"
        $notification.expression | Should -BeExactly "@equals(items('For_each_notification')?['valid'], true)"
        $notification.else.actions.Count | Should -Be 0
        $actions = $notification.actions
        $actions.Get_alert_details.runAfter.Compose_alert_id | Should -Be @('Succeeded')
        $actions.Get_alert_details.inputs.authentication.type | Should -Be 'ManagedServiceIdentity'
        $actions.Get_alert_details.inputs.authentication.audience | Should -Be 'https://graph.microsoft.com'
        $actions.Compose_message.runAfter.Get_alert_details | Should -Be @('Succeeded')
        $actions.Post_message_in_a_chat_or_channel.runAfter.Compose_message | Should -Be @('Succeeded')
        $actions.Check_near_expiration.runAfter.Post_message_in_a_chat_or_channel | Should -Be @('Succeeded')
    }

    It 'routes alert and warning posts through the same user-authorized connector binding' {
        $processing.Verify_internal_message.inputs | Should -BeExactly "@and(not(equals(triggerBody()?['internalMessage'], null)), equals(triggerBody()?['internalMessage']?['clientState'], parameters('GraphSubscriptionClientState')))"
        $internal = $processing.Check_internal_message
        $internal.runAfter.Verify_internal_message | Should -Be @('Succeeded')
        $internal.expression | Should -BeExactly "@equals(outputs('Verify_internal_message'), true)"
        $internal.else.actions.Count | Should -Be 0
        $posts = @(
            $notification.actions.Post_message_in_a_chat_or_channel
            $notification.actions.Check_near_expiration.actions.Post_near_expiration_warning
            $internal.actions.Post_internal_message_to_teams
        )
        foreach ($post in $posts) {
            $post.type | Should -Be 'ApiConnection'
            $post.inputs.host.connection.name | Should -BeExactly '@parameters(''$connections'')[''teams''][''connectionId'']'
            $post.inputs.method | Should -Be 'post'
            $post.inputs.path | Should -BeExactly "/beta/teams/conversation/message/poster/@{encodeURIComponent('User')}/location/@{encodeURIComponent('Channel')}"
            $post.inputs.body.recipient.groupId | Should -BeExactly "@parameters('TargetTeamId')"
            $post.inputs.body.recipient.channelId | Should -BeExactly "@parameters('TargetChannelId')"
            $post.inputs.Contains('retryPolicy') | Should -BeFalse
        }
        $receiver.outputs.Count | Should -Be 0
    }

    It 'uses detail expiration for the renewal decision and sends a distinct PATCH request' {
        $existing.expression.equals | Should -Be @("@outputs('Has_callback_subscription')", $false)
        $existing.actions.Create_subscription.inputs.method | Should -Be 'POST'
        $detail.Compose_expiration.inputs | Should -BeExactly "@outputs('Record_inspect')?['observedExpirationUtc']"
        $detail.Check_expiring_soon.runAfter.Compose_expiration | Should -Be @('Succeeded')
        $detail.Check_expiring_soon.expression.lessOrEquals | Should -Be @("@ticks(outputs('Compose_expiration'))", '@ticks(addDays(utcNow(), 10))')
        $renewal.Contains('Reauthorize_subscription') | Should -BeFalse
        $renewal.Renew_subscription.runAfter.Count | Should -Be 0
        $renewal.Renew_subscription.inputs.method | Should -Be 'PATCH'
        $renewal.Renew_subscription.inputs.body.expirationDateTime | Should -BeExactly "@outputs('Compose_requested_expiration')"
    }

    It 'keeps failed renewal failed after either outcome of the warning branch' {
        $window = $renewal.Check_warning_window
        $window.runAfter.Renew_subscription | Should -Be @('Failed','TimedOut')
        $window.expression.lessOrEquals | Should -Be @("@ticks(outputs('Compose_expiration'))", '@ticks(addDays(utcNow(), 7))')
        $window.actions.Relay_lifecycle_warning.inputs.uri | Should -BeExactly "@parameters('NotificationUrl')"
        $window.actions.Relay_lifecycle_warning.inputs.body.internalMessage.clientState | Should -BeExactly "@parameters('GraphSubscriptionClientState')"
        $window.else.actions.Count | Should -Be 0
        $failure = $renewal.Fail_on_renewal_failure
        $failure.type | Should -Be 'Terminate'
        $failure.runAfter.Check_warning_window | Should -Be @('Succeeded', 'Failed', 'TimedOut')
        $failure.inputs.runStatus | Should -Be 'Failed'
    }
}
