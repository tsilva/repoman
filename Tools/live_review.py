"""Explicit host launcher for RepoMan. No background work, writes or credential fallback."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, time, timedelta, timezone
from hashlib import sha256
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
from time import monotonic, sleep
from zoneinfo import ZoneInfo

HOME = Path.home()
BASE = HOME / "Library/Application Support/RepoMan/Maintenance"
GA = HOME / ".config/infisical/ga4-reporting"
SENTRY = HOME / ".config/infisical/sentry-mcp"
RUNBOX = HOME / ".local/bin/runbox"
CLI = Path(__file__).resolve().parents[1] / ".build/debug/repoman"
FAILURES = (OSError, ValueError, KeyError, TypeError, IndexError, AttributeError, subprocess.SubprocessError)


HOST_FAILURES = FAILURES + (ImportError,)


def require(ok):
    if not ok:
        raise ValueError("unverified reader data")


def stamp(dt=None):
    return (dt or datetime.now(timezone.utc)).astimezone(timezone.utc).isoformat(timespec="seconds")


def runtime():
    """Import only the existing private, content-addressed host helpers. Never start the cycle."""
    agent = HOME / "Library/LaunchAgents/com.tsilva.repoman.maintenance.plist"
    path = Path(plistlib.loads(agent.read_bytes())["ProgramArguments"][-1])
    root = path.parent
    require(path.name == "cycle.py" and root.parent == BASE / "releases" and root.resolve() == root
            and root.stat().st_uid == os.getuid() and not root.stat().st_mode & 0o077)
    files = {f.name: sha256(f.read_bytes()).hexdigest() for f in root.glob("*.py") if not f.is_symlink()}
    require(sha256(json.dumps(files, sort_keys=True).encode()).hexdigest() == root.name)
    sys.path.insert(0, str(root))
    import cycle
    import published_fleet
    cycle.safe_env()
    cycle.published = published_fleet
    return cycle


def target_key(t):
    return t["id"], t["repo"], t["host"], t["release"], t["service"]


def verified(targets, host, state):
    host.identity()
    active, _ = host.current_members()
    eligible, _ = host.candidates(active, host.ROOT)
    rows = {r["id"]: r for r in state["repositories"]}
    projects = [p for p in host.projects() if host.project_allowed(p, active)]
    domains = json.loads((BASE / "state/domains.json").read_bytes())
    accepted = {}
    for t in targets:
        rid, name = t["id"], t["repo"]
        if (host.excluded(name, rid) or eligible.get(name) != rid
                or any(host.excluded(label) for label in t["host"].split("."))):
            continue
        row = rows[rid]
        if row["repo"] != name or row.get("blocked") or row.get("observeOnly"):
            continue
        d = row["provider"]
        found = [p for p in projects if host.published.digest(p["id"]) == d["projectHash"]]
        if len(found) != 1:
            continue
        p = found[0]
        link, live = p.get("link"), p.get("productionTarget") or {}
        if link:
            if (link.get("type"), link.get("org"), link.get("repo"), link.get("repoId", rid)) != (
                    "github", "tsilva", name, rid):
                continue
        # The state writer removes manifest project IDs. Match the signed-off
        # project hash and the domain record bound to the exact link and build.
        record = domains.get(host.observation_key(p), {})
        if record.get("checked") != d.get("domainsChecked") or t["host"] not in record.get("hosts", []):
            continue
        if (live.get("id") and host.published.digest(live["id"]) == d["deploymentHash"]
                and live.get("readyState") == "READY" and live.get("aliasAssigned") is True
                and live.get("prebuiltCommit") == t["release"] == d["sha"]
                and str(live.get("prebuiltRun")) == d["run"]
                and live.get("prebuiltRunAttempt") == d.get("attempt")
                and t["host"] in d["hosts"] and t["host"] in row["hosts"]
                and row["telemetry"][t["host"]].get(t["service"]) == "required"):
            accepted[target_key(t)] = p["id"]
    return accepted


def read(route, profile, args, data=None):
    result = subprocess.run([RUNBOX, "--repo", route, "--profile", profile, "run", "--", *args],
                            input=json.dumps(data).encode() if data is not None else b"",
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=55, check=True)
    require(len(result.stdout) <= 1_000_000)
    return json.loads(result.stdout)


def local_bindings():
    """Read operator-reviewed metadata only. Never accept reader commands from this file."""
    path = BASE.parent / "telemetry-bindings.json"
    if not path.exists():
        return {}
    require(path.resolve() == path and path.is_file() and path.stat().st_uid == os.getuid()
            and not path.stat().st_mode & 0o077 and path.stat().st_size <= 100_000)
    data = json.loads(path.read_bytes())
    require(data["schema"] == 1 and isinstance(data["repositories"], dict))
    return data["repositories"]


def local_route(bindings, target, project):
    entry = bindings.get(str(target["id"]), {})
    if (not isinstance(entry, dict) or entry.get("githubRepositoryId") != target["id"]
            or entry.get("repository") != "tsilva/" + target["repo"]
            or entry.get("vercelProjectId") != project
            or entry.get("productionDomains") != [target["host"]]):
        return {}
    return entry


def ga_routes():
    props = json.loads((GA / "properties.json").read_text())
    routes = {}
    for profile in ("historical", "historical-2"):
        path = HOME / ".config/runvault/ga4-reporting" / profile / "policy.json"
        for pid in json.loads(path.read_text())["route"]["property_ids"]:
            if pid in props and re.fullmatch(r"[0-9]+", pid):
                routes.setdefault(props[pid], []).append((profile, pid))
    local = BASE.parent / "analytics.json"
    if local.exists():
        for entry in json.loads(local.read_text())["repositories"].values():
            for hostname in entry["hostnames"]:
                choices = routes.get(hostname, [])
                if any(pid != entry["propertyId"] for _, pid in choices):
                    routes[hostname] = []
    return routes


def ga_choices(routes, hostname, entry):
    direct = routes.get(hostname)
    alias = entry.get("historicalLabel")
    if alias is None:
        return direct or []
    expected = entry.get("propertyId")
    options = routes.get(alias, direct or []) if isinstance(alias, str) else []
    if len(options) != 1 or options[0][1] != expected:
        return []
    if direct is not None and direct != options:
        return []
    local = BASE.parent / "analytics.json"
    if local.exists():
        for item in json.loads(local.read_text())["repositories"].values():
            if hostname in item["hostnames"] and item["propertyId"] != expected:
                return []
    return options


def views(target, route, now):
    tz = ZoneInfo("Europe/Lisbon")
    end = datetime.combine(now.astimezone(tz).date(), time.min, tz)
    start = end - timedelta(days=7)
    body = {"dateRanges": [{"startDate": start.date().isoformat(),
                            "endDate": (end.date() - timedelta(days=1)).isoformat()}],
            "metrics": [{"name": "screenPageViews"}], "limit": 1,
            "dimensionFilter": {"filter": {"fieldName": "hostName", "stringFilter": {
                "matchType": "EXACT", "value": target["host"], "caseSensitive": True}}}}
    profile, pid = route
    data = read(GA, profile, ["python", "report.py", "--request-json", pid], body)
    meta = data["metadata"]
    if (meta.get("subjectToThresholding") or meta.get("dataLossFromOtherRow")
            or meta.get("samplingMetadatas") or meta.get("timeZone") != tz.key):
        return dict(gap="partial")
    rows = data.get("rows", [])
    require(data.get("kind") == "analyticsData#runReport" and
            (data["metricHeaders"] == [{"name": "screenPageViews", "type": "TYPE_INTEGER"}]
             or (rows == [] and data["metricHeaders"] == [{"name": "screenPageViews"}]))
            and not any(data.get(k) for k in ("dimensionHeaders", "totals", "minimums", "maximums"))
            and not meta.get("schemaRestrictionResponse"))
    require(isinstance(rows, list) and type(data.get("rowCount", 0)) is int
            and data.get("rowCount", 0) == len(rows) <= 1)
    count = "0"
    if rows:
        require(not rows[0].get("dimensionValues") and len(rows[0]["metricValues"]) == 1)
        count = rows[0]["metricValues"][0]["value"]
    require(re.fullmatch(r"[0-9]{1,15}", count))
    return dict(count=int(count), start=stamp(start), end=stamp(end))


def mcp(name, args):
    data = read(SENTRY, "mcp", ["sentry-mcp", "call"], dict(name=name, arguments=args))
    require(not data.get("error") and not data["result"].get("isError"))
    return data["result"]["structuredContent"]


def errors(target, destination):
    query = "environment:production release:" + target["release"]
    data = mcp("search_errors", dict(organizationSlug=destination[0], projectSlug=destination[1],
                                     query=query, fields=["count()"], period="7d", limit=1, fresh=True))
    search = data["executedSearch"]
    require(data["resultType"] == "aggregates" and not data.get("notes")
            and search["query"] == query and search["fields"] == ["count()"]
            and search["timeRange"]["statsPeriod"] == "7d" and len(data["results"]) == 1)
    count = data["results"][0]["values"]["count()"]
    require(type(count) is int and 0 <= count < 10**15)
    return dict(count=count)


def sentry_routes(state):
    result = read(SENTRY, "mcp", ["sentry-mcp", "check"])
    require(result["ok"] is True and result["read_only"] is True)
    orgs = mcp("find_organizations", {})
    require(orgs["hasMore"] is False and len(orgs["organizations"]) == 1)
    org = orgs["organizations"][0]["slug"]
    require(org == "tsilva" and re.fullmatch("[a-f0-9]{40}", state["revision"]))
    registry = subprocess.check_output(["/usr/bin/git", "--git-dir", BASE / "state/hub.git", "show",
        state["revision"] + ":.github/actions/production-delivery/sentry-projects.json"],
        timeout=10, stderr=subprocess.DEVNULL)
    return org, json.loads(registry)


def collect(plan, host):
    targets = plan["targets"]
    if not targets:
        return None
    def gap(t, reason):
        return dict(target=t, observed=stamp(), gap=reason)
    try:
        state = json.loads((BASE / "state/state.json").read_bytes())
        require(state["snapshot"] == plan["snapshot"])
        projects = verified(targets, host, state)
    except FAILURES:
        return [gap(t, "inventory") for t in targets]
    readings, queues = [], {}
    try:
        bindings = local_bindings()
    except FAILURES:
        bindings = {}
    routes = {}
    registry = None
    now = datetime.now(timezone.utc)
    for t in targets:
        project = projects.get(target_key(t))
        if not project:
            readings.append(gap(t, "deployment"))
            continue
        local = local_route(bindings, t, project)
        if t["service"] == "ga4":
            if "ga4" not in routes:
                try:
                    routes["ga4"] = ga_routes()
                except FAILURES:
                    routes["ga4"] = None
            if routes["ga4"] is None:
                readings.append(gap(t, "reader"))
                continue
            try:
                opts = ga_choices(routes["ga4"], t["host"], local)
            except FAILURES:
                opts = []
            if len(opts) != 1:
                readings.append(gap(t, "mapping"))
                continue
            queues.setdefault(opts[0][0], []).append((t, opts[0]))
        elif t["service"] == "sentry":
            if registry is None:
                try:
                    org, registry = sentry_routes(state)
                except FAILURES:
                    registry = {}
            # Never override an existing shared registration or a failed contract check.
            entry = registry.get(str(t["id"]), local)
            if not registry:
                readings.append(gap(t, "contract"))
            elif (entry.get("githubRepositoryId") != t["id"] or entry.get("repository") != "tsilva/" + t["repo"]
                  or t["host"] not in entry.get("productionDomains", [])
                  or project != entry.get("vercelProjectId")
                  or not re.fullmatch("[a-z0-9_-]+", entry.get("sentryProject", ""))):
                readings.append(gap(t, "mapping"))
            else:
                queues.setdefault("sentry", []).append((t, (org, entry["sentryProject"])))

    def batch(entries):
        result = []
        blocked = False
        next_search = 0.0
        for t, route in entries:
            if blocked:
                result.append(gap(t, "reader"))
                continue
            try:
                if t["service"] == "sentry":
                    # Every isolated MCP request includes its own handshake and catalog check.
                    delay = next_search - monotonic()
                    if delay > 0:
                        sleep(delay)
                    next_search = monotonic() + 8
                    values = errors(t, route)
                else:
                    values = views(t, route, now)
                result.append(dict(target=t, observed=stamp(), **values))
            except (OSError, subprocess.SubprocessError):
                blocked = True
                result.append(gap(t, "reader"))
            except FAILURES:
                result.append(gap(t, "response"))
        return result

    with ThreadPoolExecutor(max_workers=2) as pool:
        for batch_result in pool.map(batch, queues.values()):
            readings.extend(batch_result)
    return sorted(readings, key=lambda x: (x["target"]["host"], x["target"]["service"]))


def compare_pull(key, repo, pull):
    """Compare Git trees on the same live read. Never grant a write or an approval."""
    gap = dict(key=key, status="changed")
    try:
        branch = repo["defaultBranchRef"]
        base = branch["target"]
        files = pull["files"]
        head, = pull["commits"]["nodes"]
        head = head["commit"]
        if not (repo["databaseId"] == key["id"] and not repo["isArchived"] and not repo["isFork"]
                and repo["nameWithOwner"] == "tsilva/" + key["repo"] and repo["isPrivate"] is key["isPrivate"]
                and branch["name"] == pull["baseRefName"] == key["branch"] and base["oid"] == key["revision"]
                and pull["state"] == "OPEN" and pull["number"] == key["number"] and not pull["isDraft"]
                and pull["author"]["__typename"] == "Bot" and pull["author"]["login"] in ("dependabot", "dependabot[bot]")
                and pull["headRepository"]["databaseId"] == key["id"]
                and pull["headRefOid"] == head["oid"] == key["head"] and pull["baseRefOid"] == key["base"]
                and not files["pageInfo"]["hasNextPage"] and files["nodes"]
                and sha256(json.dumps(sorted(f["path"] for f in files["nodes"])).encode()).hexdigest() == key["files"]):
            return gap
        trees = [commit["tree"]["oid"] for commit in (base, head)]
        if not all(re.fullmatch("[0-9a-f]{40}", oid) for oid in trees):
            return gap
        checks = [(commit.get("statusCheckRollup") or {}).get("state") for commit in (base, head)]
        return dict(key=key, status="current", baseTree=trees[0], headTree=trees[1],
                    checks="SUCCESS" if checks == ["SUCCESS", "SUCCESS"] else "review")
    except (KeyError, TypeError, ValueError):
        return gap


def reconcile(plan, host):
    """Existing maintenance GitHub reader. Query metadata only, never raw diffs or logs."""
    observed = stamp()
    host.identity()
    active, _ = host.current_members()
    eligible, _ = host.candidates(active, host.ROOT)
    keys = [k for k in plan["pulls"] if not host.excluded(k["repo"], k["id"])
            and eligible.get(k["repo"]) == k["id"] and re.fullmatch(r"[a-zA-Z0-9_.-]+", k["repo"])
            and type(k["number"]) is int and k["number"] > 0]
    results = []
    for start in range(0, len(keys), 12):
        batch = keys[start:start+12]
        fields = []
        for i, k in enumerate(batch):
            fields.append('r%d:repository(owner:"tsilva",name:"%s"){' % (i, k["repo"]) + """
              databaseId nameWithOwner isArchived isFork isPrivate
              defaultBranchRef{name target{oid ... on Commit{tree{oid} statusCheckRollup{state}}}}
              pullRequest(number:%d){number state isDraft author{__typename login} headRepository{databaseId}
                headRefOid baseRefOid baseRefName files(first:30){pageInfo{hasNextPage} nodes{path}}
                commits(last:1){nodes{commit{oid tree{oid} statusCheckRollup{state}}}}}
            }""" % k["number"])
        response = json.loads(host.published.gh("graphql", "-f", "query=query{"+" ".join(fields)+"}"))
        require(not response.get("errors"))
        for i, k in enumerate(batch):
            repo = response["data"]["r"+str(i)] or {}
            results.append(compare_pull(k, repo, repo.get("pullRequest")))
    return dict(snapshot=plan["snapshot"], observed=observed, results=results)


def hosting(data, providers):
    """Select only purpose-built account profiles. Keep caller-supplied evidence distinct."""
    for vendor in ("cloudflare", "neon"):
        if providers and vendor not in providers:
            continue
        if any(row.get("provider") == vendor and not row.get("repo")
               for key in ("usage", "charges") for row in data.get(key, [])):
            continue
        route = HOME / ".config/infisical" / ("repoman-" + vendor + "-usage")
        if not (route / ".runbox.yaml").is_file():
            continue
        try:
            result = read(route, "usage", ["python", "usage.py"])
            require(result.get("schema") == 1 and set(result) <= {"schema", "usage", "charges"})
            for key in ("usage", "charges"):
                require(isinstance(result.get(key, []), list))
                for row in result.get(key, []):
                    require(row["provider"] == vendor and "repo" not in row)
            for key in ("usage", "charges"):
                if result.get(key):
                    data.setdefault(key, []).extend(result[key])
        except FAILURES:
            print(vendor + " usage reader unavailable. Check the approved route.", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("mode", choices=["health", "telemetry", "costs", "all"])
    for key in ("repo", "host", "exclude", "provider"):
        parser.add_argument("--" + key, action="append", default=[])
    parser.add_argument("--format", choices=["json", "text"], default="json")
    parser.add_argument("--evidence", choices=["-"], help="additional approved aggregates on stdin")
    args = parser.parse_args()
    cmd = [CLI, "review", args.mode]
    args.exclude = sorted(set(["scummbench", *(x.lower() for x in args.exclude)]))
    for key in ("repo", "host", "exclude", "provider"):
        for value in getattr(args, key):
            cmd.extend(["--" + key, value])
    data = {"schema": 1}
    if args.evidence:
        raw = sys.stdin.buffer.read(4_000_001)
        require(len(raw) <= 4_000_000)
        data = json.loads(raw)
        require(data.get("schema") == 1 and set(data) <= {"schema", "usage", "sites", "charges"})
    req = subprocess.run([*cmd, "--format", "requests"], capture_output=True, timeout=30, check=True)
    if args.mode in ("costs", "all"):
        hosting(data, {v.lower() for v in args.provider})
    plan = json.loads(req.stdout)
    if args.mode in ("health", "all") and plan.get("pulls"):
        require(plan["schema"] == 1 and plan["snapshot"])
        try:
            data["reconciliation"] = reconcile(plan, runtime())
        except HOST_FAILURES:
            data["reconciliation"] = dict(snapshot=plan["snapshot"], observed=stamp(), results=[])
            print("Live PR verification unavailable. Refresh the authorized inventory.", file=sys.stderr)
    if args.mode in ("telemetry", "all"):
        require(plan["schema"] == 1)
        if plan["targets"]:
            try:
                results = collect(plan, runtime())
            except HOST_FAILURES:
                results = [dict(target=t, observed=stamp(), gap="inventory") for t in plan["targets"]]
            data["live"] = dict(snapshot=plan["snapshot"], readings=results)
    return subprocess.run([*cmd, "--format", args.format, "--evidence", "-"],
                          input=json.dumps(data).encode(), timeout=30).returncode


if __name__ == "__main__":
    try:
        sys.exit(main())
    except HOST_FAILURES:
        print("Review input or host runtime unavailable. Check the trusted CLI and local snapshot.", file=sys.stderr)
        sys.exit(2)
