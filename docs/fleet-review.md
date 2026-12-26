# Review the fleet from the CLI

Build with `swift build --product repoman`. Use `.build/debug/repoman`
from the checkout or the helper embedded in a build with `review --help`.
The commands read a [fleet snapshot](maintenance.md) and optional observations.
They do not start a scan, execute repository code, make network calls,
change CI, create schedules or write a report to disk.

```sh
repoman review health
repoman review telemetry --repo example --host www.example.org
repoman review costs --provider cloudflare --evidence usage.json
repoman review all --state-dir /path/to/private/state --format json --evidence -
```

Use repeated `--repo NAME` and `--exclude NAME` for repository names, and
`--host HOST` for production hosts. Filters intersect. The provider filter
selects cost providers only. Costs use shared account totals even with a
project selection. Never add attributed project amounts to the shared total.
The caller must supply a trusted, authorized inventory with retired and
archived identities already removed. Apply the same exclusions to observation
collection before making any targeted provider request.

The default state directory is `~/Library/Application Support/RepoMan/Maintenance/state`.
The reader checks `health.json` and schema 1 `state.json`, including the existing
Python proposal checksum, member IDs and published heads. The checksum covers
decision inputs. It does not authenticate the file or cover all provider data.
Use protected local storage. Discovery must be within two hours and a full review
within 26 hours. A running scan becomes stalled after 90 minutes. Blocked rows
and observation-only forks are held. Scope and coverage gaps remain visible.
Shared costs can run without a snapshot. Project attribution needs an eligible repository.

## Maintenance in the Mac app

Open **Repositories > Maintenance** with Shift-Command-M. The window runs
the embedded CLI against the latest local report. Reload after a new review.
Findings, decisions, coverage gaps and verified checks are separate. Search
by repository, provider or check. Expand a decision for the published revision,
PR head and matching paths where available. Held repositories are excluded
from decisions. The app never publishes, runs a provider client or changes
a schedule. Its local view cannot verify a new push.

## Dependabot reconciliation

The periodic collector binds proposed changes to numeric repository IDs,
published heads and reviewed files. It compares current Git trees for
same-repository Dependabot PRs targeting the default branch. Full tree equality
includes modes, nested directories and every tracked file. An identical tree
with successful check rollups on both revisions is a **closure review candidate**.
Review the author, merge requirements, individual checks, advisories and
latest revisions again before any action. No status constitutes approval.
A static workflow match still requires runtime and trust review. A rebase,
missing result or closed PR alone never establishes a fix.

For an additional live comparison without changing the saved snapshot run
`python3 -I -B Tools/live_review.py health` on the approved host. This uses
the installed maintenance GitHub reader. It checks the current branch,
visibility, bot identity, head, base and full changed-path digest. Partial
lists and changed inputs stay on hold. Missing live evidence never falls
back to the periodic check. Run the existing native audits and review every
new version and its dependencies manually after the 24-hour minimum.

The CLI JSON field `decisions` groups work by action, visibility and potential
release effect. Members carry exact base revisions, PR heads when applicable,
and file or proposal digests. Workflow filenames only give an initial indication
of release risk. Check actual triggers and provider access before proceeding.

## On-demand provider collection

For an authorized live review use the separate host launcher in this checkout.
Use the trusted Python 3.11 interpreter from the existing maintenance installation.
Build the CLI first. No scheduled task or background service is installed.

```sh
python3 -I -B Tools/live_review.py telemetry
python3 -I -B Tools/live_review.py telemetry --repo example --host www.example.org
python3 -I -B Tools/live_review.py all --evidence - < approved-aggregates.json
```

The launcher also supports `health` and `costs` and the CLI's filters and output formats.
It never implicitly combines old observations with a new collection.
Supply any separately authorized site observations and usage on stdin.
Use the connector procedure below to gather charges. A local invocation
without a connected host cannot obtain billing data by itself.

The launcher reads the content-verified helpers of the existing private
maintenance installation and the current snapshot. It uses the installation
metadata to locate the helpers only. It never invokes a maintenance cycle.
`repoman review telemetry --format requests` produces the restricted
request list. It includes only required services on eligible, verified
deployments. The host checks current owner and archive status, exclusions
by name and identity, the current production target, the project and domain
binding, deployment ID, SHA, run and attempt before targeted queries.
It uses only the approved inventory reader and existing reporting profiles.
The CLI checks the snapshot and exact request again when ingesting results.
Changed inventory or an unavailable profile leaves a gap.

* **GA4** uses a unique property in the host reporting inventory and one of
  the two historical profiles. It requests seven complete Lisbon calendar
  days with an exact case-sensitive hostname filter and no country exclusion.
  Thresholded, sampled or ambiguous responses are incomplete. A host total
  cannot establish a release receipt or duplicate views on one document.
* **Sentry** requires the reviewed MCP catalog and organization and the
  project registry at the snapshot's shared revision. It requests only
  the seven-day production error count for the deployed SHA. A project
  aggregate does not establish a browser receipt or prove transport.
* No reader opens a site, changes consent, submits errors or writes settings.
  Unavailable readers do not trigger alternate credentials. Check the
  approved route before another run. A reader gap is distinct from a
  zero count. The per-site checks still require independent evidence.

### Local telemetry bindings

The host launcher can read an optional owner-only `telemetry-bindings.json`
beside `analytics.json`. Use a regular file with mode 0600. The object has
`schema` 1 and a `repositories` map keyed by decimal repository ID. Each entry
must match the verified numeric `githubRepositoryId`, full `repository`,
`vercelProjectId` and one exact hostname in `productionDomains`. Keep this
file outside Git. Store only identifiers and labels, never credentials.

For a historical property label which differs from the production hostname,
set `historicalLabel` and the matching string `propertyId` after verifying
the production stream. The reader still requires a unique approved historical
route, rejects conflicting app mappings and filters by the live hostname.
For a site missing from the shared Sentry registry, verify project ownership
and match production releases to successful deliveries before setting
`sentryProject`. A local entry cannot replace an existing shared entry or
recover from a failed catalog check. Searches start at least eight seconds
apart to limit load from isolated MCP handshakes. Reader failures leave
uncollected results explicitly incomplete.

### Connected hosting account

In a host with an approved Vercel billing connector, import
`reviewWithCharges` from [the adapter](../Tools/vercel_charges.mjs).
Provide the verified team slug, bind `listBillingCharges` to the connected
read-only billing tool, and bind `runReview` to a trusted launcher invocation
with the JSON string as standard input. For example, with a host-provided
`run` that accepts an argument array and stdin, use

```js
await reviewWithCharges({
  listBillingCharges, slug,
  runReview: stdin => run(["python3", "-I", "-B", "Tools/live_review.py",
                            "all", "--evidence", "-"], {stdin})
})
```

Run only for a selection that includes Vercel. Preserve exit codes 1 and 3
and inspect `chargesAvailable`. One daily charge bucket is requested. The
adapter uses the actual returned service period and checks counts, billed
and effective amounts against service totals by currency. Only a recent,
complete day is accepted. This is a shared subtotal, including any shared
account overhead. It is neither a cycle total nor a quota measurement.
Project samples never enter the CLI. Keep billed and effective amounts
separate. No invoice or billing settings are modified.

For selected Cloudflare and Neon accounts the host launcher looks for a
dedicated approved `usage` profile under `~/.config/infisical/repoman-PROVIDER-usage`.
The only invocation is `python usage.py` through the scoped runner.
A missing or rejected route leaves the provider incomplete. Supplying a
shared aggregate skips that provider's live request. Never reuse database,
storage or deployment credentials.

[The Cloudflare client](../Tools/cloudflare_usage.py) runs from a protected
host installation with the verified account ID in a pinned `account.txt`.
Allow only the query-free [current billing period endpoint](https://developers.cloudflare.com/api/billing/usage/methods/get-v1/).
The client reports subtotals by currency and consumed quantities by service
and explicit unit over closed charge periods. It omits quantities with
implicit units and ignores pricing quantities and cumulative columns.
Raw records, zone names and subscription identifiers stay out of the report.
An empty result cannot establish zero spend.
Check physical quotas independently. For Neon verify organization eligibility
for the [consumption API](https://neon.com/docs/guides/consumption-metrics)
before provisioning. Never wake a database for a usage check.

The [Neon reader](../Tools/neon_usage.py) requires a separately approved
sandbox, pinned organization in `account.txt` and a proxy restricted to
the consumption history v2 projects endpoint. The proxy must enforce the
organization, fixed daily metric set, previous UTC day and opaque pagination
cursor. Do not substitute a general API token or a database connection.
Free organizations cannot use this endpoint. For eligible organizations
the reader emits only shared numeric amounts, without project names or
identifiers. The previous completed day is partial coverage. Empty data,
repeated cursors and incomplete pagination cannot establish zero usage.
The client makes no price, quota or invoice assumptions.

Run the offline adapter tests with `python3 -B Tools/test_live_review.py`,
`python3 -B Tools/test_hosting_usage.py` and `node --test Tools/test_vercel_charges.mjs`.

## Input from approved readers

Without `--evidence` the reader uses `observations.json` in the selected
state directory when present. An explicit file or `--evidence -` on stdin
replaces that source. Pass a single schema 1 JSON object.
Use redacted, verified aggregates. Never include credentials, service IDs,
event contents, sensitive URLs or raw API responses. The input is limited
to 4 MB and each snapshot file to 32 MB. Use UTC RFC 3339 whole seconds.
All observation arrays are optional. These synthetic values illustrate the format.
Replace the dates, limits and release with actual observations.

```json
{
  "schema": 1,
  "sites": [{
    "host": "www.example.org",
    "release": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "observed": "2026-01-08T12:00:00Z",
    "available": true,
    "protected": true,
    "assets": true,
    "promoted": true,
    "fresh": true,
    "issues": 0,
    "ga4": {"configured": true, "transport": true, "receipt": true, "pageViews": 1},
    "sentry": {"configured": true, "transport": true}
  }],
  "usage": [{
    "provider": "cloudflare",
    "account": "team",
    "metric": "requests",
    "unit": "requests",
    "kind": "fixed",
    "start": "2026-01-01T00:00:00Z",
    "end": "2026-02-01T00:00:00Z",
    "observed": "2026-01-08T12:00:00Z",
    "used": 25,
    "limit": 100,
    "charge": 0,
    "currency": "EUR",
    "representative": true,
    "complete": false
  }]
}
```

### Health and telemetry

Use one observation per host and deployed Git SHA. A matching verified
run and attempt, ready deployment, domain assignment and recent evidence
are required. An absent provider attempt matches only a first attempt.
An observation on main cannot stand in for a different deployed commit.
Health accepts observations up to 26 hours old. Telemetry accepts up to
seven days. When combining measurements use the oldest observation time
and omit anything that cannot be tied to the release.

Each site flag means the corresponding check passed. Use `false` only for
a confirmed failure and omit unknowns. Availability and protection mean
the expected response and access policy, including signed-out redirects
on restricted sites. Assets means the exact R2 manifest and public CDN
passed before staging. Promotion and freshness refer to the same deployment.
Issues counts actionable production Sentry issues. Review grouped advisories,
open PRs, CI rollups, private application workflow settings, onboarding and
draft references against the full report before taking action.

For each service distinguish setup, normal runtime transport and provider
receipt. Only mark receipt true with matching provider evidence for the
intended destination and release. A quiet period, unavailable property,
consent block or processing delay is unknown. Use `pageViews` only for
a single observed document. Optional services may be absent. Unexpected
instrumentation or collection while disabled is a finding.

### Costs

Use `vercel`, `cloudflare` or `neon`. Provide opaque account aliases,
a metric, unit and reporting window per resource. Omit `repo` for shared
totals and set it to the repository name for project attribution. Keep
amounts in consistent units. Supply charges together with an uppercase
currency. Use `complete` only for verified coverage of usage and costs.
Missing limits remain unknown. A zero allowance has no percentage.
Use only current windows and measurements no older than 31 days.

Review headroom from 70% used, with higher urgency from 90%.
A representative fixed window of at least one elapsed day permits a
linear projection. Rolling windows and retained storage do not. Use
`rolling` and `retained` respectively. Use `closed` for partial metered
totals with a known cutoff no more than 48 hours ago. The cutoff cannot
follow the observation. Omit limits and forecasts for those totals.
The CLI never extrapolates money
from usage or sums accounts, currencies, or overlapping windows.

## Results

JSON schema 1 contains the mode, snapshot identity when applicable,
eligible and held counts and review items. Each item gives the area,
scope, check, status, detail and any measured values. Exit 0 means no
finding or known coverage gap for the evaluated checks. Exit 1 means
findings, possibly alongside gaps. Exit 2 means invalid options or input.
Exit 3 means incomplete verification without findings. Inspect every
incomplete item before relying on the result. No exit status authorizes
a repair, publication, service change or deployment.
