#!/usr/bin/env pwsh
# Behavioural tests for Install-LlamaCpp's keep-or-reinstall decision, the one
# a re-run makes before it downloads anything:
#   * release.json names the chosen tag and llama-server.exe is in place, so the
#     run does nothing at all (no download, no extract, release.json untouched);
#   * release.json names another tag, so the install is replaced and release.json
#     is rewritten with the tag that was actually installed;
#   * release.json names the chosen tag but the binary is gone, so it reinstalls
#     instead of trusting the stamp.
#
# The download, the archive and the process checks are mocks, so nothing here
# touches the network, expands a real zip or needs a server; the release file,
# the zip path and the bin move are real. Run directly, or through
# `python -m unittest discover -s tests`:
#     pwsh -NoProfile -File tests/test-setup-install.ps1

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$repoRoot = Split-Path -Parent $PSScriptRoot
$setupScript = Join-Path (Join-Path $repoRoot 'scripts') 'llama-rx580.ps1'

$script:Cases = 0
$script:Failures = 0

# Dot-source this in a test body. Only the helpers Install-LlamaCpp calls are
# loaded, and they are taken from the parsed script, so the code under test is
# the one that ships; the installer's main never runs.
$loadSetup = {
    param([string] $Path, [string] $Root)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        $Path, [ref] $tokens, [ref] $errors)
    if ($errors.Count -gt 0) {
        throw ('{0} does not parse: {1}' -f $Path, $errors[0].Message)
    }
    $used = @('Get-Prop', 'Read-JsonFile', 'Write-JsonFile', 'Install-LlamaCpp')
    $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $used -contains $node.Name
        }, $false) | ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }

    # The paths Install-LlamaCpp reads, laid out exactly as the script lays them
    # out from -Root, so release.json, tmp and bin are the ones it would use.
    $rootPath = [IO.Path]::GetFullPath($Root)
    $binDir = Join-Path $rootPath 'bin'
    $tmpDir = Join-Path $rootPath 'tmp'
    $releasePath = Join-Path $rootPath 'release.json'
    $serverExe = Join-Path $binDir 'llama-server.exe'
}

# For Install-LlamaCpp: the download, the archive and the two process checks.
# Save-File records the call instead of downloading, and Expand-Archive writes a
# llama-server.exe into the extract directory so the rest of the install runs
# for real.
$installMocks = {
    param([string] $Launcher = 'new launcher')

    $script:Downloads = @()
    $script:Expands = @()
    $script:Notes = @()
    $script:Launcher = $Launcher

    # No stored server, and no llama-server process holding the DLLs.
    function Get-LiveServer { return $null }
    function Get-Process {
        [CmdletBinding()]
        param([string[]] $Name)
        return @()
    }

    function Write-Step { param([string] $Message) }
    function Write-Note { param([string] $Message) $script:Notes += $Message }

    function Save-File {
        [CmdletBinding()]
        param(
            [string] $Uri,
            [string] $Path,
            [int64] $ExpectedSize,
            [string] $ExpectedSha256
        )
        $script:Downloads += [pscustomobject]@{ Uri = $Uri; Path = $Path }
    }

    function Expand-Archive {
        [CmdletBinding()]
        param(
            [string] $LiteralPath,
            [string] $DestinationPath,
            [switch] $Force
        )
        $script:Expands += [pscustomobject]@{ Zip = $LiteralPath; Into = $DestinationPath }
        New-Item -ItemType Directory -Path $DestinationPath -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $DestinationPath 'llama-server.exe') -Value $script:Launcher
    }
}

# A release as Get-VulkanRelease returns one, so Install-LlamaCpp sees the same
# shape the real run hands it.
function New-ChosenRelease {
    param([string] $Tag, [int64] $Size = 4321)
    return [pscustomobject]@{
        Tag       = $Tag
        AssetName = ("llama-{0}-bin-win-vulkan-x64.zip" -f $Tag)
        Url       = ("https://example.test/download/{0}.zip" -f $Tag)
        Size      = $Size
        Sha256    = ''
    }
}

function Write-InstalledStamp {
    param([string] $Path, [string] $Tag, [string] $InstalledAt = '2026-01-01T00:00:00.0000000+00:00')
    $stamp = [pscustomobject]@{
        tag         = $Tag
        asset       = ("llama-{0}-bin-win-vulkan-x64.zip" -f $Tag)
        installedAt = $InstalledAt
    }
    $stamp | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Read-InstalledStamp {
    param([string] $Path)
    return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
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

function New-TestRoot {
    $path = Join-Path ([IO.Path]::GetTempPath()) ('llama-rx580-install-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    return $path
}

Test-Case 'Install-LlamaCpp leaves a matching install alone, with no download' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $installMocks
        New-Item -ItemType Directory -Path $binDir -Force | Out-Null
        Set-Content -LiteralPath $serverExe -Value 'old launcher'
        Write-InstalledStamp -Path $releasePath -Tag 'b6123'

        Install-LlamaCpp -Release (New-ChosenRelease -Tag 'b6123')

        Assert-Equal 0 $script:Downloads.Count 'downloads'
        Assert-Equal 0 $script:Expands.Count 'archive extractions'
        Assert-Match ($script:Notes -join ' ') 'already installed, nothing to do' 'the note'
        Assert-Equal 'old launcher' (Get-Content -LiteralPath $serverExe -Raw).Trim() 'the installed binary'
        $stamp = Read-InstalledStamp -Path $releasePath
        Assert-Equal 'b6123' $stamp.tag 'the stored tag'
        # ConvertFrom-Json turns installedAt into a DateTime, so read the file
        # itself: the run must leave the original stamp's text untouched.
        Assert-Match (Get-Content -LiteralPath $releasePath -Raw) '2026-01-01T00:00:00' 'the stored install time, so the stamp was not rewritten'
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Case 'Install-LlamaCpp replaces an install stamped with another tag' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $installMocks
        New-Item -ItemType Directory -Path $binDir -Force | Out-Null
        Set-Content -LiteralPath $serverExe -Value 'old launcher'
        Write-InstalledStamp -Path $releasePath -Tag 'b6000'
        $release = New-ChosenRelease -Tag 'b6123'

        Install-LlamaCpp -Release $release

        Assert-Equal 1 $script:Downloads.Count 'downloads'
        Assert-Equal $release.Url $script:Downloads[0].Uri 'download URL'
        Assert-Match $script:Downloads[0].Path 'llama-b6123\.zip$' 'download path'
        Assert-Equal 1 $script:Expands.Count 'archive extractions'
        Assert-Equal 'new launcher' (Get-Content -LiteralPath $serverExe -Raw).Trim() 'the replaced binary'
        $stamp = Read-InstalledStamp -Path $releasePath
        Assert-Equal 'b6123' $stamp.tag 'the stored tag'
        Assert-Equal 'llama-b6123-bin-win-vulkan-x64.zip' $stamp.asset 'the stored asset'
        Assert-Match ($script:Notes -join ' ') ('installed into ' + [regex]::Escape($binDir)) 'the install note'
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Case 'Install-LlamaCpp reinstalls a matching tag whose binary is missing' {
    $root = New-TestRoot
    try {
        . $loadSetup -Path $setupScript -Root $root
        . $installMocks
        Write-InstalledStamp -Path $releasePath -Tag 'b6123'
        $release = New-ChosenRelease -Tag 'b6123'

        Install-LlamaCpp -Release $release

        Assert-Equal 1 $script:Downloads.Count 'downloads, so the stamp alone was not trusted'
        Assert-Equal 1 $script:Expands.Count 'archive extractions'
        Assert-Equal $true (Test-Path -LiteralPath $serverExe) 'the reinstalled binary'
        Assert-Equal 'new launcher' (Get-Content -LiteralPath $serverExe -Raw).Trim() 'the reinstalled binary contents'
        Assert-Equal 'b6123' (Read-InstalledStamp -Path $releasePath).tag 'the stored tag'
        Assert-Match ($script:Notes -join ' ') ('installed into ' + [regex]::Escape($binDir)) 'the install note'
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($script:Failures -gt 0) {
    Write-Host ('{0} of {1} case(s) failed' -f $script:Failures, $script:Cases)
    exit 1
}

Write-Host ('ok   {0} install case(s), all cases passed' -f $script:Cases)
exit 0
