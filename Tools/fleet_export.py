"""Revalidate a prepared review against the published base and export changes to private scratch."""
from datetime import datetime, timezone
import difflib
import json
import os
import re

from fleet_review import PLAIN, REGISTRY, policy, pin_plan, require, verify_additions
from published_fleet import Hub, gh, query, signals, summarize
from workflow_impact import SHA, digest


def patch_text(row, raw, target, bootstrap, pin):
    """Reconstruct only generated additions and simple single-line pin edits."""
    require(not row["fork"] and not row.get("observeOnly") and row["repo"] != ".github", "excluded")
    base = raw["defaultBranchRef"]["target"]["oid"]
    require(not raw["isArchived"] and not raw["isFork"] and raw["databaseId"] == row["id"]
            and base == row["head"] and SHA.fullmatch(base) and SHA.fullmatch(target)
            and raw["nameWithOwner"] == "tsilva/"+row["repo"] and raw["isPrivate"] == row["private"]
            and raw["defaultBranchRef"]["name"] == row["branch"], "stale repository")
    require(row["proposal"] == digest([row["id"],base,target,row.get("changes"),row.get("additions")]),
            "stale proposal")
    output = []
    if row.get("additions"):
        create = bootstrap(row, raw, pin)
        if row.get("hosts") or row.get("registered") or row.get("siteSetup"):
            create = {k:v for k,v in create.items() if not k.startswith(".github/workflows/")}
        require(create == row["additions"], "setup drift")
        verify_additions(create)
        for file, text in sorted(create.items()):
            output.append("diff --git a/"+file+" b/"+file+"\nnew file mode 100644\n")
            output.extend(difflib.unified_diff([],text.splitlines(True),"/dev/null","b/"+file,n=0))
    entries = {item["name"]:item for item in (raw.get("wf") or {}).get("entries",[])}
    for plan in row.get("changes",[]):
        file = plan["file"]
        name = file.removeprefix(".github/workflows/")
        require(PLAIN.fullmatch(name) and entries[name]["mode"] in (33188,33261), "unsafe path")
        source = entries[name]["object"]["text"]
        edits = plan["edits"]
        # Groups can list components in a different order than the caller's jobs.
        available = {c["location"]:c for c in row["calls"] if c["file"] == name}
        locations = [edit["location"] for edit in edits]
        require(len(set(locations)) == len(locations) and set(locations) <= available.keys(),
                "duplicate or unknown pin location")
        selected = [available[location] for location in locations]
        actual = pin_plan(source,name,selected,target)
        require(all(plan[k]==v for k,v in actual.items()), "pin proposal changed")
        result = source
        for edit in edits:
            result = result.replace(edit["old"],edit["new"],1)
        diff = list(difflib.unified_diff(source.splitlines(True),result.splitlines(True),
                                         "a/"+file,"b/"+file,n=0))
        for line in diff[2:]:
            if line.startswith(("+","-")):
                require(re.fullmatch(r'''[+-]\s*(?:-\s*)?uses:\s*["']?tsilva/\.github/[a-zA-Z0-9._/-]+@[0-9a-f]{40}["']?\s*''', line)
                        and line.endswith("\n"), "review nonstandard or annotated pin in place")
        output.append("diff --git a/"+file+" b/"+file+"\n")
        output.extend(diff)
    require(output, "nothing to export")
    return "".join(output)


def export(store, name, bootstrap, root):
    require(PLAIN.fullmatch(name) and name not in (".",".."), "invalid repository")
    data = store.read("state.json")
    require(store.read("health.json").get("status") in ("review","discovery"),"incomplete review")
    age = (datetime.now(timezone.utc)-datetime.fromisoformat(data["checked"])).total_seconds()
    require(0 <= age < 86400, "refresh stale report")
    row, = [r for r in data["repositories"] if r["repo"] == name]
    require(not row.get("blocked") and row.get("proposal"), "no proposal")
    require(signals({name:row["id"]})[name] == data.get("signals",{}).get(name),
            "repository or open PR changed, refresh review")
    target = data["revision"]
    hub = Hub(store.path/"hub.git")
    require(hub.git("rev-parse","refs/heads/main").decode().strip()==target,"refresh baseline")
    remote = json.loads(gh("repos/tsilva/.github/branches/main"))
    require(remote["protected"] and remote["commit"]["sha"]==target, "refresh baseline")
    settings,_ = policy(hub,target)
    raw, = query([(name,row["head"])])
    require(not os.path.lexists(root/".archived"/name) and not (root/name).is_symlink()
            and not (root/name/".git").is_file() and not (root/name/".git").is_symlink()
            and not (root/name/".git/commondir").exists(), "review archive status")
    current = summarize(hub,json.loads(hub.read(target,REGISTRY)),name,row["head"],raw)
    require(current["calls"] == row["calls"] and current["workflows"] == row["workflows"], "stale caller")
    return patch_text(row,raw,target,bootstrap,settings["workflows"]["bootstrapRevision"])
