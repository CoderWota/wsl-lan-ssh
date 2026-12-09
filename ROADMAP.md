# Roadmap

This file tracks the work that turns the kit from a personal script set into a maintained project. Each item lists what "done" means so it can be picked up independently.

## Done: host security hardening and engineering baseline

- The relay folder in ProgramData is locked down, and the relay task runs without elevation (`relayRunLevel`).
- The Linux password goes over stdin only. The confirmation check is case-sensitive, and the GUI hides characters by default.
- Key-first SSH (`-AuthorizedKeysPath`, `-AllowPasswordAuth`). setup verifies the effective config with `sshd -T` and handles `PerSourcePenalties` correctly behind the relay.
- The relay has connection limits, per-client rate limits, an optional CIDR allow list, source-address logging, log rotation, process timeouts, TCP keepalive and an optional pinned bind address.
- `manifest.json` is validated and relay values are rendered as escaped literals.
- setup no longer stops unrelated WSL distros, and only removes the portproxy entries this kit created.
- Uninstall supports `-WhatIf`, `-KeepDistro`, `-ExportPath` and `-Force`, asks before deleting the distro, and isolates errors per step.
- Machine-specific files are no longer committed, and validation blocks private addresses and account names.
- Pester tests, PSScriptAnalyzer with a canary check, ShellCheck, and GitHub Actions CI are in place.

## Next

### 1. Split setup into a module

`setup-ubuntu-ssh.ps1` is about 2,000 lines. Move its functions into `src/WslSshLan.psm1`, grouped into files by area (Linux, relay, firewall, ACL, manifest). setup, uninstall and validate import the module instead of extracting functions from the AST.

Done when:

- the three entry scripts contain no function definitions other than parameter handling
- the tests import the module directly
- coverage is reported in CI.

### 2. `status` / `doctor` command

Add `status-ubuntu-ssh.ps1`. It reports:

- scheduled task state and run level
- ACL findings for the relay folder (reuse `Get-InsecureAclFindings`)
- the firewall rule's scope
- whether the relay is listening
- the last relay log lines
- the distro's state
- the effective sshd settings, including whether password login is on.

Done when:

- the command exits non-zero on any finding
- the README troubleshooting section points to it first.

### 3. Schema for `manifest.json`

Publish `manifest.schema.json` (JSON Schema draft 2020-12) that mirrors `Get-ManifestValidationErrors`, and reference it with `$schema` so editors can validate it.

Done when:

- CI checks that the schema and the PowerShell validator accept and reject the same fixture set.

### 4. Versioning, changelog and upgrades

Add `version` to `manifest.json` and to `state/setup-state.json`, start `CHANGELOG.md` (Keep a Changelog), and tag releases with SemVer. setup detects the version of an existing installation and runs explicit migrations, such as the `99-` to `00-` sshd drop-in rename and the relay log moving to `logs\`.

Done when:

- a v1 → v2 upgrade path is covered by a test using a recorded old state file.

### 5. Signed relay instead of `-ExecutionPolicy Bypass`

Ship the relay as a small compiled `WslSshRelay.exe` (or Authenticode-sign the rendered script) so the scheduled task no longer needs `-ExecutionPolicy Bypass` or `Add-Type` at every start.

Done when:

- the task action points at a signed binary, or at a script that passes `AllSigned`
- the README documents how to verify the signature.

### 6. Optional WSL interop lockdown

Offer `-DisableInterop`, which writes `[interop] enabled=false` and `appendWindowsPath=false` to `/etc/wsl.conf`. Code reached over SSH could then no longer start Windows programs as the installing user.

Done when:

- the option is documented with the features it breaks (for example `code .` from inside WSL)
- validation covers both modes.

### 7. IPv6 and multiple interfaces

Let the relay listen on several pinned addresses and on IPv6 link-local or ULA ranges, with matching firewall scopes.

Done when:

- `-ListenAddress` accepts several addresses
- `ConnectionGate` handles IPv6 CIDRs
- tests cover both address families.

### 8. End-to-end tests on a self-hosted runner

GitHub-hosted runners cannot run WSL. A self-hosted Windows runner with WSL would run setup → SSH login with a test key → idle shutdown → uninstall on every release tag.

Done when:

- the workflow exists, is required for release tags, and cleans up after itself.

### 9. Release packaging

A release workflow builds a zip with the scripts, templates and a `SHA256SUMS` file, and attaches it to the GitHub release.

Done when:

- the README install instructions use the release zip and show how to verify the checksum.

### 10. Project hygiene

Add the following:

- `LICENSE`
- `CONTRIBUTING.md`, covering how to run validate, lint and tests, and the commit message style
- issue and PR templates
- Dependabot for GitHub Actions versions.
