[CmdletBinding()]
param(
  # Write NUnit XML results here (used by CI).
  [string]$ResultPath
)

# Runs the Pester suite. Requires Pester 5 or newer:
#   Install-Module Pester -MinimumVersion 5.5.0 -Scope CurrentUser -SkipPublisherCheck

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$repoRoot = Split-Path -Parent $PSScriptRoot
$pester = Get-Module -ListAvailable Pester | Sort-Object Version -Descending | Select-Object -First 1
if (-not $pester -or $pester.Version -lt [version]"5.0.0") {
  throw "Pester 5 or newer is required. Install it with: Install-Module Pester -MinimumVersion 5.5.0 -Scope CurrentUser -SkipPublisherCheck"
}
Import-Module $pester.Path -Force

$configuration = New-PesterConfiguration
$configuration.Run.Path = Join-Path $repoRoot "tests"
$configuration.Run.Exit = $true
$configuration.Output.Verbosity = "Detailed"
if ($ResultPath) {
  $configuration.TestResult.Enabled = $true
  $configuration.TestResult.OutputFormat = "NUnitXml"
  $configuration.TestResult.OutputPath = $ResultPath
}

Invoke-Pester -Configuration $configuration
