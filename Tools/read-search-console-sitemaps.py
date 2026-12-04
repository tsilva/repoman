#!/usr/bin/env python3
"""Adapt a read-only Search Console response to RepoMan's reader protocol."""

import json
import os
import re
import sys
from urllib.parse import unquote
from urllib.request import Request


def main(arguments=None):
    arguments = sys.argv[1:] if arguments is None else arguments
    try:
        if len(arguments) != 1 or not re.fullmatch(
            r"https://www\.googleapis\.com/webmasters/v3/sites/"
            r"sc-domain(?::|%3A)[A-Za-z0-9.-]+/sitemaps", arguments[0]
        ):
            raise ValueError
        token = os.environ["SEARCH_CONSOLE_ACCESS_TOKEN"]
        if not token.strip():
            raise ValueError
        request = Request(
            unquote(arguments[0]), headers={"Authorization": "Bearer " + token}
        )
        # Never follow a redirect with the selected credential.
        from urllib.request import HTTPRedirectHandler, build_opener

        class NoRedirect(HTTPRedirectHandler):
            def redirect_request(self, *_args, **_kwargs):
                return None

        with build_opener(NoRedirect()).open(request, timeout=12) as response:
            raw = response.read(1024 * 1024 + 1)
            if len(raw) > 1024 * 1024 or response.status != 200:
                raise ValueError
        data = json.loads(raw)
        entries = data.get("sitemap", [])
        if not isinstance(entries, list) or len(entries) > 4096:
            raise ValueError
        body = {"sitemap": [{"path": entry["path"]} for entry in entries]}
        print(json.dumps({"status": 200, "body": body}))
        return 0
    except Exception:
        # Provider diagnostics and unrelated response fields are never forwarded.
        print(json.dumps({"status": 502, "body": {}}))
        return 1


if __name__ == "__main__":
    sys.exit(main())
