#!/usr/bin/env pwsh
# Behavioural tests for the download and verify steps of scripts/llama-rx580.ps1.
#
# The installer only runs on the user's PC, so the rules that decide whether a
# download is good are checked here with a fake curl and a temporary root: how a
# release's header block is read, what makes a download complete, and when an
# existing model may be kept instead of fetched again.
#
# The script is parsed and only its function definitions are loaded, so its main
# never runs. That keeps the tests to no install, no network and no server, and
# leaves the installer itself unchanged.
#
# Run directly, or through `python -m unittest discover -s tests`:
#     pwsh -NoProfile -File tests/test-setup-behaviour.ps1

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$repoRoot = Split-Path -Parent $PSScriptRoot
$setupScript = Join-Path (Join-Path $repoRoot 'scripts') 'llama-rx580.ps1'

$script:Cases = 0
$script:Failures = 0

# Dot-source this in a test body: the script's functions land in that scope.
$loadSetup = {
    param([string] $Path, [string] $Root)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        $Path, [ref] $tokens, [ref] $errors)
    if ($errors.Count -gt 0) {
        throw ('{0} does not parse: {1}' -f $Path, $errors[0].Message)
    }
    $definitions = $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
        }, $false)
    foreach ($definition in $definitions) {
        . ([scriptblock]::Create($definition.Extent.Text))
    }

    # The paths and names the script's own top level would set before its main.
    $modelRepo = 'Qwen/Qwen3-8B-GGUF'
    $modelFile = 'Qwen3-8B-Q4_K_M.gguf'
    $rootPath = [IO.Path]::GetFullPath($Root)
    $modelsDir = Join-Path $rootPath 'models'
    $modelPath = Join-Path $modelsDir $modelFile
}

# The steps narrate while they work; the tests keep their own output.
$quiet = {
    function Write-Step { param([string] $Message) }
    function Write-Note { param([string] $Message) }
}

# The same, but Write-Note is recorded instead of dropped, for the cases that
# check which step was reached: the notes say whether a resume was announced
# and whether the size check had passed before the SHA-256 was compared.
$recordNotes = {
    function Write-Step { param([string] $Message) }
    function Write-Note { param([string] $Message) $script:Notes += $Message }
}

# For Save-File: records the arguments and appends $script:Chunk to -o, as
# `curl -C -` does.
$appendCurl = {
    function Invoke-Curl {
        param([string[]] $Arguments)
        $script:LastArguments = $Arguments
        $target = $Arguments[[Array]::IndexOf($Arguments, '-o') + 1]
        $existing = [byte[]] @()
        if (Test-Path -LiteralPath $target) {
            $existing = [IO.File]::ReadAllBytes($target)
        }
        [IO.File]::WriteAllBytes($target, [byte[]] @($existing + $script:Chunk))
    }
}

# For Get-RemoteFileInfo: whatever headers a test sets up.
$headerCurl = {
    function Invoke-Curl {
        param([string[]] $Arguments)
        return $script:CurlLines
    }
}

# For Install-Model: a fixed remote file, and a Save-File that records the
# request. Existed says whether the old model was still on disk at that point.
$modelMocks = {
    function Get-RemoteFileInfo {
        param([string] $Uri)
        return $script:Remote
    }
    function Save-File {
        param(
            [string] $Uri,
            [string] $Path,
            [int64] $ExpectedSize = 0,
            [string] $ExpectedSha256
        )
        $script:Saves += [pscustomobject]@{
            Uri = $Uri; Path = $Path; ExpectedSize = $ExpectedSize
            ExpectedSha256 = $ExpectedSha256; Existed = (Test-Path -LiteralPath $Path)
        }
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

function Assert-Null {
    param($Value, [string] $What)
    if ($null -ne $Value) {
        throw ('{0}: expected null, got [{1}]' -f $What, $Value)
    }
}

function Assert-True {
    param([bool] $Condition, [string] $What)
    if (-not $Condition) { throw $What }
}

function Assert-Match {
    param($Value, [string] $Pattern, [string] $What)
    if ([string] $Value -notmatch $Pattern) {
        throw ('{0}: expected [{1}] to match [{2}]' -f $What, $Value, $Pattern)
    }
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
    $path = Join-Path ([IO.Path]::GetTempPath()) ('llama-rx580-test-' + [guid]::NewGuid().ToString('n'))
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

$hash = 'ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789'

# --- Get-RemoteFileInfo -----------------------------------------------------

Test-Case 'Get-RemoteFileInfo reads the linked size and SHA-256' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $headerCurl
        $script:CurlLines = @(
            'HTTP/2 302', 'location: https://cdn-lfs.example/model.gguf',
            'x-linked-size: 4661234567', ('x-linked-etag: "' + $hash + '"'),
            'HTTP/2 200', 'content-type: application/octet-stream',
            'content-length: 4661234567')
        $info = Get-RemoteFileInfo -Uri 'https://example.invalid/model.gguf'
        Assert-Equal 4661234567 $info.Size 'size'
        Assert-Equal $hash.ToLowerInvariant() $info.Sha256 'sha256'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Get-RemoteFileInfo ignores an HTML page and its length' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $headerCurl
        $script:CurlLines = @(
            'HTTP/2 200', 'content-type: text/html; charset=utf-8', 'content-length: 900')
        Assert-Null (Get-RemoteFileInfo -Uri 'https://example.invalid/model.gguf') 'info'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Get-RemoteFileInfo falls back to a binary content-length' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $headerCurl
        $script:CurlLines = @(
            'HTTP/2 200', 'content-type: application/octet-stream', 'content-length: 2048')
        $info = Get-RemoteFileInfo -Uri 'https://example.invalid/model.gguf'
        Assert-Equal 2048 $info.Size 'size'
        Assert-Null $info.Sha256 'sha256'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Get-RemoteFileInfo uses the last block, not the starting-tunnel page' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $headerCurl
        $script:CurlLines = @(
            'HTTP/1.1 503 Service Unavailable', 'content-type: text/html',
            'content-length: 900', '', 'HTTP/1.1 200 OK',
            'content-type: application/octet-stream', 'content-length: 2048')
        $info = Get-RemoteFileInfo -Uri 'https://example.invalid/model.gguf'
        Assert-Equal 2048 $info.Size 'size'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Get-RemoteFileInfo prefers the linked size over a landing page length' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $headerCurl
        $script:CurlLines = @(
            'HTTP/2 302', 'x-linked-size: 4096',
            'location: https://example.invalid/consent',
            'HTTP/2 200', 'content-type: text/html', 'content-length: 900')
        $info = Get-RemoteFileInfo -Uri 'https://example.invalid/model.gguf'
        Assert-Equal 4096 $info.Size 'size'
        Assert-Null $info.Sha256 'sha256'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Get-RemoteFileInfo reports nothing when curl fails' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        function Invoke-Curl { param([string[]] $Arguments) throw 'curl failed with exit code 6' }
        Assert-Null (Get-RemoteFileInfo -Uri 'https://example.invalid/model.gguf') 'info'
    } finally { Remove-TestRoot $root }
}

# --- Save-File --------------------------------------------------------------

Test-Case 'Save-File moves a complete download into place' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $appendCurl
        $script:Chunk = [Text.Encoding]::UTF8.GetBytes('model bytes')
        $target = Join-Path $root 'model.gguf'
        Save-File -Uri 'https://example.invalid/m.gguf' -Path $target -ExpectedSize $script:Chunk.Length
        Assert-True (Test-Path -LiteralPath $target) 'the destination was not written'
        Assert-True (-not (Test-Path -LiteralPath ($target + '.part'))) 'the partial file was left behind'
        Assert-True (-not ($script:LastArguments -contains '-C')) 'a fresh download resumed instead of starting over'
        Assert-Equal $script:Chunk.Length (Get-Item -LiteralPath $target).Length 'size'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Save-File resumes a partial download' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $recordNotes
        . $appendCurl
        $script:Notes = @()
        $script:Chunk = [Text.Encoding]::UTF8.GetBytes('bytes')
        $target = Join-Path $root 'model.gguf'
        [IO.File]::WriteAllBytes($target + '.part', [Text.Encoding]::UTF8.GetBytes('model '))
        Save-File -Uri 'https://example.invalid/m.gguf' -Path $target -ExpectedSize 11
        Assert-True ($script:LastArguments -contains '-C') 'the resume flag was not passed'
        Assert-True ($script:LastArguments -contains '-') 'the resume offset was not passed'
        Assert-Equal 11 (Get-Item -LiteralPath $target).Length 'size'
        # The bytes that were already on disk are still in the finished file, so
        # the partial was resumed and not replaced, and nothing is left behind.
        Assert-Equal 'model bytes' ([Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($target))) 'the finished file, so the partial was resumed rather than replaced'
        Assert-True (-not (Test-Path -LiteralPath ($target + '.part'))) 'the partial file was left behind'
        Assert-Match ($script:Notes -join ' ') 'resuming the partial download' 'the resume note'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Save-File refuses a download of the wrong size' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $appendCurl
        $script:Chunk = [Text.Encoding]::UTF8.GetBytes('abc')
        $target = Join-Path $root 'model.gguf'
        Assert-Throws -What 'a short download' -Pattern 'wrong size' -Body {
            Save-File -Uri 'https://example.invalid/m.gguf' -Path $target -ExpectedSize 5
        }
        Assert-True (-not (Test-Path -LiteralPath $target)) 'the short download was moved into place'
        Assert-True (Test-Path -LiteralPath ($target + '.part')) 'the partial to resume from was deleted'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Save-File deletes a download that fails its SHA-256' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $recordNotes
        . $appendCurl
        $script:Notes = @()
        $script:Chunk = [Text.Encoding]::UTF8.GetBytes('abc')
        $target = Join-Path $root 'model.gguf'
        $wrong = Get-Sha256Hex ([Text.Encoding]::UTF8.GetBytes('abd'))
        Assert-Throws -What 'a corrupt download' -Pattern 'SHA-256' -Body {
            Save-File -Uri 'https://example.invalid/m.gguf' -Path $target -ExpectedSize 3 -ExpectedSha256 $wrong
        }
        Assert-Match ($script:Notes -join ' ') 'verifying the SHA-256' 'the verify note, so the size check passed first'
        Assert-True (-not (Test-Path -LiteralPath $target)) 'the corrupt download was moved into place'
        Assert-True (-not (Test-Path -LiteralPath ($target + '.part'))) 'the corrupt partial was kept'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Save-File accepts a download whose SHA-256 matches' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $appendCurl
        $script:Chunk = [Text.Encoding]::UTF8.GetBytes('model bytes')
        $target = Join-Path $root 'model.gguf'
        $expected = Get-Sha256Hex $script:Chunk
        Save-File -Uri 'https://example.invalid/m.gguf' -Path $target -ExpectedSize $script:Chunk.Length -ExpectedSha256 $expected
        Assert-True (Test-Path -LiteralPath $target) 'the verified download was not moved into place'
        Assert-Equal 'model bytes' ([Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($target))) 'the verified contents'
        Assert-True (-not (Test-Path -LiteralPath ($target + '.part'))) 'the verified partial was left behind'
    } finally { Remove-TestRoot $root }
}

# --- Install-Model ----------------------------------------------------------

Test-Case 'Install-Model keeps a file that matches the remote size and SHA-256' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $modelMocks
        New-Item -ItemType Directory -Path $modelsDir -Force | Out-Null
        [IO.File]::WriteAllBytes($modelPath, [Text.Encoding]::UTF8.GetBytes('model'))
        $bytes = [IO.File]::ReadAllBytes($modelPath)
        $script:Saves = @()
        $script:Remote = [pscustomobject]@{ Size = [int64] $bytes.Length; Sha256 = (Get-Sha256Hex $bytes) }
        Install-Model
        Assert-Equal 0 $script:Saves.Count 'downloads'
        Assert-True (Test-Path -LiteralPath $modelPath) 'the verified model was removed'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Install-Model keeps a file when only its size can be checked' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $modelMocks
        New-Item -ItemType Directory -Path $modelsDir -Force | Out-Null
        [IO.File]::WriteAllBytes($modelPath, [Text.Encoding]::UTF8.GetBytes('abc'))
        $script:Saves = @()
        $script:Remote = [pscustomobject]@{ Size = [int64] 3; Sha256 = $null }
        Install-Model
        Assert-Equal 0 $script:Saves.Count 'downloads'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Install-Model replaces a file whose size matches but SHA-256 does not' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $modelMocks
        New-Item -ItemType Directory -Path $modelsDir -Force | Out-Null
        [IO.File]::WriteAllBytes($modelPath, [Text.Encoding]::UTF8.GetBytes('model'))
        $other = Get-Sha256Hex ([Text.Encoding]::UTF8.GetBytes('modem'))
        $script:Saves = @()
        $script:Remote = [pscustomobject]@{ Size = [int64] 5; Sha256 = $other }
        Install-Model
        Assert-Equal 1 $script:Saves.Count 'downloads'
        Assert-True (-not $script:Saves[0].Existed) 'the stale model was still on disk when the download started'
        Assert-Equal 5 $script:Saves[0].ExpectedSize 'expected size'
        Assert-Equal $other $script:Saves[0].ExpectedSha256 'expected sha256'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Install-Model replaces a file of the wrong size' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $modelMocks
        New-Item -ItemType Directory -Path $modelsDir -Force | Out-Null
        [IO.File]::WriteAllBytes($modelPath, [Text.Encoding]::UTF8.GetBytes('abc'))
        $script:Saves = @()
        $script:Remote = [pscustomobject]@{ Size = [int64] 5; Sha256 = $null }
        Install-Model
        Assert-Equal 1 $script:Saves.Count 'downloads'
        Assert-True (-not $script:Saves[0].Existed) 'the short file was still on disk when the download started'
        Assert-Equal 5 $script:Saves[0].ExpectedSize 'expected size'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Install-Model downloads when there is no local file' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $modelMocks
        $script:Saves = @()
        $script:Remote = [pscustomobject]@{ Size = [int64] 7; Sha256 = $hash }
        Install-Model
        Assert-Equal 1 $script:Saves.Count 'downloads'
        Assert-Equal 7 $script:Saves[0].ExpectedSize 'expected size'
        Assert-Equal $hash $script:Saves[0].ExpectedSha256 'expected sha256'
        Assert-True (-not $script:Saves[0].Existed) 'the download saw a file that was not there'
    } finally { Remove-TestRoot $root }
}

Test-Case 'Install-Model downloads without size or hash when the remote is unknown' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $quiet
        . $modelMocks
        $script:Saves = @()
        $script:Remote = $null
        Install-Model
        Assert-Equal 1 $script:Saves.Count 'downloads'
        Assert-Equal 0 $script:Saves[0].ExpectedSize 'expected size'
        Assert-True ([string]::IsNullOrEmpty($script:Saves[0].ExpectedSha256)) 'expected sha256'
    } finally { Remove-TestRoot $root }
}

# --- result -----------------------------------------------------------------

if ($script:Failures -gt 0) {
    Write-Host ('{0} of {1} case(s) failed' -f $script:Failures, $script:Cases)
    exit 1
}

Write-Host ('ok   {0} setup-script case(s), all cases passed' -f $script:Cases)
exit 0
