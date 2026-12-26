"""One completed UTC day's Neon consumption. Run only inside the reviewed proxy sandbox."""
from datetime import datetime, timedelta, timezone
from decimal import Decimal
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import urlencode, urlsplit

ENDPOINT = "https://console.neon.tech/api/v2/consumption_history/v2/projects"
METRICS = {
    "compute_unit_seconds": "CU-seconds",
    "root_branch_bytes_month": "byte-months",
    "child_branch_bytes_month": "byte-months",
    "instant_restore_bytes_month": "byte-months",
    "snapshot_storage_bytes_month": "byte-months",
    "public_network_transfer_bytes": "bytes",
    "private_network_transfer_bytes": "bytes",
    "extra_branches_month": "branch-months",
}


def require(ok):
    if not ok:
        raise ValueError("unverified Neon usage")


def stamp(dt):
    return dt.isoformat(timespec="seconds").replace("+00:00", "Z")


def page(params):
    proxy = urlsplit(os.environ.get("HTTPS_PROXY", ""))
    ca = os.environ.get("SSL_CERT_FILE", "")
    require(proxy.scheme == "http" and proxy.hostname == "127.0.0.1" and proxy.port
            and proxy.username == "x-agent-vault" and proxy.password and Path(ca).is_absolute())
    # No provider credential or caller-selected destination. Keep the query out of argv.
    url = ENDPOINT + "?" + urlencode(params)
    result = subprocess.run(
        ["/usr/bin/curl", "-q", "--silent", "--max-time", "10", "--noproxy", "",
         "--proto", "=https", "--cacert", ca, "--max-filesize", "4194304",
         "--write-out", "\n%{http_code}", "--config", "-"],
        input=f'url = "{url}"\n'.encode(), capture_output=True, timeout=12, check=True,
        env={"HTTPS_PROXY": os.environ["HTTPS_PROXY"]})
    raw, _, status = result.stdout.rpartition(b"\n")
    require(status == b"200")
    return json.loads(raw, parse_float=Decimal)


def collect(org, now):
    require(re.fullmatch(r"org-[a-z0-9-]{1,100}", org))
    end = now.astimezone(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
    start = end - timedelta(days=1)
    params = {"org_id": org, "from": stamp(start), "to": stamp(end), "granularity": "daily",
              "metrics": ",".join(METRICS)}
    projects, cursors, totals = set(), set(), {}
    for _ in range(20):
        data = page(params)
        require(not data.get("error") and not data.get("errors") and isinstance(data["projects"], list))
        for project in data["projects"]:
            pid = project["project_id"]
            require(isinstance(pid, str) and pid and pid not in projects)
            projects.add(pid)
            require(isinstance(project["periods"], list))
            periods = set()
            for period in project["periods"]:
                key = period["period_id"]
                require(isinstance(key, str) and key and key not in periods)
                periods.add(key)
                samples = period["consumption"]
                require(isinstance(samples, list) and len(samples) <= 1)
                for sample in samples:
                    require(datetime.fromisoformat(sample["timeframe_start"]) == start
                            and datetime.fromisoformat(sample["timeframe_end"]) == end)
                    seen = set()
                    require(isinstance(sample["metrics"], list))
                    for metric in sample["metrics"]:
                        name, value = metric["metric_name"], metric["value"]
                        require(name in METRICS and name not in seen and type(value) in (int, Decimal)
                                and Decimal(value).is_finite() and 0 <= value < 10**30)
                        seen.add(name)
                        totals[name] = totals.get(name, Decimal(0)) + value
        pagination = data["pagination"]
        require(isinstance(pagination, dict))
        cursor = pagination.get("cursor")
        if cursor is None or cursor == "":
            break
        require(isinstance(cursor, str) and len(cursor) <= 1024 and cursor not in cursors)
        cursors.add(cursor)
        params["cursor"] = cursor
    else:
        raise ValueError("pagination incomplete")
    require(totals)
    return {"schema": 1, "usage": [
        dict(provider="neon", account="fleet", metric=name, unit=METRICS[name], used=float(value),
             start=stamp(start), end=stamp(end), observed=stamp(now), kind="closed", complete=False)
        for name, value in sorted(totals.items())]}


if __name__ == "__main__":
    try:
        require(sys.argv[1:] in ([], ["--check"]))
        report = collect(Path(__file__).with_name("account.txt").read_text().strip(), datetime.now(timezone.utc))
        if not sys.argv[1:]:
            print(json.dumps(report, allow_nan=False))
    except Exception:
        sys.exit("Neon usage unavailable. Check plan eligibility, the approved route and reporting window.")
