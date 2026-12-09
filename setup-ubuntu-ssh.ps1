[CmdletBinding()]
param(
  [string]$ListenAddress,
  [securestring]$LinuxPassword,
  [switch]$ResetLinuxPassword,
  [switch]$AllowConsolePasswordPrompt,
  [switch]$ShowProgressBar,
  [string]$AuthorizedKeysPath,
  [switch]$AllowPasswordAuth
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
  Set-Variable -Scope Script -Name OutputEncoding -Value $utf8
  if (-not (Get-Variable -Scope Script -Name PSDefaultParameterValues -ErrorAction SilentlyContinue)) {
    Set-Variable -Scope Script -Name PSDefaultParameterValues -Value @{}
  }
  $script:PSDefaultParameterValues["Out-File:Encoding"] = "utf8"
  $script:PSDefaultParameterValues["Set-Content:Encoding"] = "utf8"
  $script:PSDefaultParameterValues["Add-Content:Encoding"] = "utf8"
}

Initialize-Utf8Output

$script:SetupStatusTotalSteps = 9

function Initialize-ConsolePresentation {
  if (-not [Environment]::UserInteractive) {
    return
  }

  $global:ProgressPreference = "SilentlyContinue"

  try {
    if ($Host.Name -eq "ConsoleHost") {
      Clear-Host
    }
  } catch {
    Write-Verbose "Console cleanup was skipped. $($_.Exception.Message)"
  }
}

Initialize-ConsolePresentation

function Get-ConsoleModeWithoutQuickEdit {
  # ENABLE_QUICK_EDIT_MODE (0x40) only takes effect together with ENABLE_EXTENDED_FLAGS (0x80).
  param([Parameter(Mandatory = $true)][uint32]$Mode)

  # Spelled out because PowerShell 5.1 reads hex literals such as 0xFFFFFFBF as negative Int32 values.
  $allButQuickEdit = [uint64]([uint32]::MaxValue - 0x40)
  return [uint32](([uint64]$Mode -bor 0x80) -band $allButQuickEdit)
}

function Disable-ConsoleQuickEdit {
  # In the classic console window a click starts a text selection, and while a selection is active
  # every program writing to the window is paused until Enter or Esc is pressed. A stray click could
  # therefore stall setup indefinitely in the middle of a step. Returns the previous input mode so it
  # can be restored, or $null when there is no console whose mode can be changed.
  if (-not [Environment]::UserInteractive -or $Host.Name -ne "ConsoleHost") {
    return $null
  }

  try {
    if (-not ("WslSshLanConsoleMode" -as [type])) {
      Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class WslSshLanConsoleMode
{
    private const int StdInputHandle = -10;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int nStdHandle);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);

    private static IntPtr GetInputHandle()
    {
        IntPtr handle = GetStdHandle(StdInputHandle);
        return handle == new IntPtr(-1) ? IntPtr.Zero : handle;
    }

    public static bool TryGetInputMode(out uint mode)
    {
        mode = 0;
        IntPtr handle = GetInputHandle();
        return handle != IntPtr.Zero && GetConsoleMode(handle, out mode);
    }

    public static bool TrySetInputMode(uint mode)
    {
        IntPtr handle = GetInputHandle();
        return handle != IntPtr.Zero && SetConsoleMode(handle, mode);
    }
}
'@
    }

    $mode = [uint32]0
    if (-not [WslSshLanConsoleMode]::TryGetInputMode([ref]$mode)) {
      return $null
    }
    $newMode = Get-ConsoleModeWithoutQuickEdit -Mode $mode
    if ($newMode -ne $mode -and [WslSshLanConsoleMode]::TrySetInputMode($newMode)) {
      return $mode
    }
  } catch {
    Write-Verbose "Console QuickEdit mode was left unchanged. $($_.Exception.Message)"
  }
  return $null
}

function Restore-ConsoleInputMode {
  param([AllowNull()][object]$Mode)

  if ($null -eq $Mode) {
    return
  }
  try {
    # Keep ENABLE_EXTENDED_FLAGS so the QuickEdit bit of the saved mode is applied as well.
    [void][WslSshLanConsoleMode]::TrySetInputMode([uint32]([uint64]$Mode -bor 0x80))
  } catch {
    Write-Verbose "Console input mode could not be restored. $($_.Exception.Message)"
  }
}

function Write-SetupStatus {
  param(
    [Parameter(Mandatory = $true)][int]$Step,
    [Parameter(Mandatory = $true)][string]$Message
  )

  $boundedStep = [Math]::Min([Math]::Max($Step, 1), $script:SetupStatusTotalSteps)
  if ($ShowProgressBar) {
    $percentComplete = [int][Math]::Floor((($boundedStep - 1) * 100) / $script:SetupStatusTotalSteps)
    Write-Progress -Activity "Setting up WSL Ubuntu SSH" -Status $Message -PercentComplete $percentComplete
  }

  Write-Output "[Step $boundedStep/$($script:SetupStatusTotalSteps)] $Message"
}

function Complete-SetupStatus {
  param([Parameter(Mandatory = $true)][string]$Message)

  if ($ShowProgressBar) {
    Write-Progress -Activity "Setting up WSL Ubuntu SSH" -Status $Message -PercentComplete 100 -Completed
  }

  Write-Output $Message
}

function Test-IsAdministrator {
  $currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $principal = [Security.Principal.WindowsPrincipal]::new($currentIdentity)
  return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-CurrentWindowsUser {
  return [Security.Principal.WindowsIdentity]::GetCurrent().Name
}

function Read-JsonFile {
  param([Parameter(Mandatory = $true)][string]$Path)
  return Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Write-JsonFile {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)]$Object
  )

  $json = $Object | ConvertTo-Json -Depth 8
  [System.IO.File]::WriteAllText($Path, $json, [System.Text.UTF8Encoding]::new($false))
}

function Read-TextFileIfPresent {
  param([Parameter(Mandatory = $true)][string]$Path)

  if (-not (Test-Path -LiteralPath $Path)) {
    return $null
  }

  return Get-Content -LiteralPath $Path -Raw -Encoding UTF8
}

function Write-Utf8TextFile {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
  )

  [System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
}

function ConvertTo-PowerShellStringLiteral {
  param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)

  # Single-quoted PowerShell strings never expand $ or backticks. PowerShell also treats the
  # typographic quotes U+2018..U+201B as single quotes, so all of them are doubled.
  $escaped = [System.Text.StringBuilder]::new()
  foreach ($character in $Text.ToCharArray()) {
    $codePoint = [int]$character
    if ($character -eq "'" -or ($codePoint -ge 0x2018 -and $codePoint -le 0x201B)) {
      [void]$escaped.Append($character)
    }
    [void]$escaped.Append($character)
  }

  return "'" + $escaped.ToString() + "'"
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

function Test-Ipv4CidrText {
  param([AllowEmptyString()][string]$Text)

  if ($Text -notmatch '^(\d{1,3}(?:\.\d{1,3}){3})/(\d{1,2})$') {
    return $false
  }

  $address = $null
  if (-not [System.Net.IPAddress]::TryParse($matches[1], [ref]$address)) {
    return $false
  }

  return ([int]$matches[2] -ge 0 -and [int]$matches[2] -le 32)
}

function Test-LinuxUserName {
  param([AllowEmptyString()][string]$Name)

  return $Name -cmatch '^[a-z_][a-z0-9_-]{0,31}$'
}

function Get-ManifestValidationErrors {
  param(
    [Parameter(Mandatory = $true)]$Manifest,
    [Parameter(Mandatory = $true)][string]$ScriptRoot,
    [Parameter(Mandatory = $true)][string]$ProgramDataRoot
  )

  $problems = [System.Collections.Generic.List[string]]::new()
  $names = @($Manifest.PSObject.Properties.Name)

  $requiredFields = @(
    "distroName", "setupDefaultsPath", "linuxSecurityProfilePath", "linuxSetupConfigPath",
    "linuxPackageInstallTemplatePath", "relayTypeDefinitionTemplatePath", "relayPowerShellScriptTemplatePath",
    "linuxBootstrapPackages", "sshPort", "wslMemoryLimit", "vmIdleTimeoutMs", "relayIdleShutdownSeconds",
    "programDataScriptPath", "relayTaskName", "relayRunLevel", "relayMaxConnections", "relayMaxConnectionsPerIp",
    "relayNewConnectionsPerIpPerMinute", "relayAllowedRemoteCidrs"
  )
  foreach ($field in $requiredFields) {
    if ($names -notcontains $field) {
      $problems.Add("manifest.json is missing '$field'.")
    }
  }
  if ($problems.Count -gt 0) {
    return $problems.ToArray()
  }

  $integerRanges = [ordered]@{
    sshPort = @(1024, 65535)
    vmIdleTimeoutMs = @(1000, 86400000)
    relayIdleShutdownSeconds = @(30, 604800)
    relayMaxConnections = @(1, 1024)
    relayMaxConnectionsPerIp = @(1, 1024)
    relayNewConnectionsPerIpPerMinute = @(1, 6000)
  }
  foreach ($field in $integerRanges.Keys) {
    $value = $Manifest.$field
    $range = $integerRanges[$field]
    if (-not ($value -is [int] -or $value -is [long]) -or $value -lt $range[0] -or $value -gt $range[1]) {
      $problems.Add("manifest.json '$field' must be an integer between $($range[0]) and $($range[1]).")
    }
  }

  $patternChecks = [ordered]@{
    distroName = '^[A-Za-z0-9._-]{1,64}$'
    relayTaskName = '^[A-Za-z0-9 ._-]{1,100}$'
    wslMemoryLimit = '^[1-9][0-9]{0,5}(MB|GB)$'
    relayRunLevel = '^(Limited|Highest)$'
  }
  foreach ($field in $patternChecks.Keys) {
    $value = $Manifest.$field
    if (-not ($value -is [string]) -or $value -cnotmatch $patternChecks[$field]) {
      $problems.Add("manifest.json '$field' has an invalid value.")
    }
  }

  $linuxSetupConfigPath = [string]$Manifest.linuxSetupConfigPath
  if ($linuxSetupConfigPath -cnotmatch '^/[A-Za-z0-9._/-]+$' -or $linuxSetupConfigPath -match '(^|/)\.\.(/|$)') {
    $problems.Add("manifest.json 'linuxSetupConfigPath' must be an absolute Linux path without '..'.")
  }

  $programDataScriptPath = [string]$Manifest.programDataScriptPath
  if ([string]::IsNullOrWhiteSpace($programDataScriptPath) -or
      -not [System.IO.Path]::IsPathRooted($programDataScriptPath) -or
      $programDataScriptPath -notmatch '\.ps1$' -or
      -not (Test-PathWithinRoot -Path $programDataScriptPath -Root $ProgramDataRoot)) {
    $problems.Add("manifest.json 'programDataScriptPath' must be a .ps1 file under $ProgramDataRoot.")
  } elseif ((Split-Path -Parent ([System.IO.Path]::GetFullPath($programDataScriptPath))).TrimEnd('\') -ieq [System.IO.Path]::GetFullPath($ProgramDataRoot).TrimEnd('\')) {
    $problems.Add("manifest.json 'programDataScriptPath' must live in a dedicated subdirectory of $ProgramDataRoot.")
  }

  foreach ($field in @("setupDefaultsPath", "linuxSecurityProfilePath", "linuxPackageInstallTemplatePath", "relayTypeDefinitionTemplatePath", "relayPowerShellScriptTemplatePath")) {
    $relativePath = [string]$Manifest.$field
    if ([string]::IsNullOrWhiteSpace($relativePath) -or [System.IO.Path]::IsPathRooted($relativePath) -or
        -not (Test-PathWithinRoot -Path (Join-Path $ScriptRoot $relativePath) -Root $ScriptRoot)) {
      $problems.Add("manifest.json '$field' must be a relative path inside the repository.")
    }
  }

  $packages = @($Manifest.linuxBootstrapPackages)
  if ($packages.Count -lt 1) {
    $problems.Add("manifest.json 'linuxBootstrapPackages' must not be empty.")
  }
  foreach ($packageName in $packages) {
    if (-not ($packageName -is [string]) -or $packageName -cnotmatch '^[a-z0-9][a-z0-9+.-]*$') {
      $problems.Add("manifest.json contains an invalid Linux package name: $packageName")
    }
  }

  foreach ($cidr in @($Manifest.relayAllowedRemoteCidrs)) {
    if ($null -eq $cidr) {
      continue
    }
    if (-not (Test-Ipv4CidrText -Text ([string]$cidr))) {
      $problems.Add("manifest.json 'relayAllowedRemoteCidrs' contains an invalid IPv4 CIDR: $cidr")
    }
  }

  return $problems.ToArray()
}

function Assert-ManifestValues {
  param(
    [Parameter(Mandatory = $true)]$Manifest,
    [Parameter(Mandatory = $true)][string]$ScriptRoot,
    [Parameter(Mandatory = $true)][string]$ProgramDataRoot
  )

  $problems = @(Get-ManifestValidationErrors -Manifest $Manifest -ScriptRoot $ScriptRoot -ProgramDataRoot $ProgramDataRoot)
  if ($problems.Count -gt 0) {
    throw ("manifest.json failed validation:" + [Environment]::NewLine + ($problems -join [Environment]::NewLine))
  }
}

function ConvertTo-LinuxPackageTokenList {
  param([Parameter(Mandatory = $true)][string[]]$PackageNames)

  $validatedPackageNames = foreach ($packageName in $PackageNames) {
    $trimmedName = $packageName.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmedName)) {
      throw "Linux package names must not be blank."
    }
    if ($trimmedName -notmatch '^[a-z0-9][a-z0-9+.-]*$') {
      throw "Linux package name '$trimmedName' is invalid."
    }

    $trimmedName
  }

  return [string]::Join(" ", $validatedPackageNames)
}

function ConvertTo-LinuxSingleQuotedText {
  param([Parameter(Mandatory = $true)][string]$Text)

  return "'" + ($Text -replace "'", "'""'""'") + "'"
}

function ConvertFrom-NativeCommandText {
  param([AllowNull()]$Value)

  if ($null -eq $Value) {
    return $null
  }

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
    [Parameter(Mandatory = $true)][string]$Description,
    [string]$InputText,
    # Also print each output line as it arrives, for long-running commands such as apt-get.
    [switch]$StreamOutput
  )

  $outputLines = [System.Collections.Generic.List[string]]::new()
  $collectLine = {
    process {
      $line = ConvertFrom-NativeCommandText -Value $_
      if ($null -ne $line) {
        $outputLines.Add($line)
        if ($StreamOutput -and -not [string]::IsNullOrWhiteSpace($line)) {
          Write-Host "  $line"
        }
      }
    }
  }
  if ($PSBoundParameters.ContainsKey("InputText")) {
    $InputText | & $FilePath @Arguments 2>&1 | & $collectLine
  } else {
    & $FilePath @Arguments 2>&1 | & $collectLine
  }
  $normalizedOutput = $outputLines.ToArray()
  $exitCode = $LASTEXITCODE
  if ($exitCode -ne 0) {
    $message = $normalizedOutput -join [Environment]::NewLine
    throw "$Description failed with exit code $exitCode. $message"
  }

  return $normalizedOutput
}

function Invoke-NativeCommandWithHeartbeat {
  param(
    [Parameter(Mandatory = $true)][string]$FilePath,
    [Parameter(Mandatory = $true)][string[]]$Arguments,
    [Parameter(Mandatory = $true)][string]$Description,
    [Parameter(Mandatory = $true)][string]$HeartbeatMessage,
    [int]$HeartbeatIntervalSeconds = 20,
    [switch]$StreamOutput
  )

  $sourceIdentifier = "SetupHeartbeat_$([Guid]::NewGuid().ToString('N'))"
  $timer = [System.Timers.Timer]::new($HeartbeatIntervalSeconds * 1000)
  $timer.AutoReset = $true
  $subscription = $null

  try {
    $subscription = Register-ObjectEvent -InputObject $timer -EventName Elapsed -SourceIdentifier $sourceIdentifier -MessageData $HeartbeatMessage -Action {
      Write-Host $event.MessageData
    }
    $timer.Start()

    return Invoke-NativeCommand -FilePath $FilePath -Arguments $Arguments -Description $Description -StreamOutput:$StreamOutput
  } finally {
    if ($null -ne $timer) {
      $timer.Stop()
      $timer.Dispose()
    }
    if ($null -ne $subscription) {
      Unregister-Event -SourceIdentifier $sourceIdentifier -ErrorAction SilentlyContinue
      Remove-Job -Name $sourceIdentifier -Force -ErrorAction SilentlyContinue
    }
  }
}

function Test-LinuxPathPresent {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$Path
  )

  try {
    Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/bin/test", "-f", $Path) -Description "Check Linux path '$Path'"
    return $true
  } catch {
    Write-Verbose "Linux path '$Path' is not present in distro '$DistroName'."
    return $false
  }
}

function Read-LinuxTextFile {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$Path
  )

  $content = Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/bin/cat", $Path) -Description "Read Linux file '$Path'"
  return (@($content) -join "`n")
}

function Write-LinuxTextFile {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string]$Text,
    [string]$DirectoryMode,
    [string]$FileMode,
    [string]$RunAsUser = "root"
  )

  foreach ($mode in @($DirectoryMode, $FileMode)) {
    if (-not [string]::IsNullOrEmpty($mode) -and $mode -notmatch '^[0-7]{3,4}$') {
      throw "Invalid Linux file mode '$mode'."
    }
  }

  $directory = if ($Path -match '^(.+)/[^/]+$') { $matches[1] } else { "." }
  $base64Text = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Text))
  $quotedDirectory = ConvertTo-LinuxSingleQuotedText -Text $directory
  $quotedPath = ConvertTo-LinuxSingleQuotedText -Text $Path
  $quotedBase64Text = ConvertTo-LinuxSingleQuotedText -Text $base64Text
  $shellCommand = "umask 077; /bin/mkdir -p $quotedDirectory"
  if ($PSBoundParameters.ContainsKey("DirectoryMode") -and -not [string]::IsNullOrWhiteSpace($DirectoryMode)) {
    $shellCommand += "; /bin/chmod $DirectoryMode $quotedDirectory"
  }
  $shellCommand += "; /usr/bin/printf '%s' $quotedBase64Text | /usr/bin/base64 --decode > $quotedPath"
  if ($PSBoundParameters.ContainsKey("FileMode") -and -not [string]::IsNullOrWhiteSpace($FileMode)) {
    $shellCommand += "; /bin/chmod $FileMode $quotedPath"
  }
  Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", $RunAsUser, "--exec", "/bin/sh", "-c", $shellCommand) -Description "Write Linux file '$Path'"
}

function Get-DefaultSetupProfile {
  param([Parameter(Mandatory = $true)][string]$DefaultLinuxUser)

  return [ordered]@{
    linuxUser = $DefaultLinuxUser
  }
}

function Get-LinuxPasswordValidationError {
  param([AllowEmptyString()][string]$CandidateText)

  if ([string]::IsNullOrWhiteSpace($CandidateText)) {
    return "The Linux password cannot be blank."
  }

  if ($CandidateText.Length -lt 8) {
    return "The Linux password must be at least 8 characters long."
  }

  if ($CandidateText -match "[\r\n:]") {
    return "The Linux password cannot contain a colon or newline."
  }

  if ($CandidateText -match "^\s" -or $CandidateText -match "\s$") {
    return "The Linux password cannot start or end with whitespace."
  }

  foreach ($character in $CandidateText.ToCharArray()) {
    $codePoint = [int][char]$character
    if ($codePoint -lt 33 -or $codePoint -gt 126) {
      return "The Linux password must use visible ASCII characters only. Switch to an English keyboard/input mode and avoid full-width or non-ASCII characters."
    }
  }

  return $null
}

function Test-InteractivePromptAvailable {
  try {
    return [Environment]::UserInteractive -and (-not [Console]::IsInputRedirected)
  } catch {
    return $false
  }
}

function Test-GuiPromptAvailable {
  try {
    if (-not [Environment]::UserInteractive) {
      return $false
    }

    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    Add-Type -AssemblyName System.Drawing -ErrorAction Stop
    return $true
  } catch {
    return $false
  }
}

function Get-LinuxPasswordStatusMessage {
  param(
    [AllowEmptyString()][string]$CandidateText,
    [AllowEmptyString()][string]$ConfirmText
  )

  $validationError = Get-LinuxPasswordValidationError -CandidateText $CandidateText
  if ($validationError) {
    return [pscustomobject]@{
      IsReady = $false
      Message = $validationError
    }
  }

  if ($CandidateText -cne $ConfirmText) {
    return [pscustomobject]@{
      IsReady = $false
      Message = "The two password entries do not match yet."
    }
  }

  return [pscustomobject]@{
    IsReady = $true
    Message = "Password looks valid. You can continue."
  }
}

function ConvertFrom-VisibleTextToSecureString {
  param([Parameter(Mandatory = $true)][string]$Text)

  $secureText = [securestring]::new()
  foreach ($character in $Text.ToCharArray()) {
    $secureText.AppendChar($character)
  }

  $secureText.MakeReadOnly()
  return $secureText
}

function Read-GuiLinuxPassword {
  param([Parameter(Mandatory = $true)][string]$LinuxUser)

  $form = [System.Windows.Forms.Form]::new()
  $form.Text = "Set Linux Password"
  $form.StartPosition = "CenterScreen"
  $form.FormBorderStyle = "FixedDialog"
  $form.MaximizeBox = $false
  $form.MinimizeBox = $false
  $form.ClientSize = [System.Drawing.Size]::new(520, 288)
  $form.TopMost = $true

  $introLabel = [System.Windows.Forms.Label]::new()
  $introLabel.Location = [System.Drawing.Point]::new(16, 16)
  $introLabel.Size = [System.Drawing.Size]::new(488, 58)
  $introLabel.Text = "Enter a password for Linux user '$LinuxUser'. It is used for sudo, and for SSH only when password login is enabled. Untick 'Hide characters' to check what you typed."
  $form.Controls.Add($introLabel)

  $passwordLabel = [System.Windows.Forms.Label]::new()
  $passwordLabel.Location = [System.Drawing.Point]::new(16, 82)
  $passwordLabel.Size = [System.Drawing.Size]::new(180, 20)
  $passwordLabel.Text = "Password"
  $form.Controls.Add($passwordLabel)

  $passwordBox = [System.Windows.Forms.TextBox]::new()
  $passwordBox.Location = [System.Drawing.Point]::new(16, 102)
  $passwordBox.Size = [System.Drawing.Size]::new(488, 24)
  $passwordBox.UseSystemPasswordChar = $true
  $passwordBox.ImeMode = [System.Windows.Forms.ImeMode]::Disable
  $form.Controls.Add($passwordBox)

  $confirmLabel = [System.Windows.Forms.Label]::new()
  $confirmLabel.Location = [System.Drawing.Point]::new(16, 136)
  $confirmLabel.Size = [System.Drawing.Size]::new(180, 20)
  $confirmLabel.Text = "Confirm password"
  $form.Controls.Add($confirmLabel)

  $confirmBox = [System.Windows.Forms.TextBox]::new()
  $confirmBox.Location = [System.Drawing.Point]::new(16, 156)
  $confirmBox.Size = [System.Drawing.Size]::new(488, 24)
  $confirmBox.UseSystemPasswordChar = $true
  $confirmBox.ImeMode = [System.Windows.Forms.ImeMode]::Disable
  $form.Controls.Add($confirmBox)

  $showPasswordCheckBox = [System.Windows.Forms.CheckBox]::new()
  $showPasswordCheckBox.Location = [System.Drawing.Point]::new(16, 194)
  $showPasswordCheckBox.Size = [System.Drawing.Size]::new(210, 24)
  $showPasswordCheckBox.Text = "Hide characters while typing"
  $showPasswordCheckBox.Checked = $true
  $form.Controls.Add($showPasswordCheckBox)

  $statusLabel = [System.Windows.Forms.Label]::new()
  $statusLabel.Location = [System.Drawing.Point]::new(16, 222)
  $statusLabel.Size = [System.Drawing.Size]::new(488, 32)
  $statusLabel.Text = "Use visible ASCII characters only. No spaces at the start or end."
  $form.Controls.Add($statusLabel)

  $okButton = [System.Windows.Forms.Button]::new()
  $okButton.Location = [System.Drawing.Point]::new(348, 252)
  $okButton.Size = [System.Drawing.Size]::new(75, 26)
  $okButton.Text = "OK"
  $okButton.DialogResult = [System.Windows.Forms.DialogResult]::OK
  $form.Controls.Add($okButton)

  $cancelButton = [System.Windows.Forms.Button]::new()
  $cancelButton.Location = [System.Drawing.Point]::new(429, 252)
  $cancelButton.Size = [System.Drawing.Size]::new(75, 26)
  $cancelButton.Text = "Cancel"
  $cancelButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
  $form.Controls.Add($cancelButton)

  $form.AcceptButton = $okButton
  $form.CancelButton = $cancelButton

  $updatePasswordUi = {
    $hideCharacters = $showPasswordCheckBox.Checked
    $passwordBox.UseSystemPasswordChar = $hideCharacters
    $confirmBox.UseSystemPasswordChar = $hideCharacters

    $status = Get-LinuxPasswordStatusMessage -CandidateText $passwordBox.Text -ConfirmText $confirmBox.Text
    $statusLabel.Text = "{0} Length: {1}" -f $status.Message, $passwordBox.Text.Length
    $statusLabel.ForeColor = if ($status.IsReady) { [System.Drawing.Color]::DarkGreen } else { [System.Drawing.Color]::DarkRed }
    $okButton.Enabled = $status.IsReady
  }

  $passwordBox.Add_TextChanged($updatePasswordUi)
  $confirmBox.Add_TextChanged($updatePasswordUi)
  $showPasswordCheckBox.Add_CheckedChanged($updatePasswordUi)

  while ($true) {
    $passwordBox.Text = ""
    $confirmBox.Text = ""
    $null = $form.ActiveControl = $passwordBox
    & $updatePasswordUi
    $dialogResult = $form.ShowDialog()

    if ($dialogResult -ne [System.Windows.Forms.DialogResult]::OK) {
      $form.Dispose()
      throw "Linux password entry was canceled."
    }

    $status = Get-LinuxPasswordStatusMessage -CandidateText $passwordBox.Text -ConfirmText $confirmBox.Text
    if (-not $status.IsReady) {
      [System.Windows.Forms.MessageBox]::Show($status.Message, "Invalid Linux Password", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
      continue
    }

    $securePassword = ConvertFrom-VisibleTextToSecureString -Text $passwordBox.Text
    $form.Dispose()
    return $securePassword
  }
}

function Read-InteractiveLinuxPassword {
  param(
    [Parameter(Mandatory = $true)][string]$LinuxUser,
    [switch]$AllowConsoleFallback
  )

  if (-not (Test-InteractivePromptAvailable)) {
    throw "A Linux password is required, but this session cannot prompt interactively. Rerun setup in an elevated interactive PowerShell window, or pass -LinuxPassword."
  }

  if (Test-GuiPromptAvailable) {
    return Read-GuiLinuxPassword -LinuxUser $LinuxUser
  }

  if (-not $AllowConsoleFallback) {
    throw "A graphical password dialog is not available in this session, and console password prompting is disabled by default because it can hide or distort what you typed. Rerun setup from a normal desktop PowerShell session, pass -LinuxPassword, or explicitly use -AllowConsolePasswordPrompt if you accept the console fallback."
  }

  Write-Output "Password entry is hidden in PowerShell. To avoid accidental extra characters, switch to an English keyboard/input mode and use visible ASCII characters only."

  while ($true) {
    $passwordSecure = Read-Host -AsSecureString -Prompt "Enter a password for Linux user '$LinuxUser'"
    $confirmSecure = Read-Host -AsSecureString -Prompt "Confirm the password for Linux user '$LinuxUser'"
    $passwordText = Convert-SecureStringToPlainText -SecureString $passwordSecure
    $confirmText = Convert-SecureStringToPlainText -SecureString $confirmSecure

    $validationError = Get-LinuxPasswordValidationError -CandidateText $passwordText
    $entriesMatch = $passwordText -ceq $confirmText
    $passwordText = $null
    $confirmText = $null
    if ($validationError) {
      Write-Warning $validationError
      continue
    }

    if (-not $entriesMatch) {
      Write-Warning "The Linux password entries did not match. Try again."
      continue
    }

    return $passwordSecure
  }
}

function Read-OrCreate-SetupProfile {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string]$DefaultLinuxUser,
    [securestring]$LinuxPassword,
    [switch]$ResetLinuxPassword
  )

  $defaults = Get-DefaultSetupProfile -DefaultLinuxUser $DefaultLinuxUser

  $config = $null
  if (Test-LinuxPathPresent -DistroName $DistroName -Path $Path) {
    try {
      $config = Read-LinuxTextFile -DistroName $DistroName -Path $Path | ConvertFrom-Json
    } catch {
      throw "Could not read setup metadata from $Path inside distro '$DistroName'. $($_.Exception.Message)"
    }
  }

  $linuxUser = if ($config -and ($config.PSObject.Properties.Name -contains "linuxUser") -and -not [string]::IsNullOrWhiteSpace($config.linuxUser)) {
    [string]$config.linuxUser
  } else {
    $defaults.linuxUser
  }

  if (-not (Test-LinuxUserName -Name $linuxUser)) {
    throw "linuxUser in $Path must match the standard Linux account pattern [a-z_][a-z0-9_-]{0,31}."
  }

  $normalizedConfig = [ordered]@{
    linuxUser = $linuxUser
  }

  $shouldWrite = -not $config
  if ($config) {
    $shouldWrite = $shouldWrite -or -not ($config.PSObject.Properties.Name -contains "linuxUser")
    $shouldWrite = $shouldWrite -or ($config.linuxUser -ne $linuxUser)
    $shouldWrite = $shouldWrite -or ($config.PSObject.Properties.Name -contains "linuxPassword")
  }

  if ($shouldWrite) {
    $json = $normalizedConfig | ConvertTo-Json -Depth 8 -Compress
    Write-LinuxTextFile -DistroName $DistroName -Path $Path -Text $json -DirectoryMode "700" -FileMode "600"
  }

  $passwordSecure = $null
  $promptedForPassword = $false
  $passwordActionMessage = $null
  $userAlreadyPresent = Test-LinuxUserPresent -DistroName $DistroName -LinuxUser $linuxUser
  if ($PSBoundParameters.ContainsKey("LinuxPassword")) {
    $providedCandidateText = Convert-SecureStringToPlainText -SecureString $LinuxPassword
    $validationError = Get-LinuxPasswordValidationError -CandidateText $providedCandidateText
    $providedCandidateText = $null
    if ($validationError) {
      throw $validationError
    }
    $passwordSecure = $LinuxPassword
  } elseif ($ResetLinuxPassword -or -not $userAlreadyPresent) {
    if ($ResetLinuxPassword) {
      $passwordActionMessage = "Resetting the Linux password for user '$linuxUser'."
    } else {
      $passwordActionMessage = "No password is set through this repository yet for Linux user '$linuxUser'. Setup will prompt for one now."
    }
    $passwordSecure = Read-InteractiveLinuxPassword -LinuxUser $linuxUser -AllowConsoleFallback:$AllowConsolePasswordPrompt
    $promptedForPassword = $true
  }

  return [pscustomobject]@{
    Path = $Path
    LinuxUser = $linuxUser
    PasswordSecure = $passwordSecure
    Created = -not $config
    Updated = $shouldWrite -and $config
    PromptedForPassword = $promptedForPassword
    PasswordActionMessage = $passwordActionMessage
    UserAlreadyPresent = $userAlreadyPresent
  }
}

function Convert-SecureStringToPlainText {
  param([Parameter(Mandatory = $true)][securestring]$SecureString)

  $bstr = [System.IntPtr]::Zero
  try {
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
    return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
  } finally {
    if ($bstr -ne [System.IntPtr]::Zero) {
      [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
  }
}

function Test-LinuxUserPresent {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$LinuxUser
  )

  try {
    Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/usr/bin/id", "-u", $LinuxUser) -Description "Check Linux user '$LinuxUser'"
    return $true
  } catch {
    Write-Verbose "Linux user '$LinuxUser' is not present in distro '$DistroName'."
    return $false
  }
}

function Get-LinuxPasswordHash {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][securestring]$PasswordSecure,
    [string]$Salt
  )

  $hasSalt = -not [string]::IsNullOrWhiteSpace($Salt)
  if ($hasSalt -and $Salt -cnotmatch '^[A-Za-z0-9./]{1,16}$') {
    throw "The stored password salt has an unexpected format."
  }

  # The password travels over stdin only, never on a command line (Windows process command lines
  # and Linux /proc/<pid>/cmdline are readable by other processes). The salt is passed as a
  # positional shell argument, never interpolated into the script text.
  $opensslScript = if ($hasSalt) { '/usr/bin/openssl passwd -6 -salt $1 -stdin' } else { '/usr/bin/openssl passwd -6 -stdin' }
  $mkpasswdScript = if ($hasSalt) { '/usr/bin/mkpasswd -m sha-512 -S $1 --stdin' } else { '/usr/bin/mkpasswd -m sha-512 --stdin' }
  $hashGenerators = @(
    @{ Description = "Generate password hash with openssl in distro '$DistroName'"; Script = $opensslScript },
    @{ Description = "Generate password hash with mkpasswd in distro '$DistroName'"; Script = $mkpasswdScript }
  )

  $plainPassword = Convert-SecureStringToPlainText -SecureString $PasswordSecure
  try {
    foreach ($generator in $hashGenerators) {
      $stdinParams = @{ DistroName = $DistroName; Script = $generator.Script }
      if ($hasSalt) {
        $stdinParams.PositionalArguments = @($Salt)
      }
      $arguments = Get-WslStdinCommandArguments @stdinParams
      try {
        $passwordHash = Invoke-NativeCommand -FilePath "wsl.exe" -Arguments $arguments -Description $generator.Description -InputText $plainPassword
        $passwordHashText = ConvertFrom-Sha512CryptOutput -Output $passwordHash
        if ($passwordHashText) {
          return $passwordHashText
        }
      } catch {
        Write-Verbose $_.Exception.Message
      }
    }
  } finally {
    $plainPassword = $null
  }

  throw "Could not generate a usable SHA-512 password hash in distro '$DistroName'. Install /usr/bin/openssl or /usr/bin/mkpasswd inside the distro and rerun setup."
}

function Get-WslStdinCommandArguments {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$Script,
    [string[]]$PositionalArguments = @()
  )

  # Windows PowerShell appends CRLF when piping text to a native command. Strip the CR inside the
  # distro so the Linux tool sees exactly the text plus a single LF.
  $extraArguments = @($PositionalArguments | Where-Object { -not [string]::IsNullOrEmpty($_) })
  return @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/bin/sh", "-c", ("/usr/bin/tr -d '\r' | " + $Script), "wslssh-lan") + $extraArguments
}

function ConvertFrom-Sha512CryptOutput {
  param([AllowNull()]$Output)

  $match = [regex]::Match((@($Output) -join "`n"), '\$6\$[A-Za-z0-9./]{1,16}\$[A-Za-z0-9./]{86}')
  if ($match.Success) {
    return $match.Value
  }

  return $null
}

function Test-LinuxPasswordMatchesStoredHash {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$LinuxUser,
    [Parameter(Mandatory = $true)][securestring]$PasswordSecure
  )

  $shadowLines = Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/usr/bin/getent", "shadow", $LinuxUser) -Description "Read password hash for Linux user '$LinuxUser'"
  $shadowLine = @($shadowLines) | Where-Object { $_ -and $_.StartsWith("${LinuxUser}:") } | Select-Object -First 1
  $shadowHashText = if ($shadowLine) { ($shadowLine -split ':')[1] } else { $null }
  if ([string]::IsNullOrWhiteSpace($shadowHashText) -or $shadowHashText -eq "!" -or $shadowHashText -eq "*") {
    throw "Linux user '$LinuxUser' does not have a usable password hash after setup."
  }

  if ($shadowHashText -notmatch '^\$6\$([^$]+)\$') {
    throw "Linux user '$LinuxUser' does not have a SHA-512 password hash after setup."
  }

  $storedSalt = $matches[1]
  $candidateHash = Get-LinuxPasswordHash -DistroName $DistroName -PasswordSecure $PasswordSecure -Salt $storedSalt
  return $candidateHash -eq $shadowHashText
}

function Invoke-LinuxShadowPasswordHashUpdate {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$LinuxUser,
    [Parameter(Mandatory = $true)][string]$ShadowHashText
  )

  if ($ShadowHashText -cnotmatch '^\$6\$[A-Za-z0-9./]{1,16}\$[A-Za-z0-9./]{86}$') {
    throw "Refusing to apply a password hash with an unexpected format."
  }

  # chpasswd -e reads "user:hash" from stdin, so neither the hash nor the password appears in argv.
  $arguments = Get-WslStdinCommandArguments -DistroName $DistroName -Script "/usr/sbin/chpasswd -e"
  Invoke-NativeCommand -FilePath "wsl.exe" -Arguments $arguments -Description "Apply password hash to Linux user '$LinuxUser'" -InputText "${LinuxUser}:$ShadowHashText" | Out-Null
}

function Set-LinuxUserConfigured {
  [CmdletBinding(SupportsShouldProcess = $true)]
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$LinuxUser,
    [securestring]$PasswordSecure
  )

  if ($PSCmdlet.ShouldProcess($LinuxUser, "Configure Linux user in $DistroName")) {
    $userAlreadyPresent = Test-LinuxUserPresent -DistroName $DistroName -LinuxUser $LinuxUser
    if (-not $userAlreadyPresent) {
      if (-not $PSBoundParameters.ContainsKey("PasswordSecure")) {
        throw "A password must be supplied when creating Linux user '$LinuxUser'."
      }
      Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/usr/sbin/useradd", "--create-home", "--shell", "/bin/bash", "--groups", "sudo", $LinuxUser) -Description "Create Linux user '$LinuxUser'"
    } else {
      Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/usr/sbin/usermod", "--shell", "/bin/bash", "--append", "--groups", "sudo", $LinuxUser) -Description "Refresh Linux user '$LinuxUser'"
    }

    if ($PSBoundParameters.ContainsKey("PasswordSecure")) {
      $passwordHash = Get-LinuxPasswordHash -DistroName $DistroName -PasswordSecure $PasswordSecure
      Invoke-LinuxShadowPasswordHashUpdate -DistroName $DistroName -LinuxUser $LinuxUser -ShadowHashText $passwordHash
      if (-not (Test-LinuxPasswordMatchesStoredHash -DistroName $DistroName -LinuxUser $LinuxUser -PasswordSecure $PasswordSecure)) {
        throw "The Linux password for user '$LinuxUser' was written, but the stored shadow entry does not authenticate the value entered during setup. Retry the password step."
      }
    }
  }
}

function Get-LinuxWslConfigContent {
  param(
    [Parameter(Mandatory = $true)][string]$DefaultLinuxUser,
    [Parameter(Mandatory = $true)][AllowEmptyString()][string[]]$TemplateLines
  )

  return $TemplateLines | ForEach-Object {
    $_.Replace("__DEFAULT_LINUX_USER__", $DefaultLinuxUser)
  }
}

function Get-LinuxSshdConfigContent {
  param(
    [Parameter(Mandatory = $true)][int]$Port,
    [Parameter(Mandatory = $true)][string]$LinuxUser,
    [Parameter(Mandatory = $true)][AllowEmptyString()][string[]]$TemplateLines,
    [Parameter(Mandatory = $true)][bool]$PasswordAuthentication,
    [Parameter(Mandatory = $true)][version]$OpenSshVersion
  )

  if ($Port -lt 1 -or $Port -gt 65535) {
    throw "SSH port $Port is out of range."
  }
  if (-not (Test-LinuxUserName -Name $LinuxUser)) {
    throw "Linux user name '$LinuxUser' is invalid."
  }

  $passwordValue = if ($PasswordAuthentication) { "yes" } else { "no" }
  # Every client reaches sshd through the relay, so sshd sees a single source address. OpenSSH 9.8+
  # PerSourcePenalties would then lock out every LAN client after a few failures (or relay health
  # probes), so it is disabled and per-client limits are enforced by the relay instead.
  $supportsPerSourcePenalties = $OpenSshVersion -ge [version]"9.8"

  foreach ($line in $TemplateLines) {
    if ($line -eq "__PER_SOURCE_PENALTIES__") {
      if ($supportsPerSourcePenalties) {
        "PerSourcePenalties no"
      }
      continue
    }

    $line.
      Replace("__SSH_PORT__", $Port.ToString()).
      Replace("__DEFAULT_LINUX_USER__", $LinuxUser).
      Replace("__PASSWORD_AUTHENTICATION__", $passwordValue)
  }
}

function ConvertFrom-DebianPackageVersion {
  param([AllowEmptyString()][string]$VersionText)

  if ($VersionText -match '^(?:\d+:)?(\d+)\.(\d+)') {
    return [version]::new([int]$matches[1], [int]$matches[2])
  }

  throw "Could not parse package version '$VersionText'."
}

function Get-LinuxOpenSshVersion {
  param([Parameter(Mandatory = $true)][string]$DistroName)

  $output = Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/usr/bin/dpkg-query", "-W", '-f=${Version}', "openssh-server") -Description "Read openssh-server version"
  return ConvertFrom-DebianPackageVersion -VersionText ((@($output) -join "").Trim())
}

function Get-LinuxUserHomeDirectory {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$LinuxUser
  )

  $output = Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/usr/bin/getent", "passwd", $LinuxUser) -Description "Read home directory for Linux user '$LinuxUser'"
  $line = @($output) | Where-Object { $_ -and $_.StartsWith("${LinuxUser}:") } | Select-Object -First 1
  $homeDirectory = if ($line) { ($line -split ':')[5] } else { $null }
  if ([string]::IsNullOrWhiteSpace($homeDirectory) -or $homeDirectory -cnotmatch '^/[A-Za-z0-9._/-]+$' -or $homeDirectory -match '(^|/)\.\.(/|$)') {
    throw "Linux user '$LinuxUser' has an unexpected home directory."
  }

  return $homeDirectory
}

function Get-AuthorizedKeyLines {
  param([Parameter(Mandatory = $true)][string]$Path)

  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    throw "Authorized keys file was not found: $Path"
  }

  $keyPattern = '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]+={0,3}( [\x20-\x7E]*)?$'
  $keyLines = [System.Collections.Generic.List[string]]::new()
  foreach ($rawLine in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
    $line = $rawLine.Trim()
    if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith("#")) {
      continue
    }
    if ($line -match 'PRIVATE KEY') {
      throw "$Path contains a private key. Pass the public key file (for example id_ed25519.pub) instead."
    }
    if ($line -cnotmatch $keyPattern) {
      throw "$Path contains a line that is not a plain OpenSSH public key. Key options and non-ASCII comments are not supported: $($line.Substring(0, [Math]::Min(40, $line.Length)))..."
    }
    $keyLines.Add($line)
  }

  if ($keyLines.Count -lt 1) {
    throw "$Path does not contain any public keys."
  }

  return $keyLines.ToArray()
}

function Set-LinuxAuthorizedKeys {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$LinuxUser,
    [Parameter(Mandatory = $true)][string[]]$KeyLines
  )

  foreach ($keyLine in $KeyLines) {
    $arguments = Get-WslStdinCommandArguments -DistroName $DistroName -Script "/usr/bin/ssh-keygen -l -f -"
    Invoke-NativeCommand -FilePath "wsl.exe" -Arguments $arguments -Description "Validate SSH public key" -InputText $keyLine | Out-Null
  }

  # Written as the Linux user (not root) so a symlink planted in ~/.ssh cannot redirect a root write.
  $homeDirectory = Get-LinuxUserHomeDirectory -DistroName $DistroName -LinuxUser $LinuxUser
  $authorizedKeysText = ($KeyLines -join "`n") + "`n"
  Write-LinuxTextFile -DistroName $DistroName -Path "$homeDirectory/.ssh/authorized_keys" -Text $authorizedKeysText -DirectoryMode "700" -FileMode "600" -RunAsUser $LinuxUser
}

function Test-LinuxAuthorizedKeysPresent {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$LinuxUser
  )

  $homeDirectory = Get-LinuxUserHomeDirectory -DistroName $DistroName -LinuxUser $LinuxUser
  try {
    Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", $LinuxUser, "--exec", "/usr/bin/test", "-s", "$homeDirectory/.ssh/authorized_keys") -Description "Check authorized_keys for '$LinuxUser'" | Out-Null
    return $true
  } catch {
    return $false
  }
}

function Assert-LinuxSshdEffectiveConfig {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$LinuxUser,
    [Parameter(Mandatory = $true)][bool]$PasswordAuthentication
  )

  Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/usr/sbin/sshd", "-t") -Description "Validate sshd configuration" | Out-Null
  $effective = Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/usr/sbin/sshd", "-T", "-C", "user=$LinuxUser,host=localhost,addr=127.0.0.1") -Description "Read effective sshd configuration"
  $expected = @{
    passwordauthentication = if ($PasswordAuthentication) { "yes" } else { "no" }
    pubkeyauthentication = "yes"
    permitrootlogin = "no"
  }
  foreach ($key in $expected.Keys) {
    $line = @($effective) | Where-Object { $_ -match "^$key\s" } | Select-Object -First 1
    $actual = if ($line) { ($line -split '\s+', 2)[1].Trim() } else { "<missing>" }
    if ($actual -ne $expected[$key]) {
      throw "sshd effective setting '$key' is '$actual' but '$($expected[$key])' was expected. Another file in /etc/ssh/sshd_config.d may be overriding the managed drop-in."
    }
  }
}

function Install-WslUbuntuDistro {
  param([Parameter(Mandatory = $true)][string]$DistroName)

  if (Test-DistroPresent -DistroName $DistroName) {
    try {
      Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--exec", "/bin/true") -Description "Probe WSL distro '$DistroName'"
      return [pscustomobject]@{
        InstalledNow = $false
        NeedsReboot = $false
      }
    } catch {
      $probeMessage = $_.Exception.Message
      if ($probeMessage -match "ERROR_PATH_NOT_FOUND|ext4\.vhdx|path\s+not\s+found|MountDisk") {
        Write-Output "Existing WSL distro '$DistroName' is registered but its disk is missing. Reinstalling it."
        Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--unregister", $DistroName) -Description "Unregister stale WSL distro '$DistroName'"
      } else {
        throw "Existing WSL distro '$DistroName' is registered but not usable. $probeMessage"
      }
    }
  }

  Write-Host "Step 3 detail: WSL is downloading or repairing Ubuntu. This step can take several minutes on the first run."
  Invoke-NativeCommandWithHeartbeat `
    -FilePath "wsl.exe" `
    -Arguments @("--install", "-d", $DistroName, "--web-download", "--no-launch") `
    -Description "Install WSL distro '$DistroName'" `
    -HeartbeatMessage "Step 3 detail: Ubuntu installation is still running inside WSL. Please wait..." | Out-Null

  return [pscustomobject]@{
    InstalledNow = $true
    NeedsReboot = -not (Test-DistroPresent -DistroName $DistroName)
  }
}

function Get-LinuxPackageInstallScriptContent {
  param(
    [Parameter(Mandatory = $true)][string]$TemplatePath,
    [Parameter(Mandatory = $true)][string[]]$RequiredBasePackages,
    [Parameter(Mandatory = $true)][string[]]$BootstrapPackages
  )

  $templateSource = Read-TextFileIfPresent -Path $TemplatePath
  if ($null -eq $templateSource) {
    throw "Linux package install template is missing: $TemplatePath"
  }

  $requiredPackageTokenList = ConvertTo-LinuxPackageTokenList -PackageNames $RequiredBasePackages
  $bootstrapPackageTokenList = ConvertTo-LinuxPackageTokenList -PackageNames $BootstrapPackages
  # A Windows checkout may have converted the template to CRLF, which /bin/sh cannot run.
  $templateSource = $templateSource.Replace("`r`n", "`n")
  return ($templateSource.Replace("__REQUIRED_BASE_PACKAGES__", $requiredPackageTokenList).
    Replace("__BOOTSTRAP_PACKAGES__", $bootstrapPackageTokenList))
}

function Install-LinuxBootstrapPackages {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$TemplatePath,
    [Parameter(Mandatory = $true)][string[]]$RequiredBasePackages,
    [Parameter(Mandatory = $true)][string[]]$BootstrapPackages
  )

  $scriptPath = "/var/lib/wslssh-lan/install-bootstrap-packages.sh"
  $scriptContent = Get-LinuxPackageInstallScriptContent -TemplatePath $TemplatePath -RequiredBasePackages $RequiredBasePackages -BootstrapPackages $BootstrapPackages
  Write-LinuxTextFile -DistroName $DistroName -Path $scriptPath -Text $scriptContent -DirectoryMode "700" -FileMode "700"

  # apt-get output is printed live; the heartbeat covers quiet stretches such as large downloads.
  Invoke-NativeCommandWithHeartbeat `
    -FilePath "wsl.exe" `
    -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/bin/sh", $scriptPath) `
    -Description "Install Ubuntu bootstrap packages" `
    -HeartbeatMessage "Step 6 detail: Ubuntu package installation is still running inside WSL. Please wait..." `
    -StreamOutput | Out-Null
}

function Initialize-LinuxBootstrapConfiguration {
  param(
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$LinuxUser,
    [Parameter(Mandatory = $true)][int]$SshPort,
    [Parameter(Mandatory = $true)]$SecurityProfile,
    [Parameter(Mandatory = $true)][bool]$PasswordAuthentication
  )

  $wslConfigText = [string]::Join("`n", (Get-LinuxWslConfigContent -DefaultLinuxUser $LinuxUser -TemplateLines ([string[]]$SecurityProfile.wslConfTemplateLines))) + "`n"
  Write-LinuxTextFile -DistroName $DistroName -Path "/etc/wsl.conf" -Text $wslConfigText -FileMode "644"

  # sshd uses the first value it reads for most keywords and includes sshd_config.d/*.conf in lexical
  # order, so the managed drop-in sorts first to take precedence over files added by other packages.
  $sshdDropInPath = "/etc/ssh/sshd_config.d/00-wsl-ssh-lan.conf"
  $legacySshdDropInPath = "/etc/ssh/sshd_config.d/99-wsl-ssh-lan.conf"
  $openSshVersion = Get-LinuxOpenSshVersion -DistroName $DistroName
  $sshConfigText = [string]::Join("`n", (Get-LinuxSshdConfigContent -Port $SshPort -LinuxUser $LinuxUser -TemplateLines ([string[]]$SecurityProfile.sshdTemplateLines) -PasswordAuthentication $PasswordAuthentication -OpenSshVersion $openSshVersion)) + "`n"
  $previousSshConfigText = if (Test-LinuxPathPresent -DistroName $DistroName -Path $sshdDropInPath) { Read-LinuxTextFile -DistroName $DistroName -Path $sshdDropInPath } else { $null }
  $legacyPresent = Test-LinuxPathPresent -DistroName $DistroName -Path $legacySshdDropInPath
  $previousLegacyText = if ($legacyPresent) { Read-LinuxTextFile -DistroName $DistroName -Path $legacySshdDropInPath } else { $null }

  Write-LinuxTextFile -DistroName $DistroName -Path $sshdDropInPath -Text $sshConfigText -FileMode "644"
  if ($legacyPresent) {
    Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/bin/rm", "-f", $legacySshdDropInPath) -Description "Remove legacy sshd drop-in" | Out-Null
  }

  try {
    Assert-LinuxSshdEffectiveConfig -DistroName $DistroName -LinuxUser $LinuxUser -PasswordAuthentication $PasswordAuthentication
  } catch {
    $validationError = $_.Exception.Message
    if ($null -ne $previousSshConfigText) {
      Write-LinuxTextFile -DistroName $DistroName -Path $sshdDropInPath -Text $previousSshConfigText -FileMode "644"
    } else {
      Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $DistroName, "--cd", "/", "--user", "root", "--exec", "/bin/rm", "-f", $sshdDropInPath) -Description "Remove rejected sshd drop-in" | Out-Null
    }
    if ($legacyPresent) {
      Write-LinuxTextFile -DistroName $DistroName -Path $legacySshdDropInPath -Text $previousLegacyText -FileMode "644"
    }
    throw "The new sshd configuration was rejected and the previous one was restored. $validationError"
  }
}

function Get-TrustedLanCandidate {
  return Get-NetIPConfiguration |
    Where-Object {
      $_.IPv4DefaultGateway -and
      $_.NetAdapter.Status -eq "Up" -and
      $_.IPv4Address.IPAddress -notlike "169.254.*" -and
      ($_.NetProfile.NetworkCategory -eq "Private" -or $_.NetProfile.NetworkCategory -eq "DomainAuthenticated")
    } |
    ForEach-Object {
      [pscustomobject]@{
        InterfaceAlias = $_.InterfaceAlias
        InterfaceIndex = $_.InterfaceIndex
        IPAddress = $_.IPv4Address.IPAddress
      }
    }
}

function Get-TrustedLanFailureMessage {
  # Explains why no adapter qualified. The usual cause is a home network that Windows classified as
  # Public, which setup deliberately never serves, so the message says how to change that safely.
  param(
    [AllowEmptyCollection()][object[]]$Configurations = @(),
    [string]$ListenAddress
  )

  $intro = if ([string]::IsNullOrWhiteSpace($ListenAddress)) {
    "Could not find a network adapter to serve SSH on. Setup only uses an adapter that is connected, has a default gateway, and is on a Private or Domain network."
  } else {
    "ListenAddress '$ListenAddress' is not on a connected adapter that has a default gateway and is on a Private or Domain network."
  }

  $publicAdapters = @($Configurations | Where-Object {
      $_.IPv4DefaultGateway -and
      $_.NetAdapter.Status -eq "Up" -and
      $_.NetProfile.NetworkCategory -eq "Public"
    })
  if ($publicAdapters.Count -eq 0) {
    return "$intro Check that this PC is connected to your local network, then rerun setup."
  }

  $lines = [System.Collections.Generic.List[string]]::new()
  $lines.Add($intro)
  $lines.Add("These adapters are connected, but Windows treats their network as Public, where setup never opens SSH:")
  foreach ($adapter in $publicAdapters) {
    $lines.Add("  - $($adapter.InterfaceAlias) (InterfaceIndex $($adapter.InterfaceIndex), IPv4 $(@($adapter.IPv4Address.IPAddress) -join ', '), network '$($adapter.NetProfile.Name)')")
  }
  $lines.Add("If this is your own home or office network, mark it as Private and rerun setup:")
  $lines.Add("  Settings > Network & internet > your Wi-Fi or Ethernet connection > Network profile type > Private network")
  $lines.Add("  or, in an elevated PowerShell: Set-NetConnectionProfile -InterfaceIndex $($publicAdapters[0].InterfaceIndex) -NetworkCategory Private")
  $lines.Add("Do not do this on a shared network such as cafe, hotel or airport Wi-Fi.")
  return $lines -join [Environment]::NewLine
}

function Test-WslFeatureEnabled {
  $feature = Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux
  return $feature.State -eq "Enabled"
}

function Test-VmpFeatureEnabled {
  $feature = Get-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform
  return $feature.State -eq "Enabled"
}

function Enable-WslFeaturesIfNeeded {
  $changes = $false

  if (-not (Test-WslFeatureEnabled)) {
    Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux -All -NoRestart | Out-Null
    $changes = $true
  }

  if (-not (Test-VmpFeatureEnabled)) {
    Enable-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform -All -NoRestart | Out-Null
    $changes = $true
  }

  return $changes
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

  return [bool]($distros | Where-Object { $_.Trim() -eq $DistroName } | Select-Object -First 1)
}

function Test-TaskPresent {
  param([Parameter(Mandatory = $true)][string]$TaskName)
  return [bool](Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)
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

function Test-RelayCommandLine {
  param(
    [AllowNull()][string]$CommandLine,
    [Parameter(Mandatory = $true)][string]$ScriptPath
  )

  if ([string]::IsNullOrWhiteSpace($CommandLine)) {
    return $false
  }

  # Only match processes that were started with "-File <relay script>", not any process whose
  # command line merely mentions the path.
  $escapedScriptPath = [regex]::Escape($ScriptPath)
  return $CommandLine -match "(?i)\s-File\s+(`"$escapedScriptPath`"|$escapedScriptPath)(\s|$)"
}

function Stop-RelayProcesses {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][string]$ScriptPath)

  $processIds = @(Get-RelayProcessIds -ScriptPath $ScriptPath)
  foreach ($processId in $processIds) {
    try {
      Stop-Process -Id $processId -Force -ErrorAction Stop
    } catch {
      Write-Verbose "Failed to stop relay process $processId. $($_.Exception.Message)"
    }
  }
}

function Get-WellKnownSid {
  param([Parameter(Mandatory = $true)][System.Security.Principal.WellKnownSidType]$Type)

  return [System.Security.Principal.SecurityIdentifier]::new($Type, $null)
}

function Get-WindowsAccountSid {
  param([Parameter(Mandatory = $true)][string]$AccountName)

  return ([System.Security.Principal.NTAccount]::new($AccountName)).Translate([System.Security.Principal.SecurityIdentifier])
}

function New-ProtectedDirectorySecurity {
  param(
    [Parameter(Mandatory = $true)][System.Security.Principal.SecurityIdentifier[]]$FullControlSids,
    [System.Security.Principal.SecurityIdentifier[]]$ModifySids = @(),
    [System.Security.Principal.SecurityIdentifier[]]$ReadSids = @()
  )

  $security = [System.Security.AccessControl.DirectorySecurity]::new()
  $security.SetOwner((Get-WellKnownSid -Type BuiltinAdministratorsSid))
  $security.SetAccessRuleProtection($true, $false)
  $inheritance = [System.Security.AccessControl.InheritanceFlags]"ContainerInherit, ObjectInherit"
  $propagation = [System.Security.AccessControl.PropagationFlags]::None
  $allow = [System.Security.AccessControl.AccessControlType]::Allow
  $grants = @(
    @{ Sids = $FullControlSids; Rights = [System.Security.AccessControl.FileSystemRights]::FullControl },
    @{ Sids = $ModifySids; Rights = [System.Security.AccessControl.FileSystemRights]::Modify },
    @{ Sids = $ReadSids; Rights = [System.Security.AccessControl.FileSystemRights]::ReadAndExecute }
  )
  foreach ($grant in $grants) {
    foreach ($sid in @($grant.Sids)) {
      $security.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($sid, $grant.Rights, $inheritance, $propagation, $allow))
    }
  }

  return $security
}

function Get-InsecureAclFindings {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string[]]$TrustedWriterSids
  )

  $acl = Get-Acl -LiteralPath $Path
  $findings = [System.Collections.Generic.List[string]]::new()
  $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
  $trustedOwners = @((Get-WellKnownSid -Type BuiltinAdministratorsSid).Value, (Get-WellKnownSid -Type LocalSystemSid).Value)
  if ($trustedOwners -notcontains $owner) {
    $findings.Add("$Path is owned by $owner.")
  }

  # Any right that lets an account change the file, its children, or its permissions.
  $writeMask = [int64](
    [System.Security.AccessControl.FileSystemRights]::WriteData -bor
    [System.Security.AccessControl.FileSystemRights]::AppendData -bor
    [System.Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor
    [System.Security.AccessControl.FileSystemRights]::WriteAttributes -bor
    [System.Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
    [System.Security.AccessControl.FileSystemRights]::Delete -bor
    [System.Security.AccessControl.FileSystemRights]::ChangePermissions -bor
    [System.Security.AccessControl.FileSystemRights]::TakeOwnership) -bor 0x10000000 -bor 0x40000000
  foreach ($rule in $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
    if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) {
      continue
    }
    $rights = [int64]$rule.FileSystemRights
    if (($rights -band $writeMask) -ne 0 -and $TrustedWriterSids -notcontains $rule.IdentityReference.Value) {
      $findings.Add("$Path grants write access to $($rule.IdentityReference.Value).")
    }
  }

  return $findings.ToArray()
}

function Initialize-SecureDirectory {
  [CmdletBinding(SupportsShouldProcess = $true)]
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][System.Security.AccessControl.DirectorySecurity]$Security,
    [Parameter(Mandatory = $true)][string[]]$TrustedWriterSids
  )

  if (-not $PSCmdlet.ShouldProcess($Path, "Create or lock down directory")) {
    return
  }

  $trustedOwners = @((Get-WellKnownSid -Type BuiltinAdministratorsSid).Value, (Get-WellKnownSid -Type LocalSystemSid).Value)
  if (Test-Path -LiteralPath $Path) {
    $item = Get-Item -LiteralPath $Path -Force
    if (-not $item.PSIsContainer) {
      throw "$Path exists but is not a directory."
    }
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
      throw "$Path is a junction or symbolic link. Remove it manually and rerun setup."
    }

    $owner = (Get-Acl -LiteralPath $Path).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if ($trustedOwners -notcontains $owner) {
      # Any local user can create folders under ProgramData. A folder that was not created by an
      # administrator may already contain planted files, so ownership is taken back and the folder
      # is emptied before anything is written into it.
      Write-Warning "$Path was owned by $owner instead of Administrators. Taking ownership, resetting permissions and clearing its contents."
      Invoke-NativeCommand -FilePath "takeown.exe" -Arguments @("/F", $Path, "/A") -Description "Take ownership of $Path" | Out-Null
      $item.SetAccessControl($Security)
      Get-ChildItem -LiteralPath $Path -Force | Remove-Item -Recurse -Force
    }
  } else {
    New-Item -ItemType Directory -Path $Path | Out-Null
  }

  (Get-Item -LiteralPath $Path -Force).SetAccessControl($Security)

  # Existing children (for example files written by an older version) get their explicit entries
  # removed so they only inherit the protected directory ACL.
  foreach ($child in @(Get-ChildItem -LiteralPath $Path -Force -Recurse)) {
    if ($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
      Remove-Item -LiteralPath $child.FullName -Force
      continue
    }
    $childAcl = Get-Acl -LiteralPath $child.FullName
    $childAcl.SetOwner((Get-WellKnownSid -Type BuiltinAdministratorsSid))
    $childAcl.SetAccessRuleProtection($false, $false)
    foreach ($rule in @($childAcl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]))) {
      [void]$childAcl.RemoveAccessRuleSpecific($rule)
    }
    Set-Acl -LiteralPath $child.FullName -AclObject $childAcl
  }

  $findings = @(Get-InsecureAclFindings -Path $Path -TrustedWriterSids $TrustedWriterSids)
  if ($findings.Count -gt 0) {
    throw ("Could not secure $Path. " + ($findings -join " "))
  }
}

function Initialize-RelayDirectories {
  param(
    [Parameter(Mandatory = $true)][string]$ProgramDataDir,
    [Parameter(Mandatory = $true)][string]$LogDir,
    [Parameter(Mandatory = $true)][string]$RelayUser
  )

  $administrators = Get-WellKnownSid -Type BuiltinAdministratorsSid
  $system = Get-WellKnownSid -Type LocalSystemSid
  $users = Get-WellKnownSid -Type BuiltinUsersSid
  $relayUserSid = Get-WindowsAccountSid -AccountName $RelayUser
  $trustedWriters = @($administrators.Value, $system.Value)

  # Script directory: only administrators and SYSTEM can change the relay script that the scheduled
  # task executes. Everyone else can read it.
  $scriptDirSecurity = New-ProtectedDirectorySecurity -FullControlSids @($administrators, $system) -ReadSids @($users)
  Initialize-SecureDirectory -Path $ProgramDataDir -Security $scriptDirSecurity -TrustedWriterSids $trustedWriters

  # Log directory: the relay runs without elevation, so its account may write logs here, but it
  # cannot touch the script directory.
  $logDirSecurity = New-ProtectedDirectorySecurity -FullControlSids @($administrators, $system) -ModifySids @($relayUserSid)
  Initialize-SecureDirectory -Path $LogDir -Security $logDirSecurity -TrustedWriterSids @($trustedWriters + $relayUserSid.Value)
}

function Write-SecureRelayScript {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string]$Content
  )

  [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
  $administrators = Get-WellKnownSid -Type BuiltinAdministratorsSid
  $system = Get-WellKnownSid -Type LocalSystemSid
  $findings = @(Get-InsecureAclFindings -Path $Path -TrustedWriterSids @($administrators.Value, $system.Value))
  if ($findings.Count -gt 0) {
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    throw ("The relay script was written with unsafe permissions and has been removed. " + ($findings -join " "))
  }
}

function Get-WslConfigContent {
  param(
    [Parameter(Mandatory = $true)][string]$MemoryLimit,
    [Parameter(Mandatory = $true)][int]$VmIdleTimeoutMs
  )

  return @(
    "[wsl2]",
    "memory=$MemoryLimit",
    "networkingMode=nat",
    "localhostForwarding=true",
    "firewall=true",
    "vmIdleTimeout=$VmIdleTimeoutMs",
    "",
    "[experimental]",
    "autoMemoryReclaim=dropCache"
  )
}

function Get-FirewallRuleDisplayName {
  param([Parameter(Mandatory = $true)][int]$Port)

  return "WSL SSH LAN $Port"
}

function Set-ManagedFirewallRule {
  [CmdletBinding(SupportsShouldProcess = $true)]
  param(
    [Parameter(Mandatory = $true)][int]$Port,
    [AllowEmptyString()][string]$LocalAddress = "",
    [AllowEmptyCollection()][string[]]$RemoteAddresses = @()
  )

  $displayName = Get-FirewallRuleDisplayName -Port $Port
  if ($PSCmdlet.ShouldProcess($displayName, "Replace Windows Firewall inbound allow rule")) {
    Get-NetFirewallRule -DisplayName $displayName -ErrorAction SilentlyContinue | Remove-NetFirewallRule

    $ruleParams = @{
      DisplayName = $displayName
      Description = "Managed by wsl-lan-ssh setup-ubuntu-ssh.ps1. Allows LAN clients to reach the WSL SSH relay."
      Direction = "Inbound"
      Action = "Allow"
      Profile = @("Domain", "Private")
      Protocol = "TCP"
      LocalPort = $Port
      RemoteAddress = if (@($RemoteAddresses).Count -gt 0) { $RemoteAddresses } else { "LocalSubnet" }
    }
    if (-not [string]::IsNullOrWhiteSpace($LocalAddress)) {
      $ruleParams.LocalAddress = $LocalAddress
    }
    New-NetFirewallRule @ruleParams | Out-Null
  }
}

function Get-RunningWslDistros {
  try {
    $output = Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--list", "--running", "--quiet") -Description "List running WSL distributions"
  } catch {
    # wsl.exe exits non-zero when nothing is running.
    return @()
  }

  return @($output | ForEach-Object { if ($_) { $_.Trim() } } | Where-Object { $_ })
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

  # Older versions of this kit forwarded the SSH port to WSL with portproxy. Only entries that
  # forward the managed port to the same port are removed; unrelated forwards are reported.
  foreach ($entry in @(Get-PortProxyEntries | Where-Object { $_.ListenPort -eq $ListenPort })) {
    if ($entry.ConnectPort -ne $ListenPort) {
      Write-Warning "Leaving portproxy $($entry.ListenAddress):$ListenPort -> $($entry.ConnectAddress):$($entry.ConnectPort) in place because it was not created by this kit. It will conflict with the relay; remove it with netsh if it is no longer needed."
      continue
    }
    if ($PSCmdlet.ShouldProcess("$($entry.ListenAddress):$ListenPort -> $($entry.ConnectAddress):$($entry.ConnectPort)", "Delete portproxy")) {
      Invoke-NativeCommand -FilePath "netsh.exe" -Arguments @("interface", "portproxy", "delete", "v4tov4", "listenaddress=$($entry.ListenAddress)", "listenport=$ListenPort") -Description "Delete portproxy $($entry.ListenAddress):$ListenPort" | Out-Null
    }
  }
}

function Get-RelayScriptContent {
  param(
    [Parameter(Mandatory = $true)][string]$TypeDefinitionTemplatePath,
    [Parameter(Mandatory = $true)][string]$PowerShellScriptTemplatePath,
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][int]$Port,
    [Parameter(Mandatory = $true)][int]$IdleShutdownSeconds,
    [Parameter(Mandatory = $true)][AllowEmptyString()][string]$BindAddress,
    [Parameter(Mandatory = $true)][string]$PreferredListenAddress,
    [Parameter(Mandatory = $true)][string]$PreferredInterfaceAlias,
    [Parameter(Mandatory = $true)][string]$LogPath,
    [Parameter(Mandatory = $true)][int]$MaxConnections,
    [Parameter(Mandatory = $true)][int]$MaxConnectionsPerIp,
    [Parameter(Mandatory = $true)][int]$NewConnectionsPerIpPerMinute,
    [AllowEmptyCollection()][string[]]$AllowedRemoteCidrs = @()
  )

  $typeDefinitionSource = Read-TextFileIfPresent -Path $TypeDefinitionTemplatePath
  if ($null -eq $typeDefinitionSource) {
    throw "Relay C# type definition template is missing: $TypeDefinitionTemplatePath"
  }

  $relayScriptSource = Read-TextFileIfPresent -Path $PowerShellScriptTemplatePath
  if ($null -eq $relayScriptSource) {
    throw "Relay PowerShell script template is missing: $PowerShellScriptTemplatePath"
  }

  # The C# source is embedded in a single-quoted here-string, which ends at the first line that
  # starts with '@. Such a line would let template content escape into PowerShell code.
  if ($typeDefinitionSource -match "(?m)^'@") {
    throw "Relay C# template must not contain a line starting with '@."
  }
  if ($typeDefinitionSource -match "__[A-Z_]+__") {
    throw "Relay C# template must not contain render tokens; settings are passed through WslSshRelayOptions."
  }

  if (-not [string]::IsNullOrEmpty($BindAddress)) {
    $parsedBindAddress = $null
    if (-not [System.Net.IPAddress]::TryParse($BindAddress, [ref]$parsedBindAddress) -or $parsedBindAddress.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
      throw "Relay bind address '$BindAddress' is not an IPv4 address."
    }
  }
  foreach ($cidr in $AllowedRemoteCidrs) {
    if (-not (Test-Ipv4CidrText -Text $cidr)) {
      throw "Relay allowed remote CIDR '$cidr' is invalid."
    }
  }

  $cidrLiterals = @($AllowedRemoteCidrs | ForEach-Object { ConvertTo-PowerShellStringLiteral -Text $_ })
  $tokens = [ordered]@{
    "__DISTRO__" = ConvertTo-PowerShellStringLiteral -Text $DistroName
    "__PORT__" = $Port.ToString([System.Globalization.CultureInfo]::InvariantCulture)
    "__IDLE_TIMEOUT__" = $IdleShutdownSeconds.ToString([System.Globalization.CultureInfo]::InvariantCulture)
    "__BIND_ADDRESS__" = ConvertTo-PowerShellStringLiteral -Text $BindAddress
    "__PREFERRED_ADDRESS__" = ConvertTo-PowerShellStringLiteral -Text $PreferredListenAddress
    "__PREFERRED_ALIAS__" = ConvertTo-PowerShellStringLiteral -Text $PreferredInterfaceAlias
    "__LOG_PATH__" = ConvertTo-PowerShellStringLiteral -Text $LogPath
    "__MAX_CONNECTIONS__" = $MaxConnections.ToString([System.Globalization.CultureInfo]::InvariantCulture)
    "__MAX_CONNECTIONS_PER_IP__" = $MaxConnectionsPerIp.ToString([System.Globalization.CultureInfo]::InvariantCulture)
    "__NEW_CONNECTIONS_PER_IP_PER_MINUTE__" = $NewConnectionsPerIpPerMinute.ToString([System.Globalization.CultureInfo]::InvariantCulture)
    "__ALLOWED_REMOTE_CIDRS__" = ($cidrLiterals -join ", ")
  }

  # Values are substituted first and the C# source last, so nothing inside the C# source is ever
  # treated as a token.
  $rendered = $relayScriptSource
  foreach ($token in $tokens.Keys) {
    $rendered = $rendered.Replace($token, $tokens[$token])
  }

  return $rendered.Replace("__TYPE_DEFINITION__", $typeDefinitionSource.TrimEnd("`r", "`n"))
}

function Restore-PartialSetup {
  param(
    [Parameter(Mandatory = $true)][bool]$RelayTaskCreated,
    [Parameter(Mandatory = $true)][bool]$ProgramDataScriptCreated,
    [Parameter(Mandatory = $true)][bool]$WslConfigCreated,
    [Parameter(Mandatory = $true)][bool]$ManagedFirewallRuleChanged,
    [Parameter(Mandatory = $true)][bool]$WslInstalledBySetup,
    [Parameter(Mandatory = $true)][bool]$SshdStateChanged,
    [Parameter(Mandatory = $true)][bool]$FirewallRulesChanged,
    [Parameter(Mandatory = $true)][bool]$SshdServiceExists,
    [AllowNull()]$SshdStartupType,
    [Parameter(Mandatory = $true)][bool]$SshdWasRunning,
    [AllowNull()]$PreviewRuleEnabled,
    [AllowNull()]$StableRuleEnabled,
    [Parameter(Mandatory = $true)][string]$DistroName,
    [Parameter(Mandatory = $true)][string]$ProgramDataScriptPath,
    [Parameter(Mandatory = $true)][string]$WslConfigPath,
    [Parameter(Mandatory = $true)][bool]$WslConfigHadExistingFile,
    [AllowNull()][string]$WslConfigBackupContent,
    [Parameter(Mandatory = $true)][int]$SshPort,
    [Parameter(Mandatory = $true)][string]$RelayTaskName
  )

  if ($RelayTaskCreated -and (Get-ScheduledTask -TaskName $RelayTaskName -ErrorAction SilentlyContinue)) {
    Stop-ScheduledTask -TaskName $RelayTaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $RelayTaskName -Confirm:$false -ErrorAction SilentlyContinue
  }
  Stop-RelayProcesses -ScriptPath $ProgramDataScriptPath

  if ($ProgramDataScriptCreated -and (Test-Path -LiteralPath $ProgramDataScriptPath)) {
    Remove-Item -LiteralPath $ProgramDataScriptPath -Force -ErrorAction SilentlyContinue
  }

  if ($WslConfigCreated) {
    if ($WslConfigHadExistingFile) {
      Write-Utf8TextFile -Path $WslConfigPath -Text $WslConfigBackupContent
    } elseif (Test-Path -LiteralPath $WslConfigPath) {
      Remove-Item -LiteralPath $WslConfigPath -Force -ErrorAction SilentlyContinue
    }
  }

  if ($WslInstalledBySetup -and (Test-DistroPresent -DistroName $DistroName)) {
    Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--terminate", $DistroName) -Description "Terminate WSL distro"
    Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--unregister", $DistroName) -Description "Unregister WSL distro"
  }

  if ($ManagedFirewallRuleChanged) {
    Get-NetFirewallRule -DisplayName (Get-FirewallRuleDisplayName -Port $SshPort) -ErrorAction SilentlyContinue | Remove-NetFirewallRule
  }

  if ($SshdStateChanged -and $SshdServiceExists) {
    if ($SshdStartupType) {
      Set-Service sshd -StartupType $SshdStartupType -ErrorAction SilentlyContinue
    }

    if ($SshdWasRunning) {
      Start-Service sshd -ErrorAction SilentlyContinue
    }
  }

  if ($FirewallRulesChanged) {
    if ($null -ne $PreviewRuleEnabled) {
      if ($PreviewRuleEnabled -eq "True") {
        Enable-NetFirewallRule -DisplayName "OpenSSH SSH Server Preview (sshd)" -ErrorAction SilentlyContinue | Out-Null
      } else {
        Disable-NetFirewallRule -DisplayName "OpenSSH SSH Server Preview (sshd)" -ErrorAction SilentlyContinue | Out-Null
      }
    }

    if ($null -ne $StableRuleEnabled) {
      if ($StableRuleEnabled -eq "True") {
        Enable-NetFirewallRule -DisplayName "OpenSSH SSH Server (sshd)" -ErrorAction SilentlyContinue | Out-Null
      } else {
        Disable-NetFirewallRule -DisplayName "OpenSSH SSH Server (sshd)" -ErrorAction SilentlyContinue | Out-Null
      }
    }
  }
}

if (-not (Test-IsAdministrator)) {
  throw "Run this script from an elevated PowerShell session."
}

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$manifestPath = Join-Path $scriptRoot "manifest.json"
$manifest = Read-JsonFile -Path $manifestPath
Assert-ManifestValues -Manifest $manifest -ScriptRoot $scriptRoot -ProgramDataRoot $env:ProgramData
$setupDefaultsPath = Join-Path $scriptRoot $manifest.setupDefaultsPath
$linuxSecurityProfilePath = Join-Path $scriptRoot $manifest.linuxSecurityProfilePath
$linuxPackageInstallTemplatePath = Join-Path $scriptRoot $manifest.linuxPackageInstallTemplatePath
$relayTypeDefinitionTemplatePath = Join-Path $scriptRoot $manifest.relayTypeDefinitionTemplatePath
$relayPowerShellScriptTemplatePath = Join-Path $scriptRoot $manifest.relayPowerShellScriptTemplatePath
if (-not (Test-Path -LiteralPath $setupDefaultsPath)) {
  throw "Setup defaults file is missing: $setupDefaultsPath"
}
if (-not (Test-Path -LiteralPath $linuxSecurityProfilePath)) {
  throw "Linux security profile file is missing: $linuxSecurityProfilePath"
}
if (-not (Test-Path -LiteralPath $linuxPackageInstallTemplatePath)) {
  throw "Linux package install template file is missing: $linuxPackageInstallTemplatePath"
}
if (-not (Test-Path -LiteralPath $relayTypeDefinitionTemplatePath)) {
  throw "Relay C# type definition template file is missing: $relayTypeDefinitionTemplatePath"
}
if (-not (Test-Path -LiteralPath $relayPowerShellScriptTemplatePath)) {
  throw "Relay PowerShell script template file is missing: $relayPowerShellScriptTemplatePath"
}

$setupDefaults = Read-JsonFile -Path $setupDefaultsPath
$linuxSecurityProfile = Read-JsonFile -Path $linuxSecurityProfilePath
if (-not ($setupDefaults.PSObject.Properties.Name -contains "defaultLinuxUser") -or [string]::IsNullOrWhiteSpace($setupDefaults.defaultLinuxUser)) {
  throw "Setup defaults file is missing 'defaultLinuxUser'."
}
if (-not ($linuxSecurityProfile.PSObject.Properties.Name -contains "wslConfTemplateLines") -or -not $linuxSecurityProfile.wslConfTemplateLines) {
  throw "Linux security profile is missing 'wslConfTemplateLines'."
}
if (-not ($linuxSecurityProfile.PSObject.Properties.Name -contains "sshdTemplateLines") -or -not $linuxSecurityProfile.sshdTemplateLines) {
  throw "Linux security profile is missing 'sshdTemplateLines'."
}
if (-not ($manifest.PSObject.Properties.Name -contains "linuxBootstrapPackages") -or -not $manifest.linuxBootstrapPackages) {
  throw "manifest.json is missing 'linuxBootstrapPackages'."
}
$defaultLinuxUser = [string]$setupDefaults.defaultLinuxUser
if (-not (Test-LinuxUserName -Name $defaultLinuxUser)) {
  throw "setup-defaults.json defaultLinuxUser must match [a-z_][a-z0-9_-]{0,31}."
}
$linuxBootstrapPackages = [string[]]$manifest.linuxBootstrapPackages
$authorizedKeyLines = $null
if ($PSBoundParameters.ContainsKey("AuthorizedKeysPath")) {
  # Validate the key file before anything on the system is changed.
  $authorizedKeyLines = @(Get-AuthorizedKeyLines -Path $AuthorizedKeysPath)
}

$stateDir = Join-Path $scriptRoot "state"
$statePath = Join-Path $stateDir "setup-state.json"
$programDataScriptPath = [System.IO.Path]::GetFullPath($manifest.programDataScriptPath)
$programDataDir = Split-Path -Parent $programDataScriptPath
$relayLogDir = Join-Path $programDataDir "logs"
$relayLogPath = Join-Path $relayLogDir "WslSshRelay.log"
$relayAllowedRemoteCidrs = [string[]]@($manifest.relayAllowedRemoteCidrs | Where-Object { $_ })
# The relay binds to one address only when the user pinned it with -ListenAddress. Otherwise it
# listens on all IPv4 interfaces and the firewall rule limits access to the local subnet, so a DHCP
# address change does not break the relay.
$pinListenAddress = $PSBoundParameters.ContainsKey("ListenAddress") -and -not [string]::IsNullOrWhiteSpace($ListenAddress)
$linuxSetupConfigPath = $manifest.linuxSetupConfigPath
$legacyProgramDataScriptPath = Join-Path $programDataDir "Update-WslSshLan.ps1"
$wslConfigPath = Join-Path $env:USERPROFILE ".wslconfig"
$wslConfigHadExistingFile = Test-Path -LiteralPath $wslConfigPath
$wslConfigBackupContent = Read-TextFileIfPresent -Path $wslConfigPath

$savedConsoleInputMode = Disable-ConsoleQuickEdit
# The rest of the main flow sits inside this try (not re-indented) so that the finally at the end of
# the file restores the console mode on every exit path, including the early returns and errors.
try {

Write-SetupStatus -Step 1 -Message "Checking Windows prerequisites and WSL features."
$rebootNeeded = Enable-WslFeaturesIfNeeded
$currentUser = $null
$wslInstalledBySetup = $false
$wslConfigCreated = $false
$managedFirewallRuleChanged = $false
$programDataScriptCreated = $false
$relayTaskCreated = $false
$sshdStateChanged = $false
$firewallRulesChanged = $false
$sshdServiceExists = $false
$sshdStartupType = $null
$sshdWasRunning = $false
$previewRuleEnabled = $null
$stableRuleEnabled = $null
$distroAlreadyExists = $false

if (-not $rebootNeeded) {
  if (Test-DistroPresent -DistroName $manifest.distroName) {
    try {
      Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--distribution", $manifest.distroName, "--cd", "/", "--exec", "/bin/true") -Description "Probe WSL distro '$($manifest.distroName)'"
      $distroAlreadyExists = $true
    } catch {
      Write-Verbose "Registered WSL distro '$($manifest.distroName)' is not currently usable."
      $distroAlreadyExists = $false
    }
  }
}

if (Test-TaskPresent -TaskName $manifest.relayTaskName) {
  Stop-ScheduledTask -TaskName $manifest.relayTaskName -ErrorAction SilentlyContinue
  Unregister-ScheduledTask -TaskName $manifest.relayTaskName -Confirm:$false
}
Stop-RelayProcesses -ScriptPath $programDataScriptPath

if (Test-Path -LiteralPath $programDataScriptPath) {
  Remove-Item -LiteralPath $programDataScriptPath -Force
}

if ($legacyProgramDataScriptPath -ne $programDataScriptPath -and (Test-Path -LiteralPath $legacyProgramDataScriptPath)) {
  Remove-Item -LiteralPath $legacyProgramDataScriptPath -Force
}

if ([string]::IsNullOrWhiteSpace($ListenAddress)) {
  $candidates = @(Get-TrustedLanCandidate)
  if ($candidates.Count -lt 1) {
    throw (Get-TrustedLanFailureMessage -Configurations @(Get-NetIPConfiguration))
  }
  if ($candidates.Count -gt 1) {
    $details = $candidates | ForEach-Object { "$($_.InterfaceAlias): $($_.IPAddress)" }
    Write-Output "Multiple trusted LAN IPv4s detected. Using the first one as the preferred address: $($details -join '; ')"
  }
  $listenConfig = $candidates | Sort-Object -Property InterfaceIndex | Select-Object -First 1
} else {
  $matchedCandidate = Get-TrustedLanCandidate | Where-Object { $_.IPAddress -eq $ListenAddress } | Select-Object -First 1
  if (-not $matchedCandidate) {
    throw (Get-TrustedLanFailureMessage -Configurations @(Get-NetIPConfiguration) -ListenAddress $ListenAddress)
  }
  $listenConfig = $matchedCandidate
}

$ListenAddress = $listenConfig.IPAddress
$ListenInterfaceAlias = $listenConfig.InterfaceAlias
$relayBindAddress = if ($pinListenAddress) { $ListenAddress } else { "" }

Write-SetupStatus -Step 2 -Message "Selecting the Windows LAN address and preparing local state."
New-Item -ItemType Directory -Path $stateDir -Force | Out-Null

if ($rebootNeeded) {
  # The relay script and task are only created on the post-reboot run.
  [System.IO.File]::WriteAllLines($wslConfigPath, [string[]](Get-WslConfigContent -MemoryLimit $manifest.wslMemoryLimit -VmIdleTimeoutMs $manifest.vmIdleTimeoutMs), [System.Text.UTF8Encoding]::new($false))

  $state = [ordered]@{
    listenAddress = $ListenAddress
    listenInterfaceAlias = $ListenInterfaceAlias
    distroName = $manifest.distroName
    relayTaskName = $manifest.relayTaskName
    programDataScriptPath = $programDataScriptPath
    programDataScriptCreated = $false
    wslConfigCreated = $true
    wslConfigHadExistingFile = $wslConfigHadExistingFile
    wslConfigBackupContent = $wslConfigBackupContent
    linuxSetupConfigPath = $linuxSetupConfigPath
    setupTimeUtc = (Get-Date).ToUniversalTime().ToString("o")
    pendingFeatureReboot = $true
  }
  Write-JsonFile -Path $statePath -Object $state

  Complete-SetupStatus -Message "WSL features were enabled. Reboot Windows, then rerun this script to finish installing the distro and starting the relay."
  return
}

Write-SetupStatus -Step 3 -Message "Installing or repairing the managed Ubuntu WSL distro."
$wslInstallResult = Install-WslUbuntuDistro -DistroName $manifest.distroName
$wslInstalledBySetup = $wslInstallResult.InstalledNow
if ($wslInstallResult.NeedsReboot) {
  Complete-SetupStatus -Message "Ubuntu was staged by WSL. Reboot Windows, then rerun this script to finish bootstrapping the distro."
  return
}

try {
  if ($distroAlreadyExists) {
    Write-Output "Existing WSL distro '$($manifest.distroName)' detected. Repairing in place."
  }
  Write-SetupStatus -Step 4 -Message "Loading Linux user metadata and resolving password setup behavior."
  $setupProfileParams = @{
    DistroName = $manifest.distroName
    Path = $linuxSetupConfigPath
    DefaultLinuxUser = $defaultLinuxUser
    ResetLinuxPassword = $ResetLinuxPassword
  }
  if ($PSBoundParameters.ContainsKey("LinuxPassword")) {
    $setupProfileParams.LinuxPassword = $LinuxPassword
  }
  $setupCredentials = Read-OrCreate-SetupProfile @setupProfileParams
  $linuxUser = $setupCredentials.LinuxUser

  if ($setupCredentials.Created) {
    Write-Output "Created Linux setup metadata at $linuxSetupConfigPath."
  }
  if ($setupCredentials.Updated) {
    Write-Output "Updated Linux setup metadata at $linuxSetupConfigPath."
  }
  if ($setupCredentials.PasswordActionMessage) {
    Write-Output $setupCredentials.PasswordActionMessage
  }
  if ($setupCredentials.PromptedForPassword) {
    Write-Output "Captured a Linux password interactively for user '$linuxUser'."
  }

  Write-SetupStatus -Step 5 -Message "Creating or refreshing the Linux user account."
  $setLinuxUserParams = @{
    DistroName = $manifest.distroName
    LinuxUser = $linuxUser
  }
  if ($null -ne $setupCredentials.PasswordSecure) {
    $setLinuxUserParams.PasswordSecure = $setupCredentials.PasswordSecure
  }
  Set-LinuxUserConfigured @setLinuxUserParams
  Write-SetupStatus -Step 6 -Message "Installing required Ubuntu packages and writing Linux-side WSL and SSH configuration."
  Install-LinuxBootstrapPackages -DistroName $manifest.distroName -TemplatePath $linuxPackageInstallTemplatePath -RequiredBasePackages @("apt") -BootstrapPackages $linuxBootstrapPackages

  if ($null -ne $authorizedKeyLines) {
    Set-LinuxAuthorizedKeys -DistroName $manifest.distroName -LinuxUser $linuxUser -KeyLines $authorizedKeyLines
    Write-Output "Installed $($authorizedKeyLines.Count) SSH public key(s) for '$linuxUser'."
  }
  $authorizedKeysPresent = Test-LinuxAuthorizedKeysPresent -DistroName $manifest.distroName -LinuxUser $linuxUser
  # Key-first policy: password login is only enabled when no key is installed yet, or when the
  # user explicitly opts in.
  $passwordAuthenticationEnabled = [bool]$AllowPasswordAuth -or -not $authorizedKeysPresent
  Initialize-LinuxBootstrapConfiguration -DistroName $manifest.distroName -LinuxUser $linuxUser -SshPort $manifest.sshPort -SecurityProfile $linuxSecurityProfile -PasswordAuthentication $passwordAuthenticationEnabled
  # Restart only the managed distro so /etc/wsl.conf applies; other distros keep running.
  Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--terminate", $manifest.distroName) -Description "Apply Linux bootstrap configuration" | Out-Null

  Write-SetupStatus -Step 7 -Message "Disabling conflicting Windows SSH settings and cleaning old relay state."
  $sshdService = Get-Service sshd -ErrorAction SilentlyContinue
  $sshdServiceExists = $null -ne $sshdService
  if ($sshdServiceExists) {
    $sshdStartupType = $sshdService.StartType.ToString()
    $sshdWasRunning = $sshdService.Status -eq "Running"
    Stop-Service sshd -ErrorAction SilentlyContinue
    Set-Service sshd -StartupType Disabled -ErrorAction SilentlyContinue
    $sshdStateChanged = $true
  }

  $previewRule = Get-NetFirewallRule -DisplayName "OpenSSH SSH Server Preview (sshd)" -ErrorAction SilentlyContinue | Select-Object -First 1
  $stableRule = Get-NetFirewallRule -DisplayName "OpenSSH SSH Server (sshd)" -ErrorAction SilentlyContinue | Select-Object -First 1
  $previewRuleEnabled = if ($previewRule) { $previewRule.Enabled.ToString() } else { $null }
  $stableRuleEnabled = if ($stableRule) { $stableRule.Enabled.ToString() } else { $null }
  if ($previewRule) {
    Disable-NetFirewallRule -DisplayName "OpenSSH SSH Server Preview (sshd)" | Out-Null
    $firewallRulesChanged = $true
  }
  if ($stableRule) {
    Disable-NetFirewallRule -DisplayName "OpenSSH SSH Server (sshd)" | Out-Null
    $firewallRulesChanged = $true
  }

  Remove-PortProxyForPort -ListenPort $manifest.sshPort
  Write-SetupStatus -Step 8 -Message "Rendering the relay script, writing .wslconfig, and updating the firewall rule."
  $currentUser = Get-CurrentWindowsUser
  Initialize-RelayDirectories -ProgramDataDir $programDataDir -LogDir $relayLogDir -RelayUser $currentUser
  $relayScriptParams = @{
    TypeDefinitionTemplatePath = $relayTypeDefinitionTemplatePath
    PowerShellScriptTemplatePath = $relayPowerShellScriptTemplatePath
    DistroName = $manifest.distroName
    Port = $manifest.sshPort
    IdleShutdownSeconds = $manifest.relayIdleShutdownSeconds
    BindAddress = $relayBindAddress
    PreferredListenAddress = $ListenAddress
    PreferredInterfaceAlias = $ListenInterfaceAlias
    LogPath = $relayLogPath
    MaxConnections = $manifest.relayMaxConnections
    MaxConnectionsPerIp = $manifest.relayMaxConnectionsPerIp
    NewConnectionsPerIpPerMinute = $manifest.relayNewConnectionsPerIpPerMinute
    AllowedRemoteCidrs = $relayAllowedRemoteCidrs
  }
  $relayScript = Get-RelayScriptContent @relayScriptParams
  Write-SecureRelayScript -Path $programDataScriptPath -Content $relayScript
  $programDataScriptCreated = $true

  $newWslConfigLines = [string[]](Get-WslConfigContent -MemoryLimit $manifest.wslMemoryLimit -VmIdleTimeoutMs $manifest.vmIdleTimeoutMs)
  $wslConfigChanged = (Read-TextFileIfPresent -Path $wslConfigPath) -ne (($newWslConfigLines -join "`r`n") + "`r`n")
  [System.IO.File]::WriteAllLines($wslConfigPath, $newWslConfigLines, [System.Text.UTF8Encoding]::new($false))
  $wslConfigCreated = $true
  $firewallLocalAddress = if ($pinListenAddress) { $ListenAddress } else { "" }
  Set-ManagedFirewallRule -Port $manifest.sshPort -LocalAddress $firewallLocalAddress -RemoteAddresses $relayAllowedRemoteCidrs
  $managedFirewallRuleChanged = $true

  if ($wslConfigChanged) {
    # .wslconfig only takes effect after the whole WSL VM restarts. Do that only when no other
    # distro would be interrupted.
    $otherRunningDistros = @(Get-RunningWslDistros | Where-Object { $_ -ne $manifest.distroName })
    if ($otherRunningDistros.Count -eq 0) {
      Invoke-NativeCommand -FilePath "wsl.exe" -Arguments @("--shutdown") -Description "Restart WSL to apply .wslconfig" | Out-Null
    } else {
      Write-Warning "$wslConfigPath changed, but other WSL distros are running ($($otherRunningDistros -join ', ')). Run 'wsl --shutdown' when convenient to apply it."
    }
  }

  Write-SetupStatus -Step 9 -Message "Registering and starting the Windows relay task."
  $relayAction = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$programDataScriptPath`""
  $relayBootTrigger = New-ScheduledTaskTrigger -AtStartup
  $relayBootTrigger.Delay = "PT20S"
  $relayLogonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
  $relayLogonTrigger.Delay = "PT20S"
  # Limited by default: the relay only needs a port above 1024 and wsl.exe, neither of which
  # requires elevation, so a compromise of the relay does not yield administrator rights.
  $relayPrincipal = New-ScheduledTaskPrincipal -UserId $currentUser -LogonType S4U -RunLevel $manifest.relayRunLevel
  $relaySettings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
  Register-ScheduledTask -TaskName $manifest.relayTaskName -Action $relayAction -Trigger @($relayBootTrigger, $relayLogonTrigger) -Principal $relayPrincipal -Settings $relaySettings -Force | Out-Null
  $relayTaskCreated = $true

  # Start through the task so the relay always runs with the task's account and run level, never
  # inheriting this elevated setup session.
  Start-ScheduledTask -TaskName $manifest.relayTaskName

  $state = [ordered]@{
    windowsUser = $currentUser
    listenAddress = $ListenAddress
    listenInterfaceAlias = $ListenInterfaceAlias
    distroName = $manifest.distroName
    wslInstalledBySetup = $wslInstalledBySetup
    linuxUser = $linuxUser
    relayTaskName = $manifest.relayTaskName
    relayRunLevel = $manifest.relayRunLevel
    relayBindAddress = $relayBindAddress
    programDataScriptPath = $programDataScriptPath
    relayLogPath = $relayLogPath
    linuxSetupConfigPath = $linuxSetupConfigPath
    sshPasswordAuthentication = $passwordAuthenticationEnabled
    wslConfigCreated = $true
    wslConfigHadExistingFile = $wslConfigHadExistingFile
    wslConfigBackupContent = $wslConfigBackupContent
    setupTimeUtc = (Get-Date).ToUniversalTime().ToString("o")
    windowsSshd = [ordered]@{
      serviceExists = $sshdServiceExists
      startupType = $sshdStartupType
      wasRunning = $sshdWasRunning
      previewRuleEnabled = $previewRuleEnabled
      stableRuleEnabled = $stableRuleEnabled
    }
  }
  Write-JsonFile -Path $statePath -Object $state

  Complete-SetupStatus -Message "Setup complete."
  Write-Output "ListenAddress: $ListenAddress"
  Write-Output "ListenInterfaceAlias: $ListenInterfaceAlias"
  Write-Output "Distro: $($manifest.distroName)"
  Write-Output "Relay log: $relayLogPath"
  Write-Output "SSH: ssh -p $($manifest.sshPort) $linuxUser@$ListenAddress"
  if ($passwordAuthenticationEnabled) {
    if ($authorizedKeysPresent) {
      Write-Warning "SSH password login is enabled because -AllowPasswordAuth was passed. Key-only login is safer on a shared LAN."
    } else {
      Write-Warning "SSH password login is enabled because no public key is installed for '$linuxUser'. Rerun with -AuthorizedKeysPath <your .pub file> to switch to key-only login."
    }
  } else {
    Write-Output "SSH password login is disabled; only the installed public keys can log in."
  }
}
catch {
  Write-Progress -Activity "Setting up WSL Ubuntu SSH" -Status "Setup failed." -Completed
  try {
    Restore-PartialSetup `
      -RelayTaskCreated $relayTaskCreated `
      -ProgramDataScriptCreated $programDataScriptCreated `
      -WslConfigCreated $wslConfigCreated `
      -ManagedFirewallRuleChanged $managedFirewallRuleChanged `
      -WslInstalledBySetup $wslInstalledBySetup `
      -SshdStateChanged $sshdStateChanged `
      -FirewallRulesChanged $firewallRulesChanged `
      -SshdServiceExists $sshdServiceExists `
      -SshdStartupType $sshdStartupType `
      -SshdWasRunning $sshdWasRunning `
      -PreviewRuleEnabled $previewRuleEnabled `
      -StableRuleEnabled $stableRuleEnabled `
      -DistroName $manifest.distroName `
      -ProgramDataScriptPath $programDataScriptPath `
      -WslConfigPath $wslConfigPath `
      -WslConfigHadExistingFile $wslConfigHadExistingFile `
      -WslConfigBackupContent $wslConfigBackupContent `
      -SshPort $manifest.sshPort `
      -RelayTaskName $manifest.relayTaskName
  } catch {
    Write-Warning "Rollback encountered an issue: $($_.Exception.Message)"
  }
  throw
}

} finally {
  Restore-ConsoleInputMode -Mode $savedConsoleInputMode
}
