#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
  . (Join-Path $PSScriptRoot "TestHelpers.ps1")
  $script:RepoRoot = Get-RepositoryRoot
  $script:SetupPath = Join-Path $RepoRoot "setup-ubuntu-ssh.ps1"
  $script:ShowProgressBar = $false
  $script:AllowConsolePasswordPrompt = $false
  . (Get-ScriptFunctionScriptBlock -Path $SetupPath)

  $script:ManifestJson = Get-Content -LiteralPath (Join-Path $RepoRoot "manifest.json") -Raw -Encoding UTF8
  $script:SecurityProfile = Get-Content -LiteralPath (Join-Path $RepoRoot "linux-security-profile.json") -Raw -Encoding UTF8 | ConvertFrom-Json
  $script:ProgramDataRoot = "C:\ProgramData"
  $script:FakeHash = '$6$abcdefgh$' + ('A' * 86)

  function New-TestManifest {
    param([hashtable]$Override = @{})

    $manifest = $script:ManifestJson | ConvertFrom-Json
    foreach ($key in $Override.Keys) {
      $manifest.$key = $Override[$key]
    }
    return $manifest
  }

  function ConvertTo-TestSecureString {
    param([string]$Text)

    $secure = [securestring]::new()
    foreach ($character in $Text.ToCharArray()) {
      $secure.AppendChar($character)
    }
    return $secure
  }
}

Describe "Manifest validation" {
  It "accepts the repository manifest" {
    $problems = @(Get-ManifestValidationErrors -Manifest (New-TestManifest) -ScriptRoot $RepoRoot -ProgramDataRoot $ProgramDataRoot)
    $problems | Should -BeNullOrEmpty
  }

  It "rejects <Field> = <Description>" -TestCases @(
    @{ Field = "distroName"; Value = "Ubuntu; rm -rf /"; Description = "shell metacharacters" }
    @{ Field = "distroName"; Value = ""; Description = "empty" }
    @{ Field = "relayTaskName"; Value = "Relay`"; calc"; Description = "quotes" }
    @{ Field = "sshPort"; Value = 22; Description = "privileged port" }
    @{ Field = "sshPort"; Value = 70000; Description = "out of range" }
    @{ Field = "sshPort"; Value = "2222"; Description = "string instead of integer" }
    @{ Field = "wslMemoryLimit"; Value = "12GB`nnetworkingMode=mirrored"; Description = "embedded newline" }
    @{ Field = "wslMemoryLimit"; Value = "lots"; Description = "no unit" }
    @{ Field = "relayRunLevel"; Value = "System"; Description = "unknown run level" }
    @{ Field = "relayMaxConnections"; Value = 0; Description = "zero" }
    @{ Field = "relayIdleShutdownSeconds"; Value = 1; Description = "too short" }
    @{ Field = "programDataScriptPath"; Value = "C:\Windows\System32\relay.ps1"; Description = "outside ProgramData" }
    @{ Field = "programDataScriptPath"; Value = "C:\ProgramData\relay.ps1"; Description = "directly in ProgramData" }
    @{ Field = "programDataScriptPath"; Value = "C:\ProgramData\..\Windows\relay.ps1"; Description = "path traversal" }
    @{ Field = "programDataScriptPath"; Value = "C:\ProgramData\WslSshLan\relay.exe"; Description = "not a .ps1 file" }
    @{ Field = "linuxSetupConfigPath"; Value = "/var/lib/../../etc/shadow"; Description = "path traversal" }
    @{ Field = "linuxSetupConfigPath"; Value = "relative/setup.json"; Description = "relative path" }
    @{ Field = "linuxSetupConfigPath"; Value = "/var/lib/x;reboot"; Description = "shell metacharacters" }
    @{ Field = "relayTypeDefinitionTemplatePath"; Value = "..\outside.cs"; Description = "outside the repository" }
    @{ Field = "relayTypeDefinitionTemplatePath"; Value = "C:\temp\relay.cs"; Description = "absolute path" }
    @{ Field = "linuxBootstrapPackages"; Value = @("git", "curl; reboot"); Description = "invalid package name" }
    @{ Field = "relayAllowedRemoteCidrs"; Value = @("203.0.113.0/33"); Description = "invalid prefix" }
    @{ Field = "relayAllowedRemoteCidrs"; Value = @("not-an-address/24"); Description = "invalid address" }
  ) {
    param($Field, $Value, $Description)

    $manifest = New-TestManifest -Override @{ $Field = $Value }
    $problems = @(Get-ManifestValidationErrors -Manifest $manifest -ScriptRoot $RepoRoot -ProgramDataRoot $ProgramDataRoot)
    $problems.Count | Should -BeGreaterThan 0
    ($problems -join " ") | Should -Match ([regex]::Escape($Field) + "|package|CIDR")
  }

  It "reports missing fields" {
    $manifest = New-TestManifest
    $manifest.PSObject.Properties.Remove("relayRunLevel")
    $problems = @(Get-ManifestValidationErrors -Manifest $manifest -ScriptRoot $RepoRoot -ProgramDataRoot $ProgramDataRoot)
    $problems | Should -Contain "manifest.json is missing 'relayRunLevel'."
  }

  It "Assert-ManifestValues throws with every problem listed" {
    $manifest = New-TestManifest -Override @{ sshPort = 1; distroName = "bad name!" }
    { Assert-ManifestValues -Manifest $manifest -ScriptRoot $RepoRoot -ProgramDataRoot $ProgramDataRoot } |
      Should -Throw -ExpectedMessage "*sshPort*distroName*"
  }
}

Describe "Path and name helpers" {
  It "Test-PathWithinRoot: <Path> in <Root> is <Expected>" -TestCases @(
    @{ Path = "C:\ProgramData\WslSshLan\x.ps1"; Root = "C:\ProgramData"; Expected = $true }
    @{ Path = "C:\ProgramDataEvil\x.ps1"; Root = "C:\ProgramData"; Expected = $false }
    @{ Path = "C:\ProgramData\..\Windows\x.ps1"; Root = "C:\ProgramData"; Expected = $false }
    @{ Path = "C:\ProgramData"; Root = "C:\ProgramData"; Expected = $false }
  ) {
    param($Path, $Root, $Expected)
    Test-PathWithinRoot -Path $Path -Root $Root | Should -Be $Expected
  }

  It "Test-LinuxUserName: '<Name>' is <Expected>" -TestCases @(
    @{ Name = "ubuntu"; Expected = $true }
    @{ Name = "_svc-1"; Expected = $true }
    @{ Name = "Ubuntu"; Expected = $false }
    @{ Name = "1user"; Expected = $false }
    @{ Name = "user name"; Expected = $false }
    @{ Name = ("a" * 33); Expected = $false }
  ) {
    param($Name, $Expected)
    Test-LinuxUserName -Name $Name | Should -Be $Expected
  }

  It "Test-Ipv4CidrText: '<Text>' is <Expected>" -TestCases @(
    @{ Text = "192.0.2.0/24"; Expected = $true }
    @{ Text = "0.0.0.0/0"; Expected = $true }
    @{ Text = "192.0.2.1"; Expected = $false }
    @{ Text = "192.0.2.0/33"; Expected = $false }
    @{ Text = "999.0.2.0/24"; Expected = $false }
  ) {
    param($Text, $Expected)
    Test-Ipv4CidrText -Text $Text | Should -Be $Expected
  }

  It "matches only relay processes started with -File <script>" {
    $path = "C:\ProgramData\WslSshLan\WslSshRelay.ps1"
    Test-RelayCommandLine -ScriptPath $path -CommandLine "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$path`"" | Should -BeTrue
    Test-RelayCommandLine -ScriptPath $path -CommandLine "powershell.exe -File $path" | Should -BeTrue
    Test-RelayCommandLine -ScriptPath $path -CommandLine "notepad.exe $path" | Should -BeFalse
    Test-RelayCommandLine -ScriptPath $path -CommandLine "powershell.exe -File `"$path.bak`"" | Should -BeFalse
    Test-RelayCommandLine -ScriptPath $path -CommandLine $null | Should -BeFalse
  }
}

Describe "PowerShell literal escaping" {
  It "round-trips <Description>" -TestCases @(
    @{ Description = "plain text"; Text = "Ethernet" }
    @{ Description = "single quotes"; Text = "it's" }
    @{ Description = "subexpressions"; Text = '$(Start-Process calc)' }
    @{ Description = "backticks and double quotes"; Text = 'a`"b"c' }
    @{ Description = "typographic quotes"; Text = ([string][char]0x2018 + "x" + [char]0x2019 + "; calc; " + [char]0x201B) }
    @{ Description = "non-ASCII alias"; Text = ([string][char]0x30A4 + [char]0x30FC + [char]0x30B5) }
    @{ Description = "empty"; Text = "" }
  ) {
    param($Description, $Text)

    $literal = ConvertTo-PowerShellStringLiteral -Text $Text
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($literal, [ref]$tokens, [ref]$errors)
    $errors | Should -BeNullOrEmpty
    $expression = $ast.EndBlock.Statements[0].PipelineElements[0].Expression
    $expression | Should -BeOfType ([System.Management.Automation.Language.StringConstantExpressionAst])
    $expression.Value | Should -BeExactly $Text
  }
}

Describe "Relay script rendering" {
  BeforeAll {
    $script:RelayParams = @{
      TypeDefinitionTemplatePath = Join-Path $RepoRoot "templates\WslSshRelay.TypeDefinition.cs"
      PowerShellScriptTemplatePath = Join-Path $RepoRoot "templates\WslSshRelay.ps1"
      DistroName = "Ubuntu"
      Port = 2222
      IdleShutdownSeconds = 300
      BindAddress = ""
      PreferredListenAddress = "192.0.2.10"
      PreferredInterfaceAlias = "ExampleEthernet"
      LogPath = "C:\ProgramData\WslSshLan\logs\WslSshRelay.log"
      MaxConnections = 16
      MaxConnectionsPerIp = 4
      NewConnectionsPerIpPerMinute = 20
      AllowedRemoteCidrs = [string[]]@("192.0.2.0/24", "198.51.100.0/24")
    }

    function Get-RenderedAssignmentValue {
      param([string]$Script, [string]$Property)

      $tokens = $null
      $errors = $null
      $ast = [System.Management.Automation.Language.Parser]::ParseInput($Script, [ref]$tokens, [ref]$errors)
      $assignment = $ast.Find({
          param($node)
          $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
          $node.Left.Extent.Text -eq "`$options.$Property"
        }, $true)
      return $assignment.Right.Expression
    }
  }

  It "renders a script without parse errors or leftover tokens" {
    $rendered = Get-RelayScriptContent @RelayParams
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($rendered, [ref]$tokens, [ref]$errors)
    $errors | Should -BeNullOrEmpty
    $rendered | Should -Not -Match "__[A-Z_]+__"
  }

  It "embeds the C# template verbatim in a single-quoted here-string" {
    $rendered = Get-RelayScriptContent @RelayParams
    $template = (Get-Content -LiteralPath $RelayParams.TypeDefinitionTemplatePath -Raw).TrimEnd("`r", "`n")
    $rendered.Contains("@'`r`n$template`r`n'@") -or $rendered.Contains("@'`n$template`n'@") | Should -BeTrue
  }

  It "keeps a hostile interface alias as inert data" {
    $hostile = "x'; Start-Process calc; '`$(Remove-Item C:\) " + [char]0x2019 + "; calc"
    $params = $RelayParams.Clone()
    $params.PreferredInterfaceAlias = $hostile
    $rendered = Get-RelayScriptContent @params

    $value = Get-RenderedAssignmentValue -Script $rendered -Property "PreferredListenInterfaceAlias"
    $value | Should -BeOfType ([System.Management.Automation.Language.StringConstantExpressionAst])
    $value.Value | Should -BeExactly $hostile
  }

  It "renders numeric settings and the CIDR allow list" {
    $rendered = Get-RelayScriptContent @RelayParams
    (Get-RenderedAssignmentValue -Script $rendered -Property "Port").Extent.Text | Should -Be "2222"
    (Get-RenderedAssignmentValue -Script $rendered -Property "MaxConnectionsPerIp").Extent.Text | Should -Be "4"
    $rendered | Should -Match ([regex]::Escape("[string[]]@('192.0.2.0/24', '198.51.100.0/24')"))
  }

  It "renders an empty allow list" {
    $params = $RelayParams.Clone()
    $params.AllowedRemoteCidrs = [string[]]@()
    Get-RelayScriptContent @params | Should -Match ([regex]::Escape("[string[]]@()"))
  }

  It "rejects an invalid bind address" {
    $params = $RelayParams.Clone()
    $params.BindAddress = "192.0.2.10; calc"
    { Get-RelayScriptContent @params } | Should -Throw -ExpectedMessage "*not an IPv4 address*"
  }

  It "rejects a C# template that could terminate the here-string" {
    $evilTemplate = Join-Path $TestDrive "evil.cs"
    Set-Content -LiteralPath $evilTemplate -Value @("public class X {}", "'@", "Start-Process calc") -Encoding UTF8
    $params = $RelayParams.Clone()
    $params.TypeDefinitionTemplatePath = $evilTemplate
    { Get-RelayScriptContent @params } | Should -Throw -ExpectedMessage "*must not contain a line starting with*"
  }
}

Describe "Bootstrap package script rendering" {
  It "produces LF line endings even from a CRLF template" {
    $crlfTemplate = Join-Path $TestDrive "install.sh"
    [System.IO.File]::WriteAllText($crlfTemplate, "#!/bin/sh`r`nset -eu`r`npkgs=`"__BOOTSTRAP_PACKAGES__`"`r`nbase=`"__REQUIRED_BASE_PACKAGES__`"`r`n")
    $rendered = Get-LinuxPackageInstallScriptContent -TemplatePath $crlfTemplate -RequiredBasePackages @("apt") -BootstrapPackages @("git", "openssh-server")
    $rendered | Should -Not -Match "`r"
    $rendered | Should -Match 'pkgs="git openssh-server"'
  }

  It "rejects unsafe package names" {
    { ConvertTo-LinuxPackageTokenList -PackageNames @("git", "x; reboot") } | Should -Throw
  }
}

Describe "sshd drop-in rendering" {
  BeforeAll {
    $script:SshdLines = [string[]]$SecurityProfile.sshdTemplateLines
  }

  It "disables password login when requested" {
    $text = (Get-LinuxSshdConfigContent -Port 2222 -LinuxUser "ubuntu" -TemplateLines $SshdLines -PasswordAuthentication $false -OpenSshVersion ([version]"10.2")) -join "`n"
    $text | Should -Match "(?m)^PasswordAuthentication no$"
    $text | Should -Match "(?m)^PubkeyAuthentication yes$"
    $text | Should -Match "(?m)^PermitRootLogin no$"
    $text | Should -Match "(?m)^AllowUsers ubuntu$"
  }

  It "enables password login when requested" {
    $text = (Get-LinuxSshdConfigContent -Port 2222 -LinuxUser "ubuntu" -TemplateLines $SshdLines -PasswordAuthentication $true -OpenSshVersion ([version]"10.2")) -join "`n"
    $text | Should -Match "(?m)^PasswordAuthentication yes$"
  }

  It "disables PerSourcePenalties only on OpenSSH <Version>" -TestCases @(
    @{ Version = "9.6"; Expected = $false }
    @{ Version = "9.8"; Expected = $true }
    @{ Version = "10.2"; Expected = $true }
  ) {
    param($Version, $Expected)
    $text = (Get-LinuxSshdConfigContent -Port 2222 -LinuxUser "ubuntu" -TemplateLines $SshdLines -PasswordAuthentication $false -OpenSshVersion ([version]$Version)) -join "`n"
    ($text -match "(?m)^PerSourcePenalties no$") | Should -Be $Expected
    $text | Should -Not -Match "__[A-Z_]+__"
  }

  It "refuses an invalid user name" {
    { Get-LinuxSshdConfigContent -Port 2222 -LinuxUser "root`nPermitRootLogin yes" -TemplateLines $SshdLines -PasswordAuthentication $false -OpenSshVersion ([version]"10.2") } |
      Should -Throw
  }

  It "parses Debian package versions" -TestCases @(
    @{ Text = "1:10.2p1-2ubuntu3.8"; Expected = "10.2" }
    @{ Text = "1:9.6p1-3ubuntu13.5"; Expected = "9.6" }
    @{ Text = "8.9p1-3"; Expected = "8.9" }
  ) {
    param($Text, $Expected)
    ConvertFrom-DebianPackageVersion -VersionText $Text | Should -Be ([version]$Expected)
  }
}

Describe "Password handling" {
  BeforeEach {
    $script:Calls = [System.Collections.Generic.List[object]]::new()
    Mock Invoke-NativeCommand {
      $script:Calls.Add([pscustomobject]@{ Arguments = @($Arguments); InputText = $InputText; Description = $Description })
      return @("<3>WSL (1 - Relay) ERROR: chdir failed", $script:FakeHash)
    }
  }

  It "never puts the password on a command line" {
    $password = "Sup3r'Secret`$Pass!"
    $hash = Get-LinuxPasswordHash -DistroName "Ubuntu" -PasswordSecure (ConvertTo-TestSecureString -Text $password)

    $hash | Should -BeExactly $FakeHash
    $Calls.Count | Should -BeGreaterThan 0
    foreach ($call in $Calls) {
      ($call.Arguments -join " ") | Should -Not -Match ([regex]::Escape($password))
      $call.InputText | Should -BeExactly $password
    }
  }

  It "builds a wsl argument list without empty entries when there is no salt" {
    [void](Get-LinuxPasswordHash -DistroName "Ubuntu" -PasswordSecure (ConvertTo-TestSecureString -Text "Passw0rd!"))
    $Calls[0].Arguments | Should -Not -Contain ""
    $Calls[0].Arguments[-1] | Should -BeExactly "wslssh-lan"
  }

  It "passes the salt as a positional argument, not inside the shell script" {
    [void](Get-LinuxPasswordHash -DistroName "Ubuntu" -PasswordSecure (ConvertTo-TestSecureString -Text "Passw0rd!") -Salt "abc./XYZ")
    $arguments = $Calls[0].Arguments
    $arguments[-1] | Should -BeExactly "abc./XYZ"
    ($arguments | Where-Object { $_ -like "*tr -d*" }) | Should -Not -Match "abc\./XYZ"
  }

  It "rejects a malformed salt" {
    { Get-LinuxPasswordHash -DistroName "Ubuntu" -PasswordSecure (ConvertTo-TestSecureString -Text "Passw0rd!") -Salt 'x$(reboot)' } |
      Should -Throw -ExpectedMessage "*unexpected format*"
  }

  It "applies the hash through chpasswd stdin" {
    Invoke-LinuxShadowPasswordHashUpdate -DistroName "Ubuntu" -LinuxUser "ubuntu" -ShadowHashText $FakeHash
    $Calls.Count | Should -Be 1
    ($Calls[0].Arguments -join " ") | Should -Match "chpasswd -e"
    ($Calls[0].Arguments -join " ") | Should -Not -Match ([regex]::Escape($FakeHash))
    $Calls[0].InputText | Should -BeExactly "ubuntu:$FakeHash"
  }

  It "refuses to apply something that is not a SHA-512 crypt hash" {
    { Invoke-LinuxShadowPasswordHashUpdate -DistroName "Ubuntu" -LinuxUser "ubuntu" -ShadowHashText "plaintext" } |
      Should -Throw -ExpectedMessage "*unexpected format*"
    $Calls.Count | Should -Be 0
  }

  It "treats password confirmation case-sensitively" {
    (Get-LinuxPasswordStatusMessage -CandidateText "Passw0rd!" -ConfirmText "passw0rd!").IsReady | Should -BeFalse
    (Get-LinuxPasswordStatusMessage -CandidateText "Passw0rd!" -ConfirmText "Passw0rd!").IsReady | Should -BeTrue
  }

  It "extracts the hash from noisy wsl output" {
    ConvertFrom-Sha512CryptOutput -Output @("<3>WSL noise", "  $FakeHash  ") | Should -BeExactly $FakeHash
    ConvertFrom-Sha512CryptOutput -Output @("no hash here") | Should -BeNullOrEmpty
  }
}

Describe "Authorized keys" {
  BeforeAll {
    $script:ValidKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl laptop"
  }

  It "accepts public keys and skips comments and blank lines" {
    $path = Join-Path $TestDrive "keys.pub"
    Set-Content -LiteralPath $path -Value @("# my keys", "", $ValidKey) -Encoding UTF8
    $lines = @(Get-AuthorizedKeyLines -Path $path)
    $lines | Should -HaveCount 1
    $lines[0] | Should -BeExactly $ValidKey
  }

  It "rejects <Description>" -TestCases @(
    @{ Description = "a private key"; Content = @("-----BEGIN OPENSSH PRIVATE KEY-----", "b3BlbnNzaC1rZXktdjEAAAAA", "-----END OPENSSH PRIVATE KEY-----") }
    @{ Description = "key options"; Content = @('command="/bin/sh" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl') }
    @{ Description = "an unknown key type"; Content = @("ssh-dss AAAAB3NzaC1kc3MAAACBAP") }
    @{ Description = "an empty file"; Content = @("# nothing here") }
  ) {
    param($Description, $Content)
    $path = Join-Path $TestDrive "bad.pub"
    Set-Content -LiteralPath $path -Value $Content -Encoding UTF8
    { Get-AuthorizedKeyLines -Path $path } | Should -Throw
  }

  It "fails when the file does not exist" {
    { Get-AuthorizedKeyLines -Path (Join-Path $TestDrive "missing.pub") } | Should -Throw -ExpectedMessage "*not found*"
  }
}

Describe "Directory ACL hardening" {
  It "builds a protected ACL owned by Administrators" {
    $administrators = Get-WellKnownSid -Type BuiltinAdministratorsSid
    $system = Get-WellKnownSid -Type LocalSystemSid
    $users = Get-WellKnownSid -Type BuiltinUsersSid
    $security = New-ProtectedDirectorySecurity -FullControlSids @($administrators, $system) -ReadSids @($users)

    $security.AreAccessRulesProtected | Should -BeTrue
    $security.GetOwner([System.Security.Principal.SecurityIdentifier]).Value | Should -Be $administrators.Value
    $rules = @($security.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
    $rules | Should -HaveCount 3
    $usersRule = $rules | Where-Object { $_.IdentityReference.Value -eq $users.Value }
    ($usersRule.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::WriteData) | Should -Be 0
  }

  It "flags a directory that grants write access to an untrusted account" {
    $path = Join-Path $TestDrive "writable"
    New-Item -ItemType Directory -Path $path | Out-Null
    $acl = Get-Acl -LiteralPath $path
    $everyone = Get-WellKnownSid -Type WorldSid
    $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($everyone, "Modify", "ContainerInherit, ObjectInherit", "None", "Allow"))
    Set-Acl -LiteralPath $path -AclObject $acl

    $findings = @(Get-InsecureAclFindings -Path $path -TrustedWriterSids @((Get-WellKnownSid -Type BuiltinAdministratorsSid).Value))
    ($findings -join " ") | Should -Match ([regex]::Escape($everyone.Value))
  }
}

Describe "Legacy portproxy cleanup" {
  BeforeEach {
    Mock Get-PortProxyEntries {
      [pscustomobject]@{ ListenAddress = "192.0.2.10"; ListenPort = 2222; ConnectAddress = "198.51.100.5"; ConnectPort = 2222 }
      [pscustomobject]@{ ListenAddress = "0.0.0.0"; ListenPort = 2222; ConnectAddress = "198.51.100.9"; ConnectPort = 22 }
      [pscustomobject]@{ ListenAddress = "0.0.0.0"; ListenPort = 8080; ConnectAddress = "198.51.100.9"; ConnectPort = 8080 }
    }
    Mock Invoke-NativeCommand { }
    Mock Write-Warning { }
  }

  It "removes only same-port forwards for the managed port" {
    Remove-PortProxyForPort -ListenPort 2222
    Should -Invoke Invoke-NativeCommand -Times 1 -Exactly -ParameterFilter { ($Arguments -join " ") -match "listenaddress=192\.0\.2\.10 listenport=2222" }
    Should -Invoke Write-Warning -Times 1 -Exactly
  }

  It "honours -WhatIf" {
    Remove-PortProxyForPort -ListenPort 2222 -WhatIf
    Should -Invoke Invoke-NativeCommand -Times 0 -Exactly
  }
}

Describe "Firewall rule" {
  BeforeEach {
    Mock Get-NetFirewallRule { }
    Mock Remove-NetFirewallRule { }
    Mock New-NetFirewallRule { }
  }

  It "limits the rule to the local subnet by default" {
    Set-ManagedFirewallRule -Port 2222
    Should -Invoke New-NetFirewallRule -Times 1 -Exactly -ParameterFilter {
      ($RemoteAddress -join ",") -eq "LocalSubnet" -and
      -not $PesterBoundParameters.ContainsKey("LocalAddress") -and
      ((@($PesterBoundParameters["Profile"]) -join ",") -replace '\s', '') -eq "Domain,Private"
    }
  }

  It "pins the local address and allow list when given" {
    Set-ManagedFirewallRule -Port 2222 -LocalAddress "192.0.2.10" -RemoteAddresses @("192.0.2.0/24")
    Should -Invoke New-NetFirewallRule -Times 1 -Exactly -ParameterFilter {
      $LocalAddress -eq "192.0.2.10" -and ($RemoteAddress -join ",") -eq "192.0.2.0/24"
    }
  }
}

Describe "Console QuickEdit handling" {
  It "clears QuickEdit and sets the extended-flags bit" {
    Get-ConsoleModeWithoutQuickEdit -Mode 0x1F7 | Should -Be 0x1B7
    Get-ConsoleModeWithoutQuickEdit -Mode 0x07 | Should -Be 0x87
    Get-ConsoleModeWithoutQuickEdit -Mode ([uint32]::MaxValue) | Should -Be ([uint32]::MaxValue - 0x40)
  }

  It "does not throw with or without a console, and restores what it changed" {
    {
      $saved = Disable-ConsoleQuickEdit
      Restore-ConsoleInputMode -Mode $saved
    } | Should -Not -Throw
  }

  It "ignores a missing saved mode" {
    { Restore-ConsoleInputMode -Mode $null } | Should -Not -Throw
  }
}

Describe "Native command output" {
  BeforeEach {
    Mock Write-Host { }
  }

  It "returns the output without printing it by default" {
    $output = Invoke-NativeCommand -FilePath "cmd.exe" -Arguments @("/c", "echo", "hello") -Description "echo"
    $output | Should -Contain "hello"
    Should -Invoke Write-Host -Times 0 -Exactly
  }

  It "also prints each line live with -StreamOutput" {
    $output = Invoke-NativeCommand -FilePath "cmd.exe" -Arguments @("/c", "echo", "hello") -Description "echo" -StreamOutput
    $output | Should -Contain "hello"
    Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq "  hello" }
  }

  It "includes the output in the error when the command fails" {
    { Invoke-NativeCommand -FilePath "cmd.exe" -Arguments @("/c", "echo", "broken&&", "exit", "/b", "3") -Description "failing echo" } |
      Should -Throw -ExpectedMessage "*failing echo failed with exit code 3*broken*"
  }
}

Describe "LAN adapter selection failure message" {
  BeforeAll {
    function New-FakeIpConfiguration {
      param([string]$Alias, [int]$Index, [string]$Address, [string]$Gateway, [string]$Category, [string]$Status = "Up")
      [pscustomobject]@{
        InterfaceAlias = $Alias
        InterfaceIndex = $Index
        IPv4Address = [pscustomobject]@{ IPAddress = $Address }
        IPv4DefaultGateway = if ($Gateway) { [pscustomobject]@{ NextHop = $Gateway } } else { $null }
        NetAdapter = [pscustomobject]@{ Status = $Status }
        NetProfile = [pscustomobject]@{ Name = "Network 4"; NetworkCategory = $Category }
      }
    }
  }

  It "names Public adapters and explains how to mark the network Private" {
    $configs = @(
      (New-FakeIpConfiguration -Alias "Wi-Fi" -Index 14 -Address "192.0.2.13" -Gateway "192.0.2.1" -Category "Public"),
      (New-FakeIpConfiguration -Alias "vEthernet (WSL)" -Index 23 -Address "198.51.100.1" -Gateway "" -Category "Public")
    )
    $message = Get-TrustedLanFailureMessage -Configurations $configs
    $message | Should -Match "Wi-Fi \(InterfaceIndex 14, IPv4 192\.0\.2\.13"
    $message | Should -Match "Set-NetConnectionProfile -InterfaceIndex 14 -NetworkCategory Private"
    $message | Should -Not -Match "vEthernet"
    $message | Should -Match "cafe, hotel"
  }

  It "mentions the requested address when -ListenAddress was given" {
    $configs = @(New-FakeIpConfiguration -Alias "Ethernet" -Index 7 -Address "192.0.2.20" -Gateway "192.0.2.1" -Category "Public")
    Get-TrustedLanFailureMessage -Configurations $configs -ListenAddress "192.0.2.20" | Should -Match "ListenAddress '192\.0\.2\.20'"
  }

  It "asks to check the connection when no adapter is connected at all" {
    $configs = @(New-FakeIpConfiguration -Alias "Ethernet" -Index 7 -Address "192.0.2.20" -Gateway "192.0.2.1" -Category "Public" -Status "Disconnected")
    $message = Get-TrustedLanFailureMessage -Configurations $configs
    $message | Should -Match "connected to your local network"
    $message | Should -Not -Match "Set-NetConnectionProfile"
  }
}
