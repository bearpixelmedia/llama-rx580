#!/usr/bin/env pwsh
# Behavioural tests for the re-run decision at the top of scripts/llama-rx580.ps1:
# while llama-server is already healthy for this model, accepts the key, and was
# started with the same context, GPU layers and bind address, the script does
# nothing at all; when those differ it says what differs and stops.
#
# The live server is a mock and the install root is temporary, so none of this
# opens a connection or installs anything. Run directly, or through
# `python -m unittest discover -s tests`:
#     pwsh -NoProfile -File tests/test-setup-healthy.ps1

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$repoRoot = Split-Path -Parent $PSScriptRoot
$setupScript = Join-Path (Join-Path $repoRoot 'scripts') 'llama-rx580.ps1'

$script:Cases = 0
$script:Failures = 0

# Dot-source this in a test body. Only the helpers the healthy check calls are
# loaded, and they are taken from the parsed script, so the check under test is
# the one that ships; its main never runs.
$loadSetup = {
    param([string] $Path, [string] $Root)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        $Path, [ref] $tokens, [ref] $errors)
    if ($errors.Count -gt 0) {
        throw ('{0} does not parse: {1}' -f $Path, $errors[0].Message)
    }
    $used = @('Get-Prop', 'Get-SettingDifferences')
    $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $used -contains $node.Name
        }, $false) | ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }

    $rootPath = [IO.Path]::GetFullPath($Root)
    $modelPath = Join-Path (Join-Path $rootPath 'models') 'Qwen3-8B-Q4_K_M.gguf'
}

# The healthy-server decision is the installer main's first two statements, not a
# function: the run reads the live server into $live, then decides. This returns
# both as one scriptblock, parsed from the script that ships.
$loadHealthyCheck = {
    param([string] $Path)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        $Path, [ref] $tokens, [ref] $errors)
    $statements = @($ast.EndBlock.Statements)
    for ($index = 1; $index -lt $statements.Count; $index++) {
        $previous = $statements[$index - 1].Extent.Text
        if ($previous -notmatch '^\s*\$live\s*=\s*Get-LiveServer\s*$') { continue }
        if ($statements[$index] -isnot [System.Management.Automation.Language.IfStatementAst]) {
            throw 'the statement after $live = Get-LiveServer is not its healthy check; update the test loader'
        }
        return [scriptblock]::Create($previous + "`n" + $statements[$index].Extent.Text)
    }
    throw 'the installer main does not start with $live = Get-LiveServer; update the test loader'
}

# Dot-source this in a test body: the values the installer's own parameters and
# paths would have, and a live server that matches them, so a test passes only
# what it means to differ.
$healthyServer = {
    param(
        [int] $LivePort = 8080,
        [string] $LiveModel = '',
        [string] $LiveContext = '8192',
        [string] $LiveLayers = '99',
        [string] $LiveBind = '127.0.0.1',
        [bool] $KeyAccepted = $true
    )

    $Port = 8080
    $Context = 8192
    $GpuLayers = 99
    $BindAddress = '127.0.0.1'
    $keyPath = Join-Path $rootPath 'api-key.txt'
    [IO.File]::WriteAllText($keyPath, "secret`n")

    if ($LiveModel -eq '') { $LiveModel = $modelPath }

    $script:Live = [pscustomobject]@{
        pid = 4242; port = $LivePort; model = $LiveModel
        context = $LiveContext; gpuLayers = $LiveLayers
        bindAddress = $LiveBind; keySource = 'file'
    }
    $script:KeyAccepted = $KeyAccepted
    $script:Summaries = @()
    $script:CheckedKeys = @()
    $script:Notes = @()

    function Get-LiveServer { return $script:Live }
    function Write-Step { param([string] $Message) }
    function Write-Note { param([string] $Message) $script:Notes += $Message }
    function Show-Summary { param($ServerState) $script:Summaries += $ServerState }
    function Test-ApiKey {
        param([int] $TargetPort, [string] $Key)
        $script:CheckedKeys += [pscustomobject]@{ Port = $TargetPort; Key = $Key }
        return $script:KeyAccepted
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

Test-Case 'the healthy-server check does nothing when the server matches the run' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $healthyServer
        & (& $loadHealthyCheck -Path $setupScript)
        Assert-Equal 1 $script:Summaries.Count 'summaries shown'
        Assert-Equal 1 $script:CheckedKeys.Count 'authenticated requests'
        Assert-Equal 8080 $script:CheckedKeys[0].Port 'key check port'
        Assert-Equal 'secret' $script:CheckedKeys[0].Key 'key check read the key file'
        if (($script:Notes -join ' ') -notmatch 'nothing to install, download or verify') {
            throw 'the do-nothing note was not written'
        }
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Case 'the healthy-server check reports each setting that differs' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        $check = & $loadHealthyCheck -Path $setupScript
        $changed = @(
            @{ Setting = @{ LiveContext = '4096' }; Message = 'context 4096, not 8192' },
            @{ Setting = @{ LiveLayers = '40' }; Message = 'GPU layers 40, not 99' },
            @{ Setting = @{ LiveBind = '0.0.0.0' }; Message = 'bind address 0.0.0.0, not 127.0.0.1' })
        foreach ($case in $changed) {
            $setting = $case.Setting
            . $healthyServer @setting
            Assert-Throws -What $case.Message -Pattern $case.Message -Body { & $check }
            Assert-Equal 0 $script:Summaries.Count 'summaries shown'
        }
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Case 'the healthy-server check reports a server that rejects the key file' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $healthyServer -KeyAccepted $false
        $check = & $loadHealthyCheck -Path $setupScript
        Assert-Throws -What 'a rejected key' -Pattern 'does not accept the key in' -Body { & $check }
        Assert-Equal 1 $script:CheckedKeys.Count 'authenticated requests'
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Case 'the healthy-server check leaves another model or port to the rest of the run' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $healthyServer -LivePort 8081
        & (& $loadHealthyCheck -Path $setupScript)
        Assert-Equal 0 $script:Summaries.Count 'summaries for another port'
        . $healthyServer -LiveModel 'C:\models\other.gguf'
        & (& $loadHealthyCheck -Path $setupScript)
        Assert-Equal 0 $script:Summaries.Count 'summaries for another model'
        Assert-Equal 0 $script:CheckedKeys.Count 'key checks for another model'
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($script:Failures -gt 0) {
    Write-Host ('{0} of {1} case(s) failed' -f $script:Failures, $script:Cases)
    exit 1
}

Write-Host ('ok   {0} healthy-server case(s), all cases passed' -f $script:Cases)
exit 0
