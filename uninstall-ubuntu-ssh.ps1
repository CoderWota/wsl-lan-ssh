[CmdletBinding(SupportsShouldProcess = $true)]
param(
  # Keep the WSL distro and its data; only remove the Windows-side relay, firewall rule and settings.
  [switch]$KeepDistro,
  # Export the distro to this .tar file before unregistering it.
  [string]$ExportPath,
  # Do not ask for confirmation before unregistering the distro.
  [switch]$Force
)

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
  # -WhatIf:$false: these are in-process settings, not system changes, and must apply under -WhatIf too.
  Set-Variable -Scope Script -Name OutputEncoding -Value $utf8 -WhatIf:$false
  if (-not (Get-Variable -Scope Script -Name PSDefaultParameterValues -ErrorAction SilentlyContinue)) {
    Set-Variable -Scope Script -Name PSDefaultParameterValues -Value @{} -WhatIf:$false
  }
  $script:PSDefaultParameterValues["Out-File:Encoding"] = "utf8"
  $script:PSDefaultParameterValues["Set-Content:Encoding"] = "utf8"
  $script:PSDefaultParameterValues["Add-Content:Encoding"] = "utf8"
}

Initialize-Utf8Output

function Test-IsAdministrator {
  $currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $principal = [Security.Principal.WindowsPrincipal]::new($currentIdentity)
  return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Read-JsonFile {
  param([Parameter(Mandatory = $true)][string]$Path)
  return Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Write-Utf8TextFile {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
  )

  [System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
}

function ConvertFrom-NativeCommandText {
  param([AllowNull()]$Value)

  if ($null -eq $Value) {
    return $null
  }

  # wsl.exe writes its own messages as UTF-16, which shows up as NUL-separated characters.
  $text = [string]$Value
  if ($text.IndexOf([char]0) -ge 0) {
    $text = $text.Replace([string][char]0, "")
  }

  return $text.Trim([char]0xFEFF)
}

function Invoke-NativeCommand {
  param(
    [Parameter(Mandatory = $true)][string]$FilePath,
    [Parameter(Mandatory = $true)][string[]]$Arguments,
    [Parameter(Mandatory = $true)][string]$Description
  )

  $output = & $FilePath @Arguments 2>&1
  $normalizedOutput = @($output | ForEach-Object { ConvertFrom-NativeCommandText -Value $_ })
  $exitCode = $LASTEXITCODE
  if ($exitCode -ne 0) {
    $message = $normalizedOutput -join [Environment]::NewLine
    throw "$Description failed with exit code $exitCode. $message"
  }

  return $normalizedOutput
}

function Test-DistroPresent {
  param([Parameter(Mandatory = $true)][string]$DistroName)

  try {
    $distros = Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("-l", "-q") -Description "List WSL distributions"
  } catch {
    Write-Verbose "WSL distribution list is unavailable."
    return $false
  }
  if (-not $distros) {
    return $false
  }

  return [bool]($distros | Where-Object { $_ -and $_.Trim() -eq $DistroName } | Select-Object -First 1)
}

function Get-PortProxyEntries {
  $rows = Invoke-NativeCommand -FilePath "netsh.exe" -Arguments @("interface", "portproxy", "show", "v4tov4") -Description "List portproxy entries"
  foreach ($row in $rows) {
    if ($row -match "^\s*(\d{1,3}(?:\.\d{1,3}){3})\s+(\d+)\s+(\S+)\s+(\d+)\s*$") {
      [pscustomobject]@{
        ListenAddress = $matches[1]
        ListenPort = [int]$matches[2]
        ConnectAddress = $matches[3]
        ConnectPort = [int]$matches[4]
      }
    }
  }
}

function Remove-PortProxyForPort {
  [CmdletBinding(SupportsShouldProcess = $true)]
  param([Parameter(Mandatory = $true)][int]$ListenPort)

  foreach ($entry in @(Get-PortProxyEntries | Where-Object { $_.ListenPort -eq $ListenPort -and $_.ConnectPort -eq $ListenPort })) {
    if ($PSCmdlet.ShouldProcess("$($entry.ListenAddress):$ListenPort -> $($entry.ConnectAddress):$ListenPort", "Delete portproxy")) {
      Invoke-NativeCommand -FilePath "netsh.exe" -Arguments @("interface", "portproxy", "delete", "v4tov4", "listenaddress=$($entry.ListenAddress)", "listenport=$ListenPort") -Description "Delete portproxy $($entry.ListenAddress):$ListenPort" | Out-Null
    }
  }
}

function Get-FirewallRuleDisplayName {
  param([Parameter(Mandatory = $true)][int]$Port)

  return "WSL SSH LAN $Port"
}

function Test-RelayCommandLine {
  param(
    [AllowNull()][string]$CommandLine,
    [Parameter(Mandatory = $true)][string]$ScriptPath
  )

  if ([string]::IsNullOrWhiteSpace($CommandLine)) {
    return $false
  }

  $escapedScriptPath = [regex]::Escape($ScriptPath)
  return $CommandLine -match "(?i)\s-File\s+(`"$escapedScriptPath`"|$escapedScriptPath)(\s|$)"
}

function Get-RelayProcessIds {
  param([Parameter(Mandatory = $true)][string]$ScriptPath)

  $processes = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe' OR Name = 'pwsh.exe'" -ErrorAction SilentlyContinue | Where-Object {
    Test-RelayCommandLine -CommandLine $_.CommandLine -ScriptPath $ScriptPath
  }

  if (-not $processes) {
    return @()
  }

  return @($processes | ForEach-Object { [int]$_.ProcessId })
}

function Stop-RelayProcesses {
  [CmdletBinding(SupportsShouldProcess = $true)]
  param([Parameter(Mandatory = $true)][string]$ScriptPath)

  foreach ($processId in @(Get-RelayProcessIds -ScriptPath $ScriptPath)) {
    if ($PSCmdlet.ShouldProcess("process $processId", "Stop relay process")) {
      try {
        Stop-Process -Id $processId -Force -ErrorAction Stop
      } catch {
        Write-Verbose "Failed to stop relay process $processId. $($_.Exception.Message)"
      }
    }
  }
}

function Test-PathWithinRoot {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string]$Root
  )

  $fullRoot = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/') + '\'
  $fullPath = [System.IO.Path]::GetFullPath($Path)
  return $fullPath.StartsWith($fullRoot, [System.StringComparison]::OrdinalIgnoreCase)
}

function Invoke-UninstallStep {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    [Parameter(Mandatory = $true)][scriptblock]$Action
  )

  try {
    & $Action
  } catch {
    $message = "$Name failed: $($_.Exception.Message)"
    Write-Warning $message
    $script:UninstallErrors.Add($message)
  }
}

$script:UninstallErrors = [System.Collections.Generic.List[string]]::new()

if (-not (Test-IsAdministrator)) {
  throw "Run this script from an elevated PowerShell session."
}

if ($KeepDistro -and $PSBoundParameters.ContainsKey("ExportPath")) {
  throw "-ExportPath has no effect together with -KeepDistro."
}

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$manifestPath = Join-Path $scriptRoot "manifest.json"
$manifest = Read-JsonFile -Path $manifestPath
$programDataScriptPath = [System.IO.Path]::GetFullPath([string]$manifest.programDataScriptPath)
$programDataDir = Split-Path -Parent $programDataScriptPath
if (-not (Test-PathWithinRoot -Path $programDataScriptPath -Root $env:ProgramData) -or
    ([System.IO.Path]::GetFullPath($programDataDir).TrimEnd('\') -ieq [System.IO.Path]::GetFullPath($env:ProgramData).TrimEnd('\'))) {
  throw "manifest.json programDataScriptPath must live in a dedicated subdirectory of $env:ProgramData."
}

$statePath = Join-Path (Join-Path $scriptRoot "state") "setup-state.json"
$state = $null
if (Test-Path -LiteralPath $statePath) {
  $state = Read-JsonFile -Path $statePath
}

if ($PSBoundParameters.ContainsKey("ExportPath")) {
  $ExportPath = [System.IO.Path]::GetFullPath($ExportPath)
  if (Test-Path -LiteralPath $ExportPath) {
    throw "Export target already exists: $ExportPath"
  }
}

Invoke-UninstallStep -Name "Remove relay scheduled task" -Action {
  if (Get-ScheduledTask -TaskName $manifest.relayTaskName -ErrorAction SilentlyContinue) {
    if ($PSCmdlet.ShouldProcess($manifest.relayTaskName, "Stop and unregister scheduled task")) {
      Stop-ScheduledTask -TaskName $manifest.relayTaskName -ErrorAction SilentlyContinue
      Unregister-ScheduledTask -TaskName $manifest.relayTaskName -Confirm:$false
    }
  }
  Stop-RelayProcesses -ScriptPath $programDataScriptPath
}

Invoke-UninstallStep -Name "Remove relay files" -Action {
  if (Test-Path -LiteralPath $programDataDir) {
    $item = Get-Item -LiteralPath $programDataDir -Force
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
      throw "$programDataDir is a junction or symbolic link; remove it manually."
    }
    if ($PSCmdlet.ShouldProcess($programDataDir, "Delete relay script and logs")) {
      Remove-Item -LiteralPath $programDataDir -Recurse -Force
    }
  }
}

Invoke-UninstallStep -Name "Remove firewall rule" -Action {
  $displayName = Get-FirewallRuleDisplayName -Port $manifest.sshPort
  $rules = @(Get-NetFirewallRule -DisplayName $displayName -ErrorAction SilentlyContinue)
  if ($rules.Count -gt 0 -and $PSCmdlet.ShouldProcess($displayName, "Remove firewall rule")) {
    Remove-NetFirewallRule -DisplayName $displayName
  }
}

Invoke-UninstallStep -Name "Remove legacy portproxy entries" -Action {
  Remove-PortProxyForPort -ListenPort $manifest.sshPort
}

if ($KeepDistro) {
  Write-Output "Keeping WSL distro '$($manifest.distroName)' (-KeepDistro)."
} else {
  Invoke-UninstallStep -Name "Remove WSL distro" -Action {
    if (-not (Test-DistroPresent -DistroName $manifest.distroName)) {
      return
    }

    $target = "WSL distro '$($manifest.distroName)'"
    if (-not $PSCmdlet.ShouldProcess($target, "Unregister and permanently delete all of its files")) {
      return
    }
    $exportNote = if ($ExportPath) { " It will be exported to $ExportPath first." } else { " Use -ExportPath to keep a backup, or -KeepDistro to keep it." }
    if (-not ($Force -or $PSCmdlet.ShouldContinue("Unregistering deletes every file inside $target.$exportNote Continue?", "Delete WSL distro"))) {
      Write-Output "Skipped removing $target."
      return
    }

    Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--terminate", $manifest.distroName) -Description "Terminate WSL distro" | Out-Null
    if ($ExportPath) {
      Write-Output "Exporting $target to $ExportPath ..."
      Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--export", $manifest.distroName, $ExportPath) -Description "Export WSL distro" | Out-Null
    }
    Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--unregister", $manifest.distroName) -Description "Unregister WSL distro" | Out-Null
  }
}

Invoke-UninstallStep -Name "Restore .wslconfig" -Action {
  $wslConfigPath = Join-Path $env:USERPROFILE ".wslconfig"
  if (-not ($state -and ($state.PSObject.Properties.Name -contains "wslConfigCreated") -and $state.wslConfigCreated)) {
    return
  }
  if (-not $PSCmdlet.ShouldProcess($wslConfigPath, "Restore the version from before setup")) {
    return
  }

  if (($state.PSObject.Properties.Name -contains "wslConfigHadExistingFile") -and $state.wslConfigHadExistingFile) {
    $backupContent = if ($state.PSObject.Properties.Name -contains "wslConfigBackupContent") { [string]$state.wslConfigBackupContent } else { "" }
    Write-Utf8TextFile -Path $wslConfigPath -Text $backupContent
  } elseif (Test-Path -LiteralPath $wslConfigPath) {
    Remove-Item -LiteralPath $wslConfigPath -Force
  }
}

Invoke-UninstallStep -Name "Restore Windows OpenSSH settings" -Action {
  if (-not ($state -and ($state.PSObject.Properties.Name -contains "windowsSshd") -and $state.windowsSshd)) {
    return
  }
  if (-not $PSCmdlet.ShouldProcess("Windows OpenSSH server", "Restore service and firewall rule state")) {
    return
  }

  if ($state.windowsSshd.serviceExists) {
    if ($state.windowsSshd.startupType) {
      Set-Service sshd -StartupType $state.windowsSshd.startupType -ErrorAction SilentlyContinue
    }
    if ($state.windowsSshd.wasRunning) {
      Start-Service sshd -ErrorAction SilentlyContinue
    }
  }

  foreach ($rule in @(
      @{ Name = "OpenSSH SSH Server Preview (sshd)"; Enabled = $state.windowsSshd.previewRuleEnabled },
      @{ Name = "OpenSSH SSH Server (sshd)"; Enabled = $state.windowsSshd.stableRuleEnabled })) {
    if ($null -eq $rule.Enabled) {
      continue
    }
    if ($rule.Enabled -eq "True") {
      Enable-NetFirewallRule -DisplayName $rule.Name -ErrorAction SilentlyContinue | Out-Null
    } else {
      Disable-NetFirewallRule -DisplayName $rule.Name -ErrorAction SilentlyContinue | Out-Null
    }
  }
}

if ($script:UninstallErrors.Count -gt 0) {
  # Keep the state file so the uninstall can be rerun to finish the remaining steps.
  throw ("Uninstall finished with errors. State was kept at $statePath so you can rerun this script." + [Environment]::NewLine + ($script:UninstallErrors -join [Environment]::NewLine))
}

if ($WhatIfPreference) {
  Write-Output "WhatIf: no changes were made."
  return
}

if (Test-Path -LiteralPath $statePath) {
  Remove-Item -LiteralPath $statePath -Force
}

Write-Output "Uninstall complete."
