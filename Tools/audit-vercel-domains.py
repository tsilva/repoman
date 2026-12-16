#!/usr/bin/env python3
"""Read-only comparison of Vercel's assigned tsilva.eu domains with local metadata.

Python 3.11+, authenticated vercel CLI, and local Git checkouts are required.
No environment variables or credentials are requested. Does not edit repositories.
"""
import argparse
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tomllib
from urllib.parse import urlparse


def command(arguments, *, directory=None):
    result = subprocess.run(arguments, cwd=directory, capture_output=True, text=True, timeout=45)
    if result.returncode:
        # CLI errors can include credential-bearing URLs; do not echo raw output.
        raise RuntimeError(f"{arguments[0]} command failed; check authentication and access")
    return result.stdout


def vercel_command(arguments):
    executable = os.environ.get("REPOMAN_VERCEL_EXECUTABLE", "vercel")
    if "REPOMAN_VERCEL_EXECUTABLE" in os.environ and not (
        os.path.isabs(executable) and Path(executable).is_file() and os.access(executable, os.X_OK)
    ):
        raise RuntimeError("The selected Vercel executable is unavailable")
    return command([executable, *arguments])


def vercel_api(endpoint, team):
    return json.loads(vercel_command(["api", endpoint, "--scope", team, "--paginate", "--raw"]))


def github_repository(remote):
    if remote.startswith("git@github.com:"):
        remote = "https://github.com/" + remote.removeprefix("git@github.com:")
    url = urlparse(remote)
    if url.hostname != "github.com":
        return None
    return url.path.strip("/").removesuffix(".git").lower()


def local_repositories(root):
    repositories, links = {}, {}
    for path in sorted(root.iterdir()):
        if path.name.startswith(".") or not path.is_dir() or not (path / ".git").exists():
            continue
        try:
            # Exclude linked worktrees and never select a repository by folder name alone.
            git_dir = command(["git", "rev-parse", "--path-format=absolute", "--git-dir"], directory=path).strip()
            common = command(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], directory=path).strip()
            if Path(git_dir).resolve() != Path(common).resolve():
                continue
            remote = command(["git", "remote", "get-url", "origin"], directory=path).strip()
            repository = github_repository(remote)
            if repository:
                repositories.setdefault(repository, []).append(path)
            link = path / ".vercel/project.json"
            project_id = json.loads(link.read_text()).get("projectId") if link.exists() else None
            manifest = path / ".repoman.json"
            if not manifest.exists() and not manifest.is_symlink():
                manifest = path / ".repoman.yaml"
            if manifest.is_file() and not manifest.is_symlink() and manifest.stat().st_size <= 64 * 1024:
                _, manifest_id = read_manifest(manifest.read_text())
                if project_id and manifest_id and project_id != manifest_id:
                    continue
                project_id = project_id or manifest_id
            if project_id:
                links.setdefault(project_id, []).append(path)
        except (RuntimeError, ValueError, OSError):
            continue
    return repositories, links


def assigned_domains(payload):
    domains = payload.get("domains", []) if isinstance(payload, dict) else payload
    return sorted({item["name"].lower() for item in domains
                   if item["name"].lower() == "tsilva.eu" or item["name"].lower().endswith(".tsilva.eu")})


def domain_valid(domain):
    host = domain.lower()
    return (len(host) <= 253 and (host == "tsilva.eu" or host.endswith(".tsilva.eu"))
            and all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", part)
                    for part in host.split(".")))


def read_legacy_manifest(source):
    """Read the documented block mapping without interpreting general YAML."""
    if "\t" in source:
        raise ValueError("Unsupported manifest indentation")
    version = websites = project_id = None
    sites = {}
    host = None
    repository_fields = set()
    for raw in source.splitlines():
        line = re.split(r"\s+#", raw, maxsplit=1)[0].rstrip()
        if line.lstrip().startswith("#"):
            continue
        if not line.strip() or line == "---":
            continue
        if line.startswith("version:") and version is None:
            version = line.removeprefix("version:").strip()
        elif line.startswith("vercel-project-id:") and project_id is None:
            project_id = line.removeprefix("vercel-project-id:").strip().strip("\"'")
            if not re.fullmatch(r"prj_[A-Za-z0-9]{1,124}", project_id):
                raise ValueError("Invalid Vercel project ID")
        elif line.startswith("websites:") and websites is None:
            websites = line.removeprefix("websites:").strip()
        elif match := re.match(r"^(tagline|github-url):", line):
            field = match[1]
            if field in repository_fields:
                raise ValueError("Duplicate repository metadata field")
            repository_fields.add(field)
        elif match := re.fullmatch(r"  ([a-z0-9.-]+):", line):
            host = match[1]
            if websites != "" or host in sites:
                raise ValueError("Invalid website mapping")
            sites[host] = {}
        elif host and (match := re.fullmatch(
            r"    (url|checked-on|redirect-to|availability|(?:ga4|sentry)(?:-expectation|-verification-path|-exception-reason)?): +(.+)",
            line,
        )):
            field, value = match.groups()
            if field in sites[host]:
                raise ValueError("Duplicate website field")
            if value.startswith(("\"", "'")):
                if len(value) < 2 or value[-1] != value[0]:
                    raise ValueError("Unclosed website field")
                value = value[1:-1]
            sites[host][field] = value
        else:
            raise ValueError("Unsupported manifest syntax")
    if version != "1" or (websites not in (None, "{}") and not sites):
        raise ValueError("Missing website inventory")
    validate_sites(sites)
    return (list(sites) if websites is not None else None), project_id


def validate_sites(sites):
    if not isinstance(sites, dict) or len(sites) > 32:
        raise ValueError("Invalid website mapping")
    allowed = {"url", "checked-on", "redirect-to", "availability", "ga4", "sentry"}
    allowed.update(f"{service}-{field}" for service in ("ga4", "sentry")
                   for field in ("expectation", "verification-path", "exception-reason"))
    for host, fields in sites.items():
        if (not isinstance(fields, dict) or not set(fields) <= allowed
                or not all(isinstance(value, str) for value in fields.values())):
            raise ValueError("Invalid website fields")
        if not domain_valid(host) or fields.get("url") not in {f"https://{host}", f"https://{host}/"}:
            raise ValueError("Invalid website URL")
        for service in ("ga4", "sentry"):
            if service in fields and fields[service] not in {"accepted", "observed", "tag-detected", "source-detected", "unverified"}:
                raise ValueError("Invalid telemetry evidence")
            expectation = fields.get(f"{service}-expectation", "required")
            path = fields.get(f"{service}-verification-path", "/")
            reason = fields.get(f"{service}-exception-reason")
            if expectation not in {"required", "optional", "disabled"}:
                raise ValueError("Invalid telemetry expectation")
            if (len(path) > 256 or not re.fullmatch(r"/(?:[A-Za-z0-9._~-]+/)*[A-Za-z0-9._~-]*", path)
                    or any(segment in {".", ".."} for segment in path.split("/"))):
                raise ValueError("Invalid telemetry verification path")
            if (expectation == "required" and reason is not None
                    or expectation != "required" and (reason is None or not 1 <= len(reason.strip()) <= 240)):
                raise ValueError("Invalid telemetry exception reason")
        if "availability" in fields and fields["availability"] not in {"reachable", "unavailable", "unverified"}:
            raise ValueError("Invalid website availability")
        if "checked-on" in fields and not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", fields["checked-on"]):
            raise ValueError("Invalid observation date")
        if "redirect-to" in fields and fields["redirect-to"] not in {
            url for other in sites if other != host for url in (f"https://{other}", f"https://{other}/")
        }:
            raise ValueError("Invalid website redirect")


def read_manifest(source):
    if not source.lstrip().startswith(("{", "[")):
        return read_legacy_manifest(source)
    def unique_object(pairs):
        obj = {}
        for key, value in pairs:
            if key in obj:
                raise ValueError("Duplicate manifest key")
            obj[key] = value
        return obj
    obj = json.loads(source, object_pairs_hook=unique_object,
                     parse_constant=lambda _: (_ for _ in ()).throw(ValueError()))
    if (not isinstance(obj, dict) or type(obj.get("version", 1)) is not int
            or obj.get("version", 1) != 1):
        raise ValueError("Unsupported JSON manifest version")
    if not set(obj) <= {"version", "short-name", "tagline", "github-url", "vercel-project-id", "websites",
                       "ci", "exceptions", "notebooks", "stashAgeDays", "maximumTrackedFileBytes", "requiredFiles",
                       "staleBranchAgeDays", "generatedFilePaths", "websitePolicy", "privateNamePrefixes",
                       "productionVariableExceptions"}:
        raise ValueError("Unknown manifest fields")
    project_id = obj.get("vercel-project-id")
    if "vercel-project-id" in obj and (not isinstance(project_id, str) or not re.fullmatch(r"prj_[A-Za-z0-9]{1,124}", project_id)):
        raise ValueError("Invalid Vercel project ID")
    if "websites" in obj:
        validate_sites(obj["websites"])
        return list(obj["websites"]), project_id
    return None, project_id


def manifest_domains(source):
    return read_manifest(source)[0]


def compare_metadata(path, expected):
    metadata = path / ".repo-metadata.toml"
    try:
        declared = None
        for name in (".repoman.json", ".repoman.yaml"):
            manifest = path / name
            if manifest.exists() or manifest.is_symlink():
                if manifest.is_symlink() or not manifest.is_file() or manifest.stat().st_size > 64 * 1024:
                    return "invalid-metadata", expected
                source = manifest.read_text()
                if name.endswith(".json"):
                    json.loads(source)  # Never interpret malformed canonical JSON as YAML.
                declared = manifest_domains(source)
                if declared is not None:
                    break
        if declared is None:
            values = tomllib.loads(metadata.read_text()) if metadata.exists() else {}
            declared = values.get("domains", [])
        if (not isinstance(declared, list) or len(declared) > 32
                or not all(isinstance(d, str) and domain_valid(d) for d in declared)
                or len({d.lower() for d in declared}) != len(declared)):
            return "invalid-metadata", expected
        declared = {d.lower() for d in declared}
        missing = sorted(set(expected) - declared)
        return ("missing-domains" if missing else "covered"), missing
    except (OSError, ValueError):
        return "invalid-metadata", expected


def audit(root, teams):
    repositories, links = local_repositories(root)
    rows = []
    for team in teams:
        projects = vercel_api("/v9/projects", team)
        if isinstance(projects, dict):
            projects = projects.get("projects", [])
        for project in projects:
            # Assigned domains cover old deployments and projects absent from latestDeployments.
            domains = assigned_domains(vercel_api(f"/v9/projects/{project['id']}/domains", team))
            if not domains:
                continue
            link = project.get("link") or {}
            repository = (f"{link.get('org', '')}/{link.get('repo', '')}".lower()
                          if link.get("type") == "github" else None)
            paths = repositories.get(repository, []) if repository else links.get(project["id"], [])
            row = dict(team=team, project=project["name"], projectID=project["id"],
                       repository=repository, domains=domains)
            if len(paths) == 1:
                row["path"] = str(paths[0])
                row["status"], row["missingDomains"] = compare_metadata(paths[0], domains)
            else:
                row["status"] = "ambiguous-checkout" if paths else "unmapped-project"
                row["missingDomains"] = domains
            rows.append(row)
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True, help="Folder containing direct child repositories")
    parser.add_argument("--team", action="append", help="Vercel team slug (repeatable); defaults to every accessible team")
    parser.add_argument("--json", action="store_true", help="Output the full redacted inventory as JSON")
    args = parser.parse_args()
    try:
        teams = args.team
        if teams is None:
            payload = json.loads(vercel_command(["teams", "ls", "--format", "json"]))
            if payload.get("pagination", {}).get("next") is not None:
                raise RuntimeError("Team listing is paginated; pass each team explicitly with --team")
            teams = [team["slug"] for team in payload["teams"]]
        if not teams:
            raise RuntimeError("No accessible Vercel teams; specify the intended account with --team")
        rows = audit(args.root.expanduser().resolve(), teams)
        if args.json:
            print(json.dumps(rows, indent=2))
        else:
            for row in rows:
                missing = ", ".join(row["missingDomains"])
                print(f"{row['team']}/{row['project']}: {row['status']}" + (f" ({missing})" if missing else ""))
        return 0 if all(row["status"] == "covered" for row in rows) else 1
    except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as error:
        print(f"Domain audit unavailable: {type(error).__name__}; check CLI authentication, response format, and repository access.", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
