import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import fleet_review as f
from fleet_state import Store
from workflow_impact import references

A,B = "a"*40, "b"*40
FILE = "test.yml"
COMP = ".github/workflows/test.yml"
SRC = "permissions: {contents: read}\njobs:\n  build:\n    uses: tsilva/.github/"+COMP+"@"+A+"\n"


def item(name="one"):
    return dict(repo=name, id=1, head=A, hosts=[], telemetry={}, findings=[], gaps=[], ci="SUCCESS",
                project=None, fork=False, registered=[], lock=None, calls=references({FILE:SRC},f.PREFIX)[0])


class Review(unittest.TestCase):
    def test_edit_parsed_uses_exactly(self):
        plan = f.pin_plan(SRC,FILE,item()["calls"],B,lambda s:A not in s)
        self.assertEqual(len(plan["edits"]),1)
        self.assertTrue(plan["edits"][0]["new"].endswith(B))
        for bad in (SRC+"# drift",SRC.replace(A,"main"),SRC+SRC):
            with self.assertRaises(ValueError):
                f.pin_plan(bad,FILE,item()["calls"],B)
        ambiguous = SRC+"# tsilva/.github/"+COMP+"@"+A
        calls = references({FILE:ambiguous},f.PREFIX)[0]
        with self.assertRaises(ValueError):
            f.pin_plan(ambiguous,FILE,calls,B)
        with self.assertRaises(ValueError):
            f.pin_plan(SRC,FILE,item()["calls"],B,lambda s:False)

    def test_permission_fields(self):
        self.assertTrue(f.read_only("name: Scan committed secrets\n"+SRC))
        for field in ("secrets: inherit","environment: Production","permissions: {id-token: write}",
                      "permissions: write-all","with: {key: \"secrets.CREDENTIAL\"}"):
            self.assertFalse(f.read_only(SRC+"    "+field+"\n"))

    def test_provider_both_directions(self):
        r = item()
        p = dict(id="prj_123",link=dict(type="github",org="tsilva",repo="one"))
        self.assertEqual(f.provider([r],lambda:[p],lambda _:["one.tsilva.eu"]),[])
        self.assertTrue(r["findings"])
        self.assertFalse(r["provider"]["ready"])
        self.assertTrue(f.provider([],lambda:[p],lambda _:["x.tsilva.eu"]))
        self.assertTrue(f.provider([],lambda:[],lambda _:[]))
        self.assertTrue(f.provider([item()],lambda:[p],lambda _:["bad.invalid"]))

    def test_wrong_project_id(self):
        r=item()
        r["project"]="prj_other"
        p=dict(id="prj_123",link=dict(type="github",org="tsilva",repo="one"))
        self.assertTrue(f.provider([r],lambda:[p],lambda _:[]))
        self.assertNotIn("provider",r)

    def test_effective_policy(self):
        owner = dict(privateNamePrefixes=["private-"], requiredFiles=[dict(name="LICENSE",names=["LICENSE"])],
                     websitePolicy=dict(allowedDomains=["tsilva.eu"], telemetryDefaults=dict(ga4="required",sentry="required")))
        doc = dict(requiredFiles=[],websitePolicy=dict(telemetryDefaults=dict(ga4="optional")),
                   websites={"one.tsilva.eu":{"url":"https://one.tsilva.eu","sentry-expectation":"disabled",
                                             "sentry-exception-reason":"privacy"}})
        r=dict(item(),private=True,workflows=[],updates=[],hosts=["one.tsilva.eu"],descriptor=True,
               website="https://one.tsilva.eu/")
        raw=dict(root={"entries":[dict(name=".repoman.json",mode=33188)]},defaultBranchRef=dict(target={}),
                 manifest=dict(text=json.dumps(doc),isTruncated=False))
        f.inspect(r,raw,owner,dict(documentation=dict(profileLogoOptional=True)),lambda x:None)
        self.assertEqual(r["telemetry"]["one.tsilva.eu"],dict(ga4="optional",sentry="disabled"))
        self.assertFalse(r["findings"])
        raw["root"]["entries"][0]["mode"]=40960
        with self.assertRaises(ValueError):
            f.inspect(r,raw,owner,{},None)

    def test_no_proposals_on_denied_targets(self):
        for mode in ("fork","defer","unresolved","same-static-inputs"):
            r=item()
            r["fork"]=mode=="fork"
            change=dict(callers=[dict(repo="one",head=A,**r["calls"][0])],component=COMP,
                        status=mode if mode in ("unresolved","same-static-inputs") else "direct")
            with patch.object(f,"analyze",return_value=[change]):
                f.distribution(None,[r],B,{"workflows":{"inheritedReadOnly":[]}}, {},{"one"} if mode=="defer" else set())
            self.assertNotIn("changes",r)

    def test_no_unsafe_generated_paths(self):
        for name in ("../x",".github/workflows/../../x.yml",".github/dependabot.yml"):
            with self.assertRaises((ValueError,KeyError)):
                f.verify_additions({name:"no: file"},lambda x:True)

    def test_repeated_review_and_lock(self):
        with tempfile.TemporaryDirectory() as tmp:
            path=Path(tmp).resolve()
            store=Store(path)
            self.addCleanup(store.lock.close)
            with self.assertRaises(BlockingIOError):
                Store(path)
            r=item()
            r["findings"]=["missing file"]
            data=dict(repositories=[r],checked="2026-01-01",checker=B,policy=A,coverage=[],groups=[],
                      proposed=[],revision=B,archived=2)
            self.assertEqual(store.record(data)["new"],1)
            data["checked"]="2026-01-02"
            self.assertEqual(store.record(data)["new"],0)
            self.assertEqual(next(iter(data["issues"].values()))["since"],"2026-01-01")
            data["repositories"]=[dict(repo="one",id=1,blocked="unverified")]
            self.assertEqual(store.record(data)["noLongerObserved"],1)
            self.assertNotIn("missing file", (path/"review.md").read_text())
            self.assertEqual((path/"state.json").stat().st_mode & 0o077,0)

    def test_block_indirect_state(self):
        with tempfile.TemporaryDirectory() as tmp:
            path=Path(tmp).resolve()
            (path/"link").symlink_to(path)
            with self.assertRaises(ValueError):
                Store(path/"link")


class ExportTests(unittest.TestCase):
    def fixture(self):
        r=item()
        r.update(branch="main",private=True)
        raw=dict(defaultBranchRef=dict(name="main",target=dict(oid=A)),isArchived=False,isFork=False,
                 databaseId=1,nameWithOwner="tsilva/one",isPrivate=True,
                 wf={"entries":[dict(name=FILE,mode=33188,object=dict(text=SRC))]})
        return r,raw

    def test_patch_against_synthetic_caller(self):
        from fleet_export import patch_text
        import subprocess
        r,raw=self.fixture()
        r["changes"]=[f.pin_plan(SRC,FILE,r["calls"],B,lambda _:True)]
        r["proposal"]=f.digest([1,A,B,r["changes"],None])
        with patch("fleet_export.pin_plan",return_value=r["changes"][0]):
            text=patch_text(r,raw,B,None,B)
            with tempfile.TemporaryDirectory() as tmp:
                file=Path(tmp)/COMP
                file.parent.mkdir(parents=True)
                file.write_text(SRC)
                subprocess.run(["git","apply","--unidiff-zero","--check","-"],cwd=tmp,
                               input=text,text=True,check=True)
            raw["isArchived"]=True
            with self.assertRaises(ValueError):
                patch_text(r,raw,B,None,B)

    def test_grouped_edits_in_different_order_from_jobs(self):
        from fleet_export import patch_text
        r,raw=self.fixture()
        src=SRC+"  check:\n    uses: tsilva/.github/.github/workflows/check.yml@"+A+"\n"
        raw["wf"]["entries"][0]["object"]["text"]=src
        r["calls"]=references({FILE:src},f.PREFIX)[0]
        self.assertEqual(len(r["calls"]),2)
        r["changes"]=[f.pin_plan(src,FILE,r["calls"][::-1],B,lambda _:True)]
        r["proposal"]=f.digest([1,A,B,r["changes"],None])
        with patch("fleet_export.pin_plan",side_effect=lambda *a:f.pin_plan(*a,checker=lambda _:True)):
            self.assertEqual(patch_text(r,raw,B,None,B).count("@"+B),2)
            edits=r["changes"][0]["edits"]
            edits[1]["location"]=edits[0]["location"]
            r["proposal"]=f.digest([1,A,B,r["changes"],None])
            with self.assertRaises(ValueError):
                patch_text(r,raw,B,None,B)

    def test_no_overwriting_new_or_changed_content(self):
        from fleet_export import patch_text
        r,raw=self.fixture()
        r["additions"]={".gitignore":"/.local/\n/INBOX.md\n"}
        r["proposal"]=f.digest([1,A,B,None,r["additions"]])
        self.assertIn("new file mode",patch_text(r,raw,B,lambda *a:r["additions"],B))
        with self.assertRaises(ValueError):
            patch_text(r,raw,B,lambda *a:{},B)
        raw["defaultBranchRef"]["target"]["oid"]=B
        with self.assertRaises(ValueError):
            patch_text(r,raw,B,lambda *a:r["additions"],B)


if __name__=="__main__":
    unittest.main()
