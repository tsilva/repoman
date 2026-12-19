<p align="center">
  <img src="logo.png" alt="RepoMan logo" width="280" />
  <br />
  <!-- repo-tagline:start -->
  <strong>🔎 Check your Git repositories and inspect every issue 🧭</strong>
  <!-- repo-tagline:end -->
</p>

<p align="center">
  <a href="https://github.com/tsilva/repoman/actions/workflows/ci.yml?query=branch%3Amain"><img src="https://img.shields.io/github/actions/workflow/status/tsilva/repoman/ci.yml?branch=main&amp;label=CI" alt="CI workflow status on main" /></a>
  <a href="https://github.com/tsilva/repoman/releases/latest"><img src="https://img.shields.io/github/v/release/tsilva/repoman?label=Release" alt="Latest GitHub release" /></a>
  <a href="https://github.com/tsilva/repoman/blob/main/RepoMan.xcodeproj/project.pbxproj"><img src="https://img.shields.io/badge/macOS-27%2B-blue" alt="Requires macOS 27 or newer" /></a>
  <a href="https://github.com/tsilva/repoman/blob/main/LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue" alt="MIT license" /></a>
</p>

RepoMan is a macOS dashboard for developers managing several Git repositories.
See which checkouts have uncommitted changes, commits to push or pull, failing
CI, or missing project files. Open a finding to see the evidence and the
command that can verify it.

![RepoMan app showing repositories, detected issues, and evidence with illustrative data](docs/repoman-demo.png)

## Get started

1. Download the Apple Silicon DMG from [GitHub Releases](https://github.com/tsilva/repoman/releases/latest)
   and drag **RepoMan** to **Applications**. It requires macOS 27 or later and
   Git from the Xcode command line tools. The ad hoc signed app may require
   approval on first launch.
2. Choose the parent folder that contains your repositories.
3. Select a repository and open a finding in **Issues**. After making a fix,
   use **Scan issues** to check the result.

Use [the dashboard guide](docs/using-repoman.md) for updates, Git status,
traffic, and repository inboxes. The [checks guide](docs/issues.md) explains
what the detectors inspect. See [source development](docs/development.md)
for builds and the shared CLI.

## License

[MIT License](LICENSE).
