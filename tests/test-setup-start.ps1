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
# Past those it builds the server's command line, and the tests pin that string
# exactly, including the quoting of a model path with a space, because a wrong
# flag starts a server with the wrong settings. A server that exits before it is
# ready, one that never answers /health within -StartupTimeout, or one that answers
# /health but rejects the key file fails the run and leaves no server.json behind:
# a half-started server must never be recorded as live.
#
# The server, the process, the clock and the health lookups are mocks, and
# Start-Process fails the case if a refusal ever reaches it. Run directly, or
# through `python -m unittest discover -s tests`:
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
    $used = @('Get-Prop', 'Quote-Argument', 'Get-LogTail', 'Reset-ServerLogs', 'Write-JsonFile', 'Start-LlamaServer')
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
    $statePath = Join-Path $rootPath 'server.json'
}

# For Start-LlamaServer: the live server it asks about, the port that may already
# answer /health, and the values the installer's own parameters would have.
$startMocks = {
    param(
        $Live = $null,
        $HealthPlan = @(),
        $Started = $null,
        [bool] $KeyAccepted = $true,
        [string] $StartError = ''
    )

    $Port = 8080
    $BindAddress = '127.0.0.1'
    $GpuLayers = 99
    $Context = 8192
    $StartupTimeout = 5
    $script:Live = $Live
    $script:HealthPlan = @($HealthPlan)
    $script:Started = $Started
    $script:KeyAccepted = $KeyAccepted
    $script:StartError = $StartError
    $script:Notes = @()
    $script:HealthPorts = @()
    $script:StartCalls = 0
    $script:StartedFile = ''
    $script:StartedArgs = ''
    $script:StopIds = @()
    $script:CheckedKeys = @()
    $script:Clock = 0

    function Get-LiveServer { return $script:Live }
    function Test-Health {
        param([int] $TargetPort)
        $script:HealthPorts += $TargetPort
        $index = $script:HealthPorts.Count - 1
        if ($index -lt $script:HealthPlan.Count) { return [bool] $script:HealthPlan[$index] }
        return $false
    }
    function Test-ApiKey {
        param([int] $TargetPort, [string] $Key)
        $script:CheckedKeys += $Key
        return $script:KeyAccepted
    }
    function Write-Step { param([string] $Message) }
    function Write-Note { param([string] $Message) $script:Notes += $Message }

    # The wait loop measures real time, so a timeout case would otherwise sleep
    # for -StartupTimeout. A clock that advances a second per reading and a
    # Start-Sleep that does not sleep make it finish at once.
    function Get-Date {
        $script:Clock++
        return [datetime]::Parse('2026-01-01T00:00:00').AddSeconds($script:Clock)
    }
    function Start-Sleep { param([int] $Milliseconds) }
    function Stop-Process {
        [CmdletBinding()]
        param([int] $Id, [switch] $Force)
        $script:StopIds += $Id
    }

    # With no $Started this throws, so a refusal that let the run through fails
    # the case as "Start-Process was called" rather than passing quietly.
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
        $script:StartedFile = $FilePath
        $script:StartedArgs = $ArgumentList
        if ($null -eq $script:Started) {
            throw 'Start-Process was called, so the refusal did not stop the run'
        }
        if ($script:StartError -ne '' -and $RedirectStandardError -ne '') {
            [IO.File]::WriteAllText($RedirectStandardError, $script:StartError)
        }
        return $script:Started
    }

    function New-StartedProcess {
        param([int] $Id = 5151, [bool] $HasExited = $false, [int] $ExitCode = 0)
        return [pscustomobject]@{ Id = $Id; HasExited = $HasExited; ExitCode = $ExitCode }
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
        . $startMocks -HealthPlan @($true)

        Assert-Throws -What 'a port already answering /health' -Pattern 'port 8080 already answers /health' -Body { Start-LlamaServer -Key 'secret' }

        Assert-Equal 1 $script:HealthPorts.Count 'health checks'
        Assert-Equal 8080 $script:HealthPorts[0] 'health check port'
        Assert-Equal 0 $script:StartCalls 'started processes'
        Assert-Equal 0 $script:Notes.Count 'notes, so nothing was reported as started'
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Case 'Start-LlamaServer builds the server arguments, quoting a spaced path' {
    $root = Join-Path (New-TestRoot) 'install root'
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $startMocks
        $script:Started = New-StartedProcess -Id 5151
        # The port is clear before the start, and the server answers the probe
        # the wait loop makes after it.
        $script:HealthPlan = @($false, $true)

        $state = Start-LlamaServer -Key 'secret'

        # The whole command line, built here from the values rather than from
        # the installer's array, so a changed flag, order or quote fails here.
        $expected = '-m "{0}" --host 127.0.0.1 --port 8080 --alias llama-rx580 -ngl 99 -c 8192 --api-key-file "{1}" --jinja' -f $modelPath, $keyPath
        Assert-Equal $expected $script:StartedArgs 'argument string'
        Assert-Match $modelPath ' ' 'the test model path, which the arguments must quote'
        Assert-Equal $serverExe $script:StartedFile 'server executable'
        Assert-Equal 5151 $state.pid 'started pid'
        Assert-Equal 8080 $state.port 'started port'
        Assert-Equal 'secret' ($script:CheckedKeys -join ',') 'the key the server was asked to accept'
        Assert-Equal 0 $script:StopIds.Count 'stopped processes'

        # Success is the one path that records the server as live.
        Assert-Equal $true (Test-Path -LiteralPath $statePath) 'server.json written'
        $saved = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        Assert-Equal 5151 $saved.pid 'saved pid'
        Assert-Equal $modelPath $saved.model 'saved model'
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Case 'Start-LlamaServer fails with the log tail when the server exits before it is ready' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $startMocks -StartError 'error: failed to load model'
        $script:Started = New-StartedProcess -Id 6161 -HasExited $true -ExitCode 3
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null

        $message = ''
        try {
            Start-LlamaServer -Key 'secret'
        } catch {
            $message = $_.Exception.Message
        }

        Assert-Match $message 'exited with code 3 before it was ready' 'the exit message'
        Assert-Match $message 'error: failed to load model' 'the log tail in the message'
        Assert-Equal 0 $script:StopIds.Count 'stopped processes, since it had already exited'
        Assert-Equal $false (Test-Path -LiteralPath $statePath) 'server.json'
        Assert-Match ($script:Notes -join ' ') 'pid 6161' 'the pid, reported before the wait'
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Case 'Start-LlamaServer stops and rejects a server that answers /health but not the key' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        # The port is clear and the server answers /health, but the key file is
        # refused, so a 200 on /health alone must not count as ready.
        . $startMocks -HealthPlan @($false, $true) -KeyAccepted $false
        $script:Started = New-StartedProcess -Id 8181
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null

        $message = ''
        try {
            Start-LlamaServer -Key 'secret'
        } catch {
            $message = $_.Exception.Message
        }

        Assert-Match $message 'started on port 8080 but rejects the key from' 'the rejected-key message'
        Assert-Match $message 'answered 401, so the server was stopped' 'the 401 and the stop in the message'
        Assert-Equal 1 $script:CheckedKeys.Count 'key checks'
        Assert-Equal 'secret' $script:CheckedKeys[0] 'the key the server was asked to accept'
        Assert-Equal 1 $script:StopIds.Count 'stopped processes'
        Assert-Equal 8181 $script:StopIds[0] 'stopped pid'
        Assert-Equal $false (Test-Path -LiteralPath $statePath) 'server.json'
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Case 'Start-LlamaServer stops the server when /health never answers in time' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        # An empty plan answers no to every probe, so the wait runs out.
        . $startMocks
        $script:Started = New-StartedProcess -Id 7171
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null

        $message = ''
        try {
            Start-LlamaServer -Key 'secret'
        } catch {
            $message = $_.Exception.Message
        }

        Assert-Match $message 'did not answer /health within 5 seconds, so it was stopped' 'the timeout message'
        Assert-Equal 1 $script:StopIds.Count 'stopped processes'
        Assert-Equal 7171 $script:StopIds[0] 'stopped pid'
        Assert-Equal $true ($script:HealthPorts.Count -gt 1) 'health checks, so it kept trying'
        Assert-Equal 8080 $script:HealthPorts[0] 'health check port'
        Assert-Equal $false (Test-Path -LiteralPath $statePath) 'server.json'
        Assert-Equal 0 $script:CheckedKeys.Count 'key checks, since the server never got healthy'
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($script:Failures -gt 0) {
    Write-Host ('{0} of {1} case(s) failed' -f $script:Failures, $script:Cases)
    exit 1
}

Write-Host ('ok   {0} start case(s), all cases passed' -f $script:Cases)
exit 0
