#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
  . (Join-Path $PSScriptRoot "TestHelpers.ps1")
  $script:RepoRoot = Get-RepositoryRoot
  $source = Get-Content -LiteralPath (Join-Path $RepoRoot "templates\WslSshRelay.TypeDefinition.cs") -Raw
  # Add-Type is idempotent for identical source text, so re-running the tests in one session is fine.
  Add-Type -TypeDefinition $source

  $script:T0 = [DateTime]::new(2026, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
  function Get-TestAddress {
    param([string]$Text)
    return [System.Net.IPAddress]::Parse($Text)
  }
}

Describe "Relay C# template" {
  It "compiles under Windows PowerShell's C# compiler" {
    [WslSshRelay] | Should -Not -BeNullOrEmpty
    [ConnectionGate] | Should -Not -BeNullOrEmpty
    [WslSshRelayOptions] | Should -Not -BeNullOrEmpty
  }

  It "rejects options without a distro, port or log path" {
    $options = [WslSshRelayOptions]::new()
    { [WslSshRelay]::new($options) } | Should -Throw

    $options.DistroName = "Ubuntu"
    $options.Port = 2222
    { [WslSshRelay]::new($options) } | Should -Throw

    $options.LogPath = "C:\ProgramData\WslSshLan\logs\WslSshRelay.log"
    { [WslSshRelay]::new($options) } | Should -Not -Throw
  }
}

Describe "ConnectionGate" {
  It "enforces the per-source connection limit" {
    $gate = [ConnectionGate]::new(10, 2, 100, [string[]]@())
    $address = Get-TestAddress "192.0.2.5"
    $gate.TryAcquire($address, $T0) | Should -Be ([ConnectionGateDecision]::Allowed)
    $gate.TryAcquire($address, $T0) | Should -Be ([ConnectionGateDecision]::Allowed)
    $gate.TryAcquire($address, $T0) | Should -Be ([ConnectionGateDecision]::RejectedPerIpLimit)
    $gate.TryAcquire((Get-TestAddress "192.0.2.6"), $T0) | Should -Be ([ConnectionGateDecision]::Allowed)
  }

  It "enforces the total connection limit" {
    $gate = [ConnectionGate]::new(2, 10, 100, [string[]]@())
    $gate.TryAcquire((Get-TestAddress "192.0.2.1"), $T0) | Should -Be ([ConnectionGateDecision]::Allowed)
    $gate.TryAcquire((Get-TestAddress "192.0.2.2"), $T0) | Should -Be ([ConnectionGateDecision]::Allowed)
    $gate.TryAcquire((Get-TestAddress "192.0.2.3"), $T0) | Should -Be ([ConnectionGateDecision]::RejectedTotalLimit)
    $gate.ActiveConnections | Should -Be 2
  }

  It "frees a slot on release" {
    $gate = [ConnectionGate]::new(1, 1, 100, [string[]]@())
    $address = Get-TestAddress "192.0.2.5"
    $gate.TryAcquire($address, $T0) | Should -Be ([ConnectionGateDecision]::Allowed)
    $gate.TryAcquire($address, $T0) | Should -Not -Be ([ConnectionGateDecision]::Allowed)
    $gate.Release($address)
    $gate.ActiveConnections | Should -Be 0
    $gate.TryAcquire($address, $T0) | Should -Be ([ConnectionGateDecision]::Allowed)
  }

  It "rate-limits new connections per source and refills over time" {
    $gate = [ConnectionGate]::new(100, 100, 3, [string[]]@())
    $address = Get-TestAddress "192.0.2.5"
    1..3 | ForEach-Object {
      $gate.TryAcquire($address, $T0) | Should -Be ([ConnectionGateDecision]::Allowed)
      $gate.Release($address)
    }
    $gate.TryAcquire($address, $T0) | Should -Be ([ConnectionGateDecision]::RejectedRateLimit)

    # One token comes back every 20 seconds at 3 per minute.
    $gate.TryAcquire($address, $T0.AddSeconds(21)) | Should -Be ([ConnectionGateDecision]::Allowed)
    $gate.Release($address)
    $gate.TryAcquire($address, $T0.AddSeconds(22)) | Should -Be ([ConnectionGateDecision]::RejectedRateLimit)

    # Other sources have their own bucket.
    $gate.TryAcquire((Get-TestAddress "192.0.2.6"), $T0) | Should -Be ([ConnectionGateDecision]::Allowed)
  }

  It "applies the CIDR allow list" {
    $gate = [ConnectionGate]::new(10, 10, 100, [string[]]@("192.0.2.0/24", "198.51.100.7/32"))
    $gate.TryAcquire((Get-TestAddress "192.0.2.200"), $T0) | Should -Be ([ConnectionGateDecision]::Allowed)
    $gate.TryAcquire((Get-TestAddress "198.51.100.7"), $T0) | Should -Be ([ConnectionGateDecision]::Allowed)
    $gate.TryAcquire((Get-TestAddress "198.51.100.8"), $T0) | Should -Be ([ConnectionGateDecision]::RejectedNotAllowed)
    $gate.TryAcquire((Get-TestAddress "203.0.113.1"), $T0) | Should -Be ([ConnectionGateDecision]::RejectedNotAllowed)
  }

  It "treats IPv4-mapped IPv6 addresses as the IPv4 source" {
    $gate = [ConnectionGate]::new(10, 1, 100, [string[]]@("192.0.2.0/24"))
    $gate.TryAcquire((Get-TestAddress "::ffff:192.0.2.5"), $T0) | Should -Be ([ConnectionGateDecision]::Allowed)
    $gate.TryAcquire((Get-TestAddress "192.0.2.5"), $T0) | Should -Be ([ConnectionGateDecision]::RejectedPerIpLimit)
  }

  It "rejects a missing remote address" {
    $gate = [ConnectionGate]::new(10, 10, 100, [string[]]@())
    $gate.TryAcquire($null, $T0) | Should -Be ([ConnectionGateDecision]::RejectedNotAllowed)
  }

  It "forgets idle sources when pruning" {
    $gate = [ConnectionGate]::new(10, 10, 10, [string[]]@())
    $idle = Get-TestAddress "192.0.2.5"
    $busy = Get-TestAddress "192.0.2.6"
    $gate.TryAcquire($idle, $T0) | Out-Null
    $gate.Release($idle)
    $gate.TryAcquire($busy, $T0) | Out-Null
    $gate.TrackedSources | Should -Be 2

    $gate.PruneIdleSources($T0.AddMinutes(5))
    $gate.TrackedSources | Should -Be 1
  }

  It "refuses invalid limits" {
    { [ConnectionGate]::new(0, 1, 1, [string[]]@()) } | Should -Throw
    { [ConnectionGate]::new(1, 0, 1, [string[]]@()) } | Should -Throw
    { [ConnectionGate]::new(1, 1, 0, [string[]]@()) } | Should -Throw
    { [ConnectionGate]::new(1, 1, 1, [string[]]@("192.0.2.0/40")) } | Should -Throw
  }
}

Describe "Ipv4Cidr" {
  It "<Cidr> contains <Address>: <Expected>" -TestCases @(
    @{ Cidr = "192.0.2.0/24"; Address = "192.0.2.255"; Expected = $true }
    @{ Cidr = "192.0.2.0/24"; Address = "192.0.3.0"; Expected = $false }
    @{ Cidr = "192.0.2.77/24"; Address = "192.0.2.1"; Expected = $true }
    @{ Cidr = "0.0.0.0/0"; Address = "203.0.113.9"; Expected = $true }
    @{ Cidr = "203.0.113.9/32"; Address = "203.0.113.9"; Expected = $true }
    @{ Cidr = "203.0.113.9/32"; Address = "203.0.113.10"; Expected = $false }
  ) {
    param($Cidr, $Address, $Expected)
    [Ipv4Cidr]::Parse($Cidr).Contains((Get-TestAddress $Address)) | Should -Be $Expected
  }

  It "rejects '<Text>'" -TestCases @(
    @{ Text = "192.0.2.0" }
    @{ Text = "192.0.2.0/-1" }
    @{ Text = "::1/128" }
    @{ Text = "" }
  ) {
    param($Text)
    { [Ipv4Cidr]::Parse($Text) } | Should -Throw
  }
}

Describe "Process argument quoting" {
  BeforeAll {
    Add-Type -Namespace WslSshTests -Name NativeArgs -MemberDefinition @'
[DllImport("shell32.dll", SetLastError = true)]
public static extern System.IntPtr CommandLineToArgvW([MarshalAs(UnmanagedType.LPWStr)] string lpCmdLine, out int pNumArgs);
[DllImport("kernel32.dll")]
public static extern System.IntPtr LocalFree(System.IntPtr hMem);
'@

    function Split-CommandLine {
      param([string]$CommandLine)

      $count = 0
      $pointer = [WslSshTests.NativeArgs]::CommandLineToArgvW("program.exe " + $CommandLine, [ref]$count)
      try {
        $result = for ($index = 1; $index -lt $count; $index++) {
          [System.Runtime.InteropServices.Marshal]::PtrToStringUni([System.Runtime.InteropServices.Marshal]::ReadIntPtr($pointer, $index * [IntPtr]::Size))
        }
        return , @($result)
      } finally {
        [void][WslSshTests.NativeArgs]::LocalFree($pointer)
      }
    }
  }

  It "round-trips <Description> through CommandLineToArgvW" -TestCases @(
    @{ Description = "a plain word"; Value = "Ubuntu" }
    @{ Description = "spaces"; Value = "trap 'exit 0' TERM INT; while :; do /bin/sleep 3600; done" }
    @{ Description = "embedded quotes"; Value = 'say "hi"' }
    @{ Description = "trailing backslash"; Value = 'C:\Program Files\' }
    @{ Description = "backslashes before a quote"; Value = 'a\\"b c' }
    @{ Description = "an empty string"; Value = "" }
  ) {
    param($Description, $Value)
    $quoted = [WslSshRelay]::QuoteArgument($Value)
    $parsed = Split-CommandLine -CommandLine $quoted
    $parsed | Should -HaveCount 1
    $parsed[0] | Should -BeExactly $Value
  }
}
