"""Offline v3 checks. Run with python3 -B tests/test_lifecycle_receipts.py.

Only the expression subset used in the checks below is interpreted. This
doesn't model the Logic Apps scheduler, deployment or run-history service.
"""
import ast
from datetime import datetime
import json
from pathlib import Path
import re
import subprocess
import sys
import unittest


INFRA = Path(__file__).resolve().parents[1] / 'infra'
SOURCE = json.loads((INFRA / 'lifecycle-workflow-definition.v3.json').read_text())
ACTIONS = SOURCE['actions']
BRANCH = ACTIONS['Check_existing_subscription']
EXISTING = BRANCH['else']['actions']
CREATE = BRANCH['actions']
RENEW = EXISTING['Check_expiring_soon']['actions']
STAGES = [
    ('create', CREATE, 'Read_created_subscription', 'Verify_created_subscription',
     'Stop_on_created_readback_mismatch'),
    ('inspect', EXISTING, 'Get_subscription_by_id', 'Verify_subscription_ownership',
     'Stop_on_subscription_mismatch'),
    ('renew', RENEW, 'Read_renewed_subscription', 'Verify_renewed_subscription',
     'Stop_on_renewed_readback_mismatch'),
]
OWNER = 'abcd1234-1111-4111-8111-111111111111'
GRAPH_ID = '22222222-2222-4222-8222-222222222222'
TENANT = '33333333-3333-4333-8333-333333333333'
RESOURCE = ('/subscriptions/44444444-4444-4444-8444-444444444444/resourceGroups/test'
            '/providers/Microsoft.Logic/workflows/la-graph-subscription-management')
REQUEST = '2030-01-30T12:00:00Z'
PREVIOUS = '2030-01-06T12:00:00Z'
NOW = '2030-01-01T12:00:00Z'
PARAMS = dict(LifecyclePrincipalId=OWNER, LifecycleTenantId=TENANT,
              LifecycleResourceId=RESOURCE, GraphSubscriptionClientState='private-state',
              NotificationUrl='private-callback')


def evaluate(expression, actions):
    """Allow only named functions, optional lookups and literal values."""
    if isinstance(expression, dict):
        return {k: evaluate(v, actions) for k, v in expression.items()}
    if not isinstance(expression, str) or not expression.startswith('@'):
        return expression
    source = re.sub(r'\b(and|or|not|if)\(', r'wdl_\1(', expression[1:])
    source = source.replace('?[', '[')
    functions = {
        'body': lambda k: actions[k]['outputs']['body'],
        'outputs': lambda k: actions[k]['outputs'],
        'actions': actions.get, 'parameters': PARAMS.get,
        'wdl_and': lambda *args: all(args), 'wdl_or': lambda *args: any(args),
        'wdl_not': lambda a: not a, 'wdl_if': lambda cond, a, b: a if cond else b,
        'equals': lambda a, b: type(a) is type(b) and a == b,
        'coalesce': lambda a, b: b if a is None else a,
        'greater': lambda a, b: a > b, 'toLower': str.lower, 'endsWith': str.endswith,
        'ticks': lambda s: datetime.fromisoformat(s).timestamp(),
        'formatDateTime': lambda s, fmt: datetime.fromisoformat(s).strftime('%Y-%m-%dT%H:%M:%S.%f0Z'),
        'union': lambda a, b: a | b, 'setProperty': lambda a, k, v: a | {k: v},
        'utcNow': lambda: NOW,
        'workflow': lambda: dict(id=RESOURCE + '/versions/1', run=dict(id=RESOURCE + '/runs/7')),
    }

    def visit(node):
        if isinstance(node, ast.Constant):
            return node.value
        if isinstance(node, ast.Name):
            return {'true': True, 'null': None}[node.id]
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
            return functions[node.func.id](*(visit(x) for x in node.args))
        if isinstance(node, (ast.Attribute, ast.Subscript)):
            key = node.attr if isinstance(node, ast.Attribute) else visit(node.slice)
            return (visit(node.value) or {}).get(key)
        raise AssertionError(ast.dump(node))

    return visit(ast.parse(source, mode='eval').body)


def success(value):
    return dict(status='Succeeded', outputs=value, endTime=NOW)


def run_stage(stage, group, read, verify, gate, *, patch=None, missing=False,
              lost=False, status=200, read_lost=False):
    detail = dict(id=GRAPH_ID, creatorId=OWNER.upper(), changeType='created',
                  notificationUrl=PARAMS['NotificationUrl'], clientState=PARAMS['GraphSubscriptionClientState'],
                  resource='/reports/healthmonitoring/alerts', extra='private-provider-body',
                  expirationDateTime=PREVIOUS if stage == 'inspect' else REQUEST)
    detail.update(patch or {})
    if missing:
        del detail['creatorId']
    actions = {
        'Lifecycle_context': success(dict(body=evaluate(ACTIONS['Lifecycle_context']['inputs']['content'], {}))),
        'Create_subscription': success(dict(statusCode=201, body=dict(id=GRAPH_ID))),
        'Validate_created_id': success(dict(body=dict(id=GRAPH_ID))),
        'Get_matching_subscription': success(dict(id=GRAPH_ID)),
        'Validate_existing_id': success(dict(body=dict(id=GRAPH_ID))),
        'Renew_subscription': success(dict(statusCode=200)),
        'Compose_requested_expiration': success(REQUEST),
        'Compose_expiration': success(PREVIOUS),
        read: success(dict(statusCode=status, body=detail)),
    }
    if lost or read_lost:
        if lost:
            actions['Create_subscription' if stage == 'create' else 'Renew_subscription'] = dict(status='TimedOut')
            if stage == 'create':
                actions['Validate_created_id'] = dict(status='Skipped')
        actions[read] = dict(status='Skipped' if lost else 'Failed')
        actions[verify] = dict(status='Skipped')
    else:
        try:
            actions[verify] = success(evaluate(group[verify]['inputs'], actions))
        except (ValueError, TypeError):
            actions[verify] = dict(status='Failed')
    for name in ('Project_' + stage, 'Record_' + stage):
        actions[name] = success(evaluate(group[name]['inputs'], actions))
    return actions[name]['outputs'], evaluate(group[gate]['expression'], actions)


class LifecycleTests(unittest.TestCase):
    def test_creator_and_exact_detail_are_required_at_all_three_gates(self):
        for row in STAGES:
            for changes in [dict(missing=True), dict(status=202), dict(read_lost=True)] + [
                dict(patch={key: value}) for key, value in [
                    ('creatorId', TENANT), ('creatorId', ''), ('creatorId', None),
                    ('creatorId', [OWNER]), ('creatorId', OWNER + ' '), ('id', TENANT),
                    ('notificationUrl', 'different'), ('clientState', 'different'),
                    ('resource', 'different'), ('changeType', 'updated'),
                    ('expirationDateTime', None), ('expirationDateTime', 'private-invalid'),
                ]
            ]:
                with self.subTest(stage=row[0], changes=changes):
                    receipt, stop = run_stage(*row, **changes)
                    self.assertTrue(stop)
                    self.assertEqual(receipt['readback'], 'unresolved')
                    self.assertIsNone(receipt['creatorId'])
                    self.assertIsNone(receipt['observedExpirationUtc'])
                    self.assertNotIn('private-', json.dumps(receipt))

    def test_verified_receipts_and_noop(self):
        for row in STAGES:
            stage = row[0]
            receipt, stop = run_stage(*row)
            self.assertFalse(stop)
            self.assertEqual(receipt, dict(
                tenantId=TENANT, workflowResourceId=RESOURCE, workflowId=RESOURCE + '/versions/1',
                runId=RESOURCE + '/runs/7', principalId=OWNER, graphSubscriptionId=GRAPH_ID,
                creatorId=OWNER.upper(), stage=stage, recordedUtc=NOW, readCompletedUtc=NOW,
                readback='verified', operation='notAttempted' if stage == 'inspect' else 'acknowledged',
                requestedExpirationUtc=None if stage == 'inspect' else REQUEST,
                previousExpirationUtc=PREVIOUS if stage == 'renew' else None,
                observedExpirationUtc=(PREVIOUS if stage == 'inspect' else REQUEST).replace('Z', '.0000000Z')))
            if stage == 'inspect':
                receipt, stop = run_stage(*row, patch=dict(expirationDateTime=REQUEST))
                self.assertFalse(stop)
                noop = EXISTING['Check_expiring_soon']['else']['actions']['Record_not_needed']
                self.assertEqual(evaluate(noop['inputs'], {'Record_inspect': success(receipt)}),
                                 receipt | dict(stage='renew', operation='notNeeded'))

    def test_uncertain_writes_and_expiry_mismatch(self):
        for row in (STAGES[0], STAGES[2]):
            receipt, stop = run_stage(*row, lost=True)
            self.assertTrue(stop)
            self.assertEqual(receipt['operation'], 'unknown')
            self.assertEqual(receipt['readback'], 'unresolved')
            self.assertEqual(receipt['graphSubscriptionId'], None if row[0] == 'create' else GRAPH_ID)
            for kwargs in [dict(read_lost=True), dict(patch=dict(expirationDateTime=PREVIOUS))]:
                receipt, stop = run_stage(*row, **kwargs)
                self.assertTrue(stop)
                self.assertEqual(receipt['operation'], 'acknowledged')
                self.assertEqual(receipt['readback'], 'unresolved')
                self.assertIsNone(receipt['observedExpirationUtc'])

    def test_receipt_paths_and_identity_validation(self):
        for stage, group, read, verify, gate in STAGES:
            projection = group['Project_' + stage]
            self.assertEqual(projection['runtimeConfiguration']['secureData']['properties'], ['inputs'])
            self.assertEqual(set(projection['runAfter'][verify]), {'Succeeded', 'Skipped', 'Failed', 'TimedOut'})
            self.assertEqual(group['Record_' + stage]['runAfter'], {'Project_' + stage: ['Succeeded']})
            self.assertEqual(group[gate]['runAfter']['Record_' + stage], ['Succeeded'])
            self.assertEqual(next(iter(group[gate]['actions'].values()))['inputs']['runStatus'], 'Failed')
        self.assertEqual(RENEW['Stop_on_renewed_readback_mismatch']['runAfter']['Check_warning_window'], ['Skipped'])
        self.assertIn('Succeeded', RENEW['Fail_on_renewal_failure']['runAfter']['Record_renew'])
        self.assertEqual(ACTIONS['List_subscriptions']['runAfter'], {'Lifecycle_context': ['Succeeded']})
        for action, field in [(ACTIONS['Lifecycle_context'], 'tenantId'), (ACTIONS['Lifecycle_context'], 'principalId'),
                              (CREATE['Validate_created_id'], 'id'), (EXISTING['Validate_existing_id'], 'id')]:
            schema = action['inputs']['schema']
            self.assertIn(field, schema['required'])
            prop = schema['properties'][field]
            self.assertEqual(prop['type'], 'string')
            self.assertRegex(OWNER, prop['pattern'])
            self.assertNotRegex('private-provider-body', prop['pattern'])
            self.assertIn('00000000-0000-0000-0000-000000000000', prop['not']['enum'])

    def test_generated_arm_parity(self):
        version = subprocess.check_output(['bicep', '--version'], text=True)
        self.assertIn('0.46.1 ', version)
        arm = json.loads(subprocess.check_output(['bicep', 'build', INFRA / 'main.bicep', '--stdout']))
        resources = {r['name']: r for r in arm['resources']}
        deployed = resources["[variables('lifecycleWorkflowName')]"]
        self.assertEqual(deployed['properties']['state'], 'Enabled')
        self.assertEqual(deployed['identity'], {'type': 'SystemAssigned'})
        self.assertEqual(deployed['properties']['definition'], "[variables('lifecycleWorkflowDefinition')]")
        ref = arm['variables']['lifecycleWorkflowDefinition']
        key = re.fullmatch(r"\[json\(variables\('([^']+)'\)\)\]", ref).group(1)
        self.assertEqual(json.loads(arm['variables'][key]), SOURCE)
        module, = [r for r in resources.values() if r['type'] == 'Microsoft.Resources/deployments']
        self.assertEqual(module['properties']['parameters']['workflowName']['value'], deployed['name'])
        self.assertTrue(any("Microsoft.Resources/deployments" in dep for dep in deployed['dependsOn']))
        self.assertTrue(any("Microsoft.Logic/workflows" in dep for dep in module['dependsOn']))
        inner = module['properties']['template']
        stub, = inner['resources']
        self.assertEqual(stub['name'], "[parameters('workflowName')]")
        self.assertEqual(stub['identity'], deployed['identity'])
        self.assertEqual(stub['properties']['state'], 'Disabled')
        self.assertNotIn('"Http"', json.dumps(stub))
        params = deployed['properties']['parameters']
        self.assertEqual(params['LifecycleResourceId']['value'],
                         "[resourceId('Microsoft.Logic/workflows', variables('lifecycleWorkflowName'))]")
        for prop in ('principalId', 'tenantId'):
            self.assertTrue(inner['outputs'][prop]['value'].endswith('.identity.' + prop + ']'))
            self.assertTrue(params['Lifecycle' + prop[0].upper() + prop[1:]]['value'].endswith(
                '.outputs.' + prop + '.value]'))
        self.assertNotIn('"DELETE"', json.dumps(arm).upper().replace('\\"', '"'))


def shutdown_renewal():
    """Evaluate the synthetic v3 actions for the registered shutdown tests."""
    for row in STAGES:
        for changes in (dict(missing=True), dict(patch={'creatorId': TENANT})):
            rejected, stop = run_stage(*row, **changes)
            if not stop or rejected['readback'] != 'unresolved' or rejected['creatorId'] is not None:
                raise AssertionError(f'{row[0]} accepted an unverified creator')
        receipt, stop = run_stage(*row)
        if (stop or receipt['readback'] != 'verified' or receipt['creatorId'].lower() != OWNER
                or receipt['principalId'] != OWNER or receipt['tenantId'] != TENANT
                or receipt['workflowResourceId'] != RESOURCE or receipt['graphSubscriptionId'] != GRAPH_ID):
            raise AssertionError(f'{row[0]} did not verify the expected creator and target')
        if row[0] == 'renew':
            if (receipt['runId'] != RESOURCE + '/runs/7'
                    or receipt['observedExpirationUtc'] != REQUEST.replace('Z', '.0000000Z')):
                raise AssertionError('Unexpected renewal run or observed expiry')
            fields = ('stage', 'operation', 'readback', 'creatorId', 'tenantId', 'principalId',
                      'workflowResourceId', 'runId', 'graphSubscriptionId', 'observedExpirationUtc')
            return {key: receipt[key] for key in fields}
    raise AssertionError('Missing renewal stage')


if __name__ == '__main__':
    if sys.argv[1:] == ['--shutdown-renewal']:
        print(json.dumps(shutdown_renewal()))
    else:
        unittest.main(verbosity=2)
