import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('vercel_reader', Path(__file__).with_name('vercel_inventory_reader.py'))
reader = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reader)


class VercelReaderTests(unittest.TestCase):
    def test_team_listing_filters_members_and_metadata(self):
        result = reader.execute(['teams', 'ls', '--format', 'json'],
                                lambda path, query: {'teams': [{'id': 'team_one', 'slug': 'fixture',
                                                               'members': ['private'], 'token': 'private'}],
                                                     'pagination': {'next': None}, 'private': 'discard'})
        self.assertEqual(result, {'teams': [{'id': 'team_one', 'slug': 'fixture'}], 'pagination': {'next': None}})

    def test_scoped_project_and_domain_queries_use_verified_team_id(self):
        calls = []
        def fetch(path, query):
            calls.append((path, dict(query)))
            if path == '/teams/fixture':
                return {'id': 'team_one', 'slug': 'fixture'}
            if path == '/v9/projects':
                return {'projects': [{'id': 'prj_one', 'link': {'type': 'github', 'org': 'example',
                                                             'repo': 'example.site'}, 'env': ['private']}],
                        'pagination': {'next': None}}
            return {'domains': [{'name': 'example.test', 'verified': True, 'gitBranch': None,
                                 'customEnvironmentId': None, 'private': 'discard'}], 'pagination': {'next': None}}
        result = reader.execute(['api', '/v9/projects?limit=100', '--raw', '--scope', 'fixture'], fetch)
        self.assertNotIn('env', json.dumps(result))
        self.assertEqual(calls[-1][1], {'limit': '100', 'teamId': 'team_one'})
        result = reader.execute(['api', '/v9/projects/prj_one/domains?production=true&limit=100',
                                 '--scope', 'fixture', '--raw'], fetch)
        self.assertNotIn('private', json.dumps(result))
        self.assertEqual(calls[-1][1], {'production': 'true', 'limit': '100', 'teamId': 'team_one'})

    def test_pagination_and_different_cursor_names(self):
        for path, key, cursor in [('/v9/projects', 'projects', 'from'),
                                  ('/v9/projects/prj_one/domains', 'domains', 'until')]:
            calls = []
            def fetch(selected, query):
                if selected.startswith('/teams/'):
                    return {'slug': 'fixture', 'id': 'team_one'}
                calls.append(dict(query))
                rows = [{'id': 'prj_one'}] if key == 'projects' else [{'name': 'example.test'}]
                return {key: rows, 'pagination': {'next': 123 if len(calls) == 1 else None}}
            result = reader.execute(['api', path, '--scope', 'fixture', '--paginate', '--raw'], fetch)
            self.assertEqual(len(result[key]), 2)
            self.assertEqual(calls[1][cursor], '123')

    def test_account_response_is_filtered(self):
        result = reader.execute(['api', '/v2/user', '--raw'], lambda *a: {
            'user': {'id': 'user_one', 'username': 'fixture', 'email': 'private@example.test'}})
        self.assertEqual(result, {'user': {'id': 'user_one', 'username': 'fixture'}})

    def test_production_projects_use_same_routes_and_emit_only_classification_and_provenance(self):
        private = 'fixture-value-must-never-be-emitted'
        calls = []

        def fetch(path, query):
            calls.append((path, dict(query)))
            if path == '/v2/user':
                return {'user': {'id': 'user_one'}}
            if path == '/teams/fixture':
                return {'id': 'team_one', 'slug': 'fixture',
                        'sensitiveEnvironmentVariablePolicy': 'on'}
            return {'projects': [{
                'id': 'prj_one', 'rootDirectory': 'apps/site', 'link': None,
                'env': [
                    {'key': 'APP_TOKEN', 'target': ['production'], 'type': 'sensitive', 'value': private},
                    {'key': 'PREVIEW_TOKEN', 'target': ['preview'], 'value': private},
                ],
                'targets': {'production': {
                    'id': 'dpl_one', 'projectId': 'prj_one', 'readyState': 'READY', 'aliasAssigned': 1,
                    'prebuilt': False, 'meta': {'prebuiltRun': '123', 'irrelevant': private},
                }},
            }], 'pagination': {'next': None}}

        response = reader.execute(
            ['api', '/v9/projects', '--raw', '--scope', 'fixture', '--production-metadata'],
            fetch, expected_user='user_one',
        )
        self.assertEqual(calls, [
            ('/v2/user', {}), ('/teams/fixture', {}),
            ('/v9/projects', {'limit': '100', 'teamId': 'team_one'}),
        ])
        self.assertEqual(response['projects'], [{
            'id': 'prj_one', 'accountId': 'team_one', 'rootDirectory': 'apps/site', 'link': None,
            'env': [{'key': 'APP_TOKEN', 'target': ['production'], 'scoped': False, 'type': 'sensitive'}],
            'productionTarget': {'id': 'dpl_one', 'projectId': 'prj_one', 'readyState': 'READY',
                                 'aliasAssigned': True, 'prebuilt': False, 'prebuiltRun': '123'},
        }])
        self.assertNotIn(private, json.dumps(response))

    def test_selected_account_is_checked_before_inventory(self):
        calls = []
        def fetch(path, query):
            calls.append(path)
            return {'user': {'id': 'wrong_account'}}
        with self.assertRaises(ValueError):
            reader.execute(['teams', 'ls', '--format', 'json'], fetch, expected_user='user_one')
        self.assertEqual(calls, ['/v2/user'])

    def test_deployment_details_use_only_the_discovered_ready_target_of_the_pinned_team(self):
        project, deployment = 'prj_fixture', 'dpl_production'
        team = reader.PRODUCTION_TEAM_ID
        calls = []
        inventory = {'projects': [{'id': project, 'accountId': team, 'targets': {
            'production': {'id': deployment, 'readyState': 'READY', 'aliasAssigned': True},
            'preview': {'id': 'dpl_preview', 'readyState': 'READY', 'aliasAssigned': True},
        }}], 'pagination': {'next': None}}
        detail = {'id': deployment, 'projectId': project, 'ownerId': team,
                  'target': 'production', 'readyState': 'READY', 'aliasAssigned': True,
                  'prebuilt': True, 'createdAt': 1767225603000,
                  'meta': {'prebuiltRun': '42', 'prebuiltCommit': 'a' * 40, 'prebuiltRunAttempt': '2', 'ignored': 'private'},
                  'env': 'private'}

        def fetch(path, query):
            calls.append((path, dict(query)))
            if path == '/v2/user':
                return {'user': {'id': 'user_fixture'}}
            if path == '/teams/' + reader.PRODUCTION_TEAM:
                return {'id': team, 'slug': reader.PRODUCTION_TEAM}
            if path == '/v9/projects':
                return inventory
            self.assertEqual(path, '/v13/deployments/' + deployment)
            return detail

        def read(id=project):
            return reader.execute(['production-deployment', '--project', id], fetch, 'user_fixture')

        result = read()['productionTarget']
        self.assertEqual(calls, [
            ('/v2/user', {}), ('/teams/' + reader.PRODUCTION_TEAM, {}),
            ('/v9/projects', {'limit': '100', 'teamId': team}),
            ('/v13/deployments/' + deployment, {'teamId': team}),
        ])
        self.assertTrue(result['prebuilt'])
        self.assertEqual(result['prebuiltRun'], '42')
        self.assertEqual(result['prebuiltRunAttempt'], '2')
        self.assertNotIn('private', json.dumps(result))

        target = inventory['projects'][0]['targets']['production']
        target['meta'] = {'prebuiltRunAttempt': '1'}
        with self.assertRaises(ValueError):
            read()
        del target['meta']
        detail['meta']['prebuiltRunAttempt'] = 'private'
        self.assertEqual(read()['productionTarget']['prebuiltRunAttempt'], '')

        for id in ('prj_unlisted', 'dpl_production'):
            calls.clear()
            with self.assertRaises(ValueError):
                read(id)
            self.assertFalse(any(path.startswith('/v13/') for path, _ in calls))
        detail['target'] = 'preview'
        with self.assertRaises(ValueError):
            read()
        inventory['projects'][0]['targets']['production']['aliasAssigned'] = False
        calls.clear()
        with self.assertRaises(ValueError):
            read()
        self.assertFalse(any(path.startswith('/v13/') for path, _ in calls))

    def test_arbitrary_urls_methods_queries_and_scope_bypasses_are_rejected(self):
        arguments = [['api', 'https://other.test/v9/projects', '--raw'],
                     ['api', '/v9/projects/prj_one/env', '--raw'],
                     ['api', '/v9/projects/prj_one/env', '--raw', '--scope', 'fixture', '--production-metadata'],
                     ['api', '/v9/projects/prj_one/domains', '--raw', '--scope', 'fixture', '--production-metadata'],
                     ['api', '/v13/deployments/dpl_one', '--raw', '--scope', 'fixture', '--production-metadata'],
                     ['api', '/v9/projects?teamId=other', '--raw', '--scope', 'fixture'],
                     ['api', '/v9/projects?limit=1&limit=2', '--raw', '--scope', 'fixture'],
                     ['api', '/v9/projects?limit=101', '--raw', '--scope', 'fixture'],
                     ['api', '/v9/projects', '--raw'],
                     ['api', '/v2/user', '--raw', '--method', 'POST'],
                     ['api', '/v2/user', '--raw', '--raw'],
                     ['api', '/v2/teams#fragment', '--raw'],
                     ['api', '/v9/projects/a%2fb/domains', '--scope', 'fixture', '--raw']]
        for args in arguments:
            with self.subTest(args=args), self.assertRaises(ValueError):
                reader.execute(args, lambda *a: self.fail('Unexpected request'))

    def test_wrong_team_missing_pagination_and_repeated_cursor_fail_closed(self):
        with self.assertRaises(ValueError):
            reader.execute(['api', '/v9/projects', '--scope', 'fixture', '--raw'],
                           lambda *a: {'slug': 'other', 'id': 'team_one'})
        with self.assertRaises(ValueError):
            reader.execute(['api', '/v2/teams', '--raw'], lambda *a: {'teams': []})
        calls = []
        def repeated(*args):
            calls.append(args)
            return {'teams': [], 'pagination': {'next': 1}}
        with self.assertRaises(ValueError):
            reader.execute(['teams', 'ls', '--format', 'json'], repeated)
        self.assertEqual(len(calls), 2)

    def test_missing_credentials_never_open_network_or_load_a_login(self):
        with patch.dict(os.environ, {}, clear=True), patch.object(reader.urllib.request, 'build_opener') as opener:
            with self.assertRaises(ValueError):
                reader.request('/v2/user', {})
            opener.assert_not_called()

    def test_provider_errors_are_not_echoed(self):
        stderr = io.StringIO()
        with patch.object(reader.sys, 'argv', ['reader', 'api', 'https://private-token.test', '--raw']), contextlib.redirect_stderr(stderr):
            self.assertEqual(reader.main(), 1)
        self.assertNotIn('private-token', stderr.getvalue())


if __name__ == '__main__':
    unittest.main()
