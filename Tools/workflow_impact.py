"""Read-only static comparison of shared GitHub Actions revisions (Python 3.11+, PyYAML)."""
import argparse
from collections import defaultdict
from functools import lru_cache
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

import yaml


SHA = re.compile(r"[0-9a-f]{40}")
PATH = re.compile(r"[a-zA-Z0-9._/-]+")
LOCK = ".github/workflows/actions.lock"


class Loader(yaml.BaseLoader):
    """Keep 'on' and all values literal. Reject duplicate keys and aliases."""

    def compose_node(self, parent, index):
        if self.check_event(yaml.AliasEvent):
            raise ValueError("alias")
        return super().compose_node(parent, index)

    def construct_mapping(self, node, deep=False):
        result = super().construct_mapping(node, deep)
        if len(result) != len(node.value) or "<<" in result:
            raise ValueError("ambiguous mapping")
        return result


def parse(text):
    doc = yaml.load(text, Loader=Loader)
    if not isinstance(doc, dict):
        raise ValueError("expected mapping")
    return doc


def digest(obj):
    return hashlib.sha256(json.dumps(obj, sort_keys=True).encode()).hexdigest()


def calls(doc):
    """Yield the actual uses fields, never strings in comments or shell blocks."""
    if "jobs" in doc:
        jobs = doc["jobs"]
        if not isinstance(jobs, dict) or not jobs:
            raise ValueError("missing jobs")
        for key, job in jobs.items():
            if "uses" in job:
                yield key, True, job["uses"]
            for i, step in enumerate(job.get("steps", [])):
                if "uses" in step:
                    yield f"{key}/{i}", False, step["uses"]
    elif "runs" in doc:
        for i, step in enumerate(doc["runs"].get("steps", [])):
            if "uses" in step:
                yield str(i), False, step["uses"]
    else:
        raise ValueError("missing jobs or runs")


def contract(doc):
    jobs = doc.get("jobs", {})
    fields = ("name", "permissions", "environment", "secrets", "if", "runs-on", "with", "strategy")
    selected = {k: doc.get(k) for k in ("name", "on", "permissions", "inputs", "outputs")}
    selected["jobs"] = {key: {k: job.get(k) for k in fields} for key, job in jobs.items()}
    text = json.dumps(doc).lower()
    return dict(contract=digest(selected), jobs=sorted(jobs),
                sensitive=bool(re.search(r'id-token|secrets|write|environment"|oidc|workflow_ref|workflow_sha', text)))


def valid(path):
    return PATH.fullmatch(path) and not set(path.split("/")) & {"", ".", ".."}


class Hub:
    def __init__(self, path, slug="tsilva/.github"):
        self.path = path
        self.prefix = slug.lower() + "/"

    def git(self, *args):
        return subprocess.check_output(["git", "--no-replace-objects", "-C", self.path, *args],
                                       stderr=subprocess.DEVNULL, timeout=30)

    @lru_cache(maxsize=128)
    def tree(self, rev):
        if not SHA.fullmatch(rev) or self.git("cat-file", "-t", rev).strip() != b"commit":
            raise ValueError("missing revision")
        result = {}
        for record in self.git("ls-tree", "-rz", rev).split(b"\0"):
            if not record:
                continue
            info, path = record.decode().split("\t", 1)
            mode, kind, oid = info.split()
            result[path] = (mode, oid)
        return result

    @lru_cache(maxsize=1024)
    def blob(self, oid):
        if int(self.git("cat-file", "-s", oid)) > 2_000_000:
            raise ValueError("large blob")
        return self.git("cat-file", "blob", oid).decode()

    def read(self, rev, path):
        mode, oid = self.tree(rev)[path]
        if mode not in ("100644", "100755"):
            raise ValueError("indirect file")
        return self.blob(oid)

    @lru_cache(maxsize=2048)
    def trace(self, rev, component):
        files, contracts, unresolved, active, visited = {}, {}, set(), set(), set()

        def walk(ref, path):
            key = (ref, path)
            if key in active:
                unresolved.add("cycle " + path)
                return
            if key in visited:
                return
            if len(visited) > 250 or not valid(path):
                raise ValueError("unsupported path")
            active.add(key)
            visited.add(key)
            try:
                tree = self.tree(ref)
            except (ValueError, KeyError, subprocess.SubprocessError):
                unresolved.add("missing revision " + (ref if SHA.fullmatch(ref) else "or mutable reference"))
                active.remove(key)
                return
            workflow = path.startswith(".github/workflows/")
            entry = path
            # Include executable bits and every sibling script, lock and registry.
            if not workflow:
                entries = [path + "/action." + ext for ext in ("yml", "yaml")
                           if path + "/action." + ext in tree]
                if len(entries) != 1:
                    unresolved.add("missing or ambiguous action " + path)
                    active.remove(key)
                    return
                entry = entries[0]
                for name, item in tree.items():
                    if name.startswith(path + "/"):
                        files.setdefault(name, set()).add(item)
                        if item[0] not in ("100644", "100755"):
                            unresolved.add("indirect file " + name)
            if entry not in tree:
                unresolved.add("missing " + entry)
                active.remove(key)
                return
            files.setdefault(entry, set()).add(tree[entry])
            source = self.read(ref, entry)
            doc = parse(source)
            surface = contract(doc)
            contracts.setdefault(entry, set()).add(digest(surface))
            if surface["sensitive"]:
                unresolved.add("check trust and caller authorization for " + entry)
            if re.search(r"(?m)^\s*(?:-\s*)?run\s*:", source):
                unresolved.add("runtime inputs and scripts require verification")
            if workflow and LOCK in tree:
                lock = parse(self.read(ref, LOCK))
                deps = lock["workflows"].get(entry, [])
                if deps:
                    files.setdefault(LOCK + "#" + entry, set()).add(
                        digest([lock["version"], {d: lock["dependencies"][d] for d in deps}]))
            for _, job, use in calls(doc):
                if use.startswith("$/"):
                    walk(ref, use[2:])
                elif use.startswith("./"):
                    if job:
                        walk(ref, use[2:])
                    else:
                        unresolved.add("caller checkout " + use)
                elif use.lower().startswith(self.prefix):
                    other, _, pin = use[len(self.prefix):].partition("@")
                    if SHA.fullmatch(pin):
                        walk(pin, other)
                    else:
                        unresolved.add("unresolved nested revision")
                elif not SHA.fullmatch(use.partition("@")[2]):
                    unresolved.add("verify external dependency resolution")
            # Trusted checkouts can invoke files without a uses field.
            for script in re.findall(r"(?<![\w.-])(?:trusted-delivery/)?(\.github/(?:actions|scripts)/[\w./-]+\.(?:py|m?js|sh|json|yaml))\b", source):
                if script in tree:
                    files.setdefault(script, set()).add(tree[script])
                unresolved.add("verify checkout origin " + script)
            active.remove(key)

        try:
            walk(rev, component)
        except (ValueError, KeyError, TypeError, AttributeError, RecursionError,
                yaml.YAMLError, subprocess.SubprocessError):
            unresolved.add("unresolved revision, reference or document")
        return files, contracts, unresolved

    def compare(self, path, old, target, mandatory=False):
        a, ca, ua = self.trace(old, path)
        b, cb, ub = self.trace(target, path)
        changed = sorted(k for k in a.keys() | b.keys() if a.get(k) != b.get(k))
        surface = sorted(k for k in ca.keys() | cb.keys() if ca.get(k) != cb.get(k))
        direct = any(k == path or k.startswith(path + "/") for k in changed)
        status = ("unresolved" if not a or not b or any(x.startswith(("unresolved", "missing", "cycle"))
                                                       for x in ua | ub)
                  else "direct" if direct else "nested" if changed else "same-static-inputs")
        return dict(component=path, base=old, target=target, status=status,
                    changed=changed, contracts=surface, mandatory=mandatory,
                    review=sorted(ua | ub), decision="review" if old != target or mandatory else "current pin")


def references(workflows, prefix):
    uses, gaps = [], []
    for path, text in workflows.items():
        if not path.endswith((".yaml", ".yml")):
            continue
        try:
            doc = parse(text)
            context = contract(doc)
            for loc, job, use in calls(doc):
                if use.lower().startswith(prefix):
                    component, sep, pin = use[len(prefix):].partition("@")
                    if not sep or not valid(component) or not valid(pin):
                        raise ValueError("invalid reference")
                    uses.append(dict(file=path, location=loc, component=component,
                                     pin=pin, caller=context, source=digest(text)))
                elif use.startswith("./") and not job:
                    gaps.append(path + " inspect caller action " + loc)
                elif "$" in use and not use.startswith("$/"):
                    gaps.append(path + " dynamic reference " + loc)
        except (ValueError, TypeError, AttributeError, KeyError, RecursionError, yaml.YAMLError):
            gaps.append(path + " unsupported workflow")
    return uses, gaps


def analyze(hub, repositories, target, main=None, required=()):
    hub.tree(target)
    groups = defaultdict(list)
    for repo in repositories:
        for call in repo["calls"]:
            groups[call["component"], call["pin"]].append(
                dict(repo=repo["repo"], head=repo["head"], **call))
    for (path, pin), sites in sorted(groups.items()):
        resolved = main if pin == "main" and main else pin
        result = hub.compare(path, resolved, target, path in required)
        if pin != resolved:
            result.update(symbolic=pin, decision="review floating reference")
        yield dict(**result, callers=sites)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--hub", type=Path, required=True)
    parser.add_argument("--target", required=True)
    parser.add_argument("--from", dest="base", required=True)
    parser.add_argument("--component", required=True)
    parser.add_argument("--mandatory", action="store_true")
    args = parser.parse_args()
    result = Hub(args.hub).compare(args.component, args.base, args.target, args.mandatory)
    print(json.dumps(result, indent=2))
    return 3 if result["status"] == "unresolved" else 0


if __name__ == "__main__":
    sys.exit(main())
