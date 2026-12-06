#!/usr/bin/env pwsh
# Behavioural tests for the decisions Start-LlamaServer makes before it starts
# anything:
#   * a live server already serving this model on this port is handed back, so
#     the run has nothing to start;
#   * a live server on another model or another port is refused with the pid and
#     the Stop-Process command, because a second server would fight it for the
#     port and the VRAM;
#   * with nothing stored but the port already answering /health, something else
#     owns the port and the run refuses instead of starting a second server.
#
# The server, the process and the health lookups are mocks, and Start-Process
# fails the case if it is ever reached, so a refusal is proven to be a refusal
# rather than a start that happened to throw later. Run directly, or through
# `python -m unittest discover -s tests`:
#     pwsh -NoProfile -File tests/test-setup-start.ps1

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$repoRoot = Split-Path -Parent $PSScriptRoot
$setupScript = Join-Path (Join-Path $repoRoot 'scripts') 'llama-rx580.ps1'

$script:Cases = 0
$script:Failures = 0

# Dot-source this in a test body. Only the helpers Start-LlamaServer calls
# before it starts anything are loaded, and they are taken from the parsed
# script, so the code under test is the one that ships; its main never runs.
$loadSetup = {
    param([string] $Path, [string] $Root)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        $Path, [ref] $tokens, [ref] $errors)
    if ($errors.Count -gt 0) {
        throw ('{0} does not parse: {1}' -f $Path, $errors[0].Message)
    }
    # Quote-Argument and Reset-ServerLogs are loaded too, so a refusal that lets
    # the run through reaches Start-Process (which fails the case) rather than
    # failing on a helper that was never loaded.
    $used = @('Get-Prop', 'Quote-Argument', 'Reset-ServerLogs', 'Start-LlamaServer')
    $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $used -contains $node.Name
        }, $false) | ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }

    $rootPath = [IO.Path]::GetFullPath($Root)
    $modelPath = Join-Path (Join-Path $rootPath 'models') 'Qwen3-8B-Q4_K_M.gguf'
    $keyPath = Join-Path $rootPath 'api-key.txt'
    $logDir = Join-Path $rootPath 'logs'
    $serverExe = Join-Path (Join-Path $rootPath 'bin') 'llama-server.exe'
}

# For Start-LlamaServer: the live server it asks about, the port that may already
# answer /health, and the values the installer's own parameters would have.
$startMocks = {
    param($Live = $null, [bool] $Healthy = $false)

    $Port = 8080
    $BindAddress = '127.0.0.1'
    $GpuLayers = 99
    $Context = 8192
    $StartupTimeout = 5
    $script:Live = $Live
    $script:Healthy = $Healthy
    $script:Notes = @()
    $script:HealthPorts = @()
    $script:StartCalls = 0

    function Get-LiveServer { return $script:Live }
    function Test-Health {
        param([int] $TargetPort)
        $script:HealthPorts += $TargetPort
        return $script:Healthy
    }
    function Write-Step { param([string] $Message) }
    function Write-Note { param([string] $Message) $script:Notes += $Message }

    # Reaching this means a refusal did not refuse: the run went on to start a
    # second llama-server, which is exactly what the cases below rule out.
    function Start-Process {
        [CmdletBinding()]
        param(
            [string] $FilePath,
            [string] $ArgumentList,
            [switch] $PassThru,
            [string] $WindowStyle,
            [string] $RedirectStandardOutput,
            [string] $RedirectStandardError
        )
        $script:StartCalls++
        throw 'Start-Process was called, so the refusal did not stop the run'
    }

    function New-LiveServer {
        param([string] $Model, [int] $LivePort = 8080)
        return [pscustomobject]@{ pid = 4242; model = $Model; port = $LivePort }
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

Test-Case 'Start-LlamaServer hands back a live server for this model and port' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $startMocks
        # The mock helper comes from $startMocks, so it only exists after the
        # dot-source above; the live server is assigned once it does.
        $script:Live = New-LiveServer -Model $modelPath -LivePort 8080

        $state = Start-LlamaServer -Key 'secret'

        Assert-Equal 4242 $state.pid 'handed-back pid'
        Assert-Equal $modelPath $state.model 'handed-back model'
        Assert-Equal 0 $script:StartCalls 'started processes'
        Assert-Equal 0 $script:HealthPorts.Count 'health checks, so the stored server was trusted'
        Assert-Match ($script:Notes -join ' ') 'already running on port 8080 for this model' 'the note'
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Case 'Start-LlamaServer refuses a live server on another model or port' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $startMocks

        $other = @(
            @{ Live = (New-LiveServer -Model 'C:\models\other.gguf'); Pattern = 'already running on port 8080 with .*other\.gguf'; What = 'another model' },
            @{ Live = (New-LiveServer -Model $modelPath -LivePort 8099); Pattern = 'already running on port 8099 with'; What = 'another port' })

        foreach ($case in $other) {
            $script:Live = $case.Live
            $script:Notes = @()
            $script:StartCalls = 0
            Assert-Throws -What $case.What -Pattern $case.Pattern -Body { Start-LlamaServer -Key 'secret' }
            # The refusal names the pid and the command that clears it, because
            # that is the only way out of it without guessing.
            Assert-Throws -What ('the stop instruction for ' + $case.What) -Pattern 'Stop it first: Stop-Process -Id 4242' -Body { Start-LlamaServer -Key 'secret' }
            Assert-Equal 0 $script:StartCalls ('started processes for ' + $case.What)
        }

        Assert-Equal 0 $script:HealthPorts.Count 'health checks before refusing a live server'
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Case 'Start-LlamaServer refuses when the port already answers /health' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $startMocks -Healthy $true

        Assert-Throws -What 'a port already answering /health' -Pattern 'port 8080 already answers /health' -Body { Start-LlamaServer -Key 'secret' }

        Assert-Equal 1 $script:HealthPorts.Count 'health checks'
        Assert-Equal 8080 $script:HealthPorts[0] 'health check port'
        Assert-Equal 0 $script:StartCalls 'started processes'
        Assert-Equal 0 $script:Notes.Count 'notes, so nothing was reported as started'
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($script:Failures -gt 0) {
    Write-Host ('{0} of {1} case(s) failed' -f $script:Failures, $script:Cases)
    exit 1
}

Write-Host ('ok   {0} start case(s), all cases passed' -f $script:Cases)
exit 0
