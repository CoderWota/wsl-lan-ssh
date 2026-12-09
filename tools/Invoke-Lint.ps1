[CmdletBinding()]
param()

# Runs PSScriptAnalyzer over every PowerShell file in the repository with the repository settings.
# Exits non-zero when there are findings, so it can gate CI.

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$repoRoot = Split-Path -Parent $PSScriptRoot
$settingsPath = Join-Path $repoRoot "PSScriptAnalyzerSettings.psd1"
Import-Module PSScriptAnalyzer -ErrorAction Stop

# Canary: make sure the analyzer actually reports something on known-bad code. Without this, a
# broken analyzer installation would look identical to a clean repository.
$canary = @(Invoke-ScriptAnalyzer -ScriptDefinition 'function Get-Canary { $unusedValue = 1 }' -Settings $settingsPath)
if ($canary.Count -lt 1) {
  throw "PSScriptAnalyzer returned no findings for the canary snippet; the analyzer is not working."
}

# (-Include is ignored together with -LiteralPath in Windows PowerShell, so filter explicitly.)
$files = @(Get-ChildItem -LiteralPath $repoRoot -Recurse -File |
    Where-Object { @(".ps1", ".psm1", ".psd1") -contains $_.Extension.ToLowerInvariant() -and $_.FullName -notmatch '[\\/](\.git|state)[\\/]' })

$findings = foreach ($file in $files) {
  Invoke-ScriptAnalyzer -Path $file.FullName -Settings $settingsPath
}
$findings = @($findings)

foreach ($finding in $findings) {
  $relativePath = $finding.ScriptPath.Substring($repoRoot.Length).TrimStart('\', '/')
  Write-Output ("{0}:{1} [{2}] {3}: {4}" -f $relativePath, $finding.Line, $finding.Severity, $finding.RuleName, $finding.Message)
}

Write-Output "PSScriptAnalyzer: $($findings.Count) finding(s) in $(@($files).Count) file(s)."
if ($findings.Count -gt 0) {
  exit 1
}
