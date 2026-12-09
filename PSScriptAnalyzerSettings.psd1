@{
  Severity = @("Error", "Warning")

  # Every exclusion below is deliberate. Remove an entry if the code it covers goes away.
  ExcludeRules = @(
    # Setup prints progress for a person watching the console; the package-install heartbeat runs
    # inside an event action, where Write-Output would be discarded.
    "PSAvoidUsingWriteHost",
    # Script-internal helpers (Get-RelayProcessIds, Get-AuthorizedKeyLines, ...) are not exported
    # cmdlets; their plural names describe what they return.
    "PSUseSingularNouns",
    # setup-ubuntu-ssh.ps1 is not a -WhatIf-capable script as a whole: helpers such as
    # Set-LinuxAuthorizedKeys run only after the user started an install. uninstall-ubuntu-ssh.ps1,
    # which removes data, does implement ShouldProcess end to end.
    "PSUseShouldProcessForStateChangingFunctions",
    # Pester -TestCases scriptblocks declare parameters (for example Description) that only feed the
    # test name template, which the rule cannot see.
    "PSReviewUnusedParameter"
  )
}
