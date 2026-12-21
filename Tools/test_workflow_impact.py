import unittest
from unittest.mock import patch

from workflow_impact import Hub, analyze, references
from published_fleet import inventory, proposals, scan


A, B = "a"*40, "b"*40
CI = ".github/workflows/ci.yml"
ACTION = ".github/actions/node"
ENTRY = ACTION + "/action.yml"
SOURCE = "on: workflow_call\njobs:\n  ci:\n    steps:\n    - uses: $/" + ACTION
COMPOSITE = "runs:\n  using: composite\n  steps:\n    - run: echo ok"


class Fixture(Hub):
    def __init__(self):
        super().__init__(".")
        self.data = {rev: {CI: SOURCE, ENTRY: COMPOSITE} for rev in (A, B)}

    def tree(self, rev):
        return {name: ("100644", content) for name, content in self.data[rev].items()}

    def blob(self, oid):
        return oid


class TestComparison(unittest.TestCase):
    def setUp(self):
        self.hub = Fixture()

    def compare(self):
        return self.hub.compare(CI, A, B)

    def test_same_directory_is_not_clearance(self):
        self.hub.data[B]["README.md"] = "new"
        result = self.hub.compare(ACTION, A, B, mandatory=True)
        self.assertEqual(result["status"], "same-static-inputs")
        self.assertTrue(result["mandatory"])
        self.assertEqual(result["decision"], "review")

    def test_nested_action_and_lock(self):
        self.hub.data[B][ENTRY] += " changed"
        self.hub.data[B][ACTION + "/uv.lock"] = "new"
        self.assertEqual(self.compare()["status"], "nested")
        self.assertEqual(len(self.compare()["changed"]), 2)

    def test_workflow_lock(self):
        for rev in (A, B):
            self.hub.data[rev][".github/workflows/actions.lock"] = (
                f"version: v1\nworkflows:\n  {CI}: [node]\ndependencies:\n  node: {rev}")
        self.assertEqual(self.compare()["status"], "nested")

    def test_local_step_does_not_follow_hub(self):
        for rev in (A, B):
            self.hub.data[rev][CI] = SOURCE.replace("$/", "./")
        self.hub.data[B][ENTRY] += " changed"
        self.assertEqual(self.compare()["status"], "same-static-inputs")
        self.assertIn("caller checkout ./" + ACTION, self.compare()["review"])

    def test_job_recursion_and_permissions(self):
        for rev in (A, B):
            self.hub.data[rev][CI] = "jobs:\n  test:\n    uses: ./.github/workflows/test.yml"
            self.hub.data[rev][".github/workflows/test.yml"] = SOURCE
        self.hub.data[B][".github/workflows/test.yml"] += "\npermissions: {id-token: write}"
        self.assertEqual(self.compare()["contracts"], [".github/workflows/test.yml"])
        self.assertEqual(self.compare()["status"], "nested")

    def test_unknown_cycle_or_missing_revision(self):
        self.hub.data[B][CI] = "jobs:\n  test:\n    uses: ./" + CI
        self.assertEqual(self.compare()["status"], "unresolved")
        self.assertEqual(self.hub.compare(CI, "bad", B)["status"], "unresolved")

    def test_reject_duplicate_and_ignore_comments(self):
        calls, gaps = references({"x.yml": SOURCE + "\njobs: {}", "y.yml": SOURCE +
                                  "\n# uses: tsilva/.github/thing@main"}, self.hub.prefix)
        self.assertEqual(calls, [])
        self.assertEqual(len(gaps), 1)

    def test_groups_and_pr_identity(self):
        calls, _ = references({"a.yml": "jobs:\n  job:\n    uses: tsilva/.github/" + CI + "@" + A},
                              self.hub.prefix)
        rows = [dict(repo=n, head=A, calls=calls, dependencies=[
            dict(component=CI, old=A, target=B, number=1)]) for n in ("one", "two")]
        self.assertEqual(len(list(analyze(self.hub, rows, B))[0]["callers"]), 2)
        self.assertEqual(len(list(proposals(self.hub, rows))[0]["proposals"]), 2)

    @patch("published_fleet.gh", return_value=b'[[{"owner":{"login":"tsilva"},"archived":true},'
           b'{"owner":{"login":"tsilva"},"archived":false,"name":"one","id":1}]]')
    def test_archived_exclusion(self, _):
        self.assertEqual(inventory(), ({"one": 1}, 1))

    @patch("published_fleet.query", return_value=[None])
    def test_unknown_is_blocked(self, _):
        self.assertIn("blocked", list(scan(self.hub, {"one": 1}, {}))[0])


if __name__ == "__main__":
    unittest.main()
