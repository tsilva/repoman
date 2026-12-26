"""Synthetic, loopback-only hosting reader tests."""
from datetime import datetime, timezone
from decimal import Decimal
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

import cloudflare_usage as cf
import live_review as live
import neon_usage as neon
from urllib.parse import parse_qs, urlsplit

ACCOUNT = "a" * 32
DAY = datetime(2026, 9, 3, 10, tzinfo=timezone.utc)
ROW = dict(BillingAccountId=ACCOUNT, BillingCurrency="USD", ChargeCategory="Usage",
           BillingPeriodStart="2026-09-01T00:00:00Z", ChargePeriodStart="2026-09-01T00:00:00Z",
           ChargePeriodEnd="2026-09-02T00:00:00Z", BilledCost=1, EffectiveCost=1,
           CumulatedContractedCost=100, ZoneName="sensitive.example")


class Proxy(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_CONNECT(self):
        if self.path != self.server.host + ":443" or not self.headers.get("Proxy-Authorization"):
            self.send_error(403)
            return
        self.send_response_only(200, "Connection Established")
        self.end_headers()
        with self.server.tls.wrap_socket(self.connection, server_side=True) as tls:
            Backend(tls, self.client_address, self.server)


class Backend(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        self.server.paths.append((self.path, self.headers.get("Authorization")))
        self.send_response(200)
        self.end_headers()
        if self.server.host == "console.neon.tech":
            query = parse_qs(urlsplit(self.path).query)
            body = neon_page(query["from"][0], query["to"][0])
        else:
            body = dict(success=True, result=[ROW])
        self.wfile.write(json.dumps(body).encode())


def neon_page(start, end, project="test-project"):
    sample = dict(timeframe_start=start, timeframe_end=end,
                  metrics=[dict(metric_name="compute_unit_seconds", value=42)])
    return dict(projects=[dict(project_id=project, periods=[dict(period_id="a", consumption=[sample])])],
                pagination={})


class UsageTests(unittest.TestCase):
    def test_isolated_client(self):
        self.client(cf, "api.cloudflare.com", ACCOUNT)
        self.client(neon, "console.neon.tech", "org-test-account")

    def client(self, module, host, account):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            key, cert = path / "test.key", path / "test.pem"
            config = path / "test.conf"
            config.write_text("[req]\ndistinguished_name=dn\n[dn]\n[ext]\n"
                              f"subjectAltName=DNS:{host}\nbasicConstraints=CA:TRUE\n")
            subprocess.run(["openssl", "req", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "1",
                            "-config", config, "-extensions", "ext", "-subj", f"/CN={host}",
                            "-keyout", key, "-out", cert], capture_output=True, check=True, timeout=30)
            (path / "account.txt").write_text(account)
            client = path / "usage.py"
            client.write_bytes(Path(module.__file__).read_bytes())
            with HTTPServer(("127.0.0.1", 0), Proxy) as server:
                server.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                server.tls.load_cert_chain(cert, key)
                server.host = host
                server.paths = []
                thread = threading.Thread(target=server.serve_forever)
                thread.start()
                try:
                    env = {"HTTPS_PROXY": f"http://x-agent-vault:synthetic@127.0.0.1:{server.server_port}",
                           "SSL_CERT_FILE": str(cert)}
                    result = subprocess.run([sys.executable, "-I", "-S", "-B", client], env=env,
                                            capture_output=True, check=True, timeout=35)
                    if module is neon:
                        (path, auth), = server.paths
                        self.assertIsNone(auth)
                        self.assertEqual(urlsplit(path).path, urlsplit(neon.ENDPOINT).path)
                        self.assertEqual(parse_qs(urlsplit(path).query)["org_id"], [account])
                        self.assertNotIn(account.encode(), result.stdout)
                        self.assertNotIn(b"test-project", result.stdout)
                        self.assertEqual(json.loads(result.stdout)["usage"][0]["used"], 42)
                        return
                    self.assertEqual(server.paths, [(f"/client/v4/accounts/{ACCOUNT}/billable-usage", None)])
                    self.assertEqual(json.loads(result.stdout)["charges"][0]["billed"], 1)
                    self.assertNotIn(b"sensitive", result.stdout)
                    self.assertNotIn(ACCOUNT.encode(), result.stdout)
                finally:
                    server.shutdown()
                    thread.join()

    def test_neon_pagination(self):
        def sample(pid):
            return neon_page("2026-09-02T00:00:00Z", "2026-09-03T00:00:00Z", pid)
        first = dict(sample("one"), pagination={"cursor": "opaque+value"})
        with patch.object(neon, "page", side_effect=[first, sample("two")]) as reader:
            data = neon.collect("org-test", DAY)
            self.assertEqual(reader.call_args.args[0]["cursor"], "opaque+value")
            self.assertEqual(data["usage"][0]["used"], 84)
            self.assertFalse(data["usage"][0]["complete"])
        for last in [first, sample("one"), dict(sample("two"), pagination={"cursor": "opaque+value"}),
                     dict(sample("two"), projects=[], error="denied"), dict(projects=[], pagination=None)]:
            with patch.object(neon, "page", side_effect=[first, last]), self.assertRaises(ValueError):
                neon.collect("org-test", DAY)

    def test_neon_guard(self):
        with patch.dict(neon.os.environ, {}, clear=True), patch.object(subprocess, "run") as call:
            with self.assertRaises(ValueError):
                neon.collect("org-test", DAY)
            call.assert_not_called()
        for row in [dict(projects=[], pagination={}), neon_page("2026-09-01T00:00:00Z","2026-09-02T00:00:00Z")]:
            with patch.object(neon, "page", return_value=row), self.assertRaises(ValueError):
                neon.collect("org-test", DAY)

    def test_reject_incomplete_or_wrong_account(self):
        for row in [dict(ROW, BillingAccountId="b"*32), dict(ROW, BilledCost=True),
                    dict(ROW, EffectiveCost=Decimal("NaN")), dict(ROW, ChargePeriodEnd="2026-09-04T00:00:00Z")]:
            with self.assertRaises(ValueError):
                cf.totals(dict(success=True, result=[row]), ACCOUNT, DAY)
        with self.assertRaises(ValueError):
            cf.totals(dict(success=True, result=[]), ACCOUNT, DAY)

    def test_quantity_by_product_and_unit_uses_only_closed_intervals(self):
        first = dict(ROW, ServiceName="R2 Storage", ConsumedUnit="GB-months",
                     ConsumedQuantity=Decimal("3.5"), CumulatedPricingQuantity=777)
        second = dict(first, ChargePeriodStart=first["ChargePeriodEnd"],
                      ChargePeriodEnd="2026-09-03T00:00:00Z", ConsumedQuantity=2)
        pending = dict(second, ChargePeriodEnd="2026-09-04T00:00:00Z")
        implicit = dict(first, ConsumedUnit="", PricingUnit="Count")
        report = cf.totals(dict(success=True, result=[first, second, pending, implicit]), ACCOUNT, DAY)
        row, = report["usage"]
        self.assertEqual((row["metric"], row["used"], row["unit"]), ("R2-Storage", 5.5, "GB-months"))
        self.assertEqual(row["kind"], "closed")
        self.assertFalse(row["complete"])
        self.assertNotIn("sensitive", json.dumps(report))
        with self.assertRaises(ValueError):
            cf.totals(dict(success=True, result=[first, dict(second, ServiceName="R2-Storage")]), ACCOUNT, DAY)

    def test_no_direct_http(self):
        with patch.dict(cf.os.environ, {}, clear=True), patch.object(subprocess, "run") as call:
            with self.assertRaises(ValueError):
                cf.fetch(ACCOUNT)
            call.assert_not_called()

    @patch.object(live, "read")
    @patch.object(Path, "is_file", return_value=True)
    def test_provider_selection(self, present, read):
        data = {"schema": 1}
        read.return_value = cf.totals(dict(success=True, result=[ROW]), ACCOUNT, DAY)
        live.hosting(data, {"cloudflare"})
        live.hosting(data, {"cloudflare"})
        self.assertEqual(data["charges"][0]["billed"], 1)
        read.assert_called_once_with(live.HOME / ".config/infisical/repoman-cloudflare-usage",
                                     "usage", ["python", "usage.py"])


if __name__ == "__main__":
    unittest.main()
