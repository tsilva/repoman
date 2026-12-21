# RepoMan development

## Build from source

To build from source, install **Xcode 27**:

```bash
git clone https://github.com/tsilva/repoman.git
cd repoman
open RepoMan.xcodeproj
```

In Xcode, select the **RepoMan** scheme and run it on your Mac.

## Commands

In Codex, `$repoman_build-release` or `/repoman_build-release` builds, verifies, and publishes a
GitHub Release. Request a local build explicitly to keep the artifacts local.
The shell helper below builds local artifacts without publishing.
Xcode puts the app in a `.noindex` build folder so Spotlight and Alfred skip the build copies.
Development builds show a **DEV** Dock badge regardless of their install location.
For an optimized local development installer, pass `--development` to the release
helper; omit it when building production-parity artifacts.

```bash
swift test  # run shared checker and Git integration tests
swift run repoman check --repo "$PWD" --check dependencies.safeguards --format json

# Build the app locally
xcodebuild -project RepoMan.xcodeproj -scheme RepoMan \
  -configuration Debug -derivedDataPath DerivedData build

# Show illustrative data for design review
open DerivedData/Build/Products/Debug.noindex/RepoMan.app --args --demo

# Check native toolbar alignment while resizing and capture the complete window
bash Tools/verify-window-resizing.sh --screenshot "$PWD/.build/native-window.png"

# Verify update replacement and relaunch using disposable demo app copies
swiftc -parse-as-library RepoManCore/AppUpdate.swift \
  RepoManCore/AppUpdateInstaller.swift Tools/VerifyAppUpdate.swift \
  -o .build/verify-app-update
.build/verify-app-update DerivedData/Build/Products/Debug.noindex/RepoMan.app

# Test and package an Apple Silicon DMG with a SHA-256 checksum
bash .agents/skills/repoman_build-release/scripts/build-release.sh
```

## Architecture

The diagram shows discovery and refresh. The [checks and issue-details guide](issues.md) explains detection, evidence, scheduling and the shared CLI. The [scanning performance guide](scanning-performance.md) explains phase timings and benchmarks.

![RepoMan refresh architecture: folder discovery, refresh coordination, Git scanning, and the dashboard](architecture.png)

## Shared CLI

Use `$private-skills_repo-maintenance` from the global `private-skills` collection in Codex for an iterative maintenance pass over selected repositories. The shared skill validates findings, proposes fixes and reruns checks after authorized repairs. The skill assesses checker quality first, repairs confirmed checker problems within the authorized scope, and reruns before recommending repository repairs. Ambiguous policy changes or expanded scope require a user decision. This workflow is maintained in `private-skills`.

The [repository checks workflow](../.github/workflows/ci.yml) runs Swift tests, CLI integration tests and an app build on pushes to `main`. It does not publish releases.

Every Xcode app build includes `Contents/Helpers/repoman`. For an app installed in `/Applications`:

```sh
/Applications/RepoMan.app/Contents/Helpers/repoman --list-checks
/Applications/RepoMan.app/Contents/Helpers/repoman check --repo /path/to/repo --format json
```

The CLI uses the same detectors and repository exceptions as the dashboard. Safeguard exceptions can target individual package settings; introduced-version age exceptions require an exact version. It runs fresh checks without reading desktop preferences or writing inspection caches. By default it does not fetch or change Git state. Add `--fetch` to refresh only remote-tracking refs before checking; branches, tags, index and working files remain unchanged. Add `--remote` to permit read-only GitHub checks through your existing `gh` login and anonymous public-registry and OSV advisory requests; otherwise those checks are explicitly skipped. JSON schema version 3 includes verification-prerequisite coverage separately from maintenance checks and distinguishes `information` from actionable `findings`. Exit codes are 0 when selected checks complete with no actionable findings (informational observations are allowed), 1 when actionable findings exist even with incomplete coverage, 2 for invocation/startup errors, and 3 for incomplete verification without actionable findings. Checks without applicable optional inputs report `not_applicable`; checks deliberately disabled by repository policy report `skipped`. These states are separate from passes. Native Swift/Xcode checks inspect supported package resolutions and local project references without running manifests or resolvers. Python lockfile drift checks cover dependency groups, bounded nested includes, platform-marker declarations and a single matching optional-extra guard conjoined with an environment condition, without running a resolver. Unfetched Git comparisons stay incomplete, with any local-ref findings marked provisional. Fetch failures preserve local results and keep comparisons provisional. A local pass does not establish remote health. File-content and documentation-link checks preserve findings from readable files when another path is unreadable, while keeping coverage incomplete. Documentation links into direct sibling Git repositories are checked for existence without opening their contents; other escapes remain incomplete. See [the report contract and skill integration](issues.md#shared-cli).

## Shared workflow impact

See [Recurring repository reviews](maintenance.md) for automatic enrollment,
change proposals, state and coverage limits.

Use Python 3.11 or later with PyYAML 6, Git and a trusted local object store for the shared repository. The tools read Git objects without checking out or executing workflows. Supply reviewed full commit IDs. Include historical and nested pins outside the default branch in the object store. A shallow clone can leave gaps.

```sh
python3 -B Tools/workflow_impact.py --hub "$HUB" --from "$OLD" --target "$NEW" \
  --component .github/workflows/node-npm-ci.yml
python3 -B Tools/test_workflow_impact.py
```

For the owner's published inventory, use an already authorized GitHub CLI with read access to repositories, contents and pull requests. The following command queries the signed-in user's owned tsilva repositories, excluding archived repositories. Keep JSON private. It contains repository names, file paths, commit IDs and fingerprints.

```sh
python3 -B Tools/published_fleet.py --hub "$HUB" --target "$NEW" > "$REPORT"
```

- `repositories` identifies each default head, workflow references, manifest and delivery inventory, coverage gaps and per-file Dependabot changes. Repository metadata can change during the read. The live hub registry is independent of the proposed target. Registration does not prove deployment.
- `groups` compares each external component and base against the target once. Each caller retains its own head, location, source and contract fingerprint. A floating main resolves to the observed main revision only. Use `--mandatory COMPONENT` to flag an owner-required update, including identical source. Check whether each caller is authorized separately.
- `proposed` compares the first parent of the first PR commit with its head. One PR may contain several changes. Check unique repository and PR number pairs, base movement, changed call structure and unrelated changes before review. The maximums are 50 open PRs per repository and 30 changed files per PR. Truncation is reported.
- Direct changes include the referenced workflow or whole action directory. Nested changes include same-revision workflow calls, shared actions, resolved nested pins and selected workflow lock entries. A local step following checkout can come from the caller. Confirm that checkout and inspect its hooks separately. Directory comparisons deliberately include tests and registry rows for other callers. Contract hashes include job names, input definitions, events and permission boundaries.
- Static equality never approves skipping a security update. Shell execution, dynamic paths, external dependencies, effective permissions, required checks, OIDC claims, caller checksums, provider registrations and actual CI results need independent evidence. Review missing or ambiguous dependencies even when another changed path is known. Exit 3 preserves partial coverage. Exit 0 means the comparison ran, even if changes need review. An invocation or inventory error produces no usable report.

Recheck the exact head, base and target before acting. These tools change no Git refs, approvals, deployments or update policies.
