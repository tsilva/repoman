from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import json

import fleet_state as state
import published_fleet as pub


class Decisions(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.store = state.Store(Path(tmp.name).resolve())
        self.addCleanup(self.store.lock.close)
        self.pr = dict(repo="example",number=7,head="a",file="ci.yml",location="job",
                       source="s",currentReference=True,callerChanged=False)
        self.row = dict(repo="example",id=2,findings=[],gaps=[],head="a",updates=[],calls=[],
                        dependencies=[],hosts=[],files=[],ci="SUCCESS",header={})
        self.report = dict(repositories=[self.row],checked="2026-03-02T12:00:00+00:00",
                           checker="x",revision="y",policy="p",coverage=[],groups=[],archived=0,
                           proposed=[dict(proposals=[self.pr],component="example",base="x",target="z",
                                          status="direct",review=[])])

    def test_weekly_and_rebase(self):
        s=self.store
        d=self.report
        self.assertEqual(s.record(d)["new"],1)
        self.assertFalse(d["notify"])
        self.pr["head"]="b"
        self.assertEqual(s.record(d)["new"],0)
        d["checked"]="2026-03-09T12:00:00+00:00"
        s.record(d)
        self.assertEqual(len(d["notify"]),1)
        s.delivered(d)
        s.record(d)
        self.assertFalse(d["notify"])
        self.pr["source"]="new"
        self.assertEqual(s.record(d)["new"],1)
        d["proposed"]=[]
        s.record(d)
        self.assertFalse(d["pending"])

    def test_immediate_once(self):
        self.row["findings"].append("checks failing")
        self.store.record(self.report)
        self.assertEqual(len(self.report["notify"]),1)
        self.store.delivered(self.report)
        self.store.record(self.report)
        self.assertFalse(self.report["notify"])

    def test_visible_changes_and_identity(self):
        item=dict(databaseId=4,nameWithOwner="tsilva/test",isArchived=False,
                  defaultBranchRef=dict(target=dict(oid="a")),pullRequests={})
        with patch.object(pub,"gh",side_effect=lambda *a:json.dumps({"data":{"r0":item}})):
            first=pub.signals({"test":4})
            item["defaultBranchRef"]["target"]["oid"]="b"
            self.assertNotEqual(first,pub.signals({"test":4}))
            item["isArchived"]=True
            with self.assertRaises(ValueError):
                pub.signals({"test":4})

    def test_private_pull_metadata_is_not_persisted(self):
        base = dict(oid="a"*40,tree=dict(oid="c"*40),statusCheckRollup=dict(state="SUCCESS"))
        head = dict(base,oid="b"*40)
        pr = dict(author={"__typename":"Bot","login":"dependabot"}, number=4, headRefOid=head["oid"],
                  baseRefOid=base["oid"], baseRefName="main", isDraft=False, headRepository=dict(databaseId=4),
                  commits=dict(nodes=[dict(commit=head)]))
        row = dict(databaseId=4,defaultBranchRef=dict(name="main",target=base),pullRequests=dict(totalCount=1,nodes=[pr]))
        item, = pub.pull_signals(row)
        self.assertEqual(item["checks"],"SUCCESS")
        self.assertNotIn("author",item)
        head.pop("statusCheckRollup")
        self.assertEqual(pub.pull_signals(row)[0]["checks"],"review")
        for change in (dict(isDraft=True),dict(headRepository=None),dict(headRefOid="d"*40),
                       dict(author={"__typename":"User","login":"dependabot"})):
            row["pullRequests"]["nodes"]=[dict(pr,**change)]
            self.assertEqual(pub.pull_signals(row),[])
        row["pullRequests"]["totalCount"]=51
        self.assertIsNone(pub.pull_signals(row))

    def test_batch_isolation_and_overlap(self):
        def proposal(name,**kwargs):
            return dict(dict(repo=name,id=3,private=True,proposal="hash",branch="main",head="b",
                             changes=[dict(file="ci",existingPRs=[])]),**kwargs)
        rows=[proposal("a"),proposal("b",hosts=["site"]),proposal("c",private=False),
              proposal("d",changes=[dict(file="ci",existingPRs=[7])]),proposal("fork",observeOnly=True)]
        batches=state.batches(dict(repositories=rows,groups=[]))
        self.assertEqual(len(batches),4)
        self.assertEqual([x["repositories"][0]["repo"] for x in batches if x["review"].startswith("compare")],["d"])

    def test_new_site_and_existing_custom(self):
        import fleet_review
        row=dict(repo="web",files=["vercel.json"],private=True,additions={"a":"b"})
        self.assertEqual(len(fleet_review.onboarding(row)),3)
        row.update(observeOnly=True)
        self.assertEqual(fleet_review.onboarding(row),[])
