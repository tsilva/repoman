import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import unittest
from unittest.mock import MagicMock, patch

spec = importlib.util.spec_from_file_location(
    "search_console_reader", Path(__file__).with_name("read-search-console-sitemaps.py")
)
reader = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reader)
ENDPOINT = "https://www.googleapis.com/webmasters/v3/sites/sc-domain%3Aexample.test/sitemaps"


class ReaderTests(unittest.TestCase):
    def test_only_sitemap_paths_are_returned(self):
        response = MagicMock(status=200)
        response.read.return_value = json.dumps({
            "sitemap": [{"path": "https://example.test/sitemap.xml", "private": "discard"}],
            "unexpected": "synthetic-private-data",
        }).encode()
        opener = MagicMock()
        opener.open.return_value.__enter__.return_value = response
        with (
            patch.dict(os.environ, {"SEARCH_CONSOLE_ACCESS_TOKEN": "synthetic_placeholder"}),
            patch("urllib.request.build_opener", return_value=opener),
            contextlib.redirect_stdout(io.StringIO()) as output,
        ):
            self.assertEqual(reader.main([ENDPOINT]), 0)
        self.assertEqual(json.loads(output.getvalue()), {"status": 200, "body": {
            "sitemap": [{"path": "https://example.test/sitemap.xml"}]
        }})
        request = opener.open.call_args.args[0]
        self.assertEqual(request.full_url, ENDPOINT.replace("%3A", ":"))
        self.assertEqual(request.get_method(), "GET")

    def test_bad_destinations_never_request_and_failures_are_redacted(self):
        for target in [ENDPOINT + "?access_token=invalid", ENDPOINT.replace("https:", "http:"),
                       ENDPOINT.replace("www.googleapis.com", "evil.test"), ENDPOINT + "/extra"]:
            with patch("urllib.request.build_opener") as build, contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(reader.main([target]), 1)
                build.assert_not_called()
        with (
            patch.dict(os.environ, {"SEARCH_CONSOLE_ACCESS_TOKEN": "synthetic_placeholder"}),
            patch("urllib.request.build_opener", side_effect=RuntimeError("synthetic-private-value")),
            contextlib.redirect_stdout(io.StringIO()) as output,
        ):
            self.assertEqual(reader.main([ENDPOINT]), 1)
        self.assertEqual(json.loads(output.getvalue()), {"status": 502, "body": {}})


if __name__ == "__main__":
    unittest.main()
