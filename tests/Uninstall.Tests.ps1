#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeDiscovery {
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $script:IsAdministrator = ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

BeforeAll {
  . (Join-Path $PSScriptRoot "TestHelpers.ps1")
  $script:RepoRoot = Get-RepositoryRoot
  $script:UninstallPath = Join-Path $RepoRoot "uninstall-ubuntu-ssh.ps1"
  . (Get-ScriptFunctionScriptBlock -Path $UninstallPath -Name @("ConvertFrom-NativeCommandText", "Test-RelayCommandLine", "Test-PathWithinRoot"))
}

Describe "Uninstall helpers" {
  It "strips UTF-16 NULs from wsl.exe output" {
    ConvertFrom-NativeCommandText -Value ("U`0b`0u`0n`0t`0u`0") | Should -BeExactly "Ubuntu"
  }

  It "matches only relay processes" {
    $path = "C:\ProgramData\WslSshLan\WslSshRelay.ps1"
    Test-RelayCommandLine -CommandLine "powershell.exe -NoProfile -File `"$path`"" -ScriptPath $path | Should -BeTrue
    Test-RelayCommandLine -CommandLine "code.exe $path" -ScriptPath $path | Should -BeFalse
  }
}

# These tests run the real uninstall script against mocked system commands. The script refuses to
# run without elevation, so they only run in an elevated session (GitHub Actions runners are).
Describe "Uninstall script" -Skip:(-not $IsAdministrator) {
  BeforeAll {
    $script:OriginalProgramData = $env:ProgramData

    function Get-WslCall {
      if (Test-Path -LiteralPath "TestDrive:\wsl-calls.log") {
        @(Get-Content -LiteralPath "TestDrive:\wsl-calls.log")
      }
    }
  }

  BeforeEach {
    # Sandbox: a copy of the script and manifest, with ProgramData redirected into TestDrive so the
    # relay directory removal only ever touches test files. No state file exists, so .wslconfig and
    # Windows OpenSSH settings are left alone.
    $script:Sandbox = Join-Path $TestDrive ([Guid]::NewGuid().ToString("N"))
    $script:FakeProgramData = Join-Path $Sandbox "ProgramData"
    $script:RelayDir = Join-Path $FakeProgramData "WslSshLan"
    New-Item -ItemType Directory -Path (Join-Path $RelayDir "logs") -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $RelayDir "WslSshRelay.ps1") -Value "# relay"
    $env:ProgramData = $FakeProgramData

    $repoCopy = Join-Path $Sandbox "repo"
    New-Item -ItemType Directory -Path $repoCopy | Out-Null
    Copy-Item -LiteralPath $UninstallPath -Destination $repoCopy
    $manifest = Get-Content -LiteralPath (Join-Path $RepoRoot "manifest.json") -Raw | ConvertFrom-Json
    $manifest.programDataScriptPath = Join-Path $RelayDir "WslSshRelay.ps1"
    $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $repoCopy "manifest.json") -Encoding UTF8
    $script:ScriptUnderTest = Join-Path $repoCopy "uninstall-ubuntu-ssh.ps1"

    # Calls are logged to a TestDrive: file rather than a variable: the mock body runs from inside the
    # uninstall script, where $script: is that script's scope, so a test variable is not visible there.
    Remove-Item -LiteralPath "TestDrive:\wsl-calls.log" -ErrorAction SilentlyContinue
    Mock wsl.exe {
      Add-Content -LiteralPath "TestDrive:\wsl-calls.log" -Value ($args -join " ") -WhatIf:$false
      $global:LASTEXITCODE = 0
      if ($args -contains "-l") { return "Ubuntu" }
    }
    Mock netsh.exe { $global:LASTEXITCODE = 0 }
    Mock Get-ScheduledTask { [pscustomobject]@{ TaskName = "WSL SSH Relay" } }
    Mock Stop-ScheduledTask { }
    Mock Unregister-ScheduledTask { }
    Mock Get-CimInstance { }
    Mock Stop-Process { }
    Mock Get-NetFirewallRule { [pscustomobject]@{ DisplayName = "WSL SSH LAN 2222" } }
    Mock Remove-NetFirewallRule { }
    Mock Set-Service { }
    Mock Start-Service { }
    Mock Enable-NetFirewallRule { }
    Mock Disable-NetFirewallRule { }
  }

  AfterEach {
    $env:ProgramData = $OriginalProgramData
  }

  It "changes nothing with -WhatIf" {
    & $ScriptUnderTest -WhatIf | Out-Null

    Should -Invoke Unregister-ScheduledTask -Times 0 -Exactly
    Should -Invoke Remove-NetFirewallRule -Times 0 -Exactly
    $wslCalls = Get-WslCall
    $wslCalls | Should -Contain "-l -q"
    ($wslCalls | Where-Object { $_ -match "--unregister|--terminate|--export" }) | Should -BeNullOrEmpty
    Test-Path -LiteralPath $RelayDir | Should -BeTrue
  }

  It "keeps the distro with -KeepDistro but removes the Windows side" {
    & $ScriptUnderTest -KeepDistro | Out-Null

    Should -Invoke Unregister-ScheduledTask -Times 1 -Exactly
    Should -Invoke Remove-NetFirewallRule -Times 1 -Exactly
    (Get-WslCall | Where-Object { $_ -match "--unregister" }) | Should -BeNullOrEmpty
    Test-Path -LiteralPath $RelayDir | Should -BeFalse
  }

  It "exports and then unregisters the distro with -Force -ExportPath" {
    $exportPath = Join-Path $Sandbox "backup.tar"
    & $ScriptUnderTest -Force -ExportPath $exportPath | Out-Null

    $wslCalls = [string[]](Get-WslCall)
    $exportIndex = [array]::FindIndex($wslCalls, [Predicate[string]] { param($call) $call -match "^--export Ubuntu" })
    $unregisterIndex = [array]::FindIndex($wslCalls, [Predicate[string]] { param($call) $call -eq "--unregister Ubuntu" })
    $exportIndex | Should -BeGreaterOrEqual 0
    $unregisterIndex | Should -BeGreaterThan $exportIndex
  }

  It "continues with later steps when one step fails, then reports the failure" {
    Mock Unregister-ScheduledTask { throw "task scheduler unavailable" }

    { & $ScriptUnderTest -Force -KeepDistro *> $null } | Should -Throw -ExpectedMessage "*task scheduler unavailable*"
    Should -Invoke Remove-NetFirewallRule -Times 1 -Exactly
    Test-Path -LiteralPath $RelayDir | Should -BeFalse
  }

  It "refuses -ExportPath together with -KeepDistro" {
    { & $ScriptUnderTest -KeepDistro -ExportPath (Join-Path $Sandbox "x.tar") } | Should -Throw -ExpectedMessage "*-KeepDistro*"
  }
}
