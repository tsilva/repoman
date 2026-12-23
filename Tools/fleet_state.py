"""Private, replace-on-success fleet state and a single operator review."""
from collections import Counter, defaultdict
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import tempfile

from workflow_impact import digest
from zoneinfo import ZoneInfo


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def save(path, data):
    text = data if isinstance(data,str) else json.dumps(data, sort_keys=True, indent=2)+"\n"
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", encoding="utf-8", delete=False) as handle:
        tmp = Path(handle.name)
        try:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
            tmp.replace(path)
        finally:
            tmp.unlink(missing_ok=True)


class Store:
    def __init__(self, path):
        self.path = Path(path).absolute()
        if self.path.resolve() != self.path or ".archived" in self.path.parts:
            raise ValueError("use a private state directory")
        self.path.mkdir(mode=0o700, parents=True, exist_ok=True)
        st = self.path.stat()
        if st.st_uid != os.getuid() or st.st_mode & 0o077:
            raise ValueError("state must be owner-only")
        self.lock = (self.path/"running.lock").open("a")
        try:
            fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            self.lock.close()
            raise

    def read(self, file):
        path = self.path/file
        return json.loads(path.read_text()) if path.exists() else {}

    def delivered(self, report):
        report["pending"] = sorted(set(report["pending"])-set(report["notify"]))
        if not report["pending"]:
            report["digestWeek"] = report["week"]
        report["notify"] = []
        save(self.path/"state.json",report)

    def record(self, report):
        prior = self.read("state.json")
        old = prior.get("issues", {})
        issues = {}
        def issue(identity, check, detail):
            key = digest([identity,check,detail])
            issues[key] = dict(id=identity, check=check, detail=detail,
                               since=old.get(key,{}).get("since",report["checked"]))
        known = prior.get("members", {})
        members = {str(r["id"]): r["repo"] for r in report["repositories"]}
        for r in report["repositories"]:
            key = str(r["id"])
            if prior and key not in known:
                issue(key,"enroll","new repository")
            if "blocked" in r:
                issue(key,"coverage",r["blocked"])
                continue
            for field in ("findings","gaps"):
                for item in r[field]:
                    issue(key,field,item)
            for step in r.get("onboarding", []):
                issue(key,"setup",step)
            if r.get("additions"):
                issue(key,"bootstrap",sorted(r["additions"]))
            if r.get("changes"):
                issue(key,"pin",[[c["file"],i["old"]] for c in r["changes"] for i in c["edits"]])
        for gap in report["coverage"]:
            issue("fleet","coverage",gap)
        for group in report["groups"]:
            for mode, calls in group["decisions"].items():
                if mode in ("review floating access","review contract or access","incomplete"):
                    issue("shared",mode,[group["component"],group["base"],group["changed"],
                                         sorted({c["repo"] for c in calls})])
        for group in report["proposed"]:
            # A rebase alone changes the approval evidence, not the user decision.
            calls = sorted({(x["repo"],x["file"],x["location"],x.get("source") or x["head"],
                             x["currentReference"],x["callerChanged"]) for x in group["proposals"]})
            issue("shared","dependency review",[group["component"],group["base"],group["target"],
                  group["status"], group["review"], calls])
        # Do not call vanished findings fixed when the input disappeared or became unreadable.
        delta = dict(new=len(issues.keys()-old.keys()), recurring=len(issues.keys()&old.keys()),
                     noLongerObserved=len(old.keys()-issues.keys()),
                     enrolled=sorted(members[k] for k in members.keys()-known.keys()),
                     noLongerActive=len(known.keys()-members.keys()))
        # Notify urgent failures once. Accumulate other new decisions until the
        # first review of a new Lisbon week. Keep the queue even if delivery fails.
        checked = datetime.fromisoformat(report["checked"])
        week = checked.astimezone(ZoneInfo("Europe/Lisbon")).strftime("%G-W%V")
        pending = (set(prior.get("pending", [])) | (issues.keys()-old.keys())) & issues.keys()
        urgent = {k for k in pending if issues[k]["check"] == "findings"
                  or issues[k]["check"] == "private CI"}
        report["digestWeek"] = prior.get("digestWeek", week)
        report["pending"] = sorted(pending)
        report["notify"] = sorted(pending if week != report["digestWeek"] else urgent)
        if not pending:
            report["digestWeek"] = week
        report["week"] = week
        report["delta"] = delta
        report["issues"] = issues
        report["members"] = members
        report["batches"] = batches(report)
        report["snapshot"] = digest([report["checked"], report["checker"], report["policy"], issues,
                                     report["batches"],report.get("signals"),report["proposed"]])
        save(self.path/"review.md", markdown(report))
        save(self.path/"state.json",report)
        return delta


def safe(text):
    return "".join(c if c.isalnum() or c in " ._/@-#" else " " for c in str(text))[:200]


def markdown(report):
    rows = sorted(report["repositories"],key=lambda r:r["repo"].casefold())
    delta = report["delta"]
    out = ["# Repository maintenance", "", report["checked"]+" · "+report["snapshot"][:12],
           "", f"{len(rows)} active · {report['archived']} archived excluded · "
           f"{sum('blocked' in r for r in rows)} incomplete repository reads",
           f"Policy {report['revision'][:12]} · Checker {report['checker'][:12]}",
           "", f"{delta['new']} new review items · {delta['recurring']} recurring · "
           f"{delta['noLongerObserved']} no longer observed", "",
           "Changes are proposals tied to the published commits in state.json. Recheck before publication.",
           "", "## Decisions", ""]
    if delta["enrolled"]:
        out.append(f"- ℹ️ Enrolled {len(delta['enrolled'])} repositories in this scan.")
    for gap in report["coverage"]:
        out.append("- 🟡 "+safe(gap))
    todo = defaultdict(list)
    for r in rows:
        name = r["repo"]
        if "blocked" in r:
            todo[r["blocked"]].append(name)
            continue
        if r.get("observeOnly"):
            continue
        for step in r.get("onboarding", []):
            todo[step].append(name)
        for f in r["findings"]:
            todo[f].append(name)
        if r.get("additions"):
            todo["Review additive setup"].append(name)
        if r.get("changes"):
            todo["Review linted pin changes"].append(name)
    for label, names in sorted(todo.items()):
        out.append("- ⚠️ "+safe(label)+" · "+", ".join(names))
    out.extend(["","## Publication drafts","","Verify effects and current revisions before approval.",""])
    for batch in report.get("batches", []):
        out.append("### "+batch["draft"]+" · "+batch["audience"])
        out.append("- ⚠️ "+batch["review"])
        for entry in batch["repositories"]:
            refs = ", ".join("#"+str(i) for i in entry["existingPRs"])
            out.append("- ℹ️ tsilva/"+safe(entry["repo"])+" · "+safe(entry["branch"])+" · "+
                       entry["base"][:12]+" · "+", ".join(map(safe,entry["files"]))+
                       (" · "+refs if refs else ""))
        out.append("")
    out.extend(["","## Shared workflows",""])
    counts = Counter()
    for change in report["groups"]:
        for mode, calls in change["decisions"].items():
            counts[mode] += len(calls)
    for mode,n in sorted(counts.items()):
        out.append(f"- ℹ️ {mode} · {n} references")
    out.extend(["","Each row groups a component and prior revision against the candidate. "
                "Review contracts, permissions and deployment effects separately.",""])
    for g in report["groups"]:
        for mode,calls in sorted(g["decisions"].items()):
            if mode in ("inherited","unchanged inputs","observe only"):
                continue
            names = ", ".join(sorted({c["repo"] for c in calls}))
            out.append(f"- ⚠️ {safe(g['component'])} · {safe(g.get('symbolic',g['base']))[:10]} · "
                       f"{g['status']} · {mode} · {names}")
    out.extend(["","## Existing shared Dependabot proposals",""])
    prs = defaultdict(set)
    for g in report["proposed"]:
        for pr in g["proposals"]:
            prs[g["component"], g["target"],g["status"]].add(pr["repo"]+"#"+str(pr["number"]))
    for (component,target,status), names in sorted(prs.items()):
        out.append(f"- ℹ️ {safe(component)} · {target[:10]} · {status} · "+", ".join(sorted(names)))
    out.extend(["","## Repository evidence","",
                "Checks cover published configuration and reported status. An unobserved result can also "
                "mean changed coverage. Verify runtime collection, service access and costs separately.",""])
    for row in rows:
        out.append("### "+row["repo"]+" · "+row.get("head","unavailable")[:12])
        if "blocked" in row:
            out.extend(["- 🟡 "+safe(row["blocked"]),""])
            continue
        out.append("- ✅ Verified repository identity and published revision")
        out.append("- ℹ️ GitHub check rollup · "+str(row["ci"] or "no status"))
        if row.get("observeOnly"):
            out.append("- ⏭️ Observation only")
        for field, icon in (("findings","⚠️"),("gaps","🟡")):
            out.extend("- "+icon+" "+safe(s) for s in row[field])
        if row.get("dependabot"):
            out.append("- ℹ️ Dependabot PRs · "+", ".join("#"+str(pr["number"]) for pr in row["dependabot"]))
        if row.get("legacyReader"):
            out.append("- ℹ️ Legacy release reader · retain until a compatible migration")
        if row.get("provider"):
            p = row["provider"]
            out.append(("- ✅ Delivery run and commit matched · " if p.get("verified") and p["ready"]
                        else "- 🟡 Verify deployment · ")+", ".join(p["hosts"])+" · "+(p["sha"] or "no commit")[:12]+
                       " · run "+str(p["run"] or "unknown")+" · attempt "+str(p.get("verifiedAttempt") or "unverified"))
            out.append("- ℹ️ Evidence from "+safe(p.get("evidenceTime","unknown"))+
                       " · domains from "+safe(p.get("domainsChecked","unknown")))
        for host, expectations in row.get("telemetry",{}).items():
            out.append("- ℹ️ "+host+" · "+", ".join(k+" "+v for k,v in expectations.items()))
        if row.get("proposal"):
            out.append("- ℹ️ Proposal "+row["proposal"][:12]+" · "+", ".join(
                sorted(row.get("additions",{}))+[c["file"] for c in row.get("changes",[])]))
        out.append("")
    return "\n".join(out)


def batches(report):
    """Build a review queue. Never promote a group to an approval or a release."""
    queue = defaultdict(list)
    gated = {c["repo"] for g in report["groups"] for mode, calls in g["decisions"].items()
             if mode not in ("prepare pin", "unchanged inputs", "inherited", "observe only")
             for c in calls}
    for r in report["repositories"]:
        if not r.get("proposal") or r.get("observeOnly") or r.get("blocked"):
            continue
        additions, changes = r.get("additions",{}), r.get("changes",[])
        files = sorted(set(additions) | {c["file"] for c in changes})
        overlap = sorted({n for c in changes for n in c["existingPRs"]})
        purpose = ("Complete repository setup and refresh shared workflows" if additions and changes
                   else "Add shared repository maintenance defaults" if additions
                   else "Refresh reviewed shared workflow pins")
        if overlap:
            effect = "compare open PRs first"
        elif r.get("hosts") or r.get("registered") or r.get("siteSetup"):
            effect = "verify production, trust and rollback"
        elif r["repo"] in gated or r.get("lock"):
            effect = "review workflow permissions and release effects"
        else:
            effect = "check push triggers and security scans"
        queue[purpose, effect, "private" if r["private"] else "public"].append(dict(
            repo=r["repo"], branch=r["branch"], id=r["id"], base=r["head"], files=files,
            digest=r["proposal"], existingPRs=overlap))
    return [dict(draft=title, review=effect, audience=audience,
                 repositories=sorted(entries,key=lambda r:r["repo"]))
            for (title,effect,audience),entries in sorted(queue.items())]
