"""Private, replace-on-success fleet state and a single operator review."""
from collections import Counter, defaultdict
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import tempfile

from workflow_impact import digest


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
            issue("shared","dependency review",[group["component"],group["base"],group["target"],
                  sorted({(x["repo"],x["number"],x["head"]) for x in group["proposals"]})])
        # Do not call vanished findings fixed when the input disappeared or became unreadable.
        delta = dict(new=len(issues.keys()-old.keys()), recurring=len(issues.keys()&old.keys()),
                     noLongerObserved=len(old.keys()-issues.keys()),
                     enrolled=sorted(members[k] for k in members.keys()-known.keys()),
                     noLongerActive=len(known.keys()-members.keys()))
        report["delta"] = delta
        report["issues"] = issues
        report["members"] = members
        report["snapshot"] = digest([report["checked"], report["checker"], report["policy"], issues])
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
        for f in r["findings"]:
            todo[f].append(name)
        if r.get("additions"):
            todo["Review additive setup"].append(name)
        if r.get("changes"):
            todo["Review linted pin changes"].append(name)
    for label, names in sorted(todo.items()):
        out.append("- ⚠️ "+safe(label)+" · "+", ".join(names))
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
        if row.get("legacyReader"):
            out.append("- ℹ️ Legacy release reader · retain until a compatible migration")
        if row.get("provider"):
            p = row["provider"]
            out.append(("- ✅ Delivery run and commit matched · " if p.get("verified") and p["ready"]
                        else "- 🟡 Verify deployment · ")+", ".join(p["hosts"])+" · "+(p["sha"] or "no commit")[:12]+
                       " · run "+str(p["run"] or "unknown"))
        for host, expectations in row.get("telemetry",{}).items():
            out.append("- ℹ️ "+host+" · "+", ".join(k+" "+v for k,v in expectations.items()))
        if row.get("proposal"):
            out.append("- ℹ️ Proposal "+row["proposal"][:12]+" · "+", ".join(
                sorted(row.get("additions",{}))+[c["file"] for c in row.get("changes",[])]))
        out.append("")
    return "\n".join(out)
