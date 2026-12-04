# Production website checks

RepoMan checks public production websites through shared dashboard and CLI checks:

| ID | Purpose |
| --- | --- |
| `website.domains` | Report public Vercel projects without a production domain in the configured allowlist and permitted domains missing from repository metadata. |
| `website.sitemap` | Check `/sitemap.xml` on permitted production domains for public GitHub repositories. |
| `website.sitemapSubmission` | Check whether verified production sitemap URLs were submitted to the configured Search Console domain property. |
| `website.lighthouseCI` | Check whether each permitted production hostname has Lighthouse CI configured in GitHub Actions. |
| `website.sentry` | Observe live Sentry initialization and ordinary collection responses. |
| `website.analytics` | Observe live Google Analytics initialization and ordinary collection responses. |

## Domain coverage

An authenticated Vercel CLI is required to establish domain coverage. Operators may explicitly set `REPOMAN_VERCEL_EXECUTABLE` to an absolute executable path for an external credential executor; the same setting applies to `Tools/audit-vercel-domains.py`. An unavailable selected executable fails without falling back to the default login. RepoMan passes inventory arguments to the external reader and supplies empty standard input. The native Vercel CLI receives its `--non-interactive` flag. RepoMan enumerates accessible teams, paginates their projects and production domain assignments, and matches GitHub project links to the monitored repository's remote. For projects without a Git link, set the top-level `vercel-project-id` in `.repoman.json` or use an existing `.vercel/project.json` link. Both IDs must agree when present. RepoMan never guesses from folder or project names. Projects absent from `latestDeployments` are included. Branch domains, custom environments and explicitly unverified assignments are excluded. Missing access, invalid responses and pagination limits keep coverage incomplete.

When a mapped project has no permitted production-domain assignment, RepoMan checks its assigned production `vercel.app` aliases and other verified production hostnames. A successful anonymous HTTPS response within that project confirms public access and triggers one missing-domain finding per project. Protected or unreachable URLs leave public access unverified. Both GA4 and Sentry are required on these fallback URLs by default. Once Vercel assigns a permitted production domain, RepoMan uses that domain for telemetry. A manifest can contain only the project binding with `"websites": {}` while the custom domain is pending.

Use a root `.repoman.json` to record production URLs and the latest telemetry evidence for each site:

```json
{
  "version": 1,
  "websites": {
    "example.tsilva.eu": {
      "url": "https://example.tsilva.eu/",
      "ga4": "tag-detected",
      "ga4-expectation": "required",
      "ga4-verification-path": "/pricing",
      "sentry": "unverified",
      "sentry-expectation": "required",
      "sentry-verification-path": "/",
      "checked-on": "2026-11-03"
    },
    "www.example.tsilva.eu": {
      "url": "https://www.example.tsilva.eu/",
      "redirect-to": "https://example.tsilva.eu/",
      "ga4-expectation": "disabled",
      "ga4-exception-reason": "Redirect alias. GA4 is checked on the destination.",
      "sentry-expectation": "disabled",
      "sentry-exception-reason": "Redirect alias. Sentry is checked on the destination.",
      "checked-on": "2026-11-03"
    }
  }
}
```

Use a block mapping with at most 32 unique lowercase public hostnames. When [shared policy](repository-manifest.md#shared-policy) sets `websitePolicy.allowedDomains`, each hostname must be an allowed apex or a subdomain of one. Each `url` must be the HTTPS root for its hostname. A redirect can point to another HTTPS root in the same manifest. Use `"websites": {}` for an explicitly empty inventory. Optional `ga4` and `sentry` values describe dated observations. `accepted` records a successful collection response, `observed` records a request with no visible response, `tag-detected` records a live loader or initialization signal, `source-detected` records initialization code at the serving revision, and `unverified` records inconclusive evidence. Optional `availability` records `reachable`, `unavailable` or `unverified`. Use `checked-on` for the observation date. RepoMan evaluates live collection separately from these recorded values.

Set `ga4-expectation` and `sentry-expectation` to `required`, `optional` or `disabled` to override `websitePolicy.telemetryDefaults` for a site. Declared and discovered sites use `required` when the effective policy omits a service. Both services use their respective `*-verification-path`, which defaults to `/`. Use a same-site path starting with one slash. Path segments may contain letters, digits, periods, underscores, tildes and hyphens. Queries, fragments and traversal segments are invalid. RepoMan skips automatic verification for `optional` and `disabled` services. Reports identify skips from a default and include the required `*-exception-reason` for per-site overrides. Use `optional` when telemetry may be present and `disabled` when the site is expected to omit it. Existing domain-specific exceptions in `.repoman.json` take precedence. Domain inventory still includes sites with telemetry exceptions.

Set `websitePolicy.telemetryDefaults` in a repository’s root `.repoman.json` to override the owner default for all of that repository’s sites. For example, `{"websitePolicy":{"telemetryDefaults":{"ga4":"disabled"}}}` omits the GA4 requirement while inheriting the Sentry expectation. A hostname can override either setting. Base the choice on the deployed site’s purpose, access, and privacy needs. GitHub repository visibility does not determine who can visit the deployed site.

The root `.repoman.json` is the shared manifest for website inventory, repository identity and check policy. Store an optional `short-name` there for naming tools. During transition, missing JSON fields can still be read from legacy `.repoman.yaml` and `.repo-metadata.toml` files; migrated repositories use only JSON. Invalid website metadata keeps the check incomplete. RepoMan inspects discovered domains even when the manifest omits them, and `website.domains` reports the omission. When Vercel inventory fails, RepoMan still inspects declared domains and reports incomplete discovery. Unmapped projects and projects without a monitored checkout remain outside the dashboard's repository list. The standalone inventory reports those gaps.

## Live evidence

The sitemap check uses the repository's GitHub remote to verify public visibility and sends an anonymous HTTPS request to `/sitemap.xml` on each permitted mapped custom host. It accepts a well-formed XML document with a Sitemap `urlset` or `sitemapindex` root and the standard namespace. HTTP 404, 410 and HTTP 200 responses without a sitemap document produce findings. Unverified repository visibility, blocked redirects, other HTTP errors and responses exceeding 2 MiB leave the check incomplete. Redirects stay within the repository's permitted mapped hosts. This check uses no browser and does not crawl the URLs listed in the sitemap. See the [Sitemaps protocol](https://www.sitemaps.org/protocol.html).

A bounded HTTPS request checks the verification page before an isolated, nonpersistent native WebKit probe observes ordinary client activity for up to 20 seconds after load, with a 35-second total browser deadline. Services share a visit when their hostname and verification path match. At most four probes run across repository inspections. No saved browser sessions, credentials or consent overrides are used. Top-level redirects must stay within the repository's declared or discovered HTTPS domains. The probe never calls SDK capture, flush or test-event methods; ordinary page visits may generate the site's normal telemetry.

A check passes only when ordinary collection receives a successful response. Explicit collection failures and disabled clients produce findings. SDK configuration alone, queued beacons without response evidence, denied consent, consent banners, silent clients, server-only SDKs, unsupported custom tunnels, authentication, network failures and unavailable evidence remain **incomplete**, never passed. Sentry's normal event/session/transaction envelopes and supported SDK transport callbacks can provide collection evidence. A successful response from an arbitrary proxy is not upstream Sentry proof. Google Tag Manager or Vercel Web Analytics alone does not prove GA4 collection.

Successful ingestion responses establish transport acceptance, not dashboard indexing, retention, correct property/project ownership, or complete error/route coverage. The website checks do not query Sentry project settings or Google Analytics reporting APIs. For a deeper production Vercel audit, use `$private-skills_audit-vercel-ga4` for Google Analytics or `$private-skills_audit-vercel-sentry` for Sentry. Missing initialization on a landing page remains unverified because it can also mean delayed, server-only, consent-gated or unsupported instrumentation.

Account inventory and passive probe results are cached in memory for up to five minutes. A changed verification path or domain set prevents reuse of an earlier probe. Explicit dashboard refresh invalidates inventory and bypasses passive probe caches. Fresh CLI runs bypass probe caches. Responses, DSNs, measurement IDs, payloads and provider diagnostics are not persisted or shown in findings. Website availability and Cloudflare proxy checks remain retired.

## Lighthouse CI coverage

RepoMan also recognizes a direct Node step that runs a tracked script from the
repository root and declares a literal HTTPS target in `LIGHTHOUSE_URL`. The script
must import Lighthouse and pass that environment URL to an awaited audit
call. A post-deployment `workflow_run` can provide this coverage. RepoMan
reads the script without executing it.

RepoMan reads `.github/workflows/*.yml` and `.github/workflows/*.yaml` in the monitored GitHub checkout. It recognizes the shared `tsilva/.github` Lighthouse workflow and the [Treosh Lighthouse CI action](https://github.com/treosh/lighthouse-ci-action), matching explicit HTTPS audit targets to their hostnames. A supported direct [`lhci autorun` command](https://github.com/GoogleChrome/lighthouse-ci) or a Treosh step without explicit URLs counts as build-level setup for a repository with one production hostname. With multiple hostnames, RepoMan needs explicit audit targets to attribute coverage. Dynamic targets and unsupported workflow syntax leave unmatched coverage incomplete.

The check reports each uncovered hostname separately and supports hostname exceptions for intentional redirect aliases. It inspects local workflow definitions without visiting sites or checking published workflow state, run history, or audit scores. Custom wrappers are outside automatic recognition.

## Commands and exceptions

```sh
repoman check --repo /path/to/repository --check website.domains --remote --format json
repoman check --repo /path/to/repository --check website.sitemap --remote --format json
repoman check --repo /path/to/repository --check website.sitemapSubmission --remote --format json
repoman check --repo /path/to/repository --check website.lighthouseCI --remote --format json
repoman check --repo /path/to/repository --check website.sentry --check website.analytics --remote --format json
```

All website checks require `--remote` in the CLI and are skipped in local-only runs. Incomplete evidence exits `3` when no actionable finding exists; findings exit `1` even when other domains are incomplete. Settings exposes each check separately. Domain-specific `.repoman.json` exceptions use the check ID and bare domain as subject, for example:

```json
{"version":1,"exceptions":{"website.sentry":{"example.tsilva.eu":"Intentional server-only reporting; checked separately"}}}
```

Exceptions skip that service's probe when no other selected service needs it and appear in the report. They do not remove domains from inventory coverage. Existing `website.sentry` and `website.analytics` exceptions become active again; old availability and Cloudflare exceptions remain inert.

## Google Analytics traffic in the macOS app

The **Traffic** toolbar tab loads GA4 reports for the selected repository using the approved historical reader and local website bindings. Choose 7, 30 (the default), or 90 complete calendar days and optionally compare the preceding equal-length period. The view shows sessions, pageviews, engagement, coverage, daily sessions, and a sortable website table with full-window active users and sparklines. Click a website row to load its top five session channels and landing pages. Traffic reporting is independent of website collection checks.

All traffic reports exclude activity geolocated to Portugal (`countryId = PT`) before aggregation. This excludes Portuguese visitors as well as the owner's visits. VPNs and unknown locations can still leave personal activity in the reports. See the [GA4 historical dimensions](https://developers.google.com/analytics/devguides/reporting/data/v1/api-schema).

The shared `tsilva/.github` Lighthouse CI workflow blocks Google Tag Manager and Google Analytics network requests during audits to prevent collection. Audits using other configurations or run before that blocking was enabled may still appear in reports. GA4's [automatic known-bot exclusion](https://support.google.com/analytics/answer/9888366) does not provide a Lighthouse-specific guarantee.

Each row filters by one explicitly configured production hostname. Repositories without website bindings show an empty state. To add a site, configure its reviewed property grant, reader allowlist entry, and local binding. Totals, coverage, and the chart include fresh reports, including successful zero-traffic reports. Engagement divides the sum of engaged sessions by the sum of sessions. Active-user counts are distinct per hostname over the selected period. Dates use each property's time zone, and the chart aligns comparison periods by day offset. GA4 consent, blocking, collection gaps, reporting delays, and later revisions still apply.

Open the Traffic tab, select a repository or date range, or use the refresh button to request a report. RepoMan reuses recent results for the selected site and period for one hour, and manual refresh bypasses that cache. Each uncached site uses three `runReport` requests for current totals, previous totals, and daily sessions. Opening a breakdown adds two requests. Failed refreshes preserve the last successful row with a stale label. Closing the app discards the cache.

The app never renews credentials or retrieves keys. For unattended reporting on a Mac with the reviewed broker and existing approved `ga4-reporting` and `ga4-realtime` profiles, run `python3 Tools/install-traffic-renewal.py --check`, then the same command without `--check`. This explicitly installs two user LaunchAgents that invoke the trusted broker's one-shot `refresh` command at login and at minutes 0, 10, 20, 30, 40, and 50. Calendar scheduling catches up missed renewals on wake. Tokens retain their approved 15-minute lifetime and read-only permissions; no reader routes, property grants, credentials or broker metadata are copied into RepoMan. The installer refuses changed existing job definitions and does not approve profiles.

The jobs run independently of RepoMan. `ga4-reporting` supports the app’s historical reports, and `ga4-realtime` supports separately requested reports outside the app. They do not hold the broker's profile lock between renewals, allowing ad hoc approved reporting. A failed renewal exits without opening login prompts or choosing another credential source; the next scheduled run retries. Revoked or expired Google/Infisical logins still need their normal sign-in procedure. Failed readers preserve stale values as described above. Inspect operation and expiry with `infisical-token-broker status ga4-reporting` or `status ga4-realtime`; sanitized broker output is in `~/Library/Logs/RepoMan/`. Keep these jobs active when finishing ordinary report batches; their standing purpose is automatic renewal, rather than a temporary per-chat lease.

The installed job labels are `com.tsilva.RepoMan.token-renewal.ga4-reporting` and `com.tsilva.RepoMan.token-renewal.ga4-realtime`. To disable automatic renewal, explicitly stop each with `launchctl bootout gui/$(id -u)/LABEL` and remove its matching plist from `~/Library/LaunchAgents/`; then deactivate the relevant broker profile when no reports are running. Re-running the installer is idempotent. Run `PYTHONDONTWRITEBYTECODE=1 python3 Tools/test_traffic_renewal.py` for credential-free installation tests. See [Apple's scheduling behaviour](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/ScheduledJobs.html), [GA4 data freshness](https://support.google.com/analytics/answer/11198161) and [Data API quotas](https://developers.google.com/analytics/devguides/reporting/data/v1/quotas).

For a credential-free native-window and cache-state check on macOS 27 with Xcode installed, run `bash Tools/verify-traffic-overview.sh`. It uses synthetic reports and temporary fixtures, verifies cache preservation on failure and period changes, and exits automatically. Set `REPOMAN_SCREENSHOT_DIRECTORY` to an existing ignored output directory to capture the normal and minimum window sizes. The optional `--live=owner/repository` flag exercises the configured approved reader for that repository; renew its access through the approved reporting procedure first. It prints coverage and elapsed time, without report values or provider diagnostics. Use `--demo --traffic` when launching the development app to preview the view with illustrative data. Command-R refreshes traffic when that tab is active.

Create `~/Library/Application Support/RepoMan/analytics.json` with local, reviewed bindings. Keys are lowercase GitHub `owner/repository` identities taken from the checkout's Git remote. The reader paths must be absolute and point to approved, read-only executables.

```json
{
  "reportReader": "/absolute/path/to/approved/ga4/report",
  "repositories": {
    "owner/example": {
      "propertyId": "123456789",
      "hostnames": ["example.tsilva.eu"]
    }
  }
}
```

Set `hostnames` to the production hostnames that belong to the repository. Each report filters by its configured hostname.

The reader accepts `--request-json PROPERTY_ID`, reads the GA4 Data API `runReport` request on stdin, and returns the raw report JSON on stdout. It must accept the Portugal exclusion combined with the hostname filter in an `andGroup`. The reader owns property allowlists and authentication. Configure or renew access outside the app through the approved credential broker.

For a shared runner or a reader with different flags, set `reportArguments` to
replace the default `["--request-json", "{property}"]` arguments. Include
exactly one `"{property}"` token. RepoMan replaces it with the validated
property ID and invokes `reportReader` directly.

## Search Console access

`website.sitemapSubmission` compares the final HTTPS URL of each verified live XML sitemap with the URLs submitted under the effective `websitePolicy.searchConsoleProperty`. Redirect aliases that resolve to the same sitemap share a result within the repository. A successful inventory without the exact sitemap URL produces a missing submission finding. Missing access, an invalid response, or an unverified live sitemap leaves coverage incomplete. Submission under another property and discovery through `robots.txt` are outside this check. See the [Search Console sitemap report](https://support.google.com/webmasters/answer/7451001).

Each dashboard refresh or CLI invocation makes at most one Search Console list request per property. It runs on demand after verifying a live sitemap under that property. Dashboard scans share the result across repositories, including failures.

Configure an approved read-only reader with an absolute executable path. `Tools/read-search-console-sitemaps.py` implements this protocol using an explicitly supplied `SEARCH_CONSOLE_ACCESS_TOKEN`, without OAuth refresh or credential caching. An external executor may supply that environment; the reader never discovers or starts one. For the CLI, set `REPOMAN_SEARCH_CONSOLE_READER` to the approved executable and `REPOMAN_SEARCH_CONSOLE_PROPERTY` to its approved `sc-domain:` property. For the dashboard, set the corresponding `searchConsoleReaderPath` and `searchConsoleProperty` preferences under `com.tsilva.RepoMan` and relaunch. RepoMan runs the reader only when the effective manifest property matches that scope. The reader receives one argument, a Google Sitemaps list URL such as `https://www.googleapis.com/webmasters/v3/sites/sc-domain%3Aexample.com/sitemaps`. The reader owns authentication and must perform one GET with the `https://www.googleapis.com/auth/webmasters.readonly` scope. Its stdout must be a JSON object with an integer `status` and the upstream JSON `body`, for example `{"status":200,"body":{"sitemap":[{"path":"https://example.tsilva.eu/sitemap.xml"}]}}`. An empty successful inventory is valid. RepoMan bounds reader execution and suppresses its diagnostics. Keep credentials in the approved broker and return only the response. See the [Google Sitemaps list API](https://developers.google.com/webmaster-tools/v1/sitemaps/list).

## Standalone Vercel domain inventory

`Tools/vercel_inventory_reader.py` implements the inventory executor interface using
an explicitly supplied `VERCEL_TOKEN` and `VERCEL_EXPECTED_USER_ID`. It verifies
the account before inventory access and supports only account identity, teams,
project listings and domain reads, including the inventories' pagination and
scope forms. The optional `--production-metadata` projection of project listings
supports [Production delivery checks](additional-checks.md#production-delivery).
It emits sanitized variable and deployment metadata without variable values.
It never discovers a CLI login or refreshes credentials, rejects
redirects, and filters unrelated account/project fields from its output. Operators
may select an external executor using the setting above; ordinary default CLI
authentication is unchanged.

The read-only inventory compares assigned `tsilva.eu` domains in accessible Vercel teams with local root metadata and reports unmapped projects:

```sh
python3 Tools/audit-vercel-domains.py --root /path/to/repositories
python3 Tools/audit-vercel-domains.py --root /path/to/repositories --team team-slug --json
```

Requires Python 3.11+, Git, and an authenticated Vercel CLI. It reads assigned project domains, including older deployments absent from `latestDeployments`; it does not edit files or request environment values. Exit codes: `0` means all inventory domains are declared, `1` means coverage gaps, and `2` means the inventory could not be completed. This standalone tool inventories assigned domains, including branch assignments; the dashboard restricts automatic discovery to Production.

References: [Vercel projects API](https://vercel.com/docs/rest-api), [Apple WKWebView](https://developer.apple.com/documentation/webkit/wkwebview/), [Google Analytics setup verification](https://developers.google.com/analytics/devguides/collection/ga4/troubleshoot).
