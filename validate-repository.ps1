[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Initialize-Utf8Output {
  $utf8 = [System.Text.UTF8Encoding]::new($false)
  try {
    [Console]::InputEncoding = $utf8
    [Console]::OutputEncoding = $utf8
  } catch {
    Write-Verbose "Console UTF-8 initialization was skipped. $($_.Exception.Message)"
  }
  Set-Variable -Scope Script -Name OutputEncoding -Value $utf8
  if (-not (Get-Variable -Scope Script -Name PSDefaultParameterValues -ErrorAction SilentlyContinue)) {
    Set-Variable -Scope Script -Name PSDefaultParameterValues -Value @{}
  }
  $script:PSDefaultParameterValues["Out-File:Encoding"] = "utf8"
  $script:PSDefaultParameterValues["Set-Content:Encoding"] = "utf8"
  $script:PSDefaultParameterValues["Add-Content:Encoding"] = "utf8"
}

Initialize-Utf8Output

function Assert-Condition {
  param(
    [Parameter(Mandatory = $true)][bool]$Condition,
    [Parameter(Mandatory = $true)][string]$Message
  )

  if (-not $Condition) {
    throw $Message
  }
}

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $scriptRoot "tests\TestHelpers.ps1")

$manifestPath = Join-Path $scriptRoot "manifest.json"
$validateFixturesPath = Join-Path $scriptRoot "validate-fixtures.json"
$setupPath = Join-Path $scriptRoot "setup-ubuntu-ssh.ps1"
$uninstallPath = Join-Path $scriptRoot "uninstall-ubuntu-ssh.ps1"

Assert-Condition -Condition (Test-Path -LiteralPath $manifestPath) -Message "manifest.json is missing."
Assert-Condition -Condition (Test-Path -LiteralPath $validateFixturesPath) -Message "validate-fixtures.json is missing."
Assert-Condition -Condition (Test-Path -LiteralPath $setupPath) -Message "setup-ubuntu-ssh.ps1 is missing."
Assert-Condition -Condition (Test-Path -LiteralPath $uninstallPath) -Message "uninstall-ubuntu-ssh.ps1 is missing."

# Parse checks first: everything below dot-sources functions out of these files.
foreach ($scriptPath in @($setupPath, $uninstallPath, (Join-Path $scriptRoot "templates\WslSshRelay.ps1"))) {
  $tokens = $null
  $errors = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
  Assert-Condition -Condition ($errors.Count -eq 0) -Message "$(Split-Path -Leaf $scriptPath) has parse errors."
}

Set-Variable -Name ShowProgressBar -Value $false
Set-Variable -Name AllowConsolePasswordPrompt -Value $false
. (Get-ScriptFunctionScriptBlock -Path $setupPath)

$manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
# Validate against the real ProgramData root on Windows; CI and dev machines both have it.
$programDataRoot = if ($env:ProgramData) { $env:ProgramData } else { "C:\ProgramData" }
$manifestProblems = @(Get-ManifestValidationErrors -Manifest $manifest -ScriptRoot $scriptRoot -ProgramDataRoot $programDataRoot)
Assert-Condition -Condition ($manifestProblems.Count -eq 0) -Message ("manifest.json is invalid: " + ($manifestProblems -join " "))
Assert-Condition -Condition (-not ($manifest.PSObject.Properties.Name -contains "linuxUser")) -Message "manifest.json must not define linuxUser; use setup-defaults.json instead."
Assert-Condition -Condition (-not ($manifest.PSObject.Properties.Name -contains "setupConfigPath")) -Message "manifest.json must not define setupConfigPath; use linuxSetupConfigPath instead."

$setupDefaultsPath = Join-Path $scriptRoot $manifest.setupDefaultsPath
$linuxSecurityProfilePath = Join-Path $scriptRoot $manifest.linuxSecurityProfilePath
$linuxPackageInstallTemplatePath = Join-Path $scriptRoot $manifest.linuxPackageInstallTemplatePath
$relayTypeDefinitionTemplatePath = Join-Path $scriptRoot $manifest.relayTypeDefinitionTemplatePath
$relayPowerShellScriptTemplatePath = Join-Path $scriptRoot $manifest.relayPowerShellScriptTemplatePath
foreach ($requiredPath in @($setupDefaultsPath, $linuxSecurityProfilePath, $linuxPackageInstallTemplatePath, $relayTypeDefinitionTemplatePath, $relayPowerShellScriptTemplatePath)) {
  Assert-Condition -Condition (Test-Path -LiteralPath $requiredPath) -Message "$requiredPath is missing."
}

$setupDefaults = Get-Content -LiteralPath $setupDefaultsPath -Raw -Encoding UTF8 | ConvertFrom-Json
$linuxSecurityProfile = Get-Content -LiteralPath $linuxSecurityProfilePath -Raw -Encoding UTF8 | ConvertFrom-Json
$validateFixtures = Get-Content -LiteralPath $validateFixturesPath -Raw -Encoding UTF8 | ConvertFrom-Json

Assert-Condition -Condition ($setupDefaults.PSObject.Properties.Name -contains "defaultLinuxUser") -Message "setup-defaults.json is missing 'defaultLinuxUser'."
Assert-Condition -Condition (Test-LinuxUserName -Name $setupDefaults.defaultLinuxUser) -Message "setup-defaults.json defaultLinuxUser is invalid."
Assert-Condition -Condition ($linuxSecurityProfile.PSObject.Properties.Name -contains "wslConfTemplateLines") -Message "linux-security-profile.json is missing 'wslConfTemplateLines'."
Assert-Condition -Condition ($linuxSecurityProfile.PSObject.Properties.Name -contains "sshdTemplateLines") -Message "linux-security-profile.json is missing 'sshdTemplateLines'."
Assert-Condition -Condition ($linuxSecurityProfile.wslConfTemplateLines.Count -gt 0) -Message "linux-security-profile.json wslConfTemplateLines must not be empty."
Assert-Condition -Condition ($linuxSecurityProfile.sshdTemplateLines.Count -gt 0) -Message "linux-security-profile.json sshdTemplateLines must not be empty."
foreach ($field in @("preferredListenAddress", "preferredInterfaceAlias")) {
  Assert-Condition -Condition ($validateFixtures.PSObject.Properties.Name -contains $field) -Message "validate-fixtures.json is missing '$field'."
}

# Security baseline of the sshd template.
$sshdTemplateText = ($linuxSecurityProfile.sshdTemplateLines -join "`n")
foreach ($requiredLine in @("PubkeyAuthentication yes", "PasswordAuthentication __PASSWORD_AUTHENTICATION__", "PermitRootLogin no", "PermitEmptyPasswords no", "AllowAgentForwarding no", "X11Forwarding no", "__PER_SOURCE_PENALTIES__")) {
  Assert-Condition -Condition ($linuxSecurityProfile.sshdTemplateLines -contains $requiredLine) -Message "linux-security-profile.json sshdTemplateLines must contain '$requiredLine'."
}
Assert-Condition -Condition ($sshdTemplateText -notmatch "(?m)^PubkeyAuthentication no") -Message "Public key authentication must not be disabled."

# Rendered configuration files.
$generatedWslConfig = Get-WslConfigContent -MemoryLimit $manifest.wslMemoryLimit -VmIdleTimeoutMs $manifest.vmIdleTimeoutMs
$expectedWslConfig = @(
  "[wsl2]",
  "memory=$($manifest.wslMemoryLimit)",
  "networkingMode=nat",
  "localhostForwarding=true",
  "firewall=true",
  "vmIdleTimeout=$($manifest.vmIdleTimeoutMs)",
  "",
  "[experimental]",
  "autoMemoryReclaim=dropCache"
) -join "`n"
Assert-Condition -Condition (($generatedWslConfig -join "`n") -eq $expectedWslConfig) -Message "Generated .wslconfig content is incorrect."
Assert-Condition -Condition ((Get-FirewallRuleDisplayName -Port $manifest.sshPort) -eq "WSL SSH LAN $($manifest.sshPort)") -Message "Managed firewall rule name is incorrect."

$linuxWslConfig = Get-LinuxWslConfigContent -DefaultLinuxUser $setupDefaults.defaultLinuxUser -TemplateLines ([string[]]$linuxSecurityProfile.wslConfTemplateLines)
Assert-Condition -Condition (($linuxWslConfig -join "`n") -match "(?m)^default=$([regex]::Escape($setupDefaults.defaultLinuxUser))$") -Message "Generated /etc/wsl.conf must set the default user."
Assert-Condition -Condition (($linuxWslConfig -join "`n") -match "(?m)^systemd=true$") -Message "Generated /etc/wsl.conf must enable systemd."

foreach ($case in @(
    @{ PasswordAuthentication = $true; Version = "10.2"; Password = "yes"; Penalties = $true },
    @{ PasswordAuthentication = $false; Version = "9.6"; Password = "no"; Penalties = $false })) {
  $sshdConfig = (Get-LinuxSshdConfigContent -Port $manifest.sshPort -LinuxUser $setupDefaults.defaultLinuxUser -TemplateLines ([string[]]$linuxSecurityProfile.sshdTemplateLines) -PasswordAuthentication $case.PasswordAuthentication -OpenSshVersion ([version]$case.Version)) -join "`n"
  Assert-Condition -Condition ($sshdConfig -match "(?m)^Port $($manifest.sshPort)$") -Message "Generated sshd drop-in must set the port."
  Assert-Condition -Condition ($sshdConfig -match "(?m)^PasswordAuthentication $($case.Password)$") -Message "Generated sshd drop-in must set PasswordAuthentication $($case.Password)."
  Assert-Condition -Condition ($sshdConfig -match "(?m)^AllowUsers $([regex]::Escape($setupDefaults.defaultLinuxUser))$") -Message "Generated sshd drop-in must restrict AllowUsers."
  Assert-Condition -Condition (($sshdConfig -match "(?m)^PerSourcePenalties no$") -eq $case.Penalties) -Message "PerSourcePenalties must be disabled exactly when OpenSSH supports it (case $($case.Version))."
  Assert-Condition -Condition ($sshdConfig -notmatch "__[A-Z_]+__") -Message "Generated sshd drop-in still contains template tokens."
}

# Static checks on the setup script for the security-relevant behaviour.
$setupContent = Get-Content -LiteralPath $setupPath -Raw
$setupScriptChecks = @(
  "--install",
  "--web-download",
  "--no-launch",
  "Install-LinuxBootstrapPackages",
  "00-wsl-ssh-lan.conf",
  "New-NetFirewallRule",
  "wslConfigBackupContent",
  "Read-Host -AsSecureString",
  "ResetLinuxPassword",
  "AllowConsolePasswordPrompt",
  "AuthorizedKeysPath",
  "AllowPasswordAuth",
  "Test-InteractivePromptAvailable",
  "cannot prompt interactively",
  "ImeMode",
  "base64 --decode",
  "chpasswd -e",
  "Assert-ManifestValues",
  "Initialize-RelayDirectories",
  "Write-SecureRelayScript",
  "Start-ScheduledTask",
  "Assert-LinuxSshdEffectiveConfig",
  "Disable-ConsoleQuickEdit",
  "Restore-ConsoleInputMode -Mode `$savedConsoleInputMode"
)
foreach ($needle in $setupScriptChecks) {
  Assert-Condition -Condition ($setupContent -match [regex]::Escape($needle)) -Message "setup-ubuntu-ssh.ps1 must contain '$needle'."
}
Assert-Condition -Condition ($setupContent -match 'Initialize-Utf8Output') -Message "setup-ubuntu-ssh.ps1 must initialize UTF-8 output."
Assert-Condition -Condition ($setupContent -match 'if \s*\(\$ShowProgressBar\)') -Message "setup-ubuntu-ssh.ps1 must gate Write-Progress behind ShowProgressBar."
Assert-Condition -Condition ($setupContent -match 'graphical password dialog is not available.*console password prompting is disabled by default') -Message "setup-ubuntu-ssh.ps1 must refuse console password prompting by default."
Assert-Condition -Condition ($setupContent -match "/usr/bin/openssl passwd -6.*-stdin") -Message "setup-ubuntu-ssh.ps1 must hash passwords inside WSL from stdin."
Assert-Condition -Condition ($setupContent -match 'Test-LinuxPasswordMatchesStoredHash') -Message "setup-ubuntu-ssh.ps1 must verify that the stored shadow hash authenticates the entered password."
Assert-Condition -Condition ($setupContent -notmatch 'RunLevel Highest') -Message "The relay task must take its run level from manifest.json, not hard-code Highest."
Assert-Condition -Condition ($setupContent -notmatch '"-lc"') -Message "Root commands must not run through a login shell."
Assert-Condition -Condition ($setupContent -notmatch 'UseSystemPasswordChar = \$false') -Message "Password boxes must hide characters by default."

$defaultSetupProfile = Get-DefaultSetupProfile -DefaultLinuxUser $setupDefaults.defaultLinuxUser
Assert-Condition -Condition ($defaultSetupProfile.Contains("linuxUser")) -Message "Default setup profile must contain linuxUser."
Assert-Condition -Condition (-not $defaultSetupProfile.Contains("linuxPassword")) -Message "Default setup profile must not contain a generated password."

$validPasswordStatus = Get-LinuxPasswordStatusMessage -CandidateText "AsciiPass123!" -ConfirmText "AsciiPass123!"
Assert-Condition -Condition $validPasswordStatus.IsReady -Message "A valid ASCII password should be accepted by Get-LinuxPasswordStatusMessage."
$caseMismatchStatus = Get-LinuxPasswordStatusMessage -CandidateText "AsciiPass123!" -ConfirmText "asciipass123!"
Assert-Condition -Condition (-not $caseMismatchStatus.IsReady) -Message "Password confirmation must be case-sensitive."
$fullWidthCandidate = ([char]0xFF21) + "bcdef12"
$invalidPasswordStatus = Get-LinuxPasswordStatusMessage -CandidateText $fullWidthCandidate -ConfirmText $fullWidthCandidate
Assert-Condition -Condition (-not $invalidPasswordStatus.IsReady) -Message "A password containing non-ASCII characters must be rejected by Get-LinuxPasswordStatusMessage."

# Relay rendering.
$relayTemplateContent = Get-Content -LiteralPath $relayTypeDefinitionTemplatePath -Raw -Encoding UTF8
Assert-Condition -Condition ($relayTemplateContent -match "File\.AppendAllText\(\s*_options\.LogPath,\s*line \+ Environment\.NewLine,\s*new UTF8Encoding\(false\)\s*\)") -Message "Relay logs must be appended with UTF-8 encoding."
$relayScriptParams = @{
  TypeDefinitionTemplatePath = $relayTypeDefinitionTemplatePath
  PowerShellScriptTemplatePath = $relayPowerShellScriptTemplatePath
  DistroName = $manifest.distroName
  Port = $manifest.sshPort
  IdleShutdownSeconds = $manifest.relayIdleShutdownSeconds
  BindAddress = ""
  PreferredListenAddress = $validateFixtures.preferredListenAddress
  PreferredInterfaceAlias = $validateFixtures.preferredInterfaceAlias
  LogPath = "C:\ProgramData\WslSshLan\logs\WslSshRelay.log"
  MaxConnections = $manifest.relayMaxConnections
  MaxConnectionsPerIp = $manifest.relayMaxConnectionsPerIp
  NewConnectionsPerIpPerMinute = $manifest.relayNewConnectionsPerIpPerMinute
  AllowedRemoteCidrs = [string[]]@($manifest.relayAllowedRemoteCidrs)
}
$generatedRelayScript = Get-RelayScriptContent @relayScriptParams
foreach ($needle in @("TcpListener", "WslSshRelay", "ConnectionGate", "--terminate", "systemctl", "instance keeper", "Initialize-Utf8Output", "Add-Type -TypeDefinition @'")) {
  Assert-Condition -Condition ($generatedRelayScript -match [regex]::Escape($needle)) -Message "Generated relay script must contain '$needle'."
}
Assert-Condition -Condition ($generatedRelayScript -notmatch "__[A-Z_]+__") -Message "Generated relay script still contains template tokens."
$tokens = $null
$errors = $null
[void][System.Management.Automation.Language.Parser]::ParseInput($generatedRelayScript, [ref]$tokens, [ref]$errors)
Assert-Condition -Condition ($errors.Count -eq 0) -Message "Generated relay script has parse errors."

$generatedLinuxPackageScript = Get-LinuxPackageInstallScriptContent -TemplatePath $linuxPackageInstallTemplatePath -RequiredBasePackages @("apt") -BootstrapPackages ([string[]]$manifest.linuxBootstrapPackages)
Assert-Condition -Condition ($generatedLinuxPackageScript -match "apt-get update") -Message "Generated Linux package install script must refresh apt indexes."
Assert-Condition -Condition ($generatedLinuxPackageScript -match "openssh-server") -Message "Generated Linux package install script must include openssh-server."
Assert-Condition -Condition ($generatedLinuxPackageScript -match 'Required base package ''\$package_name'' is missing') -Message "Generated Linux package install script must validate required base packages."

# Uninstall safety.
$uninstallContent = Get-Content -LiteralPath $uninstallPath -Raw
Assert-Condition -Condition ($uninstallContent -notmatch "Get-NetFirewallHyperVRule|Remove-NetFirewallHyperVRule") -Message "uninstall-ubuntu-ssh.ps1 must not reference Hyper-V firewall cmdlets."
Assert-Condition -Condition ($uninstallContent -match "Initialize-Utf8Output") -Message "uninstall-ubuntu-ssh.ps1 must initialize UTF-8 output."
Assert-Condition -Condition ($uninstallContent -match "SupportsShouldProcess = \`$true") -Message "uninstall-ubuntu-ssh.ps1 must support -WhatIf."
Assert-Condition -Condition ($uninstallContent -match "KeepDistro" -and $uninstallContent -match "ShouldContinue") -Message "uninstall-ubuntu-ssh.ps1 must confirm before deleting the distro and support -KeepDistro."

# Machine-specific data must never be committed (an earlier commit leaked a LAN address and a Windows
# account name through a generated file).
$gitAvailable = [bool](Get-Command git.exe -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath (Join-Path $scriptRoot ".git"))
if ($gitAvailable) {
  Push-Location $scriptRoot
  try {
    $trackedStateFiles = @(& git.exe ls-files -- "state" | Where-Object { $_ -ne "state/.gitkeep" })
    Assert-Condition -Condition ($trackedStateFiles.Count -eq 0) -Message "Runtime files under state/ must not be committed: $($trackedStateFiles -join ', ')"

    $privateAddressPattern = '(^|[^0-9.])(10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|192\.168\.[0-9]{1,3}\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01])\.[0-9]{1,3}\.[0-9]{1,3})([^0-9.]|$)'
    # --untracked also covers new files that are about to be committed (ignored files are skipped).
    $privateAddressHits = @(& git.exe grep --untracked -n -I -E -e $privateAddressPattern -- . 2>$null)
    Assert-Condition -Condition ($privateAddressHits.Count -eq 0) -Message "Tracked files contain private LAN addresses; use RFC 5737 documentation addresses (192.0.2.x, 198.51.100.x, 203.0.113.x) instead: $($privateAddressHits -join '; ')"

    $currentUserName = [Environment]::UserName
    $genericAccounts = @("runneradmin", "runner", "administrator", "admin", "user", "vssadministrator", "system")
    if ($currentUserName -and $currentUserName.Length -ge 3 -and $genericAccounts -notcontains $currentUserName.ToLowerInvariant()) {
      $userNameHits = @(& git.exe grep --untracked -n -I -i -F -e $currentUserName -- . 2>$null)
      Assert-Condition -Condition ($userNameHits.Count -eq 0) -Message "Tracked files contain the current Windows account name: $($userNameHits -join '; ')"
    }

    $historyLeakPasswordHits = & git.exe log --all --oneline ("-S" + [string]::Join("", @("8", "2", "2", "1", "7", "9"))) -- .
    Assert-Condition -Condition (-not $historyLeakPasswordHits) -Message "Git history still contains the removed password."
  } finally {
    Pop-Location
  }
}

Write-Output "Repository validation passed."
