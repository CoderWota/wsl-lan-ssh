# Windows WSL Ubuntu LAN SSH Kit

This project installs and manages a dedicated `Ubuntu` WSL distro, enables SSH inside it, and exposes it to your local network through a lightweight Windows-side relay.

It is aimed at the "my Windows PC should also behave like a small Ubuntu box" use case: AI agents, development workloads, remote shells, and long-running jobs inside WSL without keeping the VM permanently alive.

## What it does

Running `setup-ubuntu-ssh.ps1` will:

- install or repair the managed `Ubuntu` WSL distro
- create or refresh the default Linux user from `setup-defaults.json`
- prompt for a Linux password on first bootstrap, or when you explicitly reset it (used for `sudo`, and for SSH only while password login is enabled)
- install your SSH public key(s) when you pass `-AuthorizedKeysPath`
- install required Ubuntu packages inside the managed distro, including `openssh-server`, `build-essential`, `jq`, `ripgrep`, `fd-find`, and `fzf`
- write `/etc/wsl.conf`
- write a managed SSH drop-in at `/etc/ssh/sshd_config.d/00-wsl-ssh-lan.conf` and verify the effective sshd configuration
- create a Windows scheduled task named `WSL SSH Relay` that runs **without elevation**
- create a Windows firewall rule for TCP `2222`, limited to the local subnet on Private/Domain networks
- write `%USERPROFILE%\.wslconfig` with idle-friendly WSL settings

The default managed SSH policy is:

- port `2222`
- public key login enabled
- password login **disabled once a public key is installed** (enabled only until then, or with `-AllowPasswordAuth`)
- root login disabled
- `AllowUsers ubuntu`
- TCP and stream-local forwarding enabled for VS Code Remote-SSH
- agent forwarding, X11 forwarding and tunnels disabled
- `MaxAuthTries 3`, `LoginGraceTime 30`, `MaxStartups 10:30:60`

## Running the scripts as administrator

`setup-ubuntu-ssh.ps1` and `uninstall-ubuntu-ssh.ps1` change system settings (WSL, scheduled tasks, firewall, `C:\ProgramData`), so they must run in an **elevated** PowerShell window. Otherwise they stop with `Run this script from an elevated PowerShell session.` The development scripts (`validate-repository.ps1`, `tools\*.ps1`) do not need elevation.

The kit is tested with Windows PowerShell 5.1, the built-in `powershell.exe`.

### 1. Open an elevated PowerShell window

Use any of these:

- **Start menu:** type `PowerShell`, right-click **Windows PowerShell**, choose **Run as administrator**, then accept the User Account Control prompt.
- **Win + X menu:** press **Win + X** and choose **Terminal (Admin)**. If your Windows Terminal opens PowerShell 7 by default, open a **Windows PowerShell** tab from the drop-down instead.
- **From a normal PowerShell window:**

  ```powershell
  Start-Process powershell.exe -Verb RunAs
  ```

The window title starts with **Administrator:** when it is elevated. To check from inside the window, run this (it prints `True` when elevated):

```powershell
([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
```

### 2. Go to the kit folder

An elevated window usually starts in `C:\Windows\system32`. Change to the folder that contains the scripts:

```powershell
Set-Location C:\path\to\wsl-lan-ssh
```

### 3. Allow the scripts to run in this window

Windows blocks `.ps1` files by default. Allow them for the current window only. This does not change the machine-wide policy, and the setting ends when you close the window:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

If you downloaded the kit as a zip file, also remove the "downloaded from the internet" mark once:

```powershell
Get-ChildItem -Recurse | Unblock-File
```

Another way to run a script is to bypass the policy for that one run only:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\setup-ubuntu-ssh.ps1 -AuthorizedKeysPath $HOME\.ssh\id_ed25519.pub
```

Note that `$HOME` in an elevated window is still your own profile folder, as long as you elevated with your own account. If an administrator elevated the window with a different account, pass the full path to your key instead.

## Quick Start

Open an elevated PowerShell window in the kit folder (see [Running the scripts as administrator](#running-the-scripts-as-administrator)). Then run setup and point it at your public key:

```powershell
.\setup-ubuntu-ssh.ps1 -AuthorizedKeysPath $HOME\.ssh\id_ed25519.pub
```

If you do not have a key yet, create one first with `ssh-keygen -t ed25519`.

At the end, setup prints the SSH command to use. With default settings it will look like:

```bash
ssh -p 2222 ubuntu@<host-lan-ip>
```

If you want the relay to listen on one specific LAN IPv4 only:

```powershell
.\setup-ubuntu-ssh.ps1 -ListenAddress <your-lan-ipv4-address>
```

If setup is running non-interactively, pass the Linux password explicitly:

```powershell
$linuxPassword = Read-Host -AsSecureString "Linux password"
.\setup-ubuntu-ssh.ps1 -LinuxPassword $linuxPassword -AuthorizedKeysPath $HOME\.ssh\id_ed25519.pub
```

To reset the Linux password later:

```powershell
.\setup-ubuntu-ssh.ps1 -ResetLinuxPassword
```

To keep password login enabled even with keys installed (not recommended on shared networks):

```powershell
.\setup-ubuntu-ssh.ps1 -AllowPasswordAuth
```

## Security model

The kit opens a door from your LAN into a Linux environment running on your Windows host, so it is built to keep that door narrow and to keep the Windows host itself out of reach.

- **Exposure.** Only TCP `2222` is opened, only for the Private and Domain firewall profiles, and only for the local subnet (or the CIDRs in `relayAllowedRemoteCidrs`). Public networks are never allowed.
- **The relay is the gatekeeper.** Every connection reaches sshd through the Windows relay, so sshd sees a single source address and cannot tell clients apart. The relay therefore enforces the per-client limits and records the real client address:
  - `relayMaxConnections` (default 16) total connections
  - `relayMaxConnectionsPerIp` (default 4) concurrent connections per client
  - `relayNewConnectionsPerIpPerMinute` (default 20) new connections per client per minute, which also stops a client from repeatedly cold-starting WSL
  - `relayAllowedRemoteCidrs` (default empty, meaning the firewall's local-subnet limit applies)
  - OpenSSH's own `PerSourcePenalties` is switched off, because with a single visible source it would lock out every client at once.
- **No elevation at runtime.** The relay task runs as the installing user with `RunLevel Limited`. Its script lives in `C:\ProgramData\WslSshLan`, which setup owns and locks down so that only Administrators and SYSTEM can modify it. Setup refuses to reuse a folder that someone else created there. The relay may only write its logs to `C:\ProgramData\WslSshLan\logs`.
- **Secrets stay off command lines.** The Linux password is hashed inside WSL from stdin and applied with `chpasswd -e`, so it never appears in a Windows or Linux process command line. Nothing secret is written to disk on the Windows side.
- **Inputs are validated.** `manifest.json` values are checked (names, ports, paths, CIDRs) before anything is changed, and every value rendered into the relay script is emitted as an inert PowerShell string literal.

See [SECURITY.md](SECURITY.md) for how to report a vulnerability.

## Configuration

Most users only need these files:

- `setup-defaults.json`
  - default Linux username
- `manifest.json`
  - distro name, SSH port, relay settings and limits, file paths, and the Ubuntu bootstrap package list
- `linux-security-profile.json`
  - Linux-side WSL and SSH baseline

Useful defaults:

- distro name: `Ubuntu`
- SSH port: `2222`
- default Linux user: `ubuntu`
- WSL memory limit: `12GB`
- relay run level: `Limited` (`relayRunLevel`)
- relay idle shutdown: `300` seconds (`relayIdleShutdownSeconds`)
- `%USERPROFILE%\.wslconfig` includes `localhostForwarding=true`

## Uninstall

To remove the Windows relay configuration and the managed Ubuntu instance, run this in an elevated PowerShell window (see [Running the scripts as administrator](#running-the-scripts-as-administrator)):

```powershell
.\uninstall-ubuntu-ssh.ps1
```

Uninstall asks for confirmation before it deletes the distro, because that deletes every file inside it. Useful options:

```powershell
.\uninstall-ubuntu-ssh.ps1 -WhatIf                              # show what would happen
.\uninstall-ubuntu-ssh.ps1 -KeepDistro                          # remove only the Windows side
.\uninstall-ubuntu-ssh.ps1 -ExportPath D:\backup\ubuntu.tar     # back up the distro first
.\uninstall-ubuntu-ssh.ps1 -Force                               # no confirmation prompt
```

If a step fails, the remaining steps still run and the state file is kept so you can rerun uninstall.

## Development

```powershell
.\validate-repository.ps1     # manifest, templates and security baseline checks
.\tools\Invoke-Lint.ps1       # PSScriptAnalyzer with PSScriptAnalyzerSettings.psd1
.\tools\Invoke-Tests.ps1      # Pester 5+ unit tests in tests\
```

The same checks, plus ShellCheck for `templates/*.sh`, run in GitHub Actions on every push and pull request. Tests that execute the real uninstall script against mocked system commands need an elevated session and are skipped otherwise. Planned work is tracked in [ROADMAP.md](ROADMAP.md).

## Common Issues

### SSH says "REMOTE HOST IDENTIFICATION HAS CHANGED"

This usually means the Ubuntu instance was reinstalled and its SSH host keys changed.

```bash
ssh-keygen -R "[<host-lan-ip>]:2222"
ssh -p 2222 ubuntu@<host-lan-ip>
```

### Setup seems stuck and prints nothing

In the classic PowerShell console window, clicking inside the window starts a text selection, and the title changes to start with **Select**. While a selection is active, Windows pauses every program that writes to that window until you press **Enter** or **Esc**.

Setup switches this click-to-select mode (QuickEdit) off while it runs and restores it at the end, so a stray click cannot pause it. Other scripts, including uninstall, can still be paused this way: press **Esc** and they continue. While setup runs you can still copy text through the window menu (click the icon in the top-left corner, then **Edit > Mark**).

### Setup cannot find a network adapter to serve SSH on

Setup only exposes SSH on an adapter that is connected, has a default gateway, and is on a **Private** or **Domain** network. Windows often marks a new Wi-Fi or Ethernet network as **Public**, and setup never opens SSH there. The error lists the adapters it skipped for this reason.

If it is your own home or office network, mark it as Private and rerun setup. Either use **Settings > Network & internet > your connection > Network profile type > Private network**, or run this in an elevated PowerShell window:

```powershell
Get-NetConnectionProfile                                             # find the InterfaceIndex
Set-NetConnectionProfile -InterfaceIndex <index> -NetworkCategory Private
```

Do not do this on a shared network such as cafe, hotel or airport Wi-Fi. Passing `-ListenAddress` does not bypass this check.

### Setup cannot prompt for a password

If setup is running in a hidden or non-interactive context, pass `-LinuxPassword` explicitly:

```powershell
$linuxPassword = Read-Host -AsSecureString "Linux password"
.\setup-ubuntu-ssh.ps1 -LinuxPassword $linuxPassword
```

### Connections are refused or dropped

Check the relay log first. It records every accepted and rejected connection with the client address:

```powershell
Get-Content C:\ProgramData\WslSshLan\logs\WslSshRelay.log -Tail 50
```

A `RejectedRateLimit` or `RejectedPerIpLimit` entry means the client hit one of the relay limits in `manifest.json`.

### SSH connects, then closes after about 15 seconds

Check the Linux-side logs:

```powershell
wsl.exe -d Ubuntu -u root -- journalctl -u ssh --no-pager -n 50
wsl.exe -d Ubuntu -u root -- tail -n 100 /var/log/auth.log
```

If you changed `%USERPROFILE%\.wslconfig`, apply it with:

```powershell
wsl --shutdown
```

### The relay task does not start WSL

The relay runs without elevation by default. If WSL cannot be started from the task on your machine, set `"relayRunLevel": "Highest"` in `manifest.json` and rerun setup. The script folder stays locked down either way.

## Managed Files

Key repository files:

- `manifest.json`
- `setup-defaults.json`
- `linux-security-profile.json`
- `templates/Install-WslBootstrapPackages.sh`
- `templates/WslSshRelay.TypeDefinition.cs`
- `templates/WslSshRelay.ps1`
- `setup-ubuntu-ssh.ps1`
- `uninstall-ubuntu-ssh.ps1`
- `validate-repository.ps1`

Managed runtime paths:

- `%USERPROFILE%\.wslconfig`
- `C:\ProgramData\WslSshLan\WslSshRelay.ps1`
- `C:\ProgramData\WslSshLan\logs\WslSshRelay.log`
- `/etc/ssh/sshd_config.d/00-wsl-ssh-lan.conf`
- `/var/lib/wslssh-lan/setup.json`
- `~/.ssh/authorized_keys` of the managed Linux user (when `-AuthorizedKeysPath` is used)
- `state/setup-state.json` (machine-specific, never committed)

## Notes

- the relay starts WSL on demand and shuts it down again after the configured idle window
- if `%USERPROFILE%\.wslconfig` already existed before setup, the previous content is preserved and restored during uninstall or rollback
- setup only restarts the whole WSL VM (`wsl --shutdown`) when `.wslconfig` changed and no other distro is running; otherwise it asks you to do it
- if you want long-running jobs to survive disconnects, use `tmux` or increase `relayIdleShutdownSeconds` in `manifest.json`
- background on the low-resource relay design: [docs/IDLE-FIX.md](docs/IDLE-FIX.md)
