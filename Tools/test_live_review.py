"""Offline contract tests. Never call provider or identity readers."""
from datetime import datetime, timezone
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import live_review as live


class LiveTests(unittest.TestCase):
    def test_pull_evidence_is_bound_to_bot_and_all_changed_paths(self):
        commit = dict(oid="a"*40,tree=dict(oid="b"*40),statusCheckRollup=dict(state="SUCCESS"))
        repo = dict(databaseId=4,nameWithOwner="tsilva/example",isPrivate=True,isArchived=False,
                    isFork=False,defaultBranchRef=dict(name="main",target=commit))
        files = ["uv.lock"]
        k = dict(repo="example", id=4, number=2, branch="main", revision="a"*40,
                 head="c"*40, base="a"*40, isPrivate=True,
                 files=live.sha256(json.dumps(files).encode()).hexdigest())
        p = dict(author={"__typename":"Bot","login":"dependabot"}, number=2, state="OPEN",
                 isDraft=False, headRepository=dict(databaseId=4), headRefOid="c"*40, baseRefOid="a"*40,
                 baseRefName="main", files=dict(pageInfo=dict(hasNextPage=False),nodes=[dict(path="uv.lock")]),
                 commits=dict(nodes=[dict(commit=dict(commit,oid="c"*40))]))
        self.assertEqual(live.compare_pull(k,repo,p)["checks"], "SUCCESS")
        for changed in [dict(author={"__typename":"User","login":"dependabot"}), dict(isDraft=True),
                        dict(state="CLOSED"), dict(headRefOid="d"*40), dict(headRepository=None),
                        dict(files=dict(p["files"],nodes=[dict(path="other")]))]:
            self.assertEqual(live.compare_pull(k,repo,dict(p,**changed))["status"],"changed")
        for changed in [dict(isPrivate=False),dict(databaseId=6),dict(isArchived=True)]:
            self.assertEqual(live.compare_pull(k,dict(repo,**changed),p)["status"],"changed")
        commit.pop("statusCheckRollup")
        self.assertEqual(live.compare_pull(k,repo,p)["checks"],"review")

    def setUp(self):
        self.target = dict(repo="example", host="example.test", id=2, release="a"*40, service="ga4")
        self.day = datetime(2026, 3, 30, 12, tzinfo=timezone.utc)
        self.ga = dict(kind="analyticsData#runReport", metadata={"timeZone": "Europe/Lisbon"},
                       metricHeaders=[dict(name="screenPageViews", type="TYPE_INTEGER")],
                       rows=[dict(metricValues=[dict(value="107")])], rowCount=1)

    @patch.object(live, "read")
    def test_ga4_host_only_and_dst(self, read):
        read.return_value = self.ga
        value = live.views(self.target, ("historical", "123"), self.day)
        self.assertEqual(value, dict(count=107, start="2026-03-23T00:00:00+00:00", end="2026-03-29T23:00:00+00:00"))
        body = read.call_args.args[-1]
        self.assertEqual(body["dimensionFilter"]["filter"]["stringFilter"],
                         dict(matchType="EXACT", value=self.target["host"], caseSensitive=True))
        self.assertEqual(body["dateRanges"][0]["endDate"], "2026-03-29")
        self.ga["metadata"]["subjectToThresholding"] = True
        self.assertEqual(live.views(self.target, ("historical", "123"), self.day), dict(gap="partial"))

    @patch.object(live, "read")
    def test_ga4_malformed_and_empty(self, read):
        read.return_value = self.ga
        self.ga["rows"] = []
        with self.assertRaises(ValueError):
            live.views(self.target, ("historical", "123"), self.day)
        self.ga["rowCount"] = 0
        self.assertEqual(live.views(self.target, ("historical", "123"), self.day)["count"], 0)
        self.ga["metricHeaders"] = [{"name": "screenPageViews"}]
        self.assertEqual(live.views(self.target, ("historical", "123"), self.day)["count"], 0)
        self.ga.update(rowCount=1, rows=[dict(metricValues=[dict(value="9")])])
        with self.assertRaises(ValueError):
            live.views(self.target, ("historical", "123"), self.day)

    @patch.object(live, "read")
    def test_release_filtered_aggregate_only(self, read):
        search = dict(query="environment:production release:" + self.target["release"],
                      fields=["count()"], timeRange=dict(statsPeriod="7d"))
        data = dict(resultType="aggregates", executedSearch=search, results=[dict(values={"count()": 3})])
        read.return_value = dict(result=dict(structuredContent=data))
        self.assertEqual(live.errors(self.target, ("org", "project")), dict(count=3))
        self.assertEqual(read.call_args.args[-1]["name"], "search_errors")
        search["query"] = "environment:production"
        with self.assertRaises(ValueError):
            live.errors(self.target, ("org", "project"))

    def test_deployment_and_exclusions(self):
        project = dict(id="x", productionTarget=dict(id="d", readyState="READY", aliasAssigned=True,
                       prebuiltRun="1", prebuiltCommit=self.target["release"]))
        host = SimpleNamespace(identity=Mock(), current_members=lambda: ({"example": 2}, 0),
            candidates=lambda active, root: (active, []), ROOT=None, projects=lambda: [project],
            project_allowed=lambda p, a: True, excluded=Mock(return_value=False), observation_key=lambda p: "key",
            published=SimpleNamespace(digest=lambda x: x))
        hosts = [self.target["host"]]
        row = dict(id=2, repo="example", hosts=hosts, telemetry={hosts[0]: dict(ga4="required")},
                   provider=dict(hosts=hosts, projectHash="x", deploymentHash="d", run="1",
                                 sha=self.target["release"], domainsChecked="now"))
        with tempfile.TemporaryDirectory() as path, patch.object(live, "BASE", Path(path)):
            (live.BASE/"state").mkdir()
            (live.BASE/"state/domains.json").write_text(json.dumps(dict(key=dict(hosts=hosts, checked="now"))))
            def verify():
                return live.verified([self.target], host, dict(repositories=[row]))
            self.assertEqual(verify(), {live.target_key(self.target): "x"})
            other = dict(self.target, host="unverified.test")
            targets = [self.target, other, dict(self.target, service="sentry")]
            self.assertEqual(live.verified(targets, host, dict(repositories=[row])), verify())
            host.excluded.return_value = True
            self.assertEqual(verify(), {})
            host.excluded.return_value = False
            project["productionTarget"]["prebuiltCommit"] = "b"*40
            self.assertEqual(verify(), {})

    def test_owner_bindings_are_bound_to_repo_project_and_one_domain(self):
        entry = dict(repository="tsilva/example", githubRepositoryId=2,
                     vercelProjectId="project", productionDomains=["example.test"])
        def lookup(**changes):
            return live.local_route({"2": dict(entry, **changes)}, self.target, "project")
        self.assertEqual(lookup(), entry)
        for change in (dict(repository="tsilva/other"), dict(githubRepositoryId=1),
                       dict(vercelProjectId="other"), dict(productionDomains=["other.test"]),
                       dict(productionDomains="example.test")):
            self.assertEqual(lookup(**change), {})

    def test_legacy_label_requires_single_reviewed_property_and_matching_app(self):
        with tempfile.TemporaryDirectory() as path, patch.object(live, "BASE", Path(path)/"maintenance"):
            option = [("historical", "123")]
            binding = dict(historicalLabel="old", propertyId="123")
            def choices(**routes):
                return live.ga_choices(routes, "example.test", binding)
            self.assertEqual(choices(old=option), option)
            self.assertEqual(choices(), [])
            self.assertEqual(choices(old=option*2), [])
            self.assertEqual(choices(old=[("historical", "456")]), [])
            self.assertEqual(choices(old=option, **{"example.test": [("historical", "456")]}), [])
            app = dict(repositories={"repo": dict(propertyId="456", hostnames=["example.test"])})
            (Path(path)/"analytics.json").write_text(json.dumps(app))
            self.assertEqual(choices(old=option), [])

    def test_private_metadata_permissions_and_schema(self):
        with tempfile.TemporaryDirectory() as path, patch.object(live, "BASE", Path(path).resolve()/"maintenance"):
            data = Path(path)/"telemetry-bindings.json"
            self.assertEqual(live.local_bindings(), {})
            data.write_text(json.dumps(dict(schema=1, repositories={"2": {}})))
            data.chmod(0o600)
            self.assertEqual(live.local_bindings(), {"2": {}})
            data.chmod(0o644)
            with self.assertRaises(ValueError):
                live.local_bindings()

    @patch.object(live, "read")
    @patch.object(live, "verified", return_value={2: "project"})
    @patch.object(live, "sentry_routes")
    @patch.object(live, "local_bindings")
    def test_local_project_cannot_replace_shared_registry(self, local, registry, verified, read):
        entry = dict(repository="tsilva/example", githubRepositoryId=2,
                     vercelProjectId="project", productionDomains=["example.test"],
                     sentryProject="local")
        local.return_value = {"2": entry}
        plan = dict(snapshot="a", targets=[dict(self.target, service="sentry")])
        verified.return_value = {live.target_key(plan["targets"][0]): "project"}
        with patch.object(Path, "read_bytes", return_value=b'{"snapshot":"a"}'), \
                patch.object(live, "errors", return_value={"count": 0}) as errors:
            registry.return_value = ("org", {"1": {}})
            self.assertEqual(live.collect(plan, None)[0]["count"], 0)
            self.assertEqual(errors.call_args.args[1], ("org", "local"))
            registry.return_value = ("org", {"2": dict(entry, vercelProjectId="wrong")})
            self.assertEqual(live.collect(plan, None)[0]["gap"], "mapping")
            registry.return_value = ("org", {})
            self.assertEqual(live.collect(plan, None)[0]["gap"], "contract")
            errors.assert_called_once()

    def test_sentry_spacing_and_reader_failure_no_replay(self):
        targets = [dict(self.target, service="sentry", id=i, repo="site"+str(i)) for i in range(3)]
        projects = {live.target_key(t): "project" for t in targets}
        registry = {str(t["id"]): dict(repository="tsilva/"+t["repo"], githubRepositoryId=t["id"],
                    vercelProjectId="project", productionDomains=[t["host"]], sentryProject=t["repo"])
                    for t in targets}
        with patch.object(Path, "read_bytes", return_value=b'{"snapshot":"a"}'), \
                patch.object(live, "verified", return_value=projects), \
                patch.object(live, "local_bindings", return_value={}), \
                patch.object(live, "sentry_routes", return_value=("org", registry)), \
                patch.object(live, "monotonic", side_effect=[100, 100, 102, 108]), \
                patch.object(live, "sleep") as pause, \
                patch.object(live, "errors", side_effect=[{"count": 1}, OSError()]) as errors:
            results = live.collect(dict(snapshot="a", targets=targets), None)
            self.assertEqual([x.get("gap") for x in results], [None, "reader", "reader"])
            self.assertEqual(errors.call_count, 2)
            pause.assert_called_once_with(6)

    @patch.object(live, "read")
    @patch.object(live, "verified")
    @patch.object(live, "ga_routes", return_value={"example.test": [("historical", "123")]})
    def test_isolate_failed_catalog_from_ga4(self, routes, verify, read):
        def answer(route, *args):
            if route == live.SENTRY:
                raise ValueError("unapproved tool schema")
            return self.ga
        read.side_effect = answer
        plan = dict(snapshot="a", targets=[self.target, dict(self.target, service="sentry")])
        verify.return_value = {live.target_key(t): "x" for t in plan["targets"]}
        with patch.object(Path, "read_bytes", return_value=b'{"snapshot":"a"}'):
            result = live.collect(plan, None)
        self.assertEqual(read.call_count, 2)
        self.assertEqual(result[0]["count"], 107)
        self.assertEqual(result[1]["gap"], "contract")
        self.assertNotIn("123", json.dumps([r["target"] for r in result]))

    @patch.object(live, "read")
    @patch.object(live, "verified")
    def test_inventory_must_match_before_any_reads(self, verify, read):
        plan = dict(snapshot="a", targets=[self.target])
        with patch.object(Path, "read_bytes", return_value=b'{"snapshot":"b"}'):
            result = live.collect(plan, None)
        self.assertEqual(result[0]["gap"], "inventory")
        verify.assert_not_called()
        read.assert_not_called()

    @patch.object(live, "read", side_effect=ValueError("private-sentinel"))
    @patch.object(live, "verified", return_value={2: "x"})
    @patch.object(live, "ga_routes", return_value={})
    def test_contract_failure_and_missing_mapping(self, routes, verify, read):
        plan = dict(snapshot="a", targets=[self.target, dict(self.target, service="sentry")])
        verify.return_value = {live.target_key(t): "x" for t in plan["targets"]}
        with patch.object(Path, "read_bytes", return_value=b'{"snapshot":"a"}'):
            result = live.collect(plan, None)
        self.assertEqual([r["gap"] for r in result], ["mapping", "contract"])
        self.assertNotIn("private-sentinel", json.dumps(result))
        self.assertEqual(read.call_count, 1)
        self.assertEqual(read.call_args.args[-1], ["sentry-mcp", "check"])


if __name__ == "__main__":
    unittest.main()
