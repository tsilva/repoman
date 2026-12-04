# Repository manifest

Use one optional root `.repoman.json` for repository identity, production websites
and repository check policy. Repositories using only defaults need no file.
The manifest is data, never executable configuration. Other tools can read its
identity fields without installing RepoMan.

```json
{
  "version": 1,
  "short-name": "example",
  "tagline": "Build and ship with confidence",
  "github-url": "https://example.com/",
  "websites": {
    "example.tsilva.eu": {
      "url": "https://example.tsilva.eu/",
      "ga4-expectation": "required",
      "sentry-expectation": "required"
    }
  },
  "ci": {
    "commands": [
      {"id": "test", "command": "pnpm test"},
      {"id": "lint", "command": "pnpm lint"}
    ]
  }
}
```

- `version`: `1`; older policy-only files may omit it.
- `short-name`: optional repository label matching `[A-Za-z0-9_-]{1,20}` for chat
  titles and skill prefixes. It never changes Git identity, paths or remotes.
- `tagline`, `github-url`: expected README and GitHub About metadata.
  JSON `"github-url": null` requires an empty GitHub Website field; omitting the
  key leaves that check inapplicable.
- `vercel-project-id`, `websites`: explicit production project binding, domain
  inventory and telemetry policies. An empty `websites` object declares no custom
  domains. See [website checks](website-checks.md).
- `productionVariableExceptions` records owner-approved provider-managed
  Production variables outside the published Infisical allowlist. It maps an
  exact Vercel project ID to a map of variable names. Each entry supplies
  `type` (`config` or `secret`), its provider or integration `source`, and the
  `ownerApproval` GitHub URL for the issue, pull request, commit, or pinned file
  that records the decision. Publish the record on the default branch and keep
  values out of the manifest. Each binding still has to meet its type and scope
  requirements. See [Production checks](additional-checks.md#production-delivery).
- `ci.commands`: local verification commands that routine GitHub Actions jobs
  must invoke. These take precedence over component inference and
  `ci.components`. See [declared local commands](additional-checks.md#declared-local-commands).
- `ci`, `exceptions`, `stashAgeDays`, `maximumTrackedFileBytes`, `notebooks`:
  existing check requirements and preferences. See [check policy](additional-checks.md#repository-configuration).
- `requiredFiles`: ordered rules for `files.required`. A rule names the requirement,
  lists accepted root filenames in `names`, and can set `severity` to `information`,
  `attention` (default), or `blocked`. Set `caseInsensitive` to match regardless
  of case, or `allowExtensions` to also match a listed name followed by a dot and extension.
- `staleBranchAgeDays`: inactivity threshold from 1 to 3650 days for the stale
  branch check and dashboard count. Defaults to 90 days.
- `generatedFilePaths`: up to 64 literal repository-relative paths. A path
  covers itself and its descendants. The check flags tracked entries and
  existing untracked files lacking repository `.gitignore` coverage. This list
  adds to built-in generated paths.
- `websitePolicy.allowedDomains`: apex domains whose exact hosts and subdomains
  are eligible for production checks. Without an allowlist, eligible public
  custom domains are accepted.
- `websitePolicy.searchConsoleProperty`: optional `sc-domain:` property for sitemap
  submission checks. The property must match the approved reader's scope.
- `websitePolicy.telemetryDefaults`: defaults for `ga4` and `sentry` on declared
  and discovered production sites. Each accepts `required`, `optional`, or
  `disabled` and defaults to `required`. Site entries can override either service.
- `privateNamePrefixes`: up to 32 unique literal, case-insensitive name prefixes
  that require private GitHub visibility. The check matches checkout and GitHub
  repository names. The built-in `private-` prefix always applies.

## Shared policy

Store fleet defaults at the root of the GitHub owner's `.github` repository.
RepoMan applies built-in defaults, then shared policy, then the inspected
repository's `.repoman.json`. Object settings merge by key. `privateNamePrefixes`
combines shared and repository prefixes. Other local lists replace shared lists.
Set `requiredFiles` to `[]` to clear the shared file list.
For example, the following manifest requires either `README.md` or `README.rst`.

```json
{
  "version": 1,
  "requiredFiles": [{ "name": "README", "names": ["README.md", "README.rst"] }]
}
```

Shared settings include `requiredFiles`, `staleBranchAgeDays`, `generatedFilePaths`,
`websitePolicy`, `ci`, `stashAgeDays`, `maximumTrackedFileBytes`, `notebooks`,
and `privateNamePrefixes`.
Use `generatedFilePaths: []` in a JSON manifest to clear inherited extra paths.
RepoMan reads names, descriptions,
website metadata, and exception reasons from each repository.

The desktop issue scan and CLI `--remote` read the owner's published default
branch through GitHub. The local CLI can read the working-tree manifest in a
sibling `.github` checkout whose GitHub origin matches the owner. A CLI run
without a verified sibling uses repository settings and built-ins and reports
that published policy was skipped. Reports record the shared source and mark
affected checks incomplete when an attempted read or validation fails.

Exception reasons and recorded website observations remain explicit data. A
recorded observation does not replace live verification. Unknown policy fields,
invalid values and duplicate JSON keys leave checks incomplete.

## Migrating older manifests

RepoMan temporarily supports missing metadata through legacy `.repoman.yaml`
and `.repo-metadata.toml` readers. Explicit JSON values take precedence, including
`null` and an empty website inventory. Malformed JSON never triggers fallback.
New and migrated repositories should contain only `.repoman.json`.

After synchronizing the selected checkout and reviewing its instructions, preview:

```sh
python3 Tools/migrate-manifests.py --repo /path/to/repository
```

Apply with an independent backup directory outside the selected repositories:

```sh
python3 Tools/migrate-manifests.py --repo /path/to/repository --apply --backup-dir /path/to/backups
```

Repeat `--repo` for explicitly selected repositories. The Python 3.11+ helper
supports the historical scalar/block-mapping YAML subset. It rejects conflicts,
unknown TOML fields, duplicate keys, unsafe files and changed inputs. Existing
check policy, reasons, short names, URLs, telemetry policy and observation dates
are preserved. Legacy domains become website entries; disagreeing domain
inventories require review. Original bytes and a hash receipt are saved before
replacement; legacy files are removed only after successful JSON readback.
The helper changes no branches, index entries, commits or remotes.
