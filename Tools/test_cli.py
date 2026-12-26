"""Exercise the built CLI against isolated local fixtures; no network or installs."""
import hashlib
import json
import struct
import textwrap
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zlib

BINARY = Path(sys.argv.pop(1)).resolve() if len(sys.argv) > 1 else Path('.build/debug/repoman').resolve()


class CLITests(unittest.TestCase):
    def test_secret_scanning_uses_shared_workflow(self):
        workflow = (Path(__file__).resolve().parents[1] / '.github/workflows/secret-scanning.yml').read_text()
        self.assertRegex(
            workflow,
            r'(?m)^    uses: tsilva/\.github/\.github/workflows/secret-scanning\.yml@main$',
        )
        self.assertIn('      full_history: '+chr(36)+'{{ inputs.full_history || false }}', workflow)
        self.assertRegex(workflow, r'(?m)^  contents: read$')

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name) / "repo with 'quotes'"
        self.repo.mkdir()
        self.env = dict(os.environ, GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull,
                        GIT_AUTHOR_NAME='Fixture', GIT_AUTHOR_EMAIL='fixture@example.invalid',
                        GIT_COMMITTER_NAME='Fixture', GIT_COMMITTER_EMAIL='fixture@example.invalid')
        self.git('init', '-b', 'main')
        self.git('config', 'commit.gpgsign', 'false')
        self.git('config', 'core.hooksPath', '/dev/null')
        (self.repo / 'README.md').write_text('Fixture\n')
        self.git('add', 'README.md')
        self.git('commit', '-m', 'Fixture')

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.repo), *args], env=self.env, stderr=subprocess.DEVNULL)

    def cli(self, *args):
        return subprocess.run([str(BINARY), *args], env=self.env, capture_output=True, text=True, timeout=30)

    def check(self, *args):
        return self.cli('check', '--repo', str(self.repo), '--format', 'json', *args)

    def test_production_delivery_checks_correlate_published_and_live_evidence(self):
        project, team, repo_id = 'prj_fixture', 'team_fixture', 12345
        workflow = '.github/workflows/production-delivery.yml'
        shared = Path(self.temp.name) / '.github'
        shared.mkdir()

        def git_shared(*args):
            return subprocess.check_output(['git', '-C', str(shared), *args], env=self.env, stderr=subprocess.DEVNULL)

        def write(root, path, text):
            destination = root / path
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_text(text)

        shared_scripts = '.github/actions/production-delivery'
        git_shared('init', '-b', 'main')
        git_shared('remote', 'add', 'origin', 'https://github.com/tsilva/.github.git')
        write(shared, workflow, textwrap.dedent('''\
            on: workflow_call
            permissions:
              id-token: write
            jobs:
              sync:
                environment: Production
                steps:
                  - run: |
                      test -n "$ACTIONS_ID_TOKEN_REQUEST_URL"
                      test "$job_workflow_ref"
                  - run: python3 trusted-delivery/.github/actions/production-delivery/production_delivery.py sync
            '''))
        write(shared, shared_scripts + '/production_delivery.py', textwrap.dedent('''\
            from pathlib import Path
            import json, os
            config = json.loads(Path("apps.json").read_text())[os.environ["GITHUB_REPOSITORY_ID"]]
            request = ("/api/v1/auth/jwt-auth/login", "prod", os.environ["SHARED_DELIVERY_REVISION"])
            names = config["secretNames"]
            '''))
        write(shared, shared_scripts + '/apps.json', json.dumps({str(repo_id): {
            'repository': 'fixture/site', 'githubRepositoryId': repo_id, 'destination': 'vercel',
            'identityId': '11111111-2222-3333-4444-555555555555',
            'infisicalProjectId': '11111111-2222-3333-4444-555555555556',
            'secretNames': ['APP_TOKEN', 'PUBLIC_FLAG'], 'configNames': ['PUBLIC_FLAG'],
            'vercelProjectId': project, 'vercelTeamId': team,
        }}))
        git_shared('add', '.')
        git_shared('commit', '-m', 'Trusted delivery fixture')
        revision = git_shared('rev-parse', 'HEAD').decode().strip()

        self.git('remote', 'add', 'origin', 'https://github.com/fixture/site.git')
        write(self.repo, workflow, textwrap.dedent(f'''\
            on: workflow_dispatch
            permissions:
              contents: read
            jobs:
              sync:
                permissions:
                  id-token: write
                uses: tsilva/.github/{workflow}@{revision}
              publish:
                needs: sync
                runs-on: ubuntu-latest
                steps:
                  - uses: actions/checkout@{revision}
                  - name: Build fixture
                    run: vercel build --prod
                  - name: Upload fixture
                    run: vercel deploy --prebuilt --prod --meta "prebuiltCommit=$GITHUB_SHA" --meta "prebuiltRun=$GITHUB_RUN_ID"
            '''))
        write(self.repo, 'vercel.json', '{"git":{"deploymentEnabled":true}}')
        write(self.repo, 'apps/site/vercel.json', '{"git":{"deploymentEnabled":false}}')
        write(self.repo, '.repoman.json', json.dumps({'version': 1, 'productionVariableExceptions': {
            project: {'NATIVE_TOKEN': {'type': 'secret', 'source': 'Fixture integration',
                                       'ownerApproval': 'https://github.com/fixture/site/issues/12'}},
        }}))
        self.git('add', '.')
        self.git('commit', '-m', 'Published production fixture')
        sha = self.git('rev-parse', 'HEAD').decode().strip()
        write(self.repo, 'apps/site/vercel.json', '{"git":{"deploymentEnabled":true}}')
        write(self.repo, workflow, 'Uncommitted edits are unrelated to the published configuration.\n')

        bin_path = Path(self.temp.name) / 'bin'
        fixture_path = Path(self.temp.name) / 'metadata.json'
        fake = textwrap.dedent('''\
            #!/usr/bin/python3
            import json, os, sys
            from pathlib import Path
            fixture = json.loads(Path(os.environ["REPOMAN_TEST_METADATA"]).read_text())
            command = Path(sys.argv[0]).name
            path = next((arg for arg in sys.argv[1:] if arg.startswith("/v") or arg.startswith("/repos/")), None)
            if command == "gh":
                if path == "/repos/fixture/site/actions/runs/42":
                    reply = fixture["run"]
                elif path == "/repos/fixture/site/actions/runs/42/attempts/1/jobs":
                    reply = fixture["jobs"]
                elif any("nameWithOwner databaseId" in arg for arg in sys.argv[1:]):
                    reply = fixture["head"]
                else:
                    raise SystemExit(2)
            elif path and path.startswith("/v2/teams"):
                reply = {"teams": [{"id": "team_fixture", "slug": "fixture"}], "pagination": {"next": None}}
            elif path and path.startswith("/v9/projects?") and sys.argv[-1] == "--production-metadata":
                reply = {"projects": [fixture["project"]], "pagination": {"next": None}}
            elif sys.argv[1:] == ["production-deployment", "--project", "prj_fixture"]:
                reply = {"productionTarget": fixture["deployment"]}
            else:
                raise SystemExit(2)
            print(json.dumps(reply))
            ''')
        for program in ('gh', 'metadata-reader'):
            write(bin_path, program, fake)
            (bin_path / program).chmod(0o755)
        self.env.update(PATH=str(bin_path) + os.pathsep + os.environ['PATH'],
                        REPOMAN_TEST_METADATA=str(fixture_path), REPOMAN_VERCEL_EXECUTABLE=str(bin_path / 'metadata-reader'))
        self.env.pop('INFISICAL_AGENT_VAULT_URL', None)
        self.env.pop('REPOMAN_GITHUB_AGENT_VAULT', None)
        repository = {'id': repo_id}
        info = {
            'head': {'data': {'repository': {'nameWithOwner': 'fixture/site', 'databaseId': repo_id,
                    'defaultBranchRef': {'name': 'main', 'target': {'oid': sha}}}}},
            'run': {'id': 42, 'status': 'completed', 'conclusion': 'success', 'head_branch': 'main',
                    'head_sha': sha, 'repository': repository, 'head_repository': repository,
                    'path': workflow, 'run_attempt': 1},
            'jobs': {'total_count': 1, 'jobs': [{
                'run_id': 42, 'head_sha': sha, 'conclusion': 'success',
                'steps': [
                    {'name': 'Build fixture', 'conclusion': 'success', 'completed_at': '2026-01-01T00:00:01Z'},
                    {'name': 'Upload fixture', 'conclusion': 'success',
                     'started_at': '2026-01-01T00:00:02Z', 'completed_at': '2026-01-01T00:00:04Z'},
                ],
            }]},
            'project': {'id': project, 'accountId': team, 'rootDirectory': 'apps/site',
                        'link': {'type': 'github', 'org': 'fixture', 'repo': 'site'},
                        'requireSeparateValues': True,
                        'env': [{'key': key, 'type': kind, 'visibility': visibility,
                                 'target': ['production'], 'scoped': False}
                                for key, kind, visibility in [('APP_TOKEN', 'sensitive', 'secret'),
                                    ('NATIVE_TOKEN', 'sensitive', 'secret'), ('PUBLIC_FLAG', 'encrypted', 'config')]],
                        'productionTarget': {'id': 'dpl_fixture', 'projectId': project, 'readyState': 'READY',
                                             'aliasAssigned': True, 'prebuilt': True, 'createdAt': 1767225603000,
                                             'prebuiltRun': '42', 'prebuiltCommit': sha}},
        }
        ids = ['production.' + suffix for suffix in
               ['delivery', 'vercelVariables', 'vercelSeparation', 'vercelGit', 'vercelProvenance']]
        info['deployment'] = dict(info['project']['productionTarget'])
        del info['project']['productionTarget']['prebuilt']
        original_info = json.dumps(info)

        def report(expected_exit):
            fixture_path.write_text(json.dumps(info))
            result = self.check('--remote', *(arg for item in ids for arg in ('--check', item)))
            self.assertEqual(result.returncode, expected_exit, result.stderr + result.stdout)
            return {row['id']: row for row in json.loads(result.stdout)['checks']}

        result = report(0)
        self.assertEqual([result[item]['status'] for item in ids], ['passed'] * len(ids), result)
        self.assertIn(project + '/NATIVE_TOKEN', result[ids[1]]['exceptions'])

        info['project']['productionTarget']['prebuilt'] = False
        info['project']['env'][0].update(type='encrypted', visibility='config', target=['production', 'preview'])
        info['project']['env'].append({'key': 'UNMANAGED', 'type': 'sensitive', 'target': ['production'], 'scoped': False})
        del info['project']['requireSeparateValues']
        result = report(1)
        self.assertEqual([result[item]['status'] for item in ids], ['passed', 'findings', 'incomplete', 'passed', 'findings'])
        self.assertEqual([finding['subject'] for finding in result[ids[1]]['findings']],
                         [project + '/APP_TOKEN', project + '/UNMANAGED'])
        self.assertIn('classified as Secret', result[ids[1]]['findings'][0]['evidence'])
        self.assertIn('dpl_fixture', result[ids[4]]['findings'][0]['evidence'])

        info['project']['env'] = None
        info['project']['link'] = None
        info['project']['requireSeparateValues'] = True
        info['project']['productionTarget']['prebuilt'] = True
        info['run']['head_sha'] = 'f' * 40
        self.assertEqual([row['status'] for row in report(3).values()],
                         ['passed', 'incomplete', 'passed', 'passed', 'incomplete'])

        del info['project']['link']
        info['project']['rootDirectory'] = None
        self.assertEqual(report(3)[ids[3]]['status'], 'incomplete')

        fallback_marker = Path(self.temp.name) / 'native-vercel-called'
        write(bin_path, 'vercel', '#!/usr/bin/python3\nfrom pathlib import Path\n'
              + f'Path({str(fallback_marker)!r}).touch()\n')
        (bin_path / 'vercel').chmod(0o755)
        self.env['REPOMAN_VERCEL_EXECUTABLE'] = str(bin_path / 'unavailable-reader')
        self.assertEqual([row['status'] for row in report(3).values()],
                         ['passed', 'incomplete', 'incomplete', 'incomplete', 'incomplete'])
        self.assertFalse(fallback_marker.exists())

        self.env['REPOMAN_VERCEL_EXECUTABLE'] = str(bin_path / 'metadata-reader')
        info = json.loads(original_info)
        called_workflow = '.github/workflows/prebuilt-delivery.yml'
        write(self.repo, workflow, textwrap.dedent(f'''\
            on: workflow_dispatch
            jobs:
              sync:
                permissions:
                  id-token: write
                uses: tsilva/.github/{workflow}@{revision}
              publish:
                needs: sync
                uses: ./{called_workflow}
            '''))
        write(self.repo, called_workflow, textwrap.dedent(f'''\
            on: workflow_call
            jobs:
              stage:
                runs-on: ubuntu-latest
                steps:
                  - uses: actions/checkout@{revision}
                  - name: Build fixture
                    run: vercel build --prod
                  - name: Upload fixture
                    run: |
                      result=$(vercel deploy --prebuilt --prod --meta "prebuiltCommit=$GITHUB_SHA" \\
                        --meta "prebuiltRun=$GITHUB_RUN_ID" --meta "prebuiltRunAttempt=$GITHUB_RUN_ATTEMPT")
            '''))
        self.git('add', workflow, called_workflow)
        self.git('commit', '-m', 'Use a same-repository reusable delivery workflow')
        sha = self.git('rev-parse', 'HEAD').decode().strip()
        write(self.repo, called_workflow, 'Uncommitted edits are unrelated to the original build.')
        info['head']['data']['repository']['defaultBranchRef']['target']['oid'] = sha
        reference = {'path': f'fixture/site/{called_workflow}@{sha}', 'sha': sha, 'ref': 'refs/heads/main'}
        info['run'].update(head_sha=sha, run_attempt=2, referenced_workflows=[reference])
        job = info['jobs']['jobs'][0]
        job.update(name='publish / stage', head_sha=sha, status='completed', conclusion='failure')
        for target in (info['project']['productionTarget'], info['deployment']):
            target.update(prebuiltCommit=sha, prebuiltRunAttempt='1')
        self.assertEqual(report(0)[ids[4]]['status'], 'passed')

        reference['sha'] = 'f' * 40
        self.assertEqual(report(3)[ids[4]]['status'], 'incomplete')
        reference['sha'] = sha
        info['deployment']['prebuiltRunAttempt'] = '2'
        self.assertEqual(report(3)[ids[4]]['status'], 'incomplete')
        info['deployment']['prebuiltRunAttempt'] = '1'
        job['name'] = 'other / stage'
        self.assertEqual(report(3)[ids[4]]['status'], 'incomplete')
        job['name'] = 'publish / stage'
        job['steps'][1]['conclusion'] = 'skipped'
        self.assertEqual(report(3)[ids[4]]['status'], 'incomplete')

    def test_branding_skips_private_and_sandbox_repository_names(self):
        ids = ('--check', 'branding.assets', '--check', 'branding.provenance')
        self.git('remote', 'add', 'origin', 'https://github.com/fixture/Private-example.git')
        result = self.check(*ids)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertEqual([row['status'] for row in json.loads(result.stdout)['checks']], ['skipped', 'skipped'])

        self.git('remote', 'set-url', 'origin', 'https://github.com/fixture/sandboxing.git')
        result = self.check(*ids)
        self.assertEqual(result.returncode, 1, result.stderr + result.stdout)
        self.assertEqual([row['status'] for row in json.loads(result.stdout)['checks']], ['findings', 'incomplete'])

        sandbox = self.repo.with_name('sandbox-example')
        self.repo.rename(sandbox)
        self.repo = sandbox
        result = self.check(*ids)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertEqual([row['status'] for row in json.loads(result.stdout)['checks']], ['skipped', 'skipped'])

    def test_branding_profiles_lineage_and_changed_fingerprints(self):
        def png(width, height, credentials=False):
            def chunk(kind, data):
                return (struct.pack('>I', len(data)) + kind + data
                        + struct.pack('>I', zlib.crc32(kind + data)))
            header = struct.pack('>IIBBBBB', width, height, 8, 0, 0, 0, 0)
            metadata = chunk(b'caBX', b'fixture metadata') if credentials else b''
            return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header)
                    + metadata
                    + chunk(b'IDAT', zlib.compress(bytes((width + 1) * height)))
                    + chunk(b'IEND', b''))

        def write(path, data):
            target = self.repo / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
            self.git('add', path)
            return hashlib.sha256(data).hexdigest()

        def check(exit_code):
            result = self.check('--check', 'branding.assets', '--check', 'branding.provenance')
            self.assertEqual(result.returncode, exit_code, result.stderr + result.stdout)
            return {check['id']: check for check in json.loads(result.stdout)['checks']}

        write('index.html', b'<html></html>')
        write('Demo.xcodeproj/project.pbxproj', b'productType = "com.apple.product-type.application";')
        initial = check(1)
        self.assertEqual({row['subject'] for row in initial['branding.assets']['findings']},
                         {'readme-logo', 'favicon', 'social-preview', 'apple-icon'})
        self.assertEqual(initial['branding.provenance']['status'], 'incomplete')

        def logo_title():
            return next(row['title'] for row in check(1)['branding.assets']['findings']
                        if row['subject'] == 'readme-logo')

        self.assertEqual(logo_title(), 'README logo is missing')
        logo = self.repo / 'logo.png'
        logo.write_bytes(png(16, 16))
        self.assertEqual(logo_title(), 'README logo is untracked')
        write('logo.png', b'not a PNG')
        self.assertEqual(logo_title(), 'README logo is invalid')
        logo.unlink()
        self.assertEqual(logo_title(), 'README logo is missing')

        write('README.md', b'![Logo][brand]\n\n[brand]: ./logo.png\n')
        source_path = 'image-assets/sources/logo-source.png'
        source = {'path': source_path, 'sha256': write(source_path, png(64, 64, credentials=True)),
                  'model': 'codex/gpt-image-2.6', 'generatedAt': '2026-09-08T10:00:00Z',
                  'evidence': 'Fixture generation receipt'}
        paths = [('readme-logo', 'logo.png', png(16, 16)),
                 ('favicon', 'public/favicon.svg', b'<svg xmlns="http://www.w3.org/2000/svg"/>'),
                 ('social-preview', 'public/og-image.png', png(1200, 630)),
                 ('apple-icon', 'App/Assets.xcassets/AppIcon.appiconset/icon.png', png(64, 64))]
        exports = [{'role': role, 'path': path, 'sha256': write(path, data), 'source': source_path}
                   for role, path, data in paths]
        legacy = check(3)['branding.provenance']
        self.assertIn(source['sha256'], legacy['reason'])
        self.assertIn('signature and model unverified', legacy['reason'])
        record = {'version': 1, 'profiles': [], 'sources': [source], 'exports': exports}
        record_path = 'image-assets/provenance.json'
        write(record_path, json.dumps(record).encode())
        self.assertEqual({row['status'] for row in check(0).values()}, {'passed'})
        self.git('remote', 'add', 'origin', 'https://github.com/fixture/branding.git')
        readme = self.repo / 'README.md'
        readme.write_text('<img src="https://raw.githubusercontent.com/fixture/branding/main/logo.png">')
        self.assertEqual(check(0)['branding.assets']['status'], 'passed')
        readme.write_text('<img src="https://raw.githubusercontent.com/fixture/another/main/logo.png">')
        self.assertEqual(check(1)['branding.assets']['findings'][0]['subject'], 'readme-reference')
        readme.write_text('![Logo](logo.png)')

        source['model'] = 'gpt-image'
        write(record_path, json.dumps(record).encode())
        self.assertEqual(check(3)['branding.provenance']['status'], 'incomplete')

        source['model'] = 'gpt-image-2.5-sunburst-2026-09-08'
        write(record_path, json.dumps(record).encode())
        (self.repo / 'logo.png').write_bytes(png(32, 32))
        (self.repo / 'README.md').write_text('<!-- ![Logo](logo.png) -->\n![Logo](Logo.png)\n')
        findings = check(1)
        self.assertEqual({row['subject'] for row in findings['branding.assets']['findings']}, {'readme-reference'})
        self.assertEqual({row['subject'] for row in findings['branding.provenance']['findings']},
                         {'logo.png', source_path})

        exports[0]['path'] = '../outside.png'
        write(record_path, json.dumps(record).encode())
        self.assertEqual(check(1)['branding.provenance']['status'], 'incomplete')

    def test_skill_naming_validates_current_untracked_skills_without_writes(self):
        (self.repo / '.repo-metadata.toml').write_text('short-name = "fixture"\n')
        skill = self.repo / '.codex/skills/fixture_capture/SKILL.md'
        skill.parent.mkdir(parents=True)
        skill.write_text('---\nname: fixture_capture\ndescription: Example\n---\n')
        before = (self.repo / '.git/index').read_bytes()
        result = self.check('--check', 'skills.naming')
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertEqual(json.loads(result.stdout)['checks'][0]['status'], 'passed')
        skill.write_text('---\nname: old-name\ndescription: Example\n---\n')
        result = self.check('--check', 'skills.naming')
        self.assertEqual(result.returncode, 1, result.stderr + result.stdout)
        self.assertEqual(json.loads(result.stdout)['checks'][0]['findings'][0]['subject'],
                         '.codex/skills/fixture_capture/SKILL.md#name')
        self.assertEqual((self.repo / '.git/index').read_bytes(), before)

    def test_vulnerabilities_require_remote_opt_in_but_no_comparison_base(self):
        self.assertIn('dependencies.vulnerabilities [remote]', self.cli('--list-checks').stdout)
        denied = self.check('--check', 'dependencies.vulnerabilities')
        self.assertEqual(denied.returncode, 2)
        self.assertIn('--remote', denied.stderr)
        local = self.check()
        payload = json.loads(local.stdout)
        entry = next(x for x in payload['checks'] if x['id'] == 'dependencies.vulnerabilities')
        self.assertEqual(entry['status'], 'skipped')
        self.assertNotIn('dependencyVulnerabilities', payload)

    def test_vulnerabilities_missing_lock_is_incomplete_without_network_or_base(self):
        (self.repo / 'package.json').write_text('{"name":"fixture","dependencies":{"child":"1.0.0"}}')
        result = self.check('--remote', '--check', 'dependencies.vulnerabilities')
        self.assertEqual(result.returncode, 3, result.stderr)
        payload = json.loads(result.stdout)
        self.assertEqual(payload['schemaVersion'], 3)
        self.assertEqual(payload['checks'][0]['status'], 'incomplete')
        evidence = payload['dependencyVulnerabilities']
        self.assertEqual(evidence['provider'], 'OSV')
        self.assertEqual(evidence['candidateHead'], self.git('rev-parse', 'HEAD').decode().strip())
        self.assertTrue(evidence['includesWorkingTree'])
        self.assertTrue(evidence['incompleteReasons'])
        self.assertEqual(evidence['versions'], [])
        self.assertEqual([x['path'] for x in evidence['inputs']], ['package.json'])
        self.assertEqual(len(evidence['inputs'][0]['sha256']), 64)
        self.assertNotIn('dependencyComparison', payload)
        self.assertFalse((self.repo / '.git/FETCH_HEAD').exists())

    def test_vulnerabilities_complete_empty_lock_has_bound_clear_evidence(self):
        (self.repo / 'package.json').write_text('{"name":"fixture"}')
        (self.repo / 'package-lock.json').write_text('{"lockfileVersion":3,"packages":{}}')
        result = self.check('--remote', '--check', 'dependencies.vulnerabilities')
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = json.loads(result.stdout)
        self.assertEqual(payload['checks'][0]['status'], 'passed')
        evidence = payload['dependencyVulnerabilities']
        self.assertEqual(evidence['versions'], [])
        self.assertEqual(evidence['incompleteReasons'], [])
        self.assertEqual({x['path'] for x in evidence['inputs']}, {'package.json', 'package-lock.json'})
        self.assertTrue(all(x['side'] == 'candidate' for x in evidence['inputs']))

    def test_release_age_registration_and_explicit_base_requirement(self):
        listed = self.cli('--list-checks')
        self.assertIn('dependencies.releaseAge [remote]', listed.stdout)
        result = self.check('--check', 'dependencies.releaseAge', '--remote')
        self.assertEqual(result.returncode, 2)
        self.assertIn('--base', result.stderr)

    def test_release_age_rejects_missing_remote_duplicate_or_unused_base(self):
        for arguments in [('--check', 'dependencies.releaseAge', '--base', 'HEAD'),
                          ('--check', 'files.readme', '--remote', '--base', 'HEAD'),
                          ('--check', 'dependencies.releaseAge', '--remote', '--base', 'HEAD', '--base', 'HEAD'),
                          ('--check', 'dependencies.releaseAge', '--remote', '--base', 'not-an-existing-ref')]:
            with self.subTest(arguments=arguments):
                self.assertEqual(self.check(*arguments).returncode, 2)

    def test_release_age_is_explicitly_skipped_in_a_default_remote_run(self):
        result = self.check('--remote')
        self.assertIn(result.returncode, (0, 1, 3))
        payload = json.loads(result.stdout)
        check = next(x for x in payload['checks'] if x['id'] == 'dependencies.releaseAge')
        self.assertEqual(check['status'], 'skipped')
        self.assertIn('--base', check['reason'])
        self.assertNotIn('dependencyComparison', payload)

    def test_release_age_empty_external_inventory_records_base_and_hashes_without_writes(self):
        (self.repo / 'package.json').write_text('{"name":"fixture","version":"1.0.0","packageManager":"npm@11.20.0"}')
        (self.repo / 'package-lock.json').write_text('{"lockfileVersion":3,"packages":{"":{"name":"fixture","version":"1.0.0"}}}')
        self.git('add', '.'); self.git('commit', '-m', 'Empty external graph')
        base = self.git('rev-parse', 'HEAD').decode().strip()
        files = [self.repo / '.git' / name for name in ('index', 'HEAD', 'config')]
        before = [p.read_bytes() for p in files]
        result = self.check('--remote', '--check', 'dependencies.releaseAge', '--base', base)
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = json.loads(result.stdout); evidence = payload['dependencyComparison']
        self.assertEqual(evidence['baseCommit'], base)
        self.assertEqual(evidence['candidateHead'], base)
        self.assertTrue(evidence['includesWorkingTree'])
        self.assertEqual(evidence['minimumAgeDays'], 1)
        self.assertEqual(evidence['introduced'], [])
        self.assertEqual({x['side'] for x in evidence['inputs']}, {'base', 'candidate'})
        self.assertTrue(all(len(x['sha256']) == 64 for x in evidence['inputs']))
        self.assertEqual(before, [p.read_bytes() for p in files])

    def test_release_age_malformed_candidate_lock_is_incomplete_not_clear(self):
        (self.repo / 'package.json').write_text('{"name":"fixture"}')
        (self.repo / 'package-lock.json').write_text('{"lockfileVersion":3}')
        result = self.check('--remote', '--check', 'dependencies.releaseAge', '--base', 'HEAD')
        self.assertEqual(result.returncode, 3, result.stderr)
        payload = json.loads(result.stdout)
        self.assertEqual(payload['checks'][0]['status'], 'incomplete')
        self.assertTrue(payload['dependencyComparison']['incompleteReasons'])

    def test_release_age_npm_pnpm_migration_includes_untracked_files_and_unstaged_deletion(self):
        (self.repo / 'package.json').write_text('{"name":"fixture","packageManager":"npm@11.20.0"}')
        (self.repo / 'package-lock.json').write_text(json.dumps({'lockfileVersion':3,'packages':{'':{'name':'fixture'},
            'node_modules/child':{'version':'1.0.0','resolved':'https://registry.npmjs.org/child/-/child-1.0.0.tgz'}}}))
        self.git('add', '.'); self.git('commit', '-m', 'Locked package')
        base = self.git('rev-parse', 'HEAD').decode().strip()
        (self.repo / 'package-lock.json').unlink()
        (self.repo / 'pnpm-lock.yaml').write_text("lockfileVersion: '9.0'\npackages:\n  child@1.0.0:\n    resolution: {integrity: sha512-fixture}\n")
        result = self.check('--remote', '--check', 'dependencies.releaseAge', '--base', base)
        self.assertEqual(result.returncode, 0, result.stderr)
        evidence = json.loads(result.stdout)['dependencyComparison']
        self.assertEqual(evidence['introduced'], [])
        self.assertEqual({(x['side'],x['path']) for x in evidence['inputs']},
                         {('base','package-lock.json'),('candidate','pnpm-lock.yaml'),('candidate','package.json')})

    def test_website_checks_are_remote_and_local_mode_cannot_visit_sites(self):
        listed = self.cli('--list-checks')
        for check_id in ('website.domains', 'website.sentry', 'website.analytics', 'website.sitemap', 'website.sitemapSubmission',
                         'website.lighthouseCI'):
            self.assertIn(check_id + ' [remote]', listed.stdout)
            self.assertEqual(self.check('--check', check_id).returncode, 2)
        result = self.check()
        checks = [x for x in json.loads(result.stdout)['checks'] if x['id'].startswith('website.')]
        self.assertEqual(len(checks), 6)
        self.assertTrue(all(x['status'] == 'skipped' for x in checks))

    def test_remote_website_checks_without_domains_or_project_binding_are_not_applicable(self):
        result = self.check('--check', 'website.domains', '--check', 'website.sentry', '--check', 'website.analytics',
                            '--check', 'website.sitemap', '--check', 'website.sitemapSubmission',
                            '--check', 'website.lighthouseCI', '--remote')
        self.assertEqual(result.returncode, 0, result.stderr)
        checks = json.loads(result.stdout)['checks']
        self.assertEqual(len(checks), 6)
        self.assertTrue(all(x['status'] == 'not_applicable' for x in checks))

    def test_actions_policy_is_catalogued_as_remote_and_requires_opt_in(self):
        listed = self.cli('--list-checks')
        self.assertEqual(listed.returncode, 0, listed.stderr)
        self.assertIn('ci.allowedActions [remote]', listed.stdout)
        denied = self.check('--check', 'ci.allowedActions')
        self.assertEqual(denied.returncode, 2)
        local = self.check()
        self.assertIn(local.returncode, (0, 1, 3))
        result = next(check for check in json.loads(local.stdout)['checks'] if check['id'] == 'ci.allowedActions')
        self.assertEqual(result['status'], 'skipped')

    def test_clean_findings_and_fresh_repair(self):
        (self.repo / '.gitignore').touch()
        (self.repo / 'COPYING.txt').touch()
        clean = self.check('--check', 'files.required')
        self.assertEqual(clean.returncode, 0, clean.stderr)
        self.assertEqual(json.loads(clean.stdout)['checks'][0]['status'], 'passed')
        (self.repo / 'README.md').unlink()
        (self.repo / 'COPYING.txt').unlink()
        missing = self.check('--check', 'files.required')
        self.assertEqual(missing.returncode, 1)
        findings = json.loads(missing.stdout)['checks'][0]['findings']
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0]['evidence'], 'Missing at the repository root: README, LICENSE.')
        (self.repo / 'README.md').write_text('Repaired\n')
        repaired = self.check('--check', 'files.required')
        self.assertEqual(repaired.returncode, 0, repaired.stderr)
        check = json.loads(repaired.stdout)['checks'][0]
        self.assertEqual(check['status'], 'information')
        self.assertEqual(check['findings'][0]['evidence'], 'Missing at the repository root: LICENSE.')

    def test_required_files_is_the_only_root_file_presence_check_in_the_catalog(self):
        listed = self.cli('--list-checks')
        self.assertEqual(listed.returncode, 0, listed.stderr)
        ids = {line.split('\t', 1)[0] for line in listed.stdout.splitlines()}
        self.assertIn('files.required', ids)
        for legacy_id in ('files.readme', 'files.gitignore', 'files.license'):
            self.assertNotIn(legacy_id, ids)
            selected = self.check('--check', legacy_id)
            self.assertEqual(selected.returncode, 0, selected.stderr)
            check = json.loads(selected.stdout)['checks'][0]
            self.assertEqual(check['id'], legacy_id)
            self.assertEqual(check['status'], 'passed' if legacy_id == 'files.readme' else 'information')

    def test_required_files_inherit_from_verified_sibling_and_allow_local_replacement(self):
        self.git('remote', 'add', 'origin', 'https://github.com/fixture/project.git')
        shared = self.repo.parent / '.github'
        subprocess.run(['git', 'init', '-q', str(shared)], env=self.env, check=True)
        subprocess.run(['git', '-C', str(shared), 'remote', 'add', 'origin', 'https://github.com/fixture/.github.git'],
                       env=self.env, check=True)
        shared_manifest = shared / '.repoman.json'
        shared_manifest.write_text(json.dumps({'requiredFiles': [{'name': 'NOTICE', 'names': ['NOTICE'], 'severity': 'blocked'}]}))
        local_manifest = self.repo / '.repoman.json'

        def check():
            result = self.check('--check', 'files.required')
            report = json.loads(result.stdout)
            shared_coverage = next(row for row in report['coverage'] if row['id'] == 'sharedPolicy')
            return result.returncode, report['checks'][0], shared_coverage

        code, inherited, coverage = check()
        self.assertEqual((code, coverage['status']), (1, 'passed'))
        self.assertIn('fixture/.github local working tree', coverage['reason'])
        self.assertEqual(inherited['findings'][0]['evidence'], 'Missing at the repository root: NOTICE.')
        self.assertEqual(inherited['findings'][0]['severity'], 'blocked')
        local_manifest.write_text('{"version":1,"websites":{}}')
        self.assertEqual(check()[1]['findings'], inherited['findings'])
        local_manifest.write_text('{"requiredFiles":[]}')
        self.assertEqual(check()[1]['status'], 'passed')
        shared_manifest.write_text('{"requiredFiles":[],"requiredFiles":[]}')
        self.assertEqual(check()[1]['status'], 'passed')
        local_manifest.unlink()
        code, result, coverage = check()
        self.assertEqual((code, result['status'], coverage['status']), (3, 'incomplete', 'incomplete'))

        subprocess.run(['git', '-C', str(shared), 'remote', 'set-url', 'origin', 'https://github.com/other/.github.git'],
                       env=self.env, check=True)
        self.assertEqual(check()[2]['status'], 'skipped')

    def test_information_is_visible_without_failing_a_scan(self):
        linked = Path(self.temp.name) / 'linked'
        self.git('worktree', 'add', '--detach', str(linked), 'HEAD')
        (self.repo / 'README.md').write_text('Local work\n')
        result = self.check('--check', 'git.changes', '--check', 'git.worktrees')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report['schemaVersion'], 3)
        self.assertTrue(all(c['status'] == 'information' for c in report['checks']))
        self.assertTrue(all(c['findings'][0]['severity'] == 'information' for c in report['checks']))
        # Adding a genuine missing README still fails, even with information present.
        (self.repo / 'README.md').unlink()
        result = self.check('--check', 'git.worktrees', '--check', 'files.readme')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)

    def test_uv_dependency_groups_compare_includes_and_other_platform_requirements(self):
        project = """[project]
name = 'fixture'
[dependency-groups]
Test_Group = ["pytest>=9; sys_platform == 'linux'"]
dev = [{include-group = 'test-group'}, 'ruff>=0.15']
empty = []
"""
        lock = """version = 1
[[package]]
name = 'fixture'
source = {virtual = '.'}
[package.metadata.requires-dev]
test-group = [{name = 'pytest', specifier = '>=9', marker = "sys_platform=='linux'"}]
dev = [{name = 'pytest', specifier = '>=9', marker = "sys_platform=='linux'"}, {name = 'ruff', specifier = '>=0.15'}]
empty = []
"""
        (self.repo / 'pyproject.toml').write_text(project)
        (self.repo / 'uv.lock').write_text(lock)
        self.git('add', 'pyproject.toml', 'uv.lock')
        result = self.check('--check', 'dependencies.lockfileDrift')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(json.loads(result.stdout)['checks'][0]['status'], 'passed')
        (self.repo / 'pyproject.toml').write_text(project.replace('pytest>=9', 'pytest>=10'))
        result = self.check('--check', 'dependencies.lockfileDrift')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        finding = json.loads(result.stdout)['checks'][0]['findings'][0]
        self.assertIn('dependency-groups.dev.pytest', finding['evidence'])
        self.assertNotIn('linux', finding['evidence'])
        (self.repo / 'pyproject.toml').write_text(project)
        self.assertEqual(self.check('--check', 'dependencies.lockfileDrift').returncode, 0)

    def test_errors_have_no_partial_json(self):
        for args in [(), ('check',), ('check', '--repo', str(self.repo), '--check', 'unknown'),
                     ('check', '--repo', str(self.repo), '--check', 'github.description'),
                     ('check', '--repo', str(self.repo), '--format', 'xml'),
                     ('check', '--repo', str(self.repo), '--repo', str(self.repo)),
                     ('check', '--repo', str(self.repo), '--fetch', '--fetch')]:
            result = self.cli(*args)
            self.assertEqual(result.returncode, 2, args)
            self.assertEqual(result.stdout, '')

    def test_dependabot_skill_command_observes_configuration_repair(self):
        manifest = {'name': 'fixture', 'version': '1.0.0', 'packageManager': 'npm@10.0.0'}
        (self.repo / 'package.json').write_text(json.dumps(manifest))
        (self.repo / 'package-lock.json').write_text(json.dumps({
            'name': 'fixture', 'version': '1.0.0', 'lockfileVersion': 3,
            'packages': {'': {'name': 'fixture', 'version': '1.0.0'}}}))
        self.git('add', 'package.json', 'package-lock.json')
        checks = ('--check', 'dependencies.safeguards', '--check', 'dependencies.lockfile',
                  '--check', 'dependencies.lockfileDrift')
        before = self.check(*checks)
        self.assertEqual(before.returncode, 1, before.stderr)
        self.assertTrue(next(c for c in json.loads(before.stdout)['checks']
                             if c['id'] == 'dependencies.safeguards')['findings'])
        (self.repo / '.npmrc').write_text('min-release-age=1\nignore-scripts=true\n')
        after = self.check(*checks)
        self.assertEqual(after.returncode, 0, after.stdout + after.stderr)
        self.assertTrue(all(c['status'] == 'passed' for c in json.loads(after.stdout)['checks']))

    def test_offline_report_cannot_fetch_or_run_fsmonitor(self):
        self.git('remote', 'add', 'origin', 'https://github.com/fixture/private-fixture.git')
        monitor = self.repo / 'monitor.sh'
        marker = self.repo / 'monitor-ran'
        monitor.write_text('#!/bin/sh\ntouch "' + str(marker) + '"\n')
        monitor.chmod(0o700)
        self.git('config', 'core.fsmonitor', str(monitor))
        paths = [self.repo / '.git' / name for name in ['HEAD', 'index', 'config', 'logs/HEAD']]
        before = [p.read_bytes() for p in paths]
        report = self.check()
        self.assertEqual(report.returncode, 3, report.stderr)
        checks = {c['id']: c for c in json.loads(report.stdout)['checks']}
        self.assertEqual(checks['github.description']['status'], 'skipped')
        self.assertEqual(checks['branding.assets']['status'], 'skipped')
        self.assertEqual(checks['branding.provenance']['status'], 'skipped')
        self.assertEqual([p.read_bytes() for p in paths], before)
        self.assertFalse(marker.exists())
        self.assertFalse((self.repo / '.git/FETCH_HEAD').exists())

    def test_incomplete_policy_and_unborn_checkout(self):
        (self.repo / '.repoman.json').write_text('invalid')
        result = self.check('--check', 'dependencies.safeguards')
        self.assertEqual(result.returncode, 3)
        self.assertEqual(json.loads(result.stdout)['checks'][0]['status'], 'incomplete')
        unborn = Path(self.temp.name) / 'unborn'
        unborn.mkdir()
        subprocess.check_call(['git', 'init', '-q', str(unborn)], env=self.env)
        result = self.cli('check', '--repo', str(unborn), '--check', 'files.readme', '--format', 'json')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIsNone(json.loads(result.stdout)['head'])

    def test_no_supported_manifests_is_explicitly_not_applicable(self):
        result = self.check('--check', 'dependencies.safeguards', '--check', 'dependencies.lockfile',
                            '--check', 'dependencies.lockfileDrift')
        self.assertEqual(result.returncode, 0, result.stderr)
        checks = json.loads(result.stdout)['checks']
        self.assertTrue(all(c['status'] == 'not_applicable' and c['reason'] for c in checks))
        text = self.cli('check', '--repo', str(self.repo), '--check', 'dependencies.safeguards')
        self.assertIn('not_applicable', text.stdout)

    def test_unfetched_local_counts_are_provisional_even_when_aligned(self):
        self.git('remote', 'add', 'origin', str(Path(self.temp.name) / 'unreachable'))
        self.git('update-ref', 'refs/remotes/origin/main', 'HEAD')
        self.git('config', 'branch.main.remote', 'origin')
        self.git('config', 'branch.main.merge', 'refs/heads/main')
        aligned = self.check('--check', 'git.push')
        self.assertEqual(aligned.returncode, 3)
        self.assertEqual(json.loads(aligned.stdout)['checks'][0]['status'], 'incomplete')
        self.git('commit', '--allow-empty', '-m', 'Local work')
        ahead = self.check('--check', 'git.push')
        check = json.loads(ahead.stdout)['checks'][0]
        self.assertEqual(check['status'], 'incomplete')
        self.assertIn('provisional', check['findings'][0]['title'])
        self.assertEqual(check['findings'][0]['severity'], 'information')
        self.assertFalse((self.repo / '.git/FETCH_HEAD').exists())

    def test_explicit_fetch_refreshes_comparisons_without_changing_work_or_running_hooks(self):
        remote = Path(self.temp.name) / 'remote.git'
        subprocess.check_call(['git', 'init', '--bare', '-q', str(remote)], env=self.env)
        self.git('remote', 'add', 'origin', str(remote))
        self.git('push', '-u', 'origin', 'main')
        self.git('--git-dir', str(remote), 'update-ref', 'refs/heads/topic', self.git('rev-parse', 'HEAD').decode().strip())
        hook = self.repo / '.git/hooks/reference-transaction'
        marker = self.repo / 'hook-ran'
        hook.write_text('#!/bin/sh\ntouch "' + str(marker) + '"\n')
        hook.chmod(0o700)
        self.git('config', 'core.hooksPath', str(hook.parent))
        (self.repo / 'README.md').write_text('Local changes to preserve\n')
        paths = [self.repo / n for n in ['.git/HEAD', '.git/index', '.git/config', 'README.md']]
        before = [p.read_bytes() for p in paths]
        checks = ('--check', 'git.push', '--check', 'git.pull', '--check', 'git.diverged',
                  '--check', 'git.unpublishedBranches', '--check', 'git.upstream')
        result = self.check('--fetch', *checks)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        report = json.loads(result.stdout)
        self.assertTrue(all(c['status'] == 'passed' for c in report['checks']))
        self.assertIn('successfully refreshed', report['remoteRefs'])
        self.assertTrue(self.git('rev-parse', 'refs/remotes/origin/topic'))
        self.assertEqual([p.read_bytes() for p in paths], before)
        self.assertFalse(marker.exists())
        # A later invocation must not infer freshness from FETCH_HEAD's mtime.
        self.assertEqual(self.check(*checks).returncode, 3)

    def test_failed_fetch_keeps_local_findings_and_redacts_provider_errors(self):
        good = Path(self.temp.name) / 'good.git'
        subprocess.check_call(['git', 'init', '--bare', '-q', str(good)], env=self.env)
        self.git('remote', 'add', 'a-good', str(good))
        self.git('push', 'a-good', 'main')
        self.git('remote', 'add', 'origin', str(Path(self.temp.name) / 'secret-remote-token'))
        self.git('update-ref', 'refs/remotes/origin/main', 'HEAD')
        self.git('config', 'branch.main.remote', 'origin')
        self.git('config', 'branch.main.merge', 'refs/heads/main')
        self.git('commit', '--allow-empty', '-m', 'Unpublished work')
        result = self.check('--fetch', '--check', 'git.push', '--check', 'files.readme')
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        report = json.loads(result.stdout)
        check = next(c for c in report['checks'] if c['id'] == 'git.push')
        self.assertEqual(check['status'], 'incomplete')
        self.assertIn('failed', check['reason'])
        self.assertIn('provisional', check['findings'][0]['title'])
        self.assertIn('failed', report['remoteRefs'])
        self.assertNotIn('secret-remote-token', result.stdout + result.stderr)
        self.assertEqual(next(c for c in report['checks'] if c['id'] == 'files.readme')['status'], 'passed')

    def test_sibling_links_check_existence_and_keep_real_missing_targets(self):
        sibling = Path(self.temp.name) / 'sibling repo'
        sibling.mkdir()
        subprocess.check_call(['git', 'init', '-q', str(sibling)], env=self.env)
        (sibling / 'README.md').write_text('Sibling documentation')
        (self.repo / 'README.md').write_text('[Sibling](../sibling%20repo/README.md)\n')
        self.assertEqual(self.check('--check', 'docs.brokenLinks').returncode, 0)
        (self.repo / 'README.md').write_text('[Sibling](../sibling%20repo/missing.md)\n[Local](missing.md)')
        result = self.check('--check', 'docs.brokenLinks')
        check = json.loads(result.stdout)['checks'][0]
        self.assertEqual(check['status'], 'findings')
        self.assertIn('../sibling%20repo/missing.md', check['findings'][0]['evidence'])
        # An unsafe target must not discard known broken links in the same document.
        with (self.repo / 'README.md').open('a') as stream:
            stream.write('\n[Outside](../../private-file.md)')
        result = self.check('--check', 'docs.brokenLinks')
        check = json.loads(result.stdout)['checks'][0]
        self.assertEqual(check['status'], 'incomplete')
        self.assertTrue(check['findings'])
        self.assertIn('missing.md', check['findings'][0]['evidence'])

    def test_partial_scan_retains_findings_and_cannot_claim_clean(self):
        missing = self.repo / 'a-missing.py'
        missing.write_text('fixture')
        conflict = self.repo / 'z-conflict.py'
        conflict.write_text('<<<<<<< HEAD\nleft\n=======\nright\n>>>>>>> topic\n')
        self.git('add', missing.name, conflict.name)
        missing.unlink()
        paths = [self.repo / '.git' / name for name in ['HEAD', 'index', 'config']]
        before = [p.read_bytes() for p in paths]
        result = self.check('--check', 'files.mergeMarkers')
        check = json.loads(result.stdout)['checks'][0]
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(check['status'], 'incomplete')
        self.assertEqual([f['subject'] for f in check['findings']], [conflict.name])
        self.assertIn(missing.name, check['reason'])
        self.assertEqual([p.read_bytes() for p in paths], before)
        conflict.write_text("print('repaired')\n")
        result = self.check('--check', 'files.mergeMarkers')
        check = json.loads(result.stdout)['checks'][0]
        self.assertEqual(result.returncode, 3)
        self.assertEqual(check['status'], 'incomplete')
        self.assertEqual(check['findings'], [])
        missing.write_text('restored')
        self.assertEqual(self.check('--check', 'files.mergeMarkers').returncode, 0)

    def test_deleted_file_diagnostic_is_repository_relative(self):
        path = self.repo / 'docs' / 'nested' / 'SKILL.md'
        path.parent.mkdir(parents=True)
        path.write_text('Fixture')
        self.git('add', 'docs/nested/SKILL.md')
        path.unlink()
        result = self.check('--check', 'files.secrets', '--check', 'docs.brokenLinks')
        self.assertEqual(result.returncode, 3)
        for check in json.loads(result.stdout)['checks']:
            self.assertEqual(check['status'], 'incomplete')
            self.assertIn('docs/nested/SKILL.md', check['reason'])
            self.assertNotIn(str(self.repo), check['reason'])


class ReviewTests(unittest.TestCase):
    def setUp(self):
        from datetime import datetime, timedelta, timezone
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        now = datetime.now(timezone.utc).replace(microsecond=0)
        self.stamp = now.isoformat()
        self.old = (now - timedelta(days=32)).isoformat()
        self.sha = 'a'*40
        self.host = 'example.test'
        self.health = dict(status='review', checked=self.stamp, active=1)
        self.row = dict(repo='example', id=2, private=True, privateCI={'ci.yml':'disabled_manually'},
                        head=self.sha, ci='SUCCESS', hosts=[self.host], findings=[], gaps=[], dependabot=[],
                        advisories=dict(checked=self.stamp, alerts=[]),
                        telemetry={self.host:dict(ga4='required', sentry='required')},
                        provider=dict(verified=True, ready=True, sha=self.sha, run='12', verifiedAttempt=1,
                                      domainsChecked=self.stamp, evidenceTime=self.stamp, hosts=[self.host]))
        self.state = dict(schema=1, revision='b'*40, checked=self.stamp, repositories=[self.row],
                          members={'2':'example'}, signals={'example':dict(head=self.sha)}, coverage=[],
                          checker='c'*64, policy='p', issues={'accent':'tést · 🐍'}, batches=[], proposed=[])
        service = dict(configured=True, transport=True, receipt=True)
        self.site = dict(host=self.host, release=self.sha, observed=self.stamp, available=True,
                         protected=True, promoted=True, assets=True, fresh=True, issues=0,
                         ga4=dict(service, pageViews=1), sentry=service)
        self.usage = dict(provider='vercel', account='shared', metric='transfer', unit='GB', kind='fixed',
                          start=(now-timedelta(days=5)).isoformat(), end=(now+timedelta(days=5)).isoformat(),
                          observed=self.stamp, used=22, limit=100, complete=True, representative=True)
        self.data = dict(schema=1, sites=[self.site], usage=[self.usage])
        self.save()

    def save(self):
        fields = ['checked','checker','policy','issues','batches','signals','proposed']
        raw = json.dumps([self.state[k] for k in fields], sort_keys=True).encode()
        self.state['snapshot'] = hashlib.sha256(raw).hexdigest()
        for key in ('health', 'state'):
            (self.root/(key+'.json')).write_text(json.dumps(getattr(self,key)))

    def review(self, *args, code=0, data=True):
        cmd = [BINARY,'review',*args,'--state-dir',self.root,'--format','json']
        if data:
            cmd += ['--evidence','-']
        result = subprocess.run(cmd, input=json.dumps(self.data), capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, code, result.stderr + result.stdout[:500])
        if code == 2:
            self.assertNotIn('secret-sentinel',result.stderr+result.stdout)
            return
        return json.loads(result.stdout)

    def requests(self, *args, mode="telemetry"):
        return json.loads(subprocess.check_output([BINARY, "review", mode, "--state-dir",
            self.root, "--format", "requests", *args], timeout=30))

    def test_reader_scope_and_aggregation(self):
        from datetime import datetime, timedelta
        plan = self.requests()
        self.assertEqual(self.requests("--exclude", "example")["targets"], [])
        ga, sentry = plan["targets"]
        self.assertEqual([ga["service"], sentry["service"]], ["ga4", "sentry"])
        self.assertEqual(ga["release"], self.sha)
        now = datetime.fromisoformat(self.stamp)
        traffic = dict(target=ga, observed=self.stamp, count=56, start=(now-timedelta(days=7)).isoformat(), end=self.stamp)
        errors = dict(target=sentry, observed=self.stamp, count=0)
        self.data = dict(schema=1, live=dict(snapshot=plan["snapshot"], readings=[traffic, errors]))
        items = self.review("telemetry", code=3)["items"]
        self.assertEqual([i["status"] for i in items], ["incomplete","incomplete","info","info"])
        self.assertEqual(items[2]["values"]["hostPageViews"], 56)
        self.assertEqual(items[3]["values"]["releaseErrors"], 0)
        traffic["count"] = -1
        self.review("telemetry", code=2)
        traffic["count"] = 2
        errors["target"] = ga
        self.review("telemetry", code=2)
        self.data["live"]["snapshot"] = "0"*64
        self.assertNotIn("hostPageViews", json.dumps(self.review("telemetry", code=3)))

    def test_reader_policy_and_release(self):
        self.row["telemetry"][self.host] = dict(ga4="optional", sentry="disabled")
        self.save()
        self.assertEqual(self.requests()["targets"], [])
        self.row["telemetry"][self.host]["ga4"] = "required"
        self.row["provider"]["verifiedAttempt"] = 2
        self.save()
        self.assertEqual(self.requests()["targets"], [])

    def test_charge_window_and_coverage(self):
        from datetime import datetime, timedelta
        day = (datetime.fromisoformat(self.stamp) - timedelta(days=1)).isoformat()
        charge = dict(provider="vercel", currency="USD", start=day, end=self.stamp,
                      observed=self.stamp, billed=1.5, effective=1.4)
        self.data = dict(schema=1, charges=[charge])
        items = self.review("costs", "--provider", "vercel", code=3)["items"]
        self.assertEqual(items[0]["values"], dict(billed=1.5, effective=1.4))
        self.assertEqual(items[1]["status"], "incomplete")
        self.assertNotIn("billed", json.dumps(self.review("costs","--provider","neon",code=3)))
        self.data["charges"].append(charge)
        self.review("costs", code=2)

    def test_closed_usage_never_forecasts_or_claims_quota_coverage(self):
        from datetime import datetime, timedelta
        end = (datetime.fromisoformat(self.stamp) - timedelta(days=1)).isoformat()
        row = dict(self.usage, provider="cloudflare", kind="closed", end=end,
                   representative=False, limit=None, complete=False)
        self.data = dict(schema=1, usage=[row])
        items = self.review("costs", "--provider", "cloudflare", code=3)["items"]
        self.assertEqual(items[0]["values"], {"used": 22})
        self.assertEqual(items[0]["status"], "incomplete")
        for field in [dict(limit=50), dict(representative=True), dict(end=self.usage["end"])]:
            self.data["usage"] = [dict(row, **field)]
            self.review("costs", "--provider", "cloudflare", code=2)

    def test_all_equivalent_to_independent_sections(self):
        self.data['usage'] += [dict(self.usage,provider=p) for p in ('cloudflare','neon')]
        before = {p:p.read_bytes() for p in self.root.iterdir()}
        both = self.review('all')
        self.assertEqual(both['eligible'],1)
        for area in ('health','telemetry','costs'):
            self.assertEqual([i for i in both['items'] if i['area']==area],self.review(area)['items'])
        self.assertEqual(before,{p:p.read_bytes() for p in self.root.iterdir()})

    def test_invalid_and_missing(self):
        self.review('health','--remote','yes',code=2)
        self.review('costs','--provider','other',code=2)
        self.review('secret-sentinel',code=2)
        self.review('health','--repo','example','--exclude','Example',code=2)
        self.review('all',data=False,code=3)
        (self.root/'state.json').unlink()
        self.review('health',code=3)
        self.review('costs','--provider','vercel')

    def test_decisions_never_treat_static_matches_as_identical_trees(self):
        path = ".github/workflows/ci.yml"
        files = hashlib.sha256(json.dumps([path]).encode()).hexdigest()
        pr = dict(number=4, head='e'*40, base=self.sha, files=files, truncated=False)
        self.row.update(branch="main", dependabot=[pr])
        change = dict(repo="example", number=4, head=pr["head"], base=self.sha, file=path,
                      callerChanged=False, currentReference=True)
        self.state["proposed"] = [dict(component=path, status="same-static-inputs", changed=[],
                                            contracts=[], review=["runtime"], proposals=[change])]
        self.save()
        self.assertIn("runtime inputs", self.review("health")["decisions"][0]["action"])
        key, = self.requests(mode="health")["pulls"]
        result = dict(key=key, status="current", baseTree='f'*40, headTree='f'*40, checks="SUCCESS")
        self.data["reconciliation"] = dict(observed=self.stamp, snapshot=self.state["snapshot"], results=[result])
        group, = self.review("health")["decisions"]
        self.assertEqual(group["audience"], "private")
        self.assertIn("closure", group["action"])
        result["checks"] = "review"
        self.assertNotIn("closure", self.review("health")["decisions"][0]["action"])
        result.update(checks="SUCCESS", headTree='a'*40)
        self.assertNotIn("closure", self.review("health")["decisions"][0]["action"])
        self.data["reconciliation"]["observed"] = self.old
        self.assertNotIn("closure", self.review("health",code=3)["decisions"][0]["action"])
        self.data["reconciliation"]["observed"] = self.stamp
        key["id"] = 9
        self.review("health",code=2)
        del self.data["reconciliation"]
        signal = dict(number=4, head=pr["head"], base=pr["base"], checks="SUCCESS",
                      headTree="f"*40, baseTree="f"*40)
        self.state["signals"]["example"]["pulls"] = [signal]
        self.save()
        self.assertIn("closure", self.review("health")["decisions"][0]["action"])
        signal["head"] = "b"*40
        self.save()
        self.assertIn("Refresh", self.review("health", code=3)["decisions"][0]["action"])
        pr["truncated"] = True
        self.save()
        self.assertEqual(self.requests(mode="health")["pulls"], [])
        self.assertIn("Refresh", self.review("health",code=3)["decisions"][0]["action"])
        self.assertEqual(self.review("health","--exclude","example",code=3)["decisions"], [])

    def test_batches_bind_branch_identity_and_digest(self):
        self.row.update(branch="main",proposal="a"*64)
        entry = dict(repo="example", branch="main", base=self.sha, id=2, digest="a"*64,
                     files=[".github/dependabot.yml"],existingPRs=[])
        self.state["batches"] = [dict(draft="Update workflows", review="Check triggers",
                                      audience="private", repositories=[entry])]
        self.save()
        self.assertEqual(self.review("health")["decisions"][0]["action"],"Update workflows")
        entry["id"] = 10
        self.save()
        self.assertFalse(self.review("health",code=3)["decisions"])

    def test_health_and_alerts(self):
        self.row.update(ci='FAILURE',privateCI={'ci.yml':'active'})
        alert = dict(number=7, id='GHSA-1234', package='example', fixed='2.0', severity='high')
        self.row['advisories']['alerts']=[alert,dict(alert,number=8)]
        self.save()
        result = self.review('health',code=1)
        items = [i for i in result['items'] if i['status']=='finding']
        self.assertEqual([i['check'] for i in items],['privateCI','checks','advisory'])
        self.assertIn('example#7, example#8',items[-1]['detail'])

    def test_stale_moving_or_omitted(self):
        self.state['checked']=self.old
        self.health['status']='discovery'
        self.save()
        self.assertEqual(self.review('health',code=3)['eligible'],0)
        self.state['checked']=self.stamp
        self.state['signals']['example']['head']='c'*40
        self.save()
        self.assertEqual(self.review('telemetry',code=3)['held'],1)
        self.assertNotIn('example.test',str(self.review('all','--exclude','Example',code=3)))
        self.row['archived']=True
        self.save()
        self.assertEqual(self.review('health',code=3)['eligible'],0)

    def test_corrupt_state_and_scanner(self):
        self.state['policy']='secret-sentinel'
        (self.root/'state.json').write_text(json.dumps(self.state))
        self.review('health',code=2)
        self.health.update(status='running',started=self.old)
        self.save()
        self.assertIn('stalled',self.review('health',code=3)['items'][0]['detail'])

    def test_release_and_attempt(self):
        self.row['provider']['verifiedAttempt']=2
        self.save()
        self.review('telemetry',code=3)
        self.row['provider']['attempt']='2'
        self.save()
        self.review('telemetry')
        self.site['release']='b'*40
        self.review('telemetry',code=3)
        self.site.update(release=self.sha, observed=self.old)
        self.review('telemetry',code=3)

    def test_service_verdicts(self):
        self.site['ga4']['pageViews']=2
        self.site['sentry'].pop('receipt')
        r=self.review('telemetry',code=1)
        self.assertEqual([v['status'] for v in r['items']],['finding','incomplete'])
        self.row['telemetry'][self.host]=dict(ga4='disabled',sentry='optional')
        self.save()
        self.review('telemetry',code=1)
        self.review('telemetry',data=False)
        self.review('telemetry','--host','absent.test',code=3)

    def test_limits_and_scope(self):
        args=('costs','--provider','vercel')
        self.usage['used']=55
        v=self.review(*args,code=1)['items'][0]['values']
        self.assertEqual((v['remaining'],v['linearForecast']),(45,110))
        self.usage.update(kind='rolling')
        self.assertNotIn('linearForecast',self.review(*args)['items'][0]['values'])
        self.usage.update(limit=0)
        self.assertNotIn('percent',self.review(*args,code=1)['items'][0]['values'])
        self.usage.update(limit=None)
        self.review(*args,code=3)
        self.data['usage'].append(dict(self.usage))
        self.review(*args,code=2)

    def test_persistent_observations_and_override(self):
        (self.root/'observations.json').write_text(json.dumps(self.data))
        self.review('telemetry',data=False)
        self.site['sentry']['receipt']=False
        self.review('telemetry',code=1)
        self.data['sites'].append(dict(self.site))
        self.review('telemetry',code=2)

    def test_held_costs_never_widen_selection(self):
        self.data['usage'].append(dict(self.usage,repo="retired",used=500))
        r=self.review('costs','--provider','vercel',code=3)
        self.assertNotIn('retired',str(r))
        self.assertNotIn('500',str([i.get('values') for i in r['items']]))
        self.review('costs','--provider','vercel','--exclude','retired')
        self.data['usage'][1]['repo']='example'
        self.review('costs','--provider','vercel','--repo','example',code=1)

    def test_missing_coverage_and_no_secret_echo(self):
        self.health['status']='failed'
        self.save()
        self.review('health',code=3)
        self.data['usage'][0]['account']='https://secret-sentinel.invalid'
        self.review('costs',code=2)


if __name__ == '__main__':
    unittest.main()
