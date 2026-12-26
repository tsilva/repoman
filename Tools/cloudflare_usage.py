"""Read the current Cloudflare usage period through an externally scoped HTTPS proxy."""
from datetime import datetime, timezone
from decimal import Decimal
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import urlsplit


def require(condition):
    if not condition:
        raise ValueError("unverified usage response")


def fetch(account):
    require(re.fullmatch("[a-f0-9]{32}", account))
    proxy = urlsplit(os.environ.get("HTTPS_PROXY", ""))
    ca = os.environ.get("SSL_CERT_FILE", "")
    require(proxy.scheme == "http" and proxy.hostname == "127.0.0.1" and proxy.port
            and proxy.username == "x-agent-vault" and proxy.password and Path(ca).is_absolute())
    url = f"https://api.cloudflare.com/client/v4/accounts/{account}/billable-usage"
    result = subprocess.run(
        ["/usr/bin/curl", "-q", "--silent", "--max-time", "25", "--noproxy", "",
         "--proto", "=https", "--cacert", ca, "--max-filesize", "4194304",
         "--write-out", "\n%{http_code}", url],
        stdin=subprocess.DEVNULL, capture_output=True, timeout=30, check=True)
    raw, _, status = result.stdout.rpartition(b"\n")
    require(status == b"200")
    return json.loads(raw, parse_float=Decimal)


def instant(value):
    dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
    require(dt.tzinfo is not None)
    return dt.astimezone(timezone.utc)


def number(value):
    require(type(value) in (int, Decimal) and Decimal(value).is_finite())
    return Decimal(value)


def totals(data, account, now):
    """Sum interval amounts once. Omit cumulative and project-level fields."""
    require(data["success"] is True and not data.get("errors") and not data.get("result_info"))
    rows = data["result"]
    require(isinstance(rows, list) and rows)
    amounts = {}
    usage = {}
    labels = {}
    starts = set()
    end = None
    for row in rows:
        require(row["BillingAccountId"] == account and row["ChargeCategory"] == "Usage")
        start = instant(row["BillingPeriodStart"])
        a, b = instant(row["ChargePeriodStart"]), instant(row["ChargePeriodEnd"])
        require(start <= a < b and start <= now)
        starts.add(start)
        if b > now:
            continue
        end = max(end or b, b)
        currency = row["BillingCurrency"]
        require(re.fullmatch("[A-Z]{3}", currency))
        billed, effective = amounts.get(currency, (Decimal(0), Decimal(0)))
        amounts[currency] = (billed + number(row["BilledCost"]), effective + number(row["EffectiveCost"]))
        # A pricing quantity may be in a different unit or only include overages.
        # Never substitute it for the actual consumption in the same interval.
        if row.get("ConsumedQuantity") is not None:
            service, unit = row["ServiceName"], row["ConsumedUnit"]
            require(isinstance(service, str) and isinstance(unit, str))
            if not unit:
                continue
            require(all(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 ._()-]{0,99}", v) for v in (service, unit)))
            key = tuple(re.sub(r"[ ()]+", "-", v).rstrip("-") for v in (service, unit))
            require(labels.setdefault(key, (service, unit)) == (service, unit))
            quantity = number(row["ConsumedQuantity"])
            require(quantity >= 0)
            amount, last = usage.get(key, (Decimal(0), start))
            usage[key] = amount + quantity, max(last, b)
    require(len(starts) == 1 and amounts and end)
    start = starts.pop()
    def stamp(dt):
        return dt.isoformat(timespec="seconds")
    return {"schema": 1, "usage": [
        dict(provider="cloudflare", account="fleet", metric=metric, unit=unit,
             start=stamp(start), end=stamp(last), observed=stamp(now), kind="closed",
             used=float(used), complete=False)
        for (metric, unit), (used, last) in sorted(usage.items())], "charges": [
        dict(provider="cloudflare", currency=currency, billed=float(billed), effective=float(effective),
             start=stamp(start), end=stamp(end), observed=stamp(now))
        for currency, (billed, effective) in sorted(amounts.items())]}


def main():
    require(sys.argv[1:] in ([], ["--check"]))
    account = (Path(__file__).resolve().parent / "account.txt").read_text().strip()
    data = fetch(account)
    if sys.argv[1:]:
        require(data["success"] is True and not data.get("errors") and isinstance(data["result"], list)
                and all(row["BillingAccountId"] == account for row in data["result"]))
        # The host prints its own read-only probe status.
    else:
        print(json.dumps(totals(data, account, datetime.now(timezone.utc)), allow_nan=False))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        sys.exit("Cloudflare usage unavailable. Check the reviewed route and reporting window.")
