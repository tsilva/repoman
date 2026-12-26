"""Inventory published workflow callers at immutable default-branch revisions using gh."""
import argparse
from collections import defaultdict
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import subprocess
import sys

import yaml

from workflow_impact import Hub, SHA, analyze, digest, parse, references

FIELDS = {"manifest": ".repoman.json", "dep": ".github/dependabot.yml",
          "dep2": ".github/dependabot.yaml", "result": ".github/release-result.json",
          "readme": "README.md"}



def gh(*args):
    return subprocess.check_output(["gh", "api", *args], timeout=90, stderr=subprocess.DEVNULL)


def inventory():
    rows = json.loads(gh("--paginate", "--slurp", "user/repos?affiliation=owner&per_page=100"))
    active = {}
    archived = 0
    for page in rows:
        for repo in page:
            if repo["owner"]["login"] != "tsilva":
                continue
            if repo["archived"]:
                archived += 1
                continue
            active[repo["name"]] = repo["id"]
    if not active:
        raise ValueError("empty inventory")
    return active, archived


def query(items):
    requests = []
    for i, (name, sha) in enumerate(items):
        if not re.fullmatch(r"[\w.-]+", name):
            raise ValueError("invalid name")
        header = 'r%d:repository(owner:"tsilva",name:"%s"){databaseId nameWithOwner isArchived ' % (i, name)
        if not sha:
            fields = 'defaultBranchRef{name target{oid}}'
        else:
            if not SHA.fullmatch(sha):
                raise ValueError("invalid SHA")
            fields = """isPrivate isFork homepageUrl description defaultBranchRef{name target{oid ... on Commit {statusCheckRollup{state}}}}
                pullRequests(states:OPEN,first:50){pageInfo{hasNextPage}
                nodes{number author{login} baseRefOid headRefOid
                files(first:30){pageInfo{hasNextPage} nodes{path}}
                commits(first:1){nodes{commit{parents(first:1){nodes{oid}}}}}}}"""
            for key, path in FIELDS.items():
                fields += ' %s:object(expression:"%s:%s"){... on Blob{text isTruncated}}' % (key, sha, path)
            fields += ' wf:object(expression:"%s:.github/workflows"){... on Tree{entries{name mode type object{... on Blob{text isTruncated}}}}}' % sha
            fields += ' config:object(expression:"%s:.github"){... on Tree{entries{name mode}}}' % sha
            fields += ' root:object(expression:"%s:"){... on Tree{entries{name mode}}}' % sha
        requests.append(header + fields + "}")
    data = json.loads(gh("graphql", "-f", "query=query{" + " ".join(requests) + "}"))["data"]
    return [data[f"r{i}"] for i in range(len(items))]


def summarize(hub, registry, name, sha, row):
    gaps = []
    root = {item["name"] for item in row["root"]["entries"]}
    def blob(obj, label):
        if obj is None:
            return ""
        if obj.get("isTruncated", True) or obj.get("text") is None:
            gaps.append("unreadable " + label)
            return ""
        return obj["text"]
    files = {f["name"]: blob(f["object"], f["name"]) for f in (row["wf"] or {}).get("entries", [])
             if f["name"].endswith((".yaml", ".yml", ".lock"))}
    calls, unresolved = references(files, hub.prefix)
    gaps.extend(unresolved)
    if row["defaultBranchRef"]["target"]["oid"] != sha:
        gaps.append("head changed during read")
    docs = {k: blob(row[k], v) for k, v in FIELDS.items()}
    manifest = json.loads(docs["manifest"] or "{}")
    hosts = sorted(manifest.get("websites", {}))
    registration = registry.get(str(row["databaseId"]), {})
    if registration and registration["repository"] != row["nameWithOwner"]:
        gaps.append("registry identity mismatch")
        registration = {}
    domains = registration.get("productionDomains", [])
    if registration and manifest.get("vercel-project-id", registration["vercelProjectId"]) != registration["vercelProjectId"]:
        gaps.append("project binding mismatch")
    updates = []
    if row["dep"] and row["dep2"]:
        gaps.append("two Dependabot configs")
    if docs["dep"] or docs["dep2"]:
        for update in parse(docs["dep"] or docs["dep2"])["updates"]:
            updates.append([update["package-ecosystem"], update.get("cooldown", {}).get("default-days")])
    proposals = []
    prs = row["pullRequests"]
    if prs["pageInfo"]["hasNextPage"]:
        gaps.append("more than 50 open PRs")
    readme = docs["readme"]
    pos = readme.find("<!-- repo-tagline:start -->")
    return dict(repo=name, id=row["databaseId"], head=sha, branch=row["defaultBranchRef"]["name"],
                private=row["isPrivate"], fork=row["isFork"], workflows=sorted(files), calls=calls,
                lock=digest(files["actions.lock"]) if "actions.lock" in files else None,
                updates=updates, registered=domains, hosts=hosts, descriptor=bool(row["result"]),
                website=row["homepageUrl"], dependencies=proposals, gaps=gaps,
                header=dict(tagline=pos >= 0, image=pos >= 0 and "<img" in readme[:pos],
                            badge=pos >= 0 and bool(re.search(r"badge\.svg|shields\.io|badgen\.net", readme[pos:pos+2500]))),
                files=sorted(root.intersection({"LICENSE", ".gitignore", "README.md", ".repoman.json",
                     "pyproject.toml", "package.json", "uv.lock", "pnpm-lock.yaml", "package-lock.json",
                     "vercel.json", ".runbox.yaml", "logo.png", "logo.svg"})))


def compare_proposals(hub, repo, prs):
    """Use actual changed workflow files at the first parent and PR head, never infer from titles."""
    if not prs:
        return
    name = repo["repo"]
    queries = {}
    selected = []
    for pr in prs:
        files = pr["files"]
        if files["pageInfo"]["hasNextPage"]:
            repo["gaps"].append("large PR #" + str(pr["number"]))
        for file in files["nodes"]:
            path = file["path"]
            if not re.fullmatch(r"\.github/workflows/[^/]+\.ya?ml", path):
                continue
            parent = pr["commits"]["nodes"][0]["commit"]["parents"]["nodes"][0]["oid"]
            keys = []
            for rev in (parent, pr["headRefOid"]):
                if not SHA.fullmatch(rev):
                    raise ValueError("invalid PR commit")
                keys.append(queries.setdefault(rev + ":" + path, "r" + str(len(queries))))
            selected.append((pr, path, parent, keys))
    data = {}
    items = list(queries.items())
    for i in range(0, len(items), 40):
        fields = " ".join(key + ":object(expression:" + json.dumps(spec) +
                          "){... on Blob{text isTruncated}}" for spec, key in items[i:i+40])
        query_text = 'query{repository(owner:"tsilva",name:"' + name + '"){' + fields + '}}'
        data.update(json.loads(gh("graphql", "-f", "query=" + query_text))["data"]["repository"])
    for pr, path, parent, keys in selected:
        label = "PR #" + str(pr["number"]) + " " + path
        before, after = [], []
        for key, refs in zip(keys, (before, after)):
            obj = data[key]
            if not obj or obj.get("isTruncated", True) or obj.get("text") is None:
                repo["gaps"].append(label + " missing base or head")
                break
            calls, gaps = references({path: obj["text"]}, hub.prefix)
            if gaps:
                repo["gaps"].append(label + " inspect caller dependencies")
            refs.extend(calls)
        else:
            old = {(c["location"], c["component"]): c for c in before}
            new = {(c["location"], c["component"]): c for c in after}
            if old.keys() != new.keys():
                repo["gaps"].append(label + " changed call structure")
            for loc, component in sorted(old.keys() & new.keys()):
                a, b = old[loc, component], new[loc, component]
                if a["pin"] == b["pin"]:
                    continue
                repo["dependencies"].append(dict(number=pr["number"], head=pr["headRefOid"],
                    base=pr["baseRefOid"], parent=parent, file=path, location=loc, component=component,
                    old=a["pin"], target=b["pin"], source=b["source"], callerChanged=a["caller"] != b["caller"],
                    currentReference=any(c["component"] == component and c["pin"] == a["pin"] and
                                         c["file"] == path.split("/")[-1] and c["location"] == loc
                                         for c in repo["calls"])))


def scan(hub, active, registry, inspect=None):
    for start in range(0, len(active), 6):
        names = list(active)[start:start+6]
        try:
            heads = query([(name, None) for name in names])
            pairs = [(name, r["defaultBranchRef"]["target"]["oid"]) for name, r in zip(names, heads)
                     if r and r["defaultBranchRef"] and not r["isArchived"] and r["databaseId"] == active[name]]
            rows = query(pairs) if pairs else []
        except (ValueError, KeyError, TypeError, subprocess.SubprocessError):
            for name in names:
                yield dict(repo=name, blocked="inventory read failed")
            continue
        for name in set(names) - {n for n, _ in pairs}:
            yield dict(repo=name, blocked="missing head or changed identity")
        for (name, sha), row in zip(pairs, rows):
            try:
                if row["isArchived"] or row["nameWithOwner"] != "tsilva/" + name or row["databaseId"] != active[name]:
                    raise ValueError("identity changed")
                result = summarize(hub, registry, name, sha, row)
                bots = [p for p in row["pullRequests"]["nodes"] if
                        (p["author"] or {}).get("login") in ("dependabot", "dependabot[bot]")]
                result["dependabot"] = [
                    dict(number=p["number"], head=p["headRefOid"], base=p["baseRefOid"],
                         files=digest(sorted(f["path"] for f in p["files"]["nodes"])),
                         truncated=p["files"]["pageInfo"]["hasNextPage"]) for p in bots]
                try:
                    compare_proposals(hub, result, bots)
                except (ValueError, KeyError, TypeError, IndexError, subprocess.SubprocessError):
                    result["gaps"].append("PR evidence unavailable")
                result["gaps"] = list(dict.fromkeys(result["gaps"]))
                if inspect is not None:
                    inspect(result, row)
                yield result
            except (ValueError, AttributeError, KeyError, TypeError, RecursionError, yaml.YAMLError):
                yield dict(repo=name, blocked="unverified metadata or malformed file")


def proposals(hub, repos):
    groups = defaultdict(list)
    for repo in repos:
        for pr in repo["dependencies"]:
            groups[pr["old"], pr["target"], pr["component"]].append(dict(repo=repo["repo"], **pr))
    for (old, target, path), prs in sorted(groups.items()):
        yield dict(**hub.compare(path, old, target), proposals=prs)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--hub", type=Path, required=True)
    parser.add_argument("--target", required=True)
    parser.add_argument("--mandatory", action="append", default=[], metavar="COMPONENT")
    args = parser.parse_args()
    hub = Hub(args.hub)
    hub.tree(args.target)
    active, archived = inventory()
    meta = query([(".github", None)])[0]
    if meta["isArchived"] or meta["databaseId"] != active[".github"] or meta["defaultBranchRef"]["name"] != "main":
        raise ValueError("hub identity")
    current = meta["defaultBranchRef"]["target"]["oid"]
    registry = json.loads(hub.read(current, ".github/actions/production-delivery/vercel-fleet.json"))
    rows = list(scan(hub, active, registry))
    repos = [r for r in rows if "blocked" not in r]
    external = [r for r in repos if r["repo"] != ".github"]
    groups = list(analyze(hub, external, args.target, current, args.mandatory))
    prs = list(proposals(hub, repos))
    print(json.dumps(dict(schema=1, checked=datetime.now(timezone.utc).isoformat(),
                          checker=digest([Path(__file__).read_text(), Path(__file__).with_name("workflow_impact.py").read_text()]),
                          archived=archived, current=current, target=args.target, repositories=rows,
                          groups=groups, proposed=prs), indent=2))
    if len(repos) != len(active) or any(r["gaps"] for r in repos) or any(
            g["status"] == "unresolved" for g in groups + prs):
        return 3
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, KeyError, ValueError, subprocess.SubprocessError):
        sys.exit("Cannot read verified GitHub inventory or hub revisions. No alternate credentials attempted.")


def pull_signals(row):
    """Include just enough exact-head evidence for the offline review. Never ingest PR text."""
    prs = row["pullRequests"]
    nodes = prs.get("nodes", [])
    ref = row.get("defaultBranchRef")
    if not ref or len(nodes) != prs.get("totalCount"):
        return None
    base = ref["target"]
    results = []
    for pr in nodes:
        author = pr.get("author") or {}
        if author.get("__typename") != "Bot" or author.get("login") not in ("dependabot", "dependabot[bot]"):
            continue
        if (pr["isDraft"] or pr["baseRefName"] != ref["name"]
                or (pr["headRepository"] or {}).get("databaseId") != row["databaseId"]
                or len(pr["commits"]["nodes"]) != 1):
            continue
        head = pr["commits"]["nodes"][0]["commit"]
        if head["oid"] != pr["headRefOid"]:
            continue
        states = [(c.get("statusCheckRollup") or {}).get("state") for c in (base, head)]
        results.append(dict(number=pr["number"], head=head["oid"], base=pr["baseRefOid"],
                            baseTree=base["tree"]["oid"], headTree=head["tree"]["oid"],
                            checks="SUCCESS" if states == ["SUCCESS", "SUCCESS"] else "review"))
    return sorted(results, key=lambda x: x["number"])


def signals(active):
    """Cheap polling inputs only. Never grant publication authority from this result."""
    result = {}
    names = sorted(active)
    for start in range(0, len(names), 15):
        batch = names[start:start+15]
        fields = []
        for i, name in enumerate(batch):
            if not re.fullmatch(r"[a-zA-Z0-9_.-]+", name):
                raise ValueError("invalid name")
            fields.append('r%d:repository(owner:"tsilva",name:"%s"){' % (i, name) + """
                databaseId nameWithOwner isArchived isPrivate homepageUrl description
                defaultBranchRef{name target{oid ... on Commit{tree{oid} statusCheckRollup{state}}}}
                pullRequests(states:OPEN,first:50){totalCount nodes{number headRefOid baseRefName baseRefOid
                    author{__typename login} isDraft headRepository{databaseId}
                    commits(last:1){nodes{commit{oid tree{oid} statusCheckRollup{state}}}}}}
            }""")
        data = json.loads(gh("graphql", "-f", "query=query{"+" ".join(fields)+"}"))["data"]
        for i, name in enumerate(batch):
            row = data["r"+str(i)]
            if (not row or row["databaseId"] != active[name] or row["isArchived"]
                    or row["nameWithOwner"] != "tsilva/"+name):
                raise ValueError("changed repository identity")
            # Persist no descriptions, URLs or branch payloads.
            ref = row["defaultBranchRef"]
            result[name] = dict(head=ref["target"]["oid"] if ref else None, stamp=digest(row),
                                pulls=pull_signals(row))
    return result
