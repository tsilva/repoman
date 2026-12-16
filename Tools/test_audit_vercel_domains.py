"""Run with python3 -m unittest discover -s Tools -p 'test_*.py'."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("domain_audit", Path(__file__).with_name("audit-vercel-domains.py"))
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


class DomainAuditTests(unittest.TestCase):
    def test_team_discovery_uses_the_same_selected_external_executor(self):
        with tempfile.TemporaryDirectory() as folder:
            with patch.dict("os.environ", {"REPOMAN_VERCEL_EXECUTABLE": "/usr/bin/true"}), patch("sys.argv", ["audit", "--root", folder]), patch.object(audit, "audit", return_value=[]), patch.object(audit, "command", return_value=json.dumps({"teams": [{"slug": "fixture-team"}]})) as command:
                self.assertEqual(audit.main(), 0)
                command.assert_called_once_with(["/usr/bin/true", "teams", "ls", "--format", "json"])

    def test_external_executor_preserves_api_arguments(self):
        with patch.dict("os.environ", {"REPOMAN_VERCEL_EXECUTABLE": "/usr/bin/true"}), patch.object(audit, "command", return_value="{}") as command:
            self.assertEqual(audit.vercel_api("/v2/teams", "fixture-team"), {})
            command.assert_called_once_with([
                "/usr/bin/true", "api", "/v2/teams", "--scope", "fixture-team", "--paginate", "--raw"
            ])

    def test_invalid_external_executor_does_not_fall_back_to_login(self):
        with patch.dict("os.environ", {"REPOMAN_VERCEL_EXECUTABLE": "relative"}), patch.object(audit, "command") as command:
            with self.assertRaises(RuntimeError):
                audit.vercel_api("/v2/teams", "fixture-team")
            command.assert_not_called()

    def test_single_json_manifest_covers_sites_without_interpreting_check_policy(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = json.dumps({"version": 1, "short-name": "app", "github-url": None,
                "ci": {"components": [{"path": ".", "requires": ["test"]}]},
                "privateNamePrefixes": ["private-"],
                "productionVariableExceptions": {"prj_fixture": {"PROVIDER_KEY": {
                    "type": "secret", "source": "Native integration",
                    "ownerApproval": "https://github.com/example/app/issues/1"}}},
                "websitePolicy": {"telemetryDefaults": {"ga4": "required", "sentry": "required"}},
                "requiredFiles": [{"name": "README", "names": ["README.md"]}],
                "websites": {"app.tsilva.eu": {"url": "https://app.tsilva.eu/",
                    "sentry-expectation": "optional", "sentry-exception-reason": 'Reviewed "server" capture.'}}})
            manifest = root / ".repoman.json"
            manifest.write_text(source)
            self.assertEqual(audit.compare_metadata(root, ["app.tsilva.eu"]), ("covered", []))
            self.assertEqual(manifest.read_text(), source)

    def test_invalid_json_never_falls_through_to_legacy_domains(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".repo-metadata.toml").write_text('domains=["app.tsilva.eu"]')
            for source in ['{', '{"version":true}', '{"version":1,"version":1}',
                           '{"$comments":{"version":"Manifest format version."}}',
                           '{"websites":[]}', '{"websites":{"app.tsilva.eu":{"url":true}}}']:
                (root / ".repoman.json").write_text(source)
                self.assertEqual(audit.compare_metadata(root, ["app.tsilva.eu"])[0], "invalid-metadata")

    def test_assigned_domains_include_apex_and_only_its_subdomains(self):
        values = {"domains": [{"name": name} for name in ["tsilva.eu", "APP.tsilva.eu", "eviltsilva.eu", "tsilva.eu.evil.com", "app.vercel.app"]]}
        self.assertEqual(audit.assigned_domains(values), ["app.tsilva.eu", "tsilva.eu"])

    def test_root_metadata_preserves_other_fields_and_detects_missing(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / ".repo-metadata.toml"
            original = 'short-name = "app"\ndomains = ["APP.tsilva.eu"]\n[website]\ndomains = ["www.tsilva.eu"]\n'
            path.write_text(original)
            self.assertEqual(audit.compare_metadata(root, ["app.tsilva.eu", "www.tsilva.eu"]),
                             ("missing-domains", ["www.tsilva.eu"]))
            self.assertEqual(path.read_text(), original)
            self.assertEqual(audit.compare_metadata(root, ["app.tsilva.eu"]), ("covered", []))

    def test_invalid_metadata_cannot_report_covered(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for value in ['"app.tsilva.eu"', '["app.tsilva.eu", "APP.tsilva.eu"]', '["app.tsilva.eu", "https://app.tsilva.eu"]', '[false]', '[']:
                (root / ".repo-metadata.toml").write_text('domains = ' + value)
                self.assertEqual(audit.compare_metadata(root, ["app.tsilva.eu"])[0], "invalid-metadata")

    def test_yaml_manifest_takes_precedence_over_legacy_domains(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".repo-metadata.toml").write_text('domains = ["legacy.tsilva.eu"]\n')
            manifest = root / ".repoman.yaml"
            metadata = "version: 1\ntagline: 'Ship safely'\ngithub-url: https://example.com/\n"
            manifest.write_text(metadata)
            self.assertEqual(audit.compare_metadata(root, ["legacy.tsilva.eu"]), ("covered", []))
            source = (metadata + "websites:\n  app.tsilva.eu:\n"
                      "    url: https://app.tsilva.eu/\n    ga4: tag-detected\n")
            manifest.write_text(source)
            self.assertEqual(audit.compare_metadata(root, ["app.tsilva.eu", "legacy.tsilva.eu"]),
                             ("missing-domains", ["legacy.tsilva.eu"]))
            manifest.write_text(source.replace("https://app.", "https://other."))
            self.assertEqual(audit.compare_metadata(root, ["legacy.tsilva.eu"])[0], "invalid-metadata")

    def test_older_projects_use_assigned_domains_without_recent_deployments(self):
        projects = [{"id": "old", "name": "old", "link": {"type": "github", "org": "tsilva", "repo": "old"}}]
        responses = {"/v9/projects": projects, "/v9/projects/old/domains": [{"name": "old.tsilva.eu"}]}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with patch.object(audit, "local_repositories", return_value=({"tsilva/old": [root]}, {})), \
                 patch.object(audit, "vercel_api", side_effect=lambda endpoint, team: responses[endpoint]):
                rows = audit.audit(root, ["team"])
            self.assertEqual(rows[0]["status"], "missing-domains")
            self.assertEqual(rows[0]["missingDomains"], ["old.tsilva.eu"])

    def test_unlinked_project_requires_project_id_not_folder_name(self):
        project = {"id": "project-one", "name": "folder"}
        def response(endpoint, team):
            return [project] if endpoint == "/v9/projects" else [{"name": "folder.tsilva.eu"}]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for links, status in [({}, "unmapped-project"), ({"project-one": [root]}, "missing-domains"),
                                  ({"project-one": [root, root / "duplicate"]}, "ambiguous-checkout")]:
                with patch.object(audit, "local_repositories", return_value=({}, links)), \
                     patch.object(audit, "vercel_api", side_effect=response):
                    rows = audit.audit(root, ["team"])
                self.assertEqual(rows[0]["status"], status)

    def test_remote_identity_handles_ssh_and_https(self):
        for remote in ["git@github.com:tsilva/app.git", "https://github.com/tsilva/app.git", "ssh://git@github.com/tsilva/app.git"]:
            self.assertEqual(audit.github_repository(remote), "tsilva/app")
        self.assertIsNone(audit.github_repository("https://github.com.evil.example/tsilva/app.git"))


if __name__ == "__main__":
    unittest.main()
