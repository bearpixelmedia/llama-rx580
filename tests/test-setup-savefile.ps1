#!/usr/bin/env pwsh
# Behavioural tests for Save-File's failure paths, the ones a re-run relies on:
#   * a partial download is resumed with `-C -`, so the bytes already on disk
#     are kept and only the finished file is left behind;
#   * a download whose SHA-256 does not match is deleted, with its `.part`, so
#     the next run starts over instead of trusting a bad file.
#
# curl is mocked, and the mock appends to `-o` the way `-C -` makes curl do, so
# nothing here touches the network; the partial file, the hashing and the move
# into place are real. Run directly, or through
# `python -m unittest discover -s tests`:
#     pwsh -NoProfile -File tests/test-setup-savefile.ps1

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$repoRoot = Split-Path -Parent $PSScriptRoot
$setupScript = Join-Path (Join-Path $repoRoot 'scripts') 'llama-rx580.ps1'

$script:Cases = 0
$script:Failures = 0

# Dot-source this in a test body. Only the functions Save-File needs are
# loaded, and they are taken from the parsed script, so the code under test is
# the one that ships; the installer's main never runs.
$loadSetup = {
    param([string] $Path)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        $Path, [ref] $tokens, [ref] $errors)
    if ($errors.Count -gt 0) {
        throw ('{0} does not parse: {1}' -f $Path, $errors[0].Message)
    }
    $used = @('Save-File', 'Get-FileSha256')
    $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $used -contains $node.Name
        }, $false) | ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }
}

# For Save-File: the download. The mock appends its chunk to whatever `-o`
# already holds, which is what `curl -C -` does with the partial, and records
# the arguments so the resume flag can be checked. The notes are real enough to
# say which step was reached.
$saveMocks = {
    param([byte[]] $Chunk)

    $script:Chunk = $Chunk
    $script:CurlCalls = @()
    $script:Notes = @()

    function Write-Note { param([string] $Message) $script:Notes += $Message }

    function Invoke-Curl {
        param([string[]] $Arguments)
        $script:CurlCalls += ,@($Arguments)
        $target = $Arguments[[Array]::IndexOf($Arguments, '-o') + 1]
        $existing = [byte[]] @()
        if (Test-Path -LiteralPath $target) {
            $existing = [IO.File]::ReadAllBytes($target)
        }
        [IO.File]::WriteAllBytes($target, [byte[]] @($existing + $script:Chunk))
    }
}

function Test-Case {
    param([string] $Name, [scriptblock] $Body)
    $script:Cases++
    try {
        & $Body
        Write-Host ('ok   {0}' -f $Name)
    } catch {
        $script:Failures++
        Write-Host ('FAIL {0}: {1}' -f $Name, $_.Exception.Message)
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string] $What)
    if ($Expected -ne $Actual) {
        throw ('{0}: expected [{1}], got [{2}]' -f $What, $Expected, $Actual)
    }
}

function Assert-Match {
    param($Value, [string] $Pattern, [string] $What)
    if ([string] $Value -notmatch $Pattern) {
        throw ('{0}: expected [{1}] to match [{2}]' -f $What, $Value, $Pattern)
    }
}

function Assert-True {
    param([bool] $Condition, [string] $What)
    if (-not $Condition) { throw $What }
}

function Assert-Throws {
    param([scriptblock] $Body, [string] $Pattern, [string] $What)
    try {
        & $Body
    } catch {
        if ($_.Exception.Message -notmatch $Pattern) {
            throw ('{0}: unexpected message [{1}]' -f $What, $_.Exception.Message)
        }
        return
    }
    throw ('{0}: nothing was thrown' -f $What)
}

function New-TestRoot {
    $path = Join-Path ([IO.Path]::GetTempPath()) ('llama-rx580-savefile-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    return $path
}

function Remove-TestRoot {
    param([string] $Path)
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
}

function Get-Sha256Hex {
    param([byte[]] $Bytes)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($algorithm.ComputeHash($Bytes)) -replace '-', '').ToLowerInvariant()
    } finally {
        $algorithm.Dispose()
    }
}

Test-Case 'Save-File resumes a partial download and leaves only the finished file' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript
        . $saveMocks -Chunk ([Text.Encoding]::UTF8.GetBytes('bytes'))
        $target = Join-Path $root 'model.gguf'
        [IO.File]::WriteAllBytes($target + '.part', [Text.Encoding]::UTF8.GetBytes('model '))

        Save-File -Uri 'https://example.invalid/m.gguf' -Path $target -ExpectedSize 11

        Assert-Equal 1 $script:CurlCalls.Count 'downloads'
        $arguments = $script:CurlCalls[0]
        Assert-True ($arguments -contains '-C') 'the resume flag was not passed'
        Assert-Equal '-' $arguments[[Array]::IndexOf($arguments, '-C') + 1] 'the resume offset'
        Assert-Match ($script:Notes -join ' ') 'resuming the partial download' 'the resume note'
        Assert-Equal 'model bytes' ([Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($target))) 'the finished file, so the partial was resumed rather than replaced'
        Assert-True (-not (Test-Path -LiteralPath ($target + '.part'))) 'the partial file was left behind'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Save-File deletes the bad file when its SHA-256 does not match' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript
        . $saveMocks -Chunk ([Text.Encoding]::UTF8.GetBytes('abc'))
        $target = Join-Path $root 'model.gguf'
        $expected = Get-Sha256Hex ([Text.Encoding]::UTF8.GetBytes('abd'))

        Assert-Throws -What 'a corrupt download' -Pattern 'SHA-256' -Body {
            Save-File -Uri 'https://example.invalid/m.gguf' -Path $target -ExpectedSize 3 -ExpectedSha256 $expected
        }

        Assert-Match ($script:Notes -join ' ') 'verifying the SHA-256' 'the verify note, so the size check passed first'
        Assert-Equal 1 $script:CurlCalls.Count 'downloads'
        Assert-True (-not (Test-Path -LiteralPath $target)) 'the corrupt download was moved into place'
        Assert-True (-not (Test-Path -LiteralPath ($target + '.part'))) 'the corrupt partial was kept'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Save-File moves a download into place when its SHA-256 matches' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript
        $chunk = [Text.Encoding]::UTF8.GetBytes('model bytes')
        . $saveMocks -Chunk $chunk
        $target = Join-Path $root 'model.gguf'
        $expected = Get-Sha256Hex $chunk

        Save-File -Uri 'https://example.invalid/m.gguf' -Path $target -ExpectedSize $chunk.Length -ExpectedSha256 $expected

        Assert-True (Test-Path -LiteralPath $target) 'the verified download was not moved into place'
        Assert-Equal 'model bytes' ([Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($target))) 'the verified contents'
        Assert-True (-not (Test-Path -LiteralPath ($target + '.part'))) 'the verified partial was left behind'
    } finally { Remove-TestRoot $root }
}

if ($script:Failures -gt 0) {
    Write-Host ('{0} of {1} case(s) failed' -f $script:Failures, $script:Cases)
    exit 1
}

Write-Host ('ok   {0} save-file case(s), all cases passed' -f $script:Cases)
exit 0
