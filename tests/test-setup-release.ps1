#!/usr/bin/env pwsh
# Behavioural tests for the llama.cpp release that scripts/llama-rx580.ps1
# installs, the first network decision every run makes:
#   * without -Version it scans the 20 newest releases and takes the first one
#     that actually ships llama-b<build>-bin-win-vulkan-x64.zip, because
#     /releases/latest can point at a packaging tag with no binaries;
#   * with -Version it takes that tag and nothing else, and throws when the tag
#     has no Windows Vulkan build rather than quietly installing a newer one.
#
# Invoke-GitHubApi is a mock, so these tests never touch the network. Run
# directly, or through `python -m unittest discover -s tests`:
#     pwsh -NoProfile -File tests/test-setup-release.ps1

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$repoRoot = Split-Path -Parent $PSScriptRoot
$setupScript = Join-Path (Join-Path $repoRoot 'scripts') 'llama-rx580.ps1'

$script:Cases = 0
$script:Failures = 0

# Dot-source this in a test body. Only the helpers the release lookup calls are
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
    $used = @('Get-Prop', 'ConvertTo-Release', 'Get-VulkanRelease')
    $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $used -contains $node.Name
        }, $false) | ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }
}

# A release as GitHub's API returns it: one asset per name, each with a size and
# (for newer ones) a sha256: digest. Only the Vulkan asset carries the digest,
# so a test can tell which asset the release resolved from.
function New-Release {
    param([string] $Tag, [string[]] $Assets = @(), [string] $Digest = '')

    # A different name from $Digest: PowerShell variable names are case-blind,
    # so a local $digest would overwrite the parameter before it is read.
    $built = @($Assets | ForEach-Object {
            $assetDigest = ''
            if ($_ -match 'win-vulkan') { $assetDigest = $Digest }
            [pscustomobject]@{
                name                 = $_
                browser_download_url = ('https://example.test/{0}/{1}' -f $Tag, $_)
                size                 = 1234
                digest               = $assetDigest
            }
        })

    return [pscustomobject]@{
        tag_name = $Tag
        assets   = $built
    }
}

# For Get-VulkanRelease: the GitHub lookups, recorded so a test can see which
# URL was asked and prove a failed -Version run did not fall back to the scan.
$githubMocks = {
    param($Releases, [string] $Version = '')

    # The installer's own parameter; Get-VulkanRelease reads it in the caller's
    # scope, exactly as the real script's param() block leaves it.
    $script:Version = $Version
    $script:Releases = $Releases
    $script:Calls = @()

    function Invoke-GitHubApi {
        param([string] $Uri)
        $script:Calls += $Uri
        return $script:Releases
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

Test-Case 'Get-VulkanRelease takes the first release that ships the Windows Vulkan zip' {
    . $loadSetup -Path $setupScript
    . $githubMocks -Releases @(
        (New-Release -Tag 'b7000' -Assets @(
                'llama-b7000-bin-ubuntu-vulkan-x64.zip',
                'cudart-llama-bin-win-cuda-12.4-x64.zip')),
        (New-Release -Tag 'b6990' -Assets @(
                'llama-b6990-bin-win-vulkan-x64.zip',
                'llama-b6990-bin-win-cpu-x64.zip') -Digest ('sha256:' + ('AB' * 32)))
        (New-Release -Tag 'b6980' -Assets @('llama-b6980-bin-win-vulkan-x64.zip'))
    )

    $release = Get-VulkanRelease

    Assert-Equal 'b6990' $release.Tag 'chosen tag'
    Assert-Equal 'llama-b6990-bin-win-vulkan-x64.zip' $release.AssetName 'chosen asset'
    Assert-Match $release.Url '^https://example\.test/b6990/' 'download URL'
    Assert-Equal 1234 $release.Size 'asset size'
    Assert-Equal ('ab' * 32) $release.Sha256 'digest read from sha256:'
    Assert-Equal 1 $script:Calls.Count 'GitHub lookups'
    Assert-Match $script:Calls[0] 'releases\?per_page=20$' 'lookup URL'
}

Test-Case 'Get-VulkanRelease ignores a Windows build that is not the Vulkan one' {
    . $loadSetup -Path $setupScript
    . $githubMocks -Releases @(
        (New-Release -Tag 'b7000' -Assets @('llama-b7000-bin-win-cuda-x64.zip', 'cudart-llama-bin-win-cuda-12.4-x64.zip')),
        (New-Release -Tag 'b6990' -Assets @('llama-b6990-bin-win-vulkan-x64.zip'))
    )

    $release = Get-VulkanRelease

    Assert-Equal 'b6990' $release.Tag 'chosen tag'
    Assert-Equal 'llama-b6990-bin-win-vulkan-x64.zip' $release.AssetName 'chosen asset'
    Assert-Equal '' $release.Sha256 'a release without a digest'
}

Test-Case 'Get-VulkanRelease throws when the 20 newest releases have no Windows Vulkan zip' {
    . $loadSetup -Path $setupScript
    $releases = @(1..20 | ForEach-Object {
            New-Release -Tag ('b{0}' -f (7100 - $_)) -Assets @('llama-bin-win-cuda-x64.zip')
        })
    . $githubMocks -Releases $releases

    Assert-Throws -What 'no Vulkan build in 20 releases' -Pattern 'none of the 20 newest llama\.cpp releases' -Body { Get-VulkanRelease }
    Assert-Equal 1 $script:Calls.Count 'GitHub lookups'
}

Test-Case '-Version returns the tagged release without scanning the list' {
    . $loadSetup -Path $setupScript
    . $githubMocks -Version 'b6990' -Releases (New-Release -Tag 'b6990' -Assets @('llama-b6990-bin-win-vulkan-x64.zip'))

    $release = Get-VulkanRelease

    Assert-Equal 'b6990' $release.Tag 'chosen tag'
    Assert-Equal 'llama-b6990-bin-win-vulkan-x64.zip' $release.AssetName 'chosen asset'
    Assert-Equal 1 $script:Calls.Count 'GitHub lookups'
    Assert-Match $script:Calls[0] 'releases/tags/b6990$' 'lookup URL'
}

Test-Case '-Version throws instead of falling back when the tag has no Windows Vulkan zip' {
    . $loadSetup -Path $setupScript
    . $githubMocks -Version 'b6990' -Releases (New-Release -Tag 'b6990' -Assets @(
            'llama-b6990-bin-ubuntu-vulkan-x64.zip',
            'llama-b6990-bin-win-cpu-x64.zip'))

    Assert-Throws -What 'tagged release with no Vulkan zip' -Pattern 'has no llama-\*-bin-win-vulkan-x64\.zip asset' -Body { Get-VulkanRelease }
    Assert-Equal 1 $script:Calls.Count 'GitHub lookups, so the list scan was not reached'
    Assert-Match $script:Calls[0] 'releases/tags/b6990$' 'lookup URL'
}

if ($script:Failures -gt 0) {
    Write-Host ('{0} of {1} case(s) failed' -f $script:Failures, $script:Cases)
    exit 1
}

Write-Host ('ok   {0} release case(s), all cases passed' -f $script:Cases)
exit 0
