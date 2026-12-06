#Requires -Version 5.1
<#
.SYNOPSIS
  Runs Qwen3 8B (Q4_K_M) on an 8 GB AMD RX 580 (Polaris / gfx803) with the
  llama.cpp Vulkan build, served by llama-server behind an API key.

.DESCRIPTION
  Safe to re-run. Every step checks before it acts:

    * the llama.cpp Vulkan build is downloaded only when a newer build exists;
    * the model is checked against Hugging Face's SHA-256 (x-linked-etag), not
      just its size, and a partial download resumes instead of restarting;
    * the API key is generated once, saved to api-key.txt, and reused after, and
      llama-server reads it with --api-key-file, so it never shows up in the
      process list;
    * the server is not started twice: if it is already healthy for this model,
      the script does nothing.

  ROCm is not an option here (gfx803 was dropped), and Ollama / LM Studio fall
  back to the CPU on Windows. The Vulkan backend is the working path.

.PARAMETER Version
  Pin a llama.cpp build tag such as b13023. Default: the newest release that
  actually ships a Windows Vulkan binary.

.PARAMETER Root
  Install root. Default: %LOCALAPPDATA%\llama-rx580, so nothing large lands in
  this repository.

.EXAMPLE
  .\llama-rx580.ps1

.EXAMPLE
  .\llama-rx580.ps1 -Port 8081

.EXAMPLE
  .\llama-rx580.ps1 -BindAddress 0.0.0.0
#>
[CmdletBinding()]
param(
    [string] $Version,

    [string] $Root,

    [string] $BindAddress = '127.0.0.1',

    [ValidateRange(1024, 65535)]
    [int] $Port = 8080,

    [ValidateRange(2048, 65536)]
    [int] $Context = 8192,

    [ValidateRange(0, 999)]
    [int] $GpuLayers = 99,

    [string] $ApiKey,

    [ValidateRange(30, 1800)]
    [int] $StartupTimeout = 300
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if ($PSVersionTable.PSVersion.Major -le 5) {
    $current = [Net.ServicePointManager]::SecurityProtocol
    [Net.ServicePointManager]::SecurityProtocol = $current -bor [Net.SecurityProtocolType]::Tls12
}

$modelRepo = 'Qwen/Qwen3-8B-GGUF'
$modelFile = 'Qwen3-8B-Q4_K_M.gguf'

# --- paths ------------------------------------------------------------------

if (-not [string]::IsNullOrWhiteSpace($Root)) {
    $rootPath = $Root
} elseif (-not [string]::IsNullOrWhiteSpace($env:LLAMA_HOME)) {
    $rootPath = $env:LLAMA_HOME
} else {
    $rootPath = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'llama-rx580'
}
$rootPath = [IO.Path]::GetFullPath($rootPath)

$binDir      = Join-Path $rootPath 'bin'
$modelsDir   = Join-Path $rootPath 'models'
$logDir      = Join-Path $rootPath 'logs'
$tmpDir      = Join-Path $rootPath 'tmp'
$statePath   = Join-Path $rootPath 'server.json'
$releasePath = Join-Path $rootPath 'release.json'
$keyPath     = Join-Path $rootPath 'api-key.txt'
$serverExe   = Join-Path $binDir 'llama-server.exe'
$modelPath   = Join-Path $modelsDir $modelFile

# --- small helpers ----------------------------------------------------------

function Write-Step {
    param([string] $Message)
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Note {
    param([string] $Message)
    Write-Host "    $Message" -ForegroundColor DarkGray
}

function Test-WindowsHost {
    $isWindowsVariable = Get-Variable -Name 'IsWindows' -ErrorAction SilentlyContinue
    if ($null -ne $isWindowsVariable) {
        return [bool] $isWindowsVariable.Value
    }
    return ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT)
}

function Get-Prop {
    param($Object, [string] $Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}

function Read-JsonFile {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction SilentlyContinue
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    try { return ($raw | ConvertFrom-Json) } catch { return $null }
}

function Write-JsonFile {
    param([string] $Path, $Value)
    $Value | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding UTF8
}

# --- downloads --------------------------------------------------------------

function Get-CurlPath {
    # Get-Command can return several matches (e.g. /usr/bin/curl and /bin/curl), and
    # .Source on an array joins them into an invalid path, so take the first one.
    $curl = @(Get-Command -Name 'curl.exe' -CommandType Application -ErrorAction SilentlyContinue) |
        Select-Object -First 1
    if ($null -ne $curl) { return [string] $curl.Source }

    if (Test-WindowsHost) {
        throw 'curl.exe was not found. It ships with Windows 10 1803+ and Windows 11; install it and re-run.'
    }

    $posixCurl = @(Get-Command -Name 'curl' -CommandType Application -ErrorAction SilentlyContinue) |
        Select-Object -First 1
    if ($null -ne $posixCurl) { return [string] $posixCurl.Source }

    throw 'curl was not found; it is needed for downloads.'
}

function Invoke-Curl {
    param([string[]] $Arguments)
    $curlPath = Get-CurlPath
    $output = & $curlPath @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw ("curl failed with exit code {0}: {1}" -f $LASTEXITCODE, ($Arguments -join ' '))
    }
    return $output
}

function Get-FileSha256 {
    param([string] $Path)
    $hash = Get-FileHash -LiteralPath $Path -Algorithm SHA256
    return ([string] $hash.Hash).ToLowerInvariant()
}

function Get-RemoteFileInfo {
    param([string] $Uri)
    try {
        $lines = Invoke-Curl -Arguments @('-sIL', '--max-time', '60', $Uri)
    } catch {
        return $null
    }

    # Split the output into one entry per response block; a status line starts
    # a new one. Hugging Face puts x-linked-size and x-linked-etag (the file's
    # SHA-256) on the redirect response, and content-length on the 200 after it.
    $blocks = New-Object System.Collections.Generic.List[object]
    $current = $null
    $linkedSize = $null
    $linkedEtag = $null

    foreach ($line in $lines) {
        if ($line -match '^HTTP/\S+\s+(\d{3})') {
            $current = @{ Status = [int] $matches[1]; Headers = @{} }
            $blocks.Add($current)
            continue
        }
        if ($null -eq $current) { continue }

        $pair = $line -split ':', 2
        if ($pair.Count -ne 2) { continue }

        $name = $pair[0].Trim().ToLowerInvariant()
        $value = $pair[1].Trim()
        $current.Headers[$name] = $value

        if ($name -eq 'x-linked-size' -and $value -match '^\d+$') {
            $linkedSize = [int64] $value
        }
        if ($name -eq 'x-linked-etag' -and $value -match '^"?([0-9a-fA-F]{64})"?$') {
            $linkedEtag = $matches[1].ToLowerInvariant()
        }
    }

    $size = $null
    if ($null -ne $linkedSize) {
        $size = $linkedSize
    } elseif ($blocks.Count -gt 0) {
        $last = $blocks[$blocks.Count - 1]
        # Never take the length of an HTML page (an error or consent page) for
        # the model size: that would delete a good download, or accept a bad one.
        if ($last.Status -eq 200 -and -not ([string] $last.Headers['content-type'] -match '^text/')) {
            $length = [string] $last.Headers['content-length']
            if ($length -match '^\d+$') { $size = [int64] $length }
        }
    }

    if ($null -eq $size -and $null -eq $linkedEtag) { return $null }

    return [pscustomobject]@{
        Size   = $size
        Sha256 = $linkedEtag
    }
}

function Save-File {
    param(
        [string] $Uri,
        [string] $Path,
        [int64]  $ExpectedSize = 0,
        [string] $ExpectedSha256
    )

    $partial = "$Path.part"
    $arguments = @(
        '-L', '--fail', '--retry', '5', '--retry-delay', '3',
        '--connect-timeout', '30', '--progress-bar',
        '-o', $partial
    )

    if (Test-Path -LiteralPath $partial) {
        Write-Note 'resuming the partial download'
        $arguments += @('-C', '-')
    } else {
        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
    }
    $arguments += $Uri

    Write-Note "downloading $Uri"
    Invoke-Curl -Arguments $arguments | Out-Null

    if ($ExpectedSize -gt 0) {
        $actualSize = (Get-Item -LiteralPath $partial).Length
        if ($actualSize -ne $ExpectedSize) {
            throw ("download is the wrong size (expected {0:N0} bytes, got {1:N0}). Delete {2} and re-run." -f $ExpectedSize, $actualSize, $partial)
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
        Write-Note 'verifying the SHA-256 (this reads the whole file once)'
        $actualHash = Get-FileSha256 -Path $partial
        if ($actualHash -ne $ExpectedSha256.ToLowerInvariant()) {
            Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
            throw ("download failed its SHA-256 check (expected {0}, got {1}). The bad file was deleted; re-run to try again." -f $ExpectedSha256, $actualHash)
        }
    }

    Move-Item -LiteralPath $partial -Destination $Path -Force
}

# --- llama.cpp release ------------------------------------------------------

function Invoke-GitHubApi {
    param([string] $Uri)
    $headers = @{
        'User-Agent' = 'llama-rx580-setup'
        'Accept'     = 'application/vnd.github+json'
    }
    try {
        return Invoke-RestMethod -Uri $Uri -Headers $headers -TimeoutSec 60
    } catch {
        $status = 0
        $responseProperty = $_.Exception.PSObject.Properties['Response']
        if ($null -ne $responseProperty -and $null -ne $responseProperty.Value) {
            $statusProperty = $responseProperty.Value.PSObject.Properties['StatusCode']
            if ($null -ne $statusProperty) { $status = [int] $statusProperty.Value }
        }
        if ($status -eq 403 -or $status -eq 429) {
            throw 'GitHub refused the request (rate limited). Pass -Version b<build> to skip the lookup.'
        }
        throw
    }
}

function ConvertTo-Release {
    param($Release)
    $asset = @($Release.assets) |
        Where-Object { $_.name -match '^llama-b\d+-bin-win-vulkan-x64\.zip$' } |
        Select-Object -First 1

    if ($null -eq $asset) { return $null }

    return [pscustomobject]@{
        Tag       = [string] $Release.tag_name
        AssetName = [string] $asset.name
        Url       = [string] $asset.browser_download_url
        Size      = [int64] $asset.size
    }
}

function Get-VulkanRelease {
    if (-not [string]::IsNullOrWhiteSpace($Version)) {
        $release = Invoke-GitHubApi -Uri "https://api.github.com/repos/ggml-org/llama.cpp/releases/tags/$Version"
        $resolved = ConvertTo-Release -Release $release
        if ($null -eq $resolved) {
            throw ("release {0} has no llama-*-bin-win-vulkan-x64.zip asset." -f $Version)
        }
        return $resolved
    }

    # /releases/latest can point at a packaging tag with no binaries, so scan
    # the newest releases for one that actually ships the Vulkan build.
    $releases = Invoke-GitHubApi -Uri 'https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=20'
    foreach ($release in @($releases)) {
        $resolved = ConvertTo-Release -Release $release
        if ($null -ne $resolved) { return $resolved }
    }
    throw 'none of the 20 newest llama.cpp releases ships a Windows Vulkan build.'
}

function Install-LlamaCpp {
    param($Release)

    Write-Step ("llama.cpp {0} ({1})" -f $Release.Tag, $Release.AssetName)

    $installed = Read-JsonFile -Path $releasePath
    $installedTag = [string] (Get-Prop $installed 'tag' '')
    $binaryPresent = Test-Path -LiteralPath $serverExe

    if ($installedTag -eq $Release.Tag -and $binaryPresent) {
        Write-Note 'already installed, nothing to do'
        return
    }

    $live = Get-LiveServer
    if ($null -ne $live) {
        throw ("llama-server (pid {0}) is running and would keep the new DLLs locked. Stop it first: Stop-Process -Id {0}" -f [int] (Get-Prop $live 'pid' 0))
    }
    $holders = @(Get-Process -Name 'llama-server' -ErrorAction SilentlyContinue)
    if ($holders.Count -gt 0) {
        throw ("llama-server (pid {0}) is running and would keep the new DLLs locked. Stop it first." -f $holders[0].Id)
    }

    $zipPath = Join-Path $tmpDir ("llama-{0}.zip" -f $Release.Tag)
    $extractDir = Join-Path $tmpDir ("extract-{0}" -f $Release.Tag)

    $zipReady = (Test-Path -LiteralPath $zipPath) -and
        ((Get-Item -LiteralPath $zipPath).Length -eq $Release.Size)

    if ($zipReady) {
        Write-Note 'using the zip already in tmp'
    } else {
        Save-File -Uri $Release.Url -Path $zipPath -ExpectedSize $Release.Size
    }

    if (Test-Path -LiteralPath $extractDir) {
        Remove-Item -LiteralPath $extractDir -Recurse -Force
    }
    Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force

    if (-not (Test-Path -LiteralPath (Join-Path $extractDir 'llama-server.exe'))) {
        throw ("the archive did not contain llama-server.exe (looked in {0})." -f $extractDir)
    }

    if (Test-Path -LiteralPath $binDir) {
        Remove-Item -LiteralPath $binDir -Recurse -Force
    }
    Move-Item -LiteralPath $extractDir -Destination $binDir

    Write-JsonFile -Path $releasePath -Value ([pscustomobject]@{
            tag         = $Release.Tag
            asset       = $Release.AssetName
            installedAt = (Get-Date).ToString('o')
        })

    Write-Note ("installed into {0}" -f $binDir)
}

# --- model ------------------------------------------------------------------

function Install-Model {
    Write-Step ("model {0}" -f $modelFile)

    $uri = "https://huggingface.co/$modelRepo/resolve/main/$modelFile"
    $remote = Get-RemoteFileInfo -Uri $uri

    $remoteSize = $null
    $remoteHash = $null
    if ($null -ne $remote) {
        $remoteSize = $remote.Size
        $remoteHash = $remote.Sha256
    }

    if ($null -ne $remoteSize) {
        Write-Note ("remote size is {0:N0} bytes" -f $remoteSize)
    } else {
        Write-Note 'could not read the remote size'
    }

    if ($null -ne $remoteHash) {
        Write-Note ("remote sha256 is {0}" -f $remoteHash)
    } else {
        Write-Note 'could not read the remote SHA-256; only the size can be checked'
    }

    if (Test-Path -LiteralPath $modelPath) {
        $localSize = (Get-Item -LiteralPath $modelPath).Length
        $sizeOk = ($null -eq $remoteSize -or $localSize -eq $remoteSize)

        # A size alone cannot tell a truncated or corrupted file from a good one,
        # so the existing file is hashed too. This reads it once per run.
        $hashOk = $true
        if ($null -ne $remoteHash) {
            Write-Note 'checking the existing file against the remote SHA-256 (reads it once)'
            $hashOk = ((Get-FileSha256 -Path $modelPath) -eq $remoteHash)
        }

        if ($sizeOk -and $hashOk) {
            Write-Note 'already downloaded and verified, nothing to do'
            return
        }

        Write-Note 'the existing file does not match; downloading again'
        Remove-Item -LiteralPath $modelPath -Force
    }

    $expected = 0
    if ($null -ne $remoteSize) { $expected = $remoteSize }

    Save-File -Uri $uri -Path $modelPath -ExpectedSize $expected -ExpectedSha256 $remoteHash
}

# --- api key ----------------------------------------------------------------

function Protect-KeyFile {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $acl = Get-Acl -LiteralPath $keyPath
        $acl.SetAccessRuleProtection($true, $false)
        $rule = New-Object Security.AccessControl.FileSystemAccessRule(
            $identity, 'FullControl', 'Allow')
        $acl.AddAccessRule($rule)
        Set-Acl -LiteralPath $keyPath -AclObject $acl
    } catch {
        Write-Note "could not tighten the permissions on the key file: $($_.Exception.Message)"
    }
}

function Save-ApiKey {
    # llama-server reads --api-key-file line by line, verbatim, so the file must
    # hold exactly these bytes: no BOM, no CRLF, no stray whitespace. Rewrite it
    # whenever it differs from the key in use, and say whether it was written.
    param([string] $Key)

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $wanted = $utf8.GetBytes($Key)

    if (Test-Path -LiteralPath $keyPath) {
        $current = [IO.File]::ReadAllBytes($keyPath)
        if ($current.Length -eq $wanted.Length) {
            $same = $true
            for ($i = 0; $i -lt $wanted.Length; $i++) {
                if ($current[$i] -ne $wanted[$i]) { $same = $false; break }
            }
            if ($same) { return $false }
        }
    }

    [IO.File]::WriteAllBytes($keyPath, $wanted)
    Protect-KeyFile
    return $true
}

function Get-ApiKey {
    if (-not [string]::IsNullOrWhiteSpace($ApiKey)) {
        $fromParameter = $ApiKey.Trim()
        if (Save-ApiKey -Key $fromParameter) {
            Write-Note ("wrote the -ApiKey value to {0}" -f $keyPath)
        }
        return $fromParameter
    }
    if (-not [string]::IsNullOrWhiteSpace($env:LLAMA_API_KEY)) {
        $fromEnvironment = $env:LLAMA_API_KEY.Trim()
        if (Save-ApiKey -Key $fromEnvironment) {
            Write-Note ("wrote the LLAMA_API_KEY value to {0}" -f $keyPath)
        }
        return $fromEnvironment
    }
    if (Test-Path -LiteralPath $keyPath) {
        $existing = (Get-Content -LiteralPath $keyPath -Raw).Trim()
        if (-not [string]::IsNullOrEmpty($existing)) {
            Save-ApiKey -Key $existing | Out-Null
            return $existing
        }
    }

    $bytes = New-Object 'byte[]' 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    $key = -join ($bytes | ForEach-Object { $_.ToString('x2') })

    Save-ApiKey -Key $key | Out-Null

    Write-Step 'generated a new API key'
    Write-Note ("stored in {0}" -f $keyPath)

    return $key
}

# --- server -----------------------------------------------------------------

function Test-Health {
    param([int] $TargetPort)

    $splat = @{}
    if ($PSVersionTable.PSVersion.Major -le 5) { $splat['UseBasicParsing'] = $true }

    try {
        $response = Invoke-WebRequest @splat -Uri ("http://127.0.0.1:{0}/health" -f $TargetPort) -TimeoutSec 5
        return ($response.StatusCode -eq 200)
    } catch {
        return $false
    }
}

function Get-LiveServer {
    $state = Read-JsonFile -Path $statePath
    if ($null -eq $state) { return $null }

    $serverPid = [int] (Get-Prop $state 'pid' 0)
    $serverPort = [int] (Get-Prop $state 'port' 0)
    if ($serverPid -le 0 -or $serverPort -le 0) { return $null }

    $process = Get-Process -Id $serverPid -ErrorAction SilentlyContinue
    if ($null -eq $process) { return $null }
    if (-not (Test-Health -TargetPort $serverPort)) { return $null }

    return $state
}

function Quote-Argument {
    param([string] $Value)
    if ($Value.Contains('"')) {
        throw ("cannot pass an argument containing a double quote: {0}" -f $Value)
    }
    if ($Value -match '\s') { return ('"' + $Value + '"') }
    return $Value
}

function Get-LogTail {
    param([string] $Path, [int] $Lines = 25)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $tail = Get-Content -LiteralPath $Path -Tail $Lines -ErrorAction SilentlyContinue
    if ($null -eq $tail) { return '' }
    return ($tail -join [Environment]::NewLine)
}

function Start-LlamaServer {
    $live = Get-LiveServer
    if ($null -ne $live) {
        $liveModel = [string] (Get-Prop $live 'model' '')
        $livePort = [int] (Get-Prop $live 'port' 0)
        if ($liveModel -eq $modelPath -and $livePort -eq $Port) {
            Write-Note ("server already running on port {0} for this model, nothing to do" -f $livePort)
            return $live
        }
        throw ("llama-server is already running on port {0} with {1}. Stop it first: Stop-Process -Id {2}" -f $livePort, $liveModel, [int] (Get-Prop $live 'pid' 0))
    }

    if (Test-Health -TargetPort $Port) {
        throw ("port {0} already answers /health. Use a different -Port, or stop whatever is there." -f $Port)
    }

    Write-Step ("starting llama-server on port {0}" -f $Port)

    $arguments = @(
        '-m', (Quote-Argument $modelPath),
        '--host', $BindAddress,
        '--port', "$Port",
        '--alias', 'llama-rx580',
        '-ngl', "$GpuLayers",
        '-c', "$Context",
        '--api-key-file', (Quote-Argument $keyPath),
        '--jinja'
    ) -join ' '

    $outLog = Join-Path $logDir 'server.out.log'
    $errLog = Join-Path $logDir 'server.err.log'

    $process = Start-Process -FilePath $serverExe -ArgumentList $arguments -PassThru `
        -WindowStyle Hidden -RedirectStandardOutput $outLog -RedirectStandardError $errLog

    Write-Note ("pid {0}, logs in {1}" -f $process.Id, $logDir)

    $deadline = (Get-Date).AddSeconds($StartupTimeout)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 700

        if ($process.HasExited) {
            $tail = Get-LogTail -Path $errLog
            throw ("llama-server exited with code {0} before it was ready.{1}{2}" -f $process.ExitCode, [Environment]::NewLine, $tail)
        }

        if (Test-Health -TargetPort $Port) {
            $state = [pscustomobject]@{
                pid       = $process.Id
                port      = $Port
                baseUrl   = ("http://127.0.0.1:{0}" -f $Port)
                model     = $modelPath
                keyPath   = $keyPath
                keySource = 'file'
                startedAt = (Get-Date).ToString('o')
            }
            Write-JsonFile -Path $statePath -Value $state
            return $state
        }
    }

    Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
    $tail = Get-LogTail -Path $errLog
    throw ("llama-server did not answer /health within {0} seconds, so it was stopped.{1}{2}" -f $StartupTimeout, [Environment]::NewLine, $tail)
}

function Show-Summary {
    param($ServerState)

    $baseUrl = "{0}/v1" -f (Get-Prop $ServerState 'baseUrl' ("http://127.0.0.1:{0}" -f $Port))

    Write-Host ''
    Write-Host 'llama-server is ready.' -ForegroundColor Green
    Write-Host ("  model    : {0}" -f $modelFile)
    Write-Host ("  base URL : {0}" -f $baseUrl)
    Write-Host ("  key file : {0}" -f $keyPath)
    if ($BindAddress -eq '0.0.0.0') {
        Write-Host ("  also on the LAN at http://<this-pc>:{0}/v1" -f $Port)
    }
    Write-Host ''
    Write-Host 'In this PowerShell window:'
    Write-Host ('  $env:LLAMA_BASE_URL = ''{0}''' -f $baseUrl)
    Write-Host ('  $env:LLAMA_API_KEY  = (Get-Content ''{0}'' -Raw)' -f $keyPath)
    Write-Host '  python llama_client.py "hello"'
    Write-Host ''
    Write-Host 'Through a tunnel, in a second window (then use the https URL it prints):'
    Write-Host ("  cloudflared tunnel --url http://127.0.0.1:{0}" -f $Port)
    Write-Host ''
}

# --- main -------------------------------------------------------------------

# A re-run against a healthy server has nothing to install, download or verify,
# so this check comes first and returns in well under a second.
$live = Get-LiveServer
if ($null -ne $live) {
    $liveModel = [string] (Get-Prop $live 'model' '')
    $livePort = [int] (Get-Prop $live 'port' 0)
    if ($liveModel -eq $modelPath -and $livePort -eq $Port) {
        Write-Step 'llama-server is already running for this model'
        Write-Note ("pid {0}, port {1}; nothing to install, download or verify" -f [int] (Get-Prop $live 'pid' 0), $livePort)
        if ((Get-Prop $live 'keySource' '') -ne 'file') {
            Write-Note 'this server was started with the key on its command line; stop it (Stop-Process -Id <pid>) and re-run to start it with --api-key-file'
        }
        Show-Summary -ServerState $live
        return
    }
}

if (-not (Test-WindowsHost)) {
    throw 'This script targets Windows: the RX 580 setup it installs is the Windows Vulkan build. On Linux, Mesa RADV works too, but use the ubuntu-vulkan tarball and tar instead of Expand-Archive.'
}

foreach ($directory in @($rootPath, $binDir, $modelsDir, $logDir, $tmpDir)) {
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
}

$release = Get-VulkanRelease
Install-LlamaCpp -Release $release
Install-Model
# Leaves the key in api-key.txt, which is the only place llama-server reads it from.
Get-ApiKey | Out-Null
$serverState = Start-LlamaServer

Show-Summary -ServerState $serverState
