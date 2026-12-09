# Shared helpers for validate-repository.ps1 and the Pester tests.
#
# The setup and uninstall scripts run their main logic at the top level (elevation checks, system
# changes), so tests never execute them directly. Instead their top-level function definitions are
# extracted from the AST and dot-sourced into the test scope:
#
#   . (Get-ScriptFunctionScriptBlock -Path $setupPath)

function Get-ScriptFunctionScriptBlock {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [string[]]$Name
  )

  $tokens = $null
  $errors = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
  if ($errors.Count -gt 0) {
    throw "$Path has parse errors: $($errors[0].Message)"
  }

  $functions = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Parent -is [System.Management.Automation.Language.NamedBlockAst] -and
        $node.Parent.Parent -eq $ast
      }, $false))

  if ($Name) {
    foreach ($requiredName in $Name) {
      if (-not ($functions | Where-Object { $_.Name -eq $requiredName })) {
        throw "Function '$requiredName' was not found in $Path."
      }
    }
    $functions = @($functions | Where-Object { $Name -contains $_.Name })
  }

  return [scriptblock]::Create((($functions | ForEach-Object { $_.Extent.Text }) -join [Environment]::NewLine))
}

function Get-RepositoryRoot {
  return (Split-Path -Parent $PSScriptRoot)
}
