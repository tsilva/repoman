"""Plan changes from immutable published GitHub inputs. No checkout or write API."""
from collections import defaultdict
import json
from pathlib import Path
import re
import runpy
import subprocess

from published_fleet import proposals, scan
from workflow_impact import SHA, analyze, contract, digest, parse, references

domains = runpy.run_path(str(Path(__file__).with_name("audit-vercel-domains.py")))
POLICY = ".github/maintenance.json"
REGISTRY = ".github/actions/production-delivery/vercel-fleet.json"
PREFIX = "tsilva/.github/"
PLAIN = re.compile(r"[A-Za-z0-9_.-]+")
DANGER = re.compile("production|broker|release|deploy|sentry|publish|vercel|cache|r2|oidc|pypi|automerge", re.I)


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def policy(hub, rev):
    settings = json.loads(hub.read(rev, POLICY))
    require(settings["version"] == 1 and settings["owner"] == "tsilva"
            and settings["defaults"] == ".repoman.json", "unknown policy")
    owner = json.loads(hub.read(rev, settings["defaults"]))
    require(owner["version"] == 1 and owner["requiredFiles"], "invalid defaults")
    flows = settings["workflows"]
    pin = flows["bootstrapRevision"]
    require(isinstance(pin,str) and SHA.fullmatch(pin) and flows["cooldownDays"] == 1 and flows["interval"] == "weekly"
            and flows["group"] == ["minor", "patch"], "unsupported dependency policy")
    hub.tree(pin)
    for name in ("secret-scanning", "dependency-review"):
        require("workflow_call" in parse(hub.read(pin, ".github/workflows/" + name + ".yml"))["on"],
                "bootstrap contract missing")
    require(settings["production"]["defaultAccess"] == "protected", "unsafe access default")
    require(settings["documentation"]["header"] == ["logo", "tagline", "badges", "body"], "unsupported header")
    return settings, owner


def required_missing(files, rule):
    for path in files:
        for name in rule["names"]:
            a, b = path, name
            if rule.get("caseInsensitive"):
                a, b = a.lower(), b.lower()
            if a == b or (rule.get("allowExtensions") and a.startswith(b + ".")):
                return False
    return True


def inspect(row, raw, owner, settings, tagline):
    """Retain verdicts and hashes only. Never copy caller scripts, config or prose to state."""
    root = {item["name"]: item.get("mode") for item in raw["root"]["entries"]}
    source = (raw["manifest"] or {}).get("text") or "{}"
    if ".repoman.json" in root:
        require(raw["manifest"] and not raw["manifest"]["isTruncated"] and
                root[".repoman.json"] in (33188, 33261), "manifest unavailable")
    _, project = domains["read_manifest"](source)
    doc = json.loads(source)
    gaps, issues = row["gaps"], []
    row.update(findings=issues, project=project, telemetry={}, ci=(
        raw["defaultBranchRef"]["target"].get("statusCheckRollup") or {}).get("state"))
    if row["fork"]:
        gaps.append("preserve upstream conventions")
        return
    if row["ci"] in ("FAILURE", "ERROR"):
        issues.append("checks failing on published head")
    if row["repo"].startswith(tuple(set(owner["privateNamePrefixes"]) | set(doc.get("privateNamePrefixes", [])))) and not row["private"]:
        issues.append("private naming conflicts with public visibility")
    for rule in doc.get("requiredFiles", owner["requiredFiles"]):
        if required_missing(root, rule):
            gaps.append("review required file " + rule["name"])
    if doc.get("exceptions"):
        gaps.append("review repository check exceptions before changes")
    if "README.md" in root:
        text = (raw["readme"] or {}).get("text") or ""
        try:
            expected = tagline(text)
        except ValueError:
            expected = None
        if not expected:
            gaps.append("unverified README tagline")
        elif expected != (raw["description"] or ""):
            issues.append("sync About from marked tagline")
        profile = settings["documentation"]["profileLogoOptional"] and row["repo"] == "tsilva"
        if not profile and not row["header"]["image"]:
            gaps.append("review opening logo")
        after = text.partition("<!-- repo-tagline:end -->")[2]
        if not row["header"]["badge"] or not re.search(r"badge\.svg|shields\.io|badgen\.net",
                                                       re.split(r"(?m)^#{1,6} ", after)[0]):
            gaps.append("review badges before README body")
    if row["workflows"]:
        if not any(k == "github-actions" for k, _ in row["updates"]):
            issues.append("missing Actions tracking")
        if not row["calls"] and row["repo"] != ".github":
            gaps.append("review custom workflows")
    if any(days != "1" for _, days in row["updates"]):
        issues.append("review update cooldown")
    if row["updates"]:
        dep = parse((raw["dep"] or raw["dep2"])["text"])
        for update in dep["updates"]:
            if update["package-ecosystem"] == "github-actions":
                if update.get("schedule", {}).get("interval") != settings["workflows"]["interval"]:
                    gaps.append("review Actions schedule")
                if not any(set(settings["workflows"]["group"]) <= set(g.get("update-types", []))
                           for g in update.get("groups", {}).values()):
                    gaps.append("review Actions grouping")
    inherited = owner["websitePolicy"]
    local = doc.get("websitePolicy", {})
    defaults = {**inherited["telemetryDefaults"], **local.get("telemetryDefaults", {})}
    permitted = local.get("allowedDomains", inherited["allowedDomains"])
    for host, site in doc.get("websites", {}).items():
        if not any(host == d or host.endswith("." + d) for d in permitted):
            issues.append("domain outside effective policy")
        if site.get("redirect-to"):
            continue
        row["telemetry"][host] = {k: site.get(k+"-expectation", defaults[k]) for k in ("ga4","sentry")}
        require(all(v in ("required","optional","disabled") for v in row["telemetry"][host].values()),
                "invalid telemetry policy")
    if row["hosts"] or row["registered"]:
        if set(row["registered"]) - set(row["hosts"]):
            issues.append("registered domain missing from manifest")
        if row["telemetry"] and (row["website"] or "").rstrip("/") not in {"https://"+h for h in row["telemetry"]}:
            issues.append("verify canonical GitHub Website")
        if not row["descriptor"]:
            row["legacyReader"] = True
        if not any(DANGER.search(f) for f in row["workflows"]):
            gaps.append("verify approved delivery and credential path")
    row["gaps"] = list(dict.fromkeys(gaps))
    row["website"] = None  # arbitrary homepage URLs may include query parameters


def lint(text):
    # stdin only. Never invoke shellcheck, pyflakes, user project config or downloaded tools.
    return subprocess.run(["actionlint", "-shellcheck=", "-pyflakes=", "-"], input=text,
                          text=True, capture_output=True, timeout=12).returncode == 0


def pin_plan(text, file, selected, target, checker=lint):
    """Create reproducible substitutions, with no executable workflow text in the report."""
    require(SHA.fullmatch(target) and PLAIN.fullmatch(file) and len(file) < 200, "invalid change target")
    before, gaps = references({file: text}, PREFIX)
    require(not gaps and selected, "incomplete workflow")
    after = text
    edits = []
    for call in selected:
        require(call in before and call["source"] == digest(text) and SHA.fullmatch(call["pin"]),
                "stale or floating caller")
        old = PREFIX + call["component"] + "@" + call["pin"]
        new = PREFIX + call["component"] + "@" + target
        require(text.count(old) == 1 and old in after, "ambiguous replacement")
        after = after.replace(old, new, 1)
        edits.append(dict(location=call["location"], old=old, new=new))
    actual, gaps = references({file: after}, PREFIX)
    expected = [dict(c, pin=target if c in selected else c["pin"], source=digest(after)) for c in before]
    require(not gaps and expected == actual and contract(parse(text)) == contract(parse(after)),
            "unexpected contract change")
    require(checker(after), "workflow lint failed")
    return dict(file=".github/workflows/"+file, source=digest(text), result=digest(after), edits=edits)


def read_only(text):
    doc = parse(text)
    for entry in [doc, *doc.get("jobs",{}).values()]:
        perms = entry.get("permissions",{})
        if not isinstance(perms,dict) or any(v not in ("read","none") for v in perms.values()):
            return False
        if entry.get("secrets") or entry.get("environment"):
            return False
    return not re.search(r"\bsecrets[.\[]|id-token\s*:\s*write|ACTIONS_ID_TOKEN", text, re.I)


def distribution(hub, rows, rev, settings, sources, deferred):
    """Tie every action to its head, caller and component. Never clear a PR by similarity."""
    groups = []
    selected = defaultdict(list)
    by_name = {r["repo"]: r for r in rows}
    inherited = settings["workflows"]["inheritedReadOnly"]
    for change in analyze(hub, [r for r in rows if r["repo"] != ".github"], rev, rev):
        sites = change.pop("callers")
        component = change["component"]
        decisions = defaultdict(list)
        for site in sites:
            name, file = site.pop("repo"), site["file"]
            row = by_name[name]
            call = {k:v for k,v in site.items() if k != "head"}
            if name in deferred or row["fork"]:
                mode = "observe only"
            elif change["status"] == "unresolved":
                mode = "incomplete"
            elif change.get("symbolic"):
                mode = ("inherited" if component in inherited and file in sources[name] and read_only(sources[name][file])
                        and not DANGER.search(file+" "+component) and
                        read_only(hub.read(rev,component))
                        else "review floating access")
            elif not SHA.fullmatch(site["pin"]):
                mode = "incomplete"
            elif change["status"] == "same-static-inputs":
                mode = "unchanged inputs"
            elif (change["contracts"] or change["review"] or site["caller"]["sensitive"]
                  or row["lock"] or DANGER.search(file+" "+component)
                  or component not in inherited or row["registered"] or row["hosts"]
                  or any(not g.startswith("review Actions") and not g.startswith("review badges")
                         for g in row["gaps"]) or row["ci"] in ("FAILURE","ERROR")):
                mode = "review contract or access"
            else:
                mode = "prepare pin"
                selected[name,file].append(call)
            if mode == "review contract or access" and file in sources[name]:
                selected[name,file].append(call)
            decisions[mode].append(dict(repo=name, head=row["head"], file=file, location=site["location"]))
        groups.append(dict(**change, decisions=dict(decisions)))
    for (name,file), calls in selected.items():
        row = by_name[name]
        try:
            plan = pin_plan(sources[name][file], file, calls, rev)
            plan["review"] = "check contract, permissions, lockfile, release and rollback before use"
            row.setdefault("changes", []).append(plan)
        except (ValueError, KeyError, OSError, subprocess.SubprocessError):
            row["gaps"].append("cannot safely prepare " + file)
    return groups


def provider(rows, read_projects, read_domains):
    """Match both directions. Never assume that names are linked or a preview is live."""
    gaps = []
    try:
        projects = read_projects()
        require(isinstance(projects, list) and projects, "no inventory")
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError):
        return ["production inventory unavailable"]
    by_name = {"tsilva/"+r["repo"]:r for r in rows}
    explicit = defaultdict(list)
    for row in rows:
        if row.get("project"):
            explicit[row["project"]].append(row)
    for project in projects:
        pid = project.get("id")
        if not isinstance(pid,str) or not re.fullmatch("prj_[A-Za-z0-9]+", pid):
            gaps.append("unknown provider identity")
            continue
        link = project.get("link") or {}
        key = str(link.get("org"))+"/"+str(link.get("repo"))
        row = by_name.get(key) if link.get("type") == "github" else None
        claimed = explicit[pid]
        if (len(claimed) > 1 or (link and claimed and row is not claimed[0])
                or (row and row.get("project") and row["project"] != pid)):
            gaps.append("conflicting project binding "+digest(pid)[:10])
            continue
        if not link and claimed:
            row = claimed[0]
        try:
            hosts = sorted(read_domains(pid))
            require(all(domains["domain_valid"](host) for host in hosts), "invalid host")
        except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError):
            gaps.append("domain inventory unavailable for "+digest(pid)[:10])
            continue
        if not hosts:
            continue
        if row is None:
            gaps.append("unmapped domains " + ", ".join(hosts))
            continue
        if "provider" in row:
            row["gaps"].append("multiple projects require review")
            continue
        t = project.get("productionTarget") or {}
        sha = t.get("prebuiltCommit") or ""
        run = str(t.get("prebuiltRun") or "")
        row["provider"] = dict(hosts=hosts, projectHash=digest(pid), deploymentHash=digest(t.get("id")),
                               attempt=t.get("prebuiltRunAttempt"), ready=t.get("readyState")=="READY" and t.get("aliasAssigned") is True,
                               sha=sha if SHA.fullmatch(sha) else None, run=run if run.isdecimal() else None)
        if hosts != row["hosts"]:
            row["findings"].append("reconcile provider and manifest domains")
        # Absent attempt metadata can only be resolved by a successful first
        # run at the exact commit. The host checks it before marking verified.
        if not t.get("id") or not all(v for k,v in row["provider"].items() if k != "attempt"):
            row["gaps"].append("verify prebuilt Actions deployment")
    for row in rows:
        if row.get("hosts") and "provider" not in row:
            row["gaps"].append("no verified provider mapping")
    return gaps


def verify_additions(create, checker=lint):
    for path, text in create.items():
        name = path.removeprefix(".github/workflows/")
        if path == ".gitignore":
            require("/.local/" in text and "/INBOX.md" in text, "missing exclusions")
        elif path == ".github/dependabot.yml":
            doc = parse(text)
            require(doc.get("version") == "2" and doc["updates"] and all(
                u["cooldown"]["default-days"] == "1" for u in doc["updates"]), "invalid cooldown")
        else:
            require(path.startswith(".github/workflows/") and PLAIN.fullmatch(name)
                    and name.endswith(".yml") and checker(text), "unsafe onboarding file")


def collect(hub, rev, active, tagline, bootstrap, deferred=()):
    settings, owner = policy(hub, rev)
    registry = json.loads(hub.read(rev, REGISTRY))
    sources = {}
    def capture(row, raw):
        inspect(row, raw, owner, settings, tagline)
        config = {i["name"]: i["mode"] for i in (raw.get("config") or {}).get("entries", [])}
        if (config.get("workflows",16384) != 16384 or any(
                config.get(n,33188) not in (33188,33261) for n in ("dependabot.yml","dependabot.yaml"))):
            row["gaps"].append("inspect indirect configuration")
        entries = (raw["wf"] or {}).get("entries", [])
        sources[row["repo"]] = {e["name"]: e["object"]["text"] for e in entries
                                if e.get("mode") in (33188,33261) and e.get("type") == "blob"
                                and e.get("object") and not e["object"].get("isTruncated")}
        if any(e["name"] not in sources[row["repo"]] for e in entries):
            row["gaps"].append("inspect indirect workflow file")
        if any("indirect" in gap for gap in row["gaps"]):
            sources[row["repo"]] = {}
        if row["repo"] in deferred or row["fork"] or row["repo"] == ".github":
            return
        if any(x in g for g in row["gaps"] for x in
               ("identity","binding","two Dependabot","unreadable","indirect","unsupported","exceptions","head changed")):
            return
        if row["lock"]:
            return
        try:
            create = bootstrap(row, raw, settings["workflows"]["bootstrapRevision"])
            if row["hosts"] or row["registered"] or row.get("project"):
                row["siteSetup"] = True
                # Delivery callers and identities need the separate site installer.
                create = {k:v for k,v in create.items() if not k.startswith(".github/workflows/")}
            if create:
                verify_additions(create)
                row["additions"] = create
        except (ValueError, OSError, subprocess.SubprocessError):
            row["gaps"].append("review onboarding plan and lint")
    all_rows = list(scan(hub, active, registry, inspect=capture))
    require(len(all_rows)==len(active) and {r["repo"] for r in all_rows}==set(active), "partial enumeration")
    good = []
    for row in all_rows:
        row["id"] = active[row["repo"]]
        if "blocked" in row:
            continue
        if "head changed during read" in row["gaps"]:
            name = row["repo"]
            row.clear()
            row.update(repo=name,
                       blocked="head changed during read")
            row["id"] = active[row["repo"]]
            continue
        good.append(row)
    groups = distribution(hub, good, rev, settings, sources, deferred)
    prs = list(proposals(hub, good))
    # A proposal key includes the caller revision. Do not equate unrelated PRs.
    for row in good:
        if row.get("changes"):
            for c in row["changes"]:
                c["existingPRs"] = sorted({p["number"] for p in row["dependencies"]
                                            if p["file"] == c["file"] and p["currentReference"]})
        row.pop("website", None)
        if row["fork"]:
            row.pop("project", None)
        row["observeOnly"] = row["repo"] in deferred or row["fork"]
        row["onboarding"] = onboarding(row)
        if row.get("changes") or row.get("additions"):
            row["proposal"] = digest([row["id"], row["head"], rev, row.get("changes"), row.get("additions")])
    return dict(schema=1, revision=rev, policy=digest([settings,owner]), repositories=all_rows,
                groups=groups, proposed=prs, standards=settings["production"],
                bootstrapRevision=settings["workflows"]["bootstrapRevision"])


def onboarding(row):
    """Derive setup work from verified remote evidence. Never guess site ownership."""
    if row.get("blocked") or row.get("observeOnly") or row["repo"] == ".github":
        return []
    files = set(row.get("files", []))
    steps = []
    if "README.md" not in files:
        steps.append("supply artwork, tagline and first-use instructions")
    if row.get("private") and row.get("additions"):
        steps.append("keep private application CI off")
    if row.get("hosts") or row.get("registered"):
        if not row.get("registered"):
            steps.append("verify delivery registration or reviewed exception")
        if not row.get("hosts"):
            steps.append("confirm hostname and telemetry expectations")
    elif "vercel.json" in files:
        steps.append("confirm protected site setup and host before delivery")
    return steps
