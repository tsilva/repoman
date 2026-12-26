# Recurring repository reviews

Use [repoman review](fleet-review.md) to evaluate health, telemetry, usage or all three from local evidence.

The fleet tools extend the [published caller comparison](development.md#shared-workflow-impact).
They run separately from the macOS app and never change a monitored checkout.
Use Python 3.11 or newer, PyYAML 6, Git, an authenticated GitHub CLI and
actionlint on a trusted host. Keep private reports outside published trees.

## How a cycle works

1. A host adapter verifies account identity, paginates owned repositories,
   removes archives and checks the protected shared branch. It supplies
   a private bare Git cache. Only the exact published head is analyzed.
2. [The owner policy](https://github.com/tsilva/.github/blob/main/.github/maintenance.json)
   selects the reviewed revision for new callers. The candidate for existing
   callers is the latest published hub revision. The companion owner
   manifest supplies required files, naming and website defaults. A local
   manifest can replace required files and refine web and host policy.
3. `Tools/fleet_review.py` reads immutable caller trees, existing Dependabot
   proposals, effective service expectations, README metadata and check
   rollups. It uses the host's trusted tagline parser and additive setup
   helper. It never imports code from a monitored repository.
4. The provider adapter reads project links, production deployment metadata
   and assigned domains. Explicit project IDs and GitHub links must agree.
   The adapter checks run identity, commit, attempt and conclusion. This is
   provenance evidence only. The release reader still owns promotion, alias,
   cache, source map and asset verification.
5. `Tools/fleet_state.py` records the report and the first observation of each
   continuing issue. Compare the snapshot IDs in the Markdown and JSON
   after an interruption. Only a successful cycle with matching evidence
   is current. Replaced evidence, unavailable inputs and archive transitions
   cannot prove remediation.

## Decision queue

The host checks published heads, rollup states, visibility, metadata and open
PR revisions between full reviews. A changed input triggers another review.
If an input changes during collection, the corresponding proposals are
withheld and the next cycle revisits that repository. Exports require a
successful full review less than 24 hours old, unchanged live inputs, the
same protected hub revision and the original published base.

The private report groups publication drafts by purpose, visibility and
potential effects. Each entry binds a numeric repository ID, branch, revision,
file list and proposal digest. Compare overlapping PRs before preparing
another change. Groups are review aids. Approval, full dependency audits,
minimum package age, exact-head checks and provider authorization still apply.

Routine changes accumulate for a weekly review. New confirmed findings
are eligible for immediate local notification. A PR rebase that preserves
the compared workflow content retains its decision while the exact PR head
in the evidence changes. No match automatically closes a PR.

A private host may supply read-only workflow status and open dependency
alerts. Verify coverage and timestamps before relying on them. A disabled
application workflow can coexist with secret scanning and dependency alerts.
Missing delivery attempt metadata can only be reconciled with an exact
successful first attempt. Later attempts need explicit matching evidence.

## Distribution and review

Group each shared component by previous revision. A direct change, nested
dependency change, contract difference, unresolved input and floating
reference have different review requirements. Preserve working pins when
the static inputs are unchanged. Static matches do not establish runtime
equivalence. Existing read-only jobs following main inherit updates on
the next run. Do not silently convert a pinned job to main.

When a full pin can be replaced unambiguously, the planner validates the
resulting calls, the rest of the workflow contract and actionlint output.
It records the source and result digests and the exact substitutions.
The digests use the JSON encoding from `workflow_impact.digest`. Treat plans
touching release paths, locks, contracts, identity or permissions as
gated even when lint succeeds. Review related open PRs first. Inspect
actions.lock, provider registrations, exact OIDC revisions, rollback and
actual caller CI before adoption. Keep manual dependency review in force.

A trusted operator can use `fleet_export.export` through the host adapter
to reconstruct a selected proposal in private scratch. Recheck the hub
and repository identities before generating a zero-context patch. Test it
with `git apply --check --unidiff-zero` at the recorded base in isolation.
The exporter rejects annotated or nonstandard lines for manual review.
It never applies a patch, approves a PR, publishes code or initiates a release.

## Coverage limits

The GitHub comparison retains its pagination limits for individual PRs
and changed files. Unreadable sources and missing branch heads remain
visible. Provider configuration cannot prove runtime error or analytics
collection, free-tier eligibility, secret provenance, database isolation
or edge cache behavior. Keep the corresponding specialist evidence.
A repository without a verified mapping needs an identity review.

Run the offline regression suite from `Tools/`.

```sh
python3 -B -m unittest test_workflow_impact test_fleet_review test_fleet_decisions test_audit_vercel_domains
```
