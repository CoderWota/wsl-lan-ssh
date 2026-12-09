# Security Policy

## Reporting a vulnerability

Please report security problems privately through GitHub's **Report a vulnerability** button (Security tab → Advisories) on this repository rather than in a public issue. Include the affected file, what an attacker needs (for example "a standard local user" or "any host on the LAN"), and steps to reproduce.

You should get an acknowledgement within a week. Fixes for confirmed issues are released on `master` and noted in the commit history.

## Supported versions

Only the latest commit on `master` is supported. Rerun `setup-ubuntu-ssh.ps1` after updating to apply fixes to an existing installation.

## Threat model (summary)

| Actor | What they can reach | Main defences |
| --- | --- | --- |
| Host on the same LAN subnet | TCP 2222 on the Windows host | Firewall limited to the local subnet on Private/Domain profiles, relay connection and rate limits, key-only SSH once a key is installed, `AllowUsers`, no root login |
| Host outside the LAN subnet / public network | Nothing | Firewall rule does not apply to the Public profile or other subnets |
| Standard (non-admin) local Windows user | `C:\ProgramData`, process list | Relay folder owned by Administrators with a protected ACL, pre-created folders are taken over and emptied, relay runs without elevation, password never on a command line |
| Linux user inside the distro | The distro, `wsl.exe` interop | Out of scope: the Linux user is the person who installed the kit. Treat the distro as an extension of your Windows account. |

Known limitations:

- WSL interop lets code inside the distro start Windows programs as the installing Windows user. Anyone who can log in over SSH can therefore act as that Windows user. Use keys, keep `AllowUsers` narrow, and do not share the account.
- Until a public key is installed, SSH password login is enabled. Pass `-AuthorizedKeysPath` on the first run to avoid that window.
- The relay script runs with `-ExecutionPolicy Bypass`. It is protected by folder permissions, not by a signature (see ROADMAP.md).
