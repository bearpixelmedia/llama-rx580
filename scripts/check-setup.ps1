#!/usr/bin/env pwsh
# Check that the setup script parses, and that every -Flag it documents -- in
# README.md and in its own .EXAMPLE blocks -- is a declared parameter.
#
# Run by .github/workflows/check-examples.yml and by .githooks/pre-push. Sticks
# to what Windows PowerShell 5.1 and PowerShell 7 both support.

param(
    [string] $ScriptPath,
    [string] $ReadmePath
)

$ErrorActionPreference = 'Stop'

if (-not $ScriptPath) { $ScriptPath = Join-Path $PSScriptRoot 'llama-rx580.ps1' }
if (-not $ReadmePath) { $ReadmePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'README.md' }
$scriptDisplay = 'scripts/' + (Split-Path -Leaf $ScriptPath)
$readmeDisplay = Split-Path -Leaf $ReadmePath

$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Resolve-Path -LiteralPath $ScriptPath).Path, [ref] $tokens, [ref] $errors)
if ($errors.Count -gt 0) {
    foreach ($parseError in $errors) {
        Write-Host ('::error file={0},line={1}::{2}' -f $scriptDisplay, $parseError.Extent.StartLineNumber, $parseError.Message)
    }
    Write-Host ('FAIL {0}: {1} parse error(s)' -f $scriptDisplay, $errors.Count)
    exit 1
}
Write-Host ('ok   {0}: parsed' -f $scriptDisplay)

$declared = @()
if ($null -ne $ast.ParamBlock) {
    $declared = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
}
Write-Host ('     parameters: {0}' -f ($declared -join ', '))

# Every command line the docs show: README lines that name the script, and the
# lines inside each .EXAMPLE block of its comment-based help.
$documented = @()
foreach ($line in Get-Content -LiteralPath $ReadmePath -Encoding UTF8) {
    if ($line -match 'llama-rx580\.ps1') {
        $documented += [pscustomobject]@{ Source = $readmeDisplay; Line = $line }
    }
}

$inExample = $false
foreach ($line in Get-Content -LiteralPath $ScriptPath -Encoding UTF8) {
    if ($line -match '^\s*\.EXAMPLE\b') { $inExample = $true; continue }
    if ($inExample -and $line -match '^\s*\.[A-Za-z]') { $inExample = $false }
    if ($inExample -and $line -match '#>') { $inExample = $false; continue }
    if ($inExample) {
        $documented += [pscustomobject]@{ Source = "$scriptDisplay .EXAMPLE"; Line = $line }
    }
}

if ($documented.Count -eq 0) {
    Write-Host ('FAIL: no documented command lines found in {0} or {1}' -f $readmeDisplay, "$scriptDisplay .EXAMPLE")
    exit 1
}

$unknown = 0
foreach ($entry in $documented) {
    foreach ($match in [regex]::Matches($entry.Line, '(?<![\w-])-([A-Za-z][A-Za-z0-9]*)')) {
        $flag = $match.Groups[1].Value
        if ($declared -notcontains $flag) {
            $unknown++
            Write-Host ('::error file={0}::{1}  documents -{2}, which {3} does not declare' -f $entry.Source, $entry.Line.Trim(), $flag, $scriptDisplay)
        }
    }
}
if ($unknown -gt 0) {
    Write-Host ('FAIL: {0} documented flag(s) are not parameters of {1}' -f $unknown, $scriptDisplay)
    exit 1
}

Write-Host ('ok   {0} and {1} .EXAMPLE: {2} documented line(s), all flags declared' -f $readmeDisplay, $scriptDisplay, $documented.Count)
