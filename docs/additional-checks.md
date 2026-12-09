# Additional repository checks

RepoMan registers deterministic checks in Issues and Settings. The dashboard may fetch remote-tracking refs and read GitHub metadata; the shared CLI fetches remote-tracking refs only with `--fetch` and permits GitHub, Vercel inventory and passive live-site reads only with `--remote`. Neither installs packages, runs project scripts, changes working files or publishes anything. Checks and repository-owned exceptions are shared through RepoManCore; see [the CLI contract](issues.md#shared-cli).

Optional access files, naming policies and absent Actions workflows report **not applicable** when out of scope. Notebook hygiene reports **skipped** until enabled, then **not applicable** if no notebooks exist. Required missing inputs remain findings or incomplete.

Dependency checks return **not applicable** when no supported manifests are present; they do not validate Swift or other unsupported ecosystems. Missing or unreadable tracked inputs remain **incomplete**, with the repository-relative path in their diagnostics.

Routine CI coverage excludes literal false job/step conditions and jobs depending on disabled jobs. Unevaluated conditions, missing dependencies and dependency cycles stay incomplete when no independent unconditional validation is recognized. Trigger filters and shell control flow are not fully interpreted.

Temporary and global tool-install exceptions in `dependencies.manager` require a
simple command. Shell operators, escapes, command/arithmetic substitutions,
process substitutions and backticks cannot use these exceptions to hide a project
installation. Workflow fixtures are parsed, never executed by this check.

## CI components and expected jobs

### Declared local commands

Use `ci.commands` in the root `.repoman.json` to make the commands that
contributors run locally the basis for `ci.coverage`. RepoMan checks that a
routine GitHub Actions job invokes each declared command with the same
arguments and working directory. The command can use any language or tool.
Its implementation determines which suites or checks run.

```json
{
  "version": 1,
  "ci": {
    "commands": [
      {"id": "web-test", "command": "pnpm test"},
      {"id": "python-test", "command": "uv run pytest", "workingDirectory": "api"},
      {"id": "rust-test", "command": "cargo test --workspace", "workingDirectory": "worker"}
    ]
  }
}
```

Declare 1 to 64 commands with unique IDs. The working directory defaults to the
repository root. Use a literal executable and arguments in a standalone
workflow `run` step, or put each command on its own line in a literal `run: |`
block using recognized external tools such as `pnpm` and `cargo`. Simple
quoting and differences in whitespace between arguments are supported. Disabled
steps and steps or jobs with
`continue-on-error: true` do not satisfy a declaration. Dynamic commands,
custom shells, folded multiline blocks and shell control flow can leave
verification incomplete. RepoMan does not run the commands or inspect their test
discovery.

### Component-based coverage

Repositories without `ci.commands` continue to use component-based coverage.

`ci.coverage` assesses every detected Python, JavaScript and Swift component separately, matching literal workflow/job/step working directories and recognizable commands, including `uv run` with a quoted `--exclude-newer` value. The `uv --config-file PATH run` and `uv run --config-file PATH` forms accept a literal path in separated or equals form, including quoted paths without shell operators or escapes. Missing values, variable expansion and option-looking values do not count as validation. The documented shared Node and pnpm job on `tsilva/.github@main` can establish coverage when the caller’s `node-pnpm-checks/action.yml` contains a recognized unconditional check in the matching directory. Native `node --test` counts as JavaScript test validation; echoed commands and reporter/name-pattern options alone do not. Direct literal `python`, `python3` or version-qualified Python commands can count as test validation when a tracked script declares an undecorated `unittest.TestCase` with test methods and a final guarded `unittest.main()` call. This bounded subset requires an unconditional same-repository checkout of the current revision at the workspace root, a matching component working directory, static standard-library imports, and supported literal module setup. RepoMan parses at most 256 KiB per script with isolated system `/usr/bin/python3` (`-I -S -B`), a three-second deadline and no inherited credentials; it never executes repository Python. It checks import-shadowing paths and caches at most 32 script inspections per coverage check. Missing Python, custom imports/setup, help or extra arguments, `load_tests`, skipped/decorated tests, suppressed exits, tolerated workflow failures, nonstandard shells, unsupported checkout layouts and ambiguous syntax remain incomplete. Structural recognition establishes a test invocation, not test quality or runtime success. Default coverage requires one routine validation per component; `.repoman.json` can require explicit `test`, `build`, `lint` and `typecheck` categories. Repository policy may also describe generic components. Supported unconditional jobs and dependencies count; disabled jobs do not. Dynamic directories, custom wrappers, unknown conditions and unsupported syntax remain incomplete, preserving known missing-component findings.

`ci.expectedChecks` is an opt-in remote check. It verifies each published branch commit against declared job names and optional workflow, event and publisher identities. Missing jobs and unexpected skipped/neutral results need attention; pending, ambiguous or unavailable identities stay incomplete. Failed jobs remain visible through `ci.failing`. The default accepted conclusion is `SUCCESS`; repositories can explicitly accept `SKIPPED` or `NEUTRAL` for jobs where nonexecution is intentional. Failure conclusions cannot be accepted. CI status reads are shared within one inspection.

```json
{
  "version": 1,
  "ci": {
    "components": [{"path": ".", "ecosystem": "swift", "requires": ["test", "build"]}],
    "expectedChecks": [{"name": "check", "workflow": "Repository checks", "event": "push", "app": "github-actions"}]
  }
}
```

Component paths must be literal repository-relative paths. Ecosystems are `python`, `javascript`, `swift` or `generic`. At most 64 components and 64 expected checks are supported. Duplicate identities, unknown fields and invalid conclusions make verification incomplete. This policy does not change GitHub branch protection or execute project commands.

## Detectors

| ID | Check | Evidence and scope |
| --- | --- | --- |
| `website.domains` | Production website coverage | Reports public Vercel production projects missing a permitted custom production domain, and permitted assigned domains missing from repository metadata. Incomplete inventory or inconclusive public access stays incomplete. |
| `production.delivery` | Published Production secret delivery | Checks the published GitHub workflow, job-scoped OIDC, immutable shared workflow pin, and caller-specific Infisical key allowlist. |
| `production.vercelVariables` | Vercel Production variable coverage | Compares project variable metadata with the published allowlist and documented provider bindings. |
| `production.vercelSeparation` | Vercel Require Separate Values | Checks the team's setting when the selected reader exposes it explicitly. |
| `production.vercelGit` | Published Vercel automatic Git deployments | Checks the published Git setting in the matched project's configured root. |
| `production.vercelProvenance` | Live Vercel Production build provenance | Correlates the alias-assigned Vercel Production target with prebuilt metadata and exact-commit GitHub Actions build and upload evidence. |
| `website.sentry` | Sentry reporting | Passive live client and successful ordinary ingestion response. Configuration, consent gates, silent SDKs and custom tunnels without upstream evidence remain incomplete. |
| `website.analytics` | Google Analytics collection | Passive Google tag and successful ordinary collection response. Queued beacons, denied consent and unavailable response status remain incomplete. |
| `dependencies.vulnerabilities` | Locked dependency vulnerabilities (OSV) | Complete current npm lock v2/v3, pnpm v9 and uv v1 inventories, plus bounded offline selected Go module graphs, including transitives and unignored pending inputs. Anonymous public-registry identity evidence precedes OSV queries. Requires CLI `--remote`, no Git base. Schema-3 `dependencyVulnerabilities` binds HEAD, input hashes, time, versions, matched IDs, aliases, withdrawals and incomplete reasons. Known high/critical advisories are blocked; other or unknown severities need review. Missing/unsupported locks, sources or provider evidence stay incomplete beside known findings. No installs, repository execution or vulnerability waivers. Pip requirements and other ecosystems are outside coverage. |
| `dependencies.swiftResolution` | Swift package resolution | Static literal SwiftPM and Xcode Git-package declarations, tracked Package.resolved schemas 1–3, revision/branch/exact/stable version-range consistency. Leaf apps and executables require resolution files when external packages exist; libraries do not impose their own locks on consumers. URLs and credentials are withheld. No manifests or resolvers execute. |
| `files.swiftProjectReferences` | Swift and Xcode references | Explicit Swift target/local-package paths and supported Xcode group-relative/SOURCE_ROOT file references. SDK and build-product references are excluded. Missing paths are findings; unreadable inputs, cyclic graphs and unsupported expressions retain incomplete coverage beside known findings. |
| `dependencies.manager` | Package-manager mismatch | JavaScript `packageManager` versions, competing lockfiles, and recognizable CI installation commands. A root project with no declared manager is reported for review. Installs in other working directories and simple global or explicit runner-temporary tool installs are skipped. |
| `dependencies.safeguards` | Dependency safeguards missing | npm `min-release-age >= 1` day and lifecycle-script settings; pnpm workspace `minimumReleaseAge >= 1440` minutes and exotic dependency blocking, plus pnpm 10 `.npmrc` compatibility settings; Bun repository-owned `install.minimumReleaseAge >= 86400` seconds, age exclusions, lifecycle-script suppression (`install.ignoreScripts` or `.npmrc`) and CI overrides; effective uv cutoff and bad-package constraints; tracked pip constraint references. |
| `dependencies.lockfile` | Missing or untracked lockfile | Dependency manifests without a matching Git-tracked lockfile in their directory or workspace ancestors. Git-staged lockfiles count as tracked; the ordinary uncommitted-change check still applies. |
| `dependencies.sources` | Dependency exceptions need review | Direct URL/Git/path dependencies, custom indexes and dependency age exclusions. Ordinary registry dependencies and explicit `workspace` references are exempt. Configuration credentials are never included in evidence. Age overrides have individual subjects such as `pyproject.toml#tool.uv.exclude-newer-package.example`, so an approved package does not exempt other packages or direct sources. |
| `ci.mutableActions` | Actions references are mutable | External mutable step actions, reusable workflows without exact SHAs, and Docker actions without SHA-256 digests. Local references and documented shared hub workflow entry points follow their own policy. A supported generated lockfile pins enrolled steps to the recorded commits. |
| `ci.suppressedFailures` | Validation failures are suppressed | Recognizable validation commands in jobs/steps with `continue-on-error: true`, or commands using failure suppression. Optional diagnostics without recognizable validation commands are skipped. Validation using `set +e` remains incomplete because wrappers may capture and propagate its status; known suppression findings are retained. This is a conservative configuration check, not shell control-flow analysis. |
| `skills.naming` | Skill naming rules | Current tracked and unignored untracked custom entrypoints under root `skills/` and repository-local `.agents/skills/` or `.codex/skills/`, including agent subfolders. Requires `<repo>_<skill>`, one underscore, lowercase hyphenated components, at most 64 characters, directory/frontmatter identity, discovery-link basename identity and an explicit matching invocation in an optional `interface.default_prompt`. Reusable skills have no prefix exemption. Resolves a valid top-level root `.repoman.json` `short-name` first, otherwise the configured remote repository name, otherwise the Git-root directory; lowercase labels normalize underscores to hyphens. Invalid metadata falls back to the repository identity; ambiguous labels or names over 20 characters remain incomplete without guessing an abbreviation. Provider/system/vendor/plugin/fixture roots are excluded; external discovery-link contents are never opened and their owner prefix is not changed. Root `AGENTS.md` naming overrides, global installed-host discovery and arbitrary prose references are outside this static check. Unsupported name/prompt syntax, deleted/unreadable files and limits retain known findings with incomplete coverage. Exact finding subjects support reasoned `.repoman.json` exceptions. No skills, model calls, resolvers or writes run. |
| `files.generatedTracked` | Generated and ignored files | Blockers include any tracked path covered by a repository `.gitignore` rule, any tracked generated path, and any untracked generated file without `.gitignore` coverage. Generated paths include dependency directories, Python bytecode and caches, `.venv`, Swift `.build`, Next.js `.next`, Ruff `.ruff_cache`, Xcode DerivedData, `.DS_Store`, and extra literal paths from `generatedFilePaths`. Git evaluates root and nested `.gitignore` rules, including negation. Machine-local excludes do not count. Each path has one finding. |
| `access.configuration` | Runbox access inventory | Optional root `.runbox.yaml`: integer version 1, named block-mapped profiles/bindings/brokers and default profile membership. Metadata-only inventories are allowed. Reports retired access filenames without reading their contents. Supports block YAML inventory headers; nested execution/provider schemas are not validated, unsupported inventory syntax stays incomplete. Never launches Runbox, contacts a provider, resolves secrets or prints values. |
| `access.localPrivacy` | Machine-local access approvals | Compatibility check ID retained for existing policies/CLI callers; reports not applicable because machine approvals live outside the repository. Shareable `.runbox.yaml` metadata is not required to be ignored, untracked or mode 0600. No approvals or credential stores are read. |
| `github.dependabotAlerts` | Open Dependabot security alerts | Read-only GitHub GraphQL inventory of open alerts on the published dependency graph. One finding per alert; high/critical are blocked, low/moderate need attention. Requires `gh` access and CLI `--remote`. Checks whether alerts are enabled, follows at most ten pages of 100 alerts with a 60-second pagination budget (each in-flight request has its own 15-second bound), detects count changes and nonadvancing cursors. Failures retain known alerts and incomplete coverage; zero alerts requires an enabled, complete inventory. No local dependency audit or exploitability claim. |
| `git.oldStashes` | Old stashes | Stashes at least 30 days old, showing their commit hash and up to ten affected paths, including untracked paths. Identity uses the commit hash, not the changing stash index. |
| `git.unfinishedOperation` | Git operation unfinished | Unmerged index entries; merge, rebase/am, cherry-pick, revert or sequencer markers; detached HEAD. Inspection works with Git-managed separate Git directories and linked checkouts. |
| `docs.readmeTagline` | README tagline drift | The local root README's marked tagline must match `tagline` in `.repoman.json`. A missing README or marker pair is a finding. |
| `github.description` | GitHub description drift | The GitHub description must match `tagline` in `.repoman.json` when set. Otherwise it is compared with the marked README tagline from the latest published default-branch commit. |
| `github.website` | GitHub website URL drift | The Website field in GitHub's About panel must exactly match `github-url` in `.repoman.json`. An explicit `null` requires an empty Website field. An omitted key leaves the check inapplicable. |
| `github.privateVisibility` | Private repository visibility | A matching local name requires every fetch and push destination to be private on GitHub. A GitHub repository name can also match independently. Prefixes match case-insensitively and include `private-` plus shared and repository `privateNamePrefixes`. `PUBLIC` and `INTERNAL` produce a blocked finding per `owner/repository`. Aliases are deduplicated case-insensitively. Unsupported destinations for matching local names and unreadable remote configuration remain incomplete. Repositories without remotes and unrelated names are inapplicable. |
| `docs.brokenLinks` | Broken local documentation links | Markdown inline/reference links, HTML image/link references, and relative skill references in root AGENTS.md. Checks root README variants, AGENTS.md, tracked SKILL.md files and tracked Markdown under docs/. Resolves paths relative to each document and decodes percent-encoded filenames. Skips external URLs, site-root routes, fragments, inline/fenced/indented code examples and HTML comments. Literal backticked skill paths in AGENTS.md are inspected as instruction references; discovery patterns containing `*` are skipped. Explicit Markdown/HTML link targets remain checked even when they contain `*`. Explicit links into direct sibling Git working trees use existence checks only; no sibling file contents are read. Missing targets are findings; unavailable sibling checkouts and unsafe escapes remain incomplete without discarding other broken links in the document. |
| `notebooks.hygiene` | Notebook hygiene | Saved error outputs or serialized outputs exceeding 256 KiB in tracked nbformat 4 notebooks. Repository opt-in is required, because teaching notebooks may deliberately contain errors and large outputs. Cells are never executed. |
| `git.unpublishedBranches` | Unpublished branch work | Commits on inactive local branches unreachable from all fetched remote branches. Branches checked out in any worktree are excluded. Identity is the full local branch ref. No remotes means skipped; absent remote refs and failed fetches remain unavailable. Patch-equivalent, rebased or squash-merged work still needs review. |
| `git.upstream` | Missing or deleted upstream | The current branch has no upstream despite configured remotes, or a local branch's configured upstream ref is absent. Intentionally local branches are legitimate, so missing upstreams are informational. Identity is the full branch ref. Failed fetches cannot resolve findings. |
| `files.secrets` | Potential tracked secrets | High-confidence private-key headers and GitHub, AWS, Slack, Stripe live and Hugging Face credential shapes in current tracked text files, including staged files. The secret and merge-marker scans accept UTF-8 and legacy single-byte plain-text notices, with an 8 MiB per-file limit and a shared 32 MiB text budget. Evidence includes only path, type and line number, never values or fragments. Binary files are skipped. Does not scan history, stashes, untracked files or every provider. Removing a finding does not establish revocation; intentional fixtures can have path exceptions. |
| `dependencies.releaseAge` | Introduced dependency release age | Opt-in npm v2/v3, pnpm v9 and uv v1 lock-inventory comparison with an explicitly selected Git base (`--base COMMIT --remote`). Includes transitive/nested versions and changed source identities; deduplicates unchanged npm/pnpm migration identities. Anonymous public-registry evidence checks 24-hour eligibility, npm deprecation and PyPI yanked files; PyPI uses the latest artifact upload. Public artifact URLs/digests must match, workspace members must be declared and verified, and custom/unavailable sources remain incomplete. Exact `npm:name@version#age` or `pypi:name@version#age` exceptions affect only known age violations. Structured input hashes and registry evidence accompany the report; comparison does not establish resolver consistency, audit safety or merge authorization. |
| `dependencies.lockfileDrift` | Manifest and lockfile disagree | Static comparisons of npm v2/v3 package declarations, pnpm v9 importer specifiers with effective root/workspace overrides, Bun text lockfile v0/v1 workspace declarations (regular, dev, optional and peer dependencies), and uv v1 direct dependency metadata, including tracked workspace manifests, requested extras, optional dependencies and PEP 735 dependency groups. Groups are compared with `package.metadata.requires-dev`, including normalized names, inline/block tables, empty groups and bounded nested `include-group` expansion; repeated identical declarations are deduplicated to match uv metadata while distinct constraints are retained. Numeric/prerelease/postrelease/dev/local pins and environment-marker declarations are compared statically across platforms; marker whitespace, quote style, boolean term order and redundant parentheses are normalized without evaluating the current host. uv's `python_version` to `python_full_version` serialization compares equally for `<` and `>=` minor-version boundaries; equality and patch-level bounds remain distinct. A single literal equality guard for a declared optional extra can be separated from conjoined environment conditions; the remaining condition still participates in requirement comparison. Repeated guards, multiple extra identities, mixed extra/environment disjunctions and extra variables inside project requirement declarations remain incomplete. Unambiguous direct pnpm overrides and root dependency-spec references (`$name`) are resolved before comparison, and the effective override map must match lock metadata. For declared pnpm 10, version-qualified overrides apply through stable numeric range intersection (exact/partial versions, wildcards, inequalities, caret and tilde); all applicable override targets must agree. Conflicting configuration sources, inline overrides, direct removal overrides, parent-qualified selectors affecting a direct dependency, competing targets, unsupported ranges and other manager versions remain incomplete. Known drift from other dependencies and manifests remains visible beside these unknown declarations. No resolver runs. Unsupported managers/schemas, binary `bun.lockb`, catalogs, pnpm peer auto-install behavior, custom sources, dynamic metadata, ambiguous optional-extra/environment markers, unsupported requirement syntax, invalid groups and exceeded expansion bounds remain unavailable. Diagnostics identify the manifest and the actual unsupported declarations (`project.dynamic`, `tool.uv.sources`, or legacy `tool.uv.dev-dependencies`) and recommend a separate `uv lock --check` with repository resolver settings; RepoMan never runs the resolver. Missing lockfiles cannot verify synchronization. Evidence never includes dependency values or authenticated URLs. |
| `dependencies.runtime` | Runtime version mismatch | Incompatible numeric Node/Python constraints across manifests, ancestor version files, `.tool-versions`, adjacent Dockerfiles and root CI setup actions. Supports simple selectors, inequalities, caret and compatible-release constraints. CI variants are not compared to each other; multiple CI versions are judged against manifest support constraints. A setup action can reference an unambiguous literal workflow-level `env` value or a quoted literal matrix axis in its own job. Bounded flow/block string arrays are supported; multiple tested versions are compared with manifest support, not each other or the developer's selected interpreter. Include/exclude rules, dynamic axes, YAML-coerced numeric values, overrides, chained expressions, aliases, prereleases and OR/exclusion ranges remain unavailable, with the declaration path in the diagnostic. |
| `ci.allowedActions` | Workflow actions blocked by repository policy | Read-only GitHub preflight for action and reusable-workflow references declared in working-tree workflows. Requires `--remote` and Administration read access through the existing `gh` login. Detects disabled Actions, repository `local_only`/selected-rule blocks and required full action SHA pins (the platform permits reusable-workflow tags; `ci.mutableActions` remains the separate stricter pin check). Resolves public source visibility, owner-local and GitHub-owned allowances, `*` patterns and trailing `!` exclusions. A matching positive after a matching exclusion, unsupported patterns, private external access, unverified Marketplace status, inherited organization/enterprise rules, Docker references and workflow `actions.lock` action identities stay incomplete. Preserves known blocks beside unsupported steps and never changes permissions. This inspects direct declarations, not transitive action code or successful execution. Inspection is bounded to 256 references, 70 read requests, 1 MiB per response, 1,000 policy patterns and 60 seconds; wildcard matching has a work budget. CLI requests are fresh; standard background inspection caching is still identified in reports. |
| `ci.security` | Risky Actions workflow | Direct interpolation of recognizable untrusted event fields into run scripts, workflow-wide token writes, any `write-all` permissions, or `pull_request_target` checking out PR code. Block jobs/steps and static block/flow permissions are supported. Environment assignments, specific job-scoped writes and shell text resembling YAML are not flagged. This is configuration review, not full data-flow analysis. |
| `files.oversized` | Oversized tracked files | Regular tracked files larger than `maximumTrackedFileBytes` (default 10 MiB) are blockers. Reads file size from metadata. Intentional assets can have path exceptions. |
| `git.checkoutIntegrity` | Broken submodule or LFS checkout | Index gitlinks with missing checkouts or unexpected HEAD commits, and exact LFS pointers remaining in files with `filter=lfs`. Does not run LFS filters, recurse submodules, download content or inspect submodule working changes. Intentional partial checkouts and submodule updates can have path exceptions. |
| `files.mergeMarkers` | Merge markers left in files | Complete opening/separator/closing conflict blocks in tracked text, including diff3 and custom marker lengths. Skips Markdown, reStructuredText, AsciiDoc and notebooks to preserve instructional examples. Ordinary divider lines are ignored; source fixtures can have path exceptions. |
| `files.projectReferences` | Broken project references | Missing npm/pnpm/uv workspace members, local Actions/workflows, explicit script invocations, setup-action version files and package entry points. Honors workspace exclusions, known generated entry-point directories and ignore rules. Explicit npm-script and `main` paths under a directly declared dependency’s `node_modules` directory are dependency-provided targets: missing installation metadata stays incomplete; an installed package missing its referenced file remains a finding. Private Expo apps declaring both `expo` and `expo-router` resolve the documented exact `main: "expo-router/entry"` contract to the dependency’s `entry.js`, with the same installation-verification rule. This does not reinterpret arbitrary bare package entry strings, typos, other entry fields or ordinary missing local source. Dependency code is never executed. Maps same-repository Actions checkout paths per job and step order, including checkouts inside conditional jobs. Local reusable workflow references stay repository-relative. For a workflow triggered by `workflow_run` with optional manual dispatch, recognizes the triggering run SHA with a `github.sha` fallback and verifies paths in the inspected local tree. This static check covers the local tree; verification of a specific historical run requires that run's commit. External repositories, unsupported revision selectors, sparse checkouts, step-level checkout conditions and references outside known checkout layouts remain incomplete, preserving known missing-reference findings. Dynamic paths, shell directory changes affecting references, escaping paths and unsupported patterns remain unavailable. Commands are never executed. |

Dependency inspection includes root manifests and tracked nested manifests. An explicit package manager or adjacent lockfile identifies a nested JavaScript installation before the root manager default is considered. Nested module-only manifests without their own installation evidence retain that default. Simple npm tool installs with an explicit quoted or unquoted `$RUNNER_TEMP/` prefix are separate from root-project installs; compound commands, single-quoted variables and traversal are not exempted. Sharing an ancestor lockfile still requires declared workspace membership; independent or excluded projects cannot borrow unrelated locks. The readers support common block YAML, scalar TOML, multiline arrays, inline TOML tables and npm key/value configuration. They are conservative recognizers rather than complete package-manager, TOML, YAML or shell interpreters. Unsupported syntax, dynamic working directories/failure policies, unreadable files, escaping symlinks, malformed notebook formats and exceeded limits produce **unavailable**, never proof that a previous finding was fixed. Workstation configuration cannot substitute for repository-owned safeguards.

The uv reader honors `uv.toml` over `[tool.uv]` settings at the same directory level. Dependency constraints are project metadata: `uv lock`, `uv sync` and `uv run` read them from the owning project or workspace root’s `pyproject.toml`, even when settings come from `uv.toml`; constraints supplied only in `uv.toml` do not satisfy the safeguard. Declared workspace members use the root’s settings and constraints. Excluded or independent nested projects keep their own project metadata, and ambiguous nested workspace ownership stays incomplete. See uv’s [constraint metadata contract](https://docs.astral.sh/uv/reference/settings/#constraint-dependencies) and [configuration precedence](https://docs.astral.sh/uv/concepts/configuration-files/). A fixed cutoff older than 24 hours also satisfies the age check. pnpm settings are interpreted according to the declared version: pnpm 10 needs the compatibility `.npmrc` settings in addition to workspace settings. Intentional lifecycle scripts, libraries without lockfiles, GPU indexes and teaching outputs should be recorded as reasoned exceptions.

Python group semantics follow the [PyPA dependency-groups specification](https://packaging.python.org/en/latest/specifications/dependency-groups/). Inspection allows at most 64 groups, 32 include levels and 4096 expanded declarations; malformed, missing or cyclic includes remain incomplete. This verifies declared metadata, not resolution or the transitive dependency graph.

## Production delivery

The five Production checks appear in the dashboard's CI category and require
`--remote` when selected in the CLI.

```sh
repoman check --repo /path/to/checkout --remote --format json \
  --check production.delivery --check production.vercelVariables \
  --check production.vercelSeparation --check production.vercelGit \
  --check production.vercelProvenance
```

GitHub identifies the current published default-branch commit and numeric
repository ID. RepoMan reads the exact local Git objects for that commit and
the full reusable workflow pin in the neighboring `tsilva/.github` checkout.
Refresh the Git objects if the provider reports a commit missing locally.
Passing the workflow check confirms the published configuration. Infisical's
server-side grants, the values in the vault, and the actual use of those values
remain outside this check.

Vercel checks require an explicitly selected sanitized inventory reader via
`REPOMAN_VERCEL_EXECUTABLE`. The bundled reader accepts
`--production-metadata` on its existing project-list request and projects only
team and project identity, Git link, project root, Production variable metadata,
and bounded Production target fields. It uses the same GET endpoints as the
domain inventory and never requests decrypted variables. For provenance, an
approved reader can supply missing deployment metadata with
`production-deployment --project PROJECT_ID`. The bundled reader resolves the
current READY, alias-assigned Production target within its approved team before
requesting deployment details. Git-linked projects
match by verified GitHub identity. An unlinked project needs an explicit project
ID from published delivery metadata, the RepoMan manifest, or a local Vercel
link. See [website reader configuration](website-checks.md#standalone-vercel-domain-inventory).

Production variable coverage uses project metadata. It checks each expected
key, explicit Config visibility, Secret storage and Production-only scope for
private keys. An approved provider binding is exempt from Infisical sourcing
and still needs the declared type and target scope. The team check requires
an explicit Require Separate Values observation from the reader. It leaves the
setting incomplete when the accessible API omits it.

The Git setting check uses the published `vercel.json` in the provider-reported
root. An explicit provider report of a disconnected Git integration also
establishes that automatic Git deployments are disabled. The live check
independently requires a READY, alias-assigned Production target. An explicit
provider report of a source build is a finding. A prebuilt pass requires the
provider's prebuilt flag and deployment timestamp, the upload's
`prebuiltCommit` and `prebuiltRun` metadata, and successful build and upload
steps in the same GitHub Actions job at the recorded commit. For reusable
workflows in the same repository, GitHub must report the called file at that
exact revision. Deployments should also record `prebuiltRunAttempt` so RepoMan
can inspect the original attempt after a rerun. Successful build and upload
steps can verify that attempt even if a later step failed. Deployments with
legacy metadata still require a successful latest attempt.

The project-list endpoint can omit the prebuilt flag, even when it returns
the run and commit. The deployment detail request can fill this gap. Coverage
stays incomplete if the flag is still absent or the target changes between
the two reads.

## Dependency release-age comparisons

`dependencies.releaseAge` compares the current working-tree locks, including unignored untracked files and unstaged deletions, with the exact Git object selected by `--base`. The base is never inferred. Git replacement objects and automatic lazy fetches do not alter base inspection. No checkout, resolver, installation, index update or credential injection is performed. `--remote` permits anonymous HTTPS reads from the public npm and PyPI registries; GitHub credentials are not forwarded.

JSON schema 3 has an optional additive `dependencyComparison` field: base commit, candidate HEAD, working-tree inclusion, fixed observation time, SHA-256 hashes for inspected inputs, and introduced version evidence. Each entry records whether its version or origin changed, lockfile paths, registry URL, publication and eligibility times, status, risks, unknown evidence and any applied age exception. Timestamps preserve microseconds, with submicrosecond publication evidence rounded upward. Candidate manifests and workspace configuration are included in the input hashes; lock coverage reuses the shared ecosystem-specific declared-workspace lookup. Candidate HEAD, relevant path inventory and inspected bytes are revalidated after registry reads; changed inputs remain incomplete. An empty introduced set proves only that these supported lock inventories add no version identities. Other checks still own manifest/lock consistency, source policy, audits and runtime compatibility.

npm public tarballs must match the version's public metadata; locked digests must match when present. pnpm integrity-only entries must match the public version digest. uv public registry entries are normalized by Python package name; local roots and declared workspace members are excluded only after their manifests and membership are verified. Supported workspace declarations use literal paths and single-component `*` patterns; external paths or ambiguous workspace layouts remain incomplete. Missing/malformed inventories or registry evidence never become empty successful comparisons. PyPI takes the latest artifact upload timestamp and retains yanked-file risk. Unchanged baseline entries are outside this introduced-version comparison; changed source identities, explicit artifact URLs and comparable digests are rechecked even when the version text is unchanged. Known violations survive incomplete evidence elsewhere.

Only an explicitly approved exact-version `exceptions.dependencies.releaseAge` subject ending in `#age` can suppress a proven young-version finding. The checker records the applied reason but cannot authenticate human intent: review authorization separately. Wildcards, risk exceptions, unknown sources and missing evidence cannot bypass the gate. Deprecated/yanked releases remain blocked independently of age exceptions. Ordinary runs without an explicit base report this comparison as skipped, not passed.

Inspection allows 128 lockfiles per side, 1 MiB per text input, 20,000 Git paths, 2,048 introduced identities, four concurrent registry reads, 20 seconds per request, 64 MiB per response and a 180-second scheduling deadline. Metadata is reduced to verdicts and discarded, not stored in a persistent cache. API failures, limits, unsupported schemas or absent prerequisites remain incomplete. Supported formats do not cover other lock ecosystems or prove the age of dependencies absent from those inventories. Registry contracts: [npm package metadata](https://github.com/npm/registry/blob/main/docs/responses/package-metadata.md) and [PyPI JSON API](https://docs.pypi.org/api/json/).

## Repository configuration

An optional root `.repoman.json` controls new-check thresholds and precise exceptions. The existing Ignore Check action and global Settings toggles also remain available as display preferences.

```json
{
  "version": 1,
  "stashAgeDays": 60,
  "maximumTrackedFileBytes": 10485760,
  "notebooks": {
    "enabled": true,
    "maximumOutputBytes": 262144
  },
  "exceptions": {
    "dependencies.lockfile": {
      "pyproject.toml": "This library intentionally tests fresh dependency resolution."
    },
    "dependencies.sources": {
      "pyproject.toml": "The documented GPU wheel index is approved for this project."
    },
    "notebooks.hygiene": {
      "lessons/expected-error.ipynb": "This lesson demonstrates the exception intentionally."
    }
  }
}
```

Exceptions map a check ID and exact finding subject to a nonempty reason; subjects are matched literally and wildcards do not expand. No executable configuration is accepted. Manifest, documentation, notebook and generated-file subjects are repository-relative paths. Workflow subjects are `.github/workflows/<name>.yml`. Stash subjects are full stash commit hashes. Branch health subjects are full `refs/heads/<branch>` refs. Checkout-integrity subjects are repository-relative paths. Runtime and lockfile-drift subjects are manifest paths. Project-reference subjects are manifest or workflow paths. Git operation subjects are `conflicts`, `HEAD`, or the Git marker name. Metadata subjects are `owner/repository`.

Changing a repository exception changes the detector's policy, and can verify a finding as absent under that policy. Global display toggles and Ignore Check do not change verification. Inspect the recorded reason when reviewing a policy-based resolution.

Unknown configuration fields, unsupported versions, empty exception reasons and out-of-range thresholds make the new checks unavailable. `stashAgeDays` accepts 1–3650; notebook output limits accept 1024–8388608 bytes. `maximumTrackedFileBytes` accepts 1024–1073741824 bytes (default 10485760). Missing fields retain [shared policy or built-in defaults](repository-manifest.md#shared-policy). Notebook checks default to disabled.

## Native Swift inspection boundaries

SwiftPM support requires a literal top-level `let package = Package(...)` (or `var`) and literal arrays for products, targets and dependencies. Supported Git dependency requirements are `from`, exact, branch, hexadecimal revision prefixes and stable numeric ranges. Xcode reads OpenStep/XML property lists and active project package/target references; source paths use supported group or source-root trees. Resolved versions support three-part stable versions, valid Git revisions and matching locations.

Conditional/computed manifests, registry declarations, prerelease version comparisons, dynamic or absolute project paths and unsupported property-list graphs remain incomplete. If a separate external `.xcworkspace` might own an absent project resolution file, RepoMan requests manual workspace review instead of asserting a missing lockfile. Transitive dependency resolution, package trust and compiler compatibility remain the responsibility of normal tooling and CI. These checks never fetch packages or execute Swift/Xcode.

## Repository metadata

Add either or both optional fields to the root `.repoman.json`. They can coexist with the [website inventory](website-checks.md).

```json
{
  "version": 1,
  "tagline": "Build and ship with confidence",
  "github-url": "https://example.com/"
}
```

Use a single-line plain-text tagline of up to 350 Unicode code points. Put the same text inside the README's opening centered paragraph.

```html
<p align="center">
  <!-- repo-tagline:start -->
  <strong>Build and ship with confidence</strong>
  <!-- repo-tagline:end -->
</p>
```

RepoMan prefers `README.md` when several recognized root README variants exist. It decodes supported HTML entities and collapses whitespace in the marked tagline before comparing it to the configured text. One valid leading `archive-repo` deprecation callout is allowed. Malformed markers, unreadable files and invalid manifest values leave the affected checks incomplete.

The configured GitHub checks read the About fields together through the installed GitHub CLI and its existing login. An empty Description produces a finding when a tagline is configured. Set `github-url` to an absolute HTTP or HTTPS URL without credentials, or use JSON `"github-url": null` to require an empty Website field. The URL comparison includes the trailing slash, path, query and fragment. For CLI runs, use `--remote` for `github.description` and `github.website`. The local `docs.readmeTagline` check works offline.

The visibility check uses a separate read-only GraphQL query with the existing GitHub CLI login, so it works without a README or published default branch. Background refresh may reuse visibility for ten minutes, keyed by owner/repository. Forced checks read fresh visibility. Every configured remote is read afresh, including all fetch URLs, explicit push URLs and Git URL rewrites. Missing visibility, authentication failures, API errors and unsupported destinations keep verification incomplete while preserving findings from other destinations. Raw remote URLs are omitted from failure diagnostics. RepoMan never changes visibility; update GitHub settings yourself when required.

Without a configured tagline, read-only GraphQL requests discover the published README filename and retrieve that README and the description from the latest default-branch view. Repositories without a published README or tagline markers are outside this fallback check. GitHub API or authentication failures leave remote checks incomplete. All checks are read-only.

## Inspection bounds

Checks continue to run off the UI actor in batches of at most four, sharing bounded file and Git reads within an inspection. Normal text files are limited to 1 MiB and the shared text cache to 32 MiB. Notebook files allow at most 8 MiB each, 32 MiB total, and 250 tracked notebooks. Git output is capped at 2 MiB, matching tracked paths at 20000 (Git path filters avoid enumerating unrelated source files), manifests at 64, documentation files at 100, and workflow directory entries at 200. Stash inspection permits at most 100 stashes and 20 old stashes. Excesses remain unavailable.

Read-only Git commands disable optional index writes and fsmonitor hooks and external diff/textconv helpers, time out after ten seconds and terminate with a bounded kill fallback. GitHub reads use the existing 15-second timeout and 2 MiB response limit. Inspection findings are cached by the existing refresh reports; changing selection does not rerun these checks. Startup and the minute scheduler run missing or expired checks; manual refresh forces fresh checks. Ordinary refresh can reuse the published README and description for at most ten minutes, keyed by the actual remote owner/repository, to limit API traffic across large repository collections. Forced dashboard refresh and CLI inspection bypass that cache. Reports explicitly track cached checks, and cached absence cannot resolve an earlier issue during ordinary refresh.

All-tracked-file checks share the 20000-path bound. Binary/text detection reads at most an 8 KiB sample per uncached file, with a separate shared 32 MiB sampling budget; decoded text still shares the 32 MiB cache. Oversized text, missing tracked files, escaping symlinks and unreadable files remain unavailable. Branch inspection permits at most 64 local branches. Workspace/reference expansion allows at most 256 visits, eight levels and 200 directory entries per read.

Refresh fetches every configured remote, even without a current-branch upstream, and prunes deleted remote-tracking branches. Explicit refspecs and an empty configured refmap restrict writes to `refs/remotes/<remote>/`; local branches and tags are preserved, including repositories with mirror-style fetch configuration. Submodule recursion is disabled. At most sixteen remotes are fetched sequentially within the existing shared 45-second deadline per repository. Any failure keeps remote-dependent findings unavailable.

Bun text lockfiles are read as JSONC, including comments and trailing commas. Bun safeguards use configuration beside the selected lockfile, or the workspace install root when no lockfile exists; standalone nested projects do not borrow unrelated ancestor policy. Bun’s built-in trusted-package list still permits some dependency lifecycle scripts, so the check requires explicit script suppression or a documented exception. Global workstation configuration is not inspected. These are static declaration checks; they do not resolve packages or validate the entire transitive graph. See [Bun configuration](https://bun.sh/docs/runtime/bunfig), [lifecycle scripts](https://bun.sh/docs/pm/lifecycle), and [text lockfiles](https://bun.sh/blog/bun-lock-text-lockfile).

### Safe CI failure locations

`ci.failing` includes bounded file/line/rule metadata from the owned secret-scan
annotation protocol documented in `.github/SECRET_SCANNING_REVIEW.md`. It never
requests annotation messages, raw details, source snippets or job logs. Unknown
annotation formats are ignored and truncated location lists are disclosed. A
failed job remains a finding even when it has no supported annotations.

## Current-lock advisory evidence

`dependencies.vulnerabilities` sends only verified public package names, exact versions and ecosystem names to OSV. Registry metadata is read anonymously from npm/PyPI; requests have no credential or cookie storage, follow no redirects and have bounded response sizes. No manifests, lockfiles, repository identities or private source URLs are uploaded. Public-registry verification failing does not cause a fallback to querying an unverified identity.

The complete supported inventory is distinct from an introduced-version age comparison and from GitHub's published dependency graph. npm alias/transitive copies are grouped by real package/version; uv names use Python normalization. Known matches survive malformed other locks, provider failures and changed inputs. Advisory IDs and details must agree on the package; aliases deduplicate findings, while verified withdrawals are retained as evidence. Unavailable details are unknown, not invented findings or clean results. Findings do not establish installed/deployed versions or reachability.

Bounds are 128 locks, 20,000 parsed entries, 2,048 distinct versions, four concurrent requests, a 180-second scheduling deadline, 20 seconds per in-flight request, 100 queries per batch, eight pagination rounds, 4,096 matches per batch and 4,096 advisory details overall. Locked source parsing uses the shared 1 MiB per-lock limit. Registry responses are limited to 2 MiB and OSV responses to 8 MiB. Reaching a bound remains incomplete. Advisory evidence is bound to HEAD and SHA-256 input hashes and rechecked for changes before completion; rerun after edits. A clear OSV result does not replace project-required native audits or security review.

Direct npm bundle members with `inBundle: true` and no standalone source record are eligible only when their nearest literal public parent declares them. Parent version metadata, public tarball and SHA-512 must match the lock; archive bytes must match that digest, and regular parent/member `package.json` files must establish the declared names, versions and bundle membership. The child must also exist under that identity in the anonymous public registry before OSV receives it. Private parents, undeclared members, links, extended/ambiguous tar forms, malformed metadata and mismatches remain incomplete. Known standalone-copy findings survive unsupported bundled copies. This verifies public embedded version claims, not byte-for-byte equivalence with a standalone distribution or exploitability.

Bundle limits are 16 parent archives, four concurrent verifications, 16 MiB compressed and 64 MiB expanded per archive, 10,000 members and 64 KiB per selected metadata file, within the advisory inspection deadline. Gzip CRC/framing and tar header checksums are validated; duplicate/traversal paths, links, special members, unsupported extensions and hidden/trailing streams are rejected. Nothing is extracted, installed or executed. Optional per-version `bundledCopies` evidence records parent identity, lock, archive URL/integrity, member path and metadata SHA-256. The introduced-version release-age check retains its independent unsupported-source gate; bundle advisory provenance does not waive package-age policy.

Canonical GHSA consistency uses the existing `gh` login and fixed read-only public GitHub advisory endpoint (API `2026-03-10`). Up to 64 distinct GHSA IDs are read, with four concurrent requests, 15 seconds per request, response sizes below 2 MiB and the existing inspection deadline. Identity, package/ecosystem, update metadata, withdrawals and published affected ranges must verify. Supported npm ranges use stable numeric components below 1,000, bounded comparison intersections and at most 16 union alternatives; stable PyPI numeric releases support up to eight components (each at most 1,000,000), zero-padding and up to 16 comparison clauses. Prereleases, Python post/dev/local releases and other unsupported forms retain known OSV findings beside incomplete consistency coverage.

A supported canonical inclusion retains the advisory finding. A proven exclusion or withdrawal conflicting with an OSV match stays in `disputedAdvisories` and `canonicalEvidence`, retains the matched OSV IDs and makes verification incomplete; it never becomes a clear result or an exception. Failed, inaccessible, malformed, missing or unsupported canonical evidence retains known findings and incomplete verification. Other confirmed matches survive a disputed match; a supported inclusion from another canonical alias is retained with the conflicting evidence disclosed. Non-GHSA advisories retain their independent OSV evidence without inventing canonical coverage. No vulnerability waiver is supported. Use the canonical public source when triaging provider discrepancies; do not change project dependencies solely to satisfy conflicting data.

Only GHSA IDs actually matched by OSV and verified in its details are compared. Other aliases remain traceability data rather than independent affected-version claims. When an actually matched alias group contains both a canonical inclusion and a conflicting record, the finding uses the included canonical ID and retains the disagreement beside it.

### Go module evidence and limits

Both `dependencies.vulnerabilities` and `dependencies.releaseAge` support independent Go modules through installed native Go metadata. RepoMan copies only `go.mod` and `go.sum` into a private temporary directory, runs `go list -m -mod=readonly -json all` offline, and verifies unchanged copies. It disables proxy/network fallback, VCS, workspace discovery, telemetry and toolchain downloads. It installs/builds nothing and executes no repository source. It accepts at most 16 components and 2,048 selected modules per component, within a 30-second metadata deadline (10 seconds per component). A compatible native Go tool (1.18 or later) outside the inspected repository and an already cached complete graph are required. Missing tools/cache, replacement/exclusion directives, workspaces (including ambient or ignored workspaces), conflicting/missing sums and unsupported input remain incomplete. Only selected module versions count, never all historical `go.sum` entries. Both base and candidate graphs must verify independently for an age comparison. Input hashes bind all inspected module and sum files; current workspace state is checked again at completion.

Operator `GOPRIVATE`, `GONOPROXY` and `GONOSUMDB` patterns are inspected before public requests. Supported segment-prefix glob patterns use `*` and `?`; ambiguous patterns withhold identities. The initial public-host subset is `golang.org/x`, `google.golang.org`, `cloud.google.com/go`, `go.opentelemetry.io`, `go.opencensus.io`, `gopkg.in` and `github.com`. GitHub modules additionally require a fresh exact repository response proving `private: false` and `visibility: public` through the existing native `gh` login. At most 64 hosting repositories are inspected with four concurrent reads. Private, unknown-host and unproved identities are withheld from checksum, registry and advisory services. Locked `h1` archive and/or `go.mod` checksums must agree with HTTPS `sum.golang.org` records before OSV receives the exact Go module/version. This is HTTPS public-checksum evidence, not an independent signed transparency-log audit.

Go advisory queries use OSV's `Go` ecosystem. Canonical GHSA comparison recognizes bounded Go semantic-version ranges, including pseudo-versions and numeric prerelease ordering; unsupported ranges retain findings plus incomplete consistency coverage. This does not inspect the installed Go standard library, build tags, reachable code or deployed binaries.

Go age evidence uses cached-only public proxy metadata and at most four chronological public-index pages (2,000 entries each). The proxy's `.info.Time` is a commit timestamp, **not a publication timestamp**; it only bounds the search cursor. An exact public-index observation at least 24 hours old proves the version was publicly available long enough. A recent observation, a bounded-search miss or unavailable evidence stays unknown; none proves an actual young publication or permits an age exception. JSON `firstSeenAt` records the index observation, `eligibleAt` its conservative 24-hour threshold, and `evidenceURL` the matching index page; `publishedAt` remains absent. Retraction/deprecation evidence comes from the proxy-selected latest version's checksum-bound `go.mod`, parsed by isolated native `go mod edit -json`. Unavailable current metadata stays incomplete; known retracted/deprecated risks remain findings. Public requests have the existing deadlines, no credential/cookie storage and no redirects. No module archives are downloaded. See the [Go proxy protocol](https://go.dev/ref/mod#goproxy-protocol) and [public index contract](https://index.golang.org/).

## Imported skill ownership

`skills.naming` preserves a third-party GitHub skill's upstream identity when a root
`skills-lock.json` entry identifies a different repository, a matching source
`skillPath` and frontmatter name, and a matching installed-folder `computedHash`.
A lock entry pointing back to the current repository still uses owner naming.
Author/source claims alone, missing hashes, conflicting origin URLs, modified
content and unsupported providers or lock schemas remain incomplete. Other known
owner violations are retained. The detector never updates locks or skills.

Hash versions follow the [upstream local lock](https://github.com/vercel-labs/skills/blob/main/src/local-lock.ts)
and [portable hash contract](https://github.com/vercel-labs/skills/blob/main/src/skill-hash.ts).
Version 1 supports ASCII paths with en-US collation and the legacy path/content
hash; a mismatch stays unknown because legacy collation varies. Version 2 sorts
UTF-8 paths and frames path, normalized content length and content with NUL bytes;
CRLF becomes LF only in files without NUL bytes. Upstream version-specific
exclusions are preserved. Linked entries, nesting beyond 12 levels, more than
1,024 entries/256 files, files over 1 MiB or folders over 8 MiB remain incomplete.
Local origin/hash agreement is not cryptographic publisher authentication.

## Repository branding

The local `branding.assets` and `branding.provenance` checks use the [repository branding profiles and provenance record](branding-checks.md). Asset exception subjects are role names or `readme-reference`. Provenance findings use the affected repository-relative path.
