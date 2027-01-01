# Installs or removes Bloodshot for Windows x64 from the Anomaly release service.
#   irm https://anoma.ly/release/bloodshot/cli/stable/install-ps1 | iex
# or from a saved file: .\install.ps1 [-Channel stable|dev] [-InstallDir DIR] [-NoPathUpdate] [-Uninstall]
# Environment overrides: BLOODSHOT_INSTALL_CHANNEL (stable|dev), BLOODSHOT_INSTALL_DIR,
# BLOODSHOT_RELEASE_BASE_URL, BLOODSHOT_NO_PATH_UPDATE.
# Integrity: HTTPS to the release origin, manifest size/SHA-256, archive SHA-256 and a
# strict member allowlist. No elevation, no registry writes beyond the user PATH entry.
[CmdletBinding()]
param(
    [string]$Channel = '',
    [string]$InstallDir = '',
    [switch]$NoPathUpdate,
    [switch]$Uninstall,
    [switch]$Help
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:Origin = 'https://anoma.ly/release'
$script:MaxManifestBytes = 1048576
$script:MaxArchiveBytes = 536870912

function Fail([string]$Message) {
    throw "Bloodshot installer: $Message"
}

function Show-Usage {
    @"
Usage: install.ps1 [-Channel stable|dev] [-InstallDir DIR] [-NoPathUpdate] [-Uninstall]

  -Channel DIR    Release channel (default stable). BLOODSHOT_INSTALL_CHANNEL overrides the default.
  -InstallDir DIR Install directory (default %LOCALAPPDATA%\Programs\bloodshot).
  -NoPathUpdate   Do not add the install directory to the user PATH.
  -Uninstall      Remove the files owned by the install receipt.
"@
}

function Test-BundleEntry([string]$Name) {
    if ($Name -ceq 'bloodshot.exe' -or $Name -ceq 'wgpu_native.dll' -or $Name -ceq 'LICENSE' -or $Name -ceq 'THIRD-PARTY-NOTICES.md' -or $Name -ceq 'FFmpeg-LICENSE.txt') {
        return $true
    }
    if (-not $Name.EndsWith('.dll', [StringComparison]::Ordinal)) { return $false }
    if ($Name.Contains('/') -or $Name.Contains('\') -or $Name.Contains('..')) { return $false }
    $prefixes = @('avcodec-', 'avformat-', 'avutil-', 'avfilter-', 'avdevice-',
        'swscale-', 'swresample-', 'zlib', 'vcruntime140', 'msvcp140', 'concrt140', 'vccorlib140')
    foreach ($prefix in $prefixes) {
        if ($Name.StartsWith($prefix, [StringComparison]::Ordinal)) { return $true }
    }
    return $false
}

function Get-Sha256Hex([string]$Path) {
    $hasher = [Security.Cryptography.SHA256]::Create()
    $stream = [IO.File]::OpenRead($Path)
    try {
        $digest = $hasher.ComputeHash($stream)
    } finally {
        $stream.Dispose()
        $hasher.Dispose()
    }
    return ([BitConverter]::ToString($digest) -replace '-', '').ToLowerInvariant()
}

function Assert-UserDirectory([string]$Path) {
    if (Test-Path -LiteralPath $Path) {
        $item = Get-Item -LiteralPath $Path -Force
        if (-not $item.PSIsContainer) { Fail "Expected a directory: $Path" }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            Fail "Refusing a directory symlink or junction: $Path"
        }
    }
}

function Ensure-UserDirectory([string]$Path) {
    if (Test-Path -LiteralPath $Path) {
        $item = Get-Item -LiteralPath $Path -Force
        if (-not $item.PSIsContainer) { Fail "Expected a directory: $Path" }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            Fail "Refusing a directory symlink or junction: $Path"
        }
        return
    }
    $parent = Split-Path -Parent $Path
    if ($parent -and (Test-Path -LiteralPath $parent)) { Assert-UserDirectory $parent }
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
}

function Get-FullPath([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    if ($full.Length -gt 3) { $full = $full.TrimEnd('\', '/') }
    return $full
}

function Invoke-Download([string]$Url, [string]$OutFile, [int]$TimeoutSec) {
    try {
        Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing -TimeoutSec $TimeoutSec
    } catch {
        Fail "Could not download $Url ($($_.Exception.Message))."
    }
}

function Read-Manifest([string]$Url) {
    try {
        $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 60
    } catch {
        Fail "Could not download $Url ($($_.Exception.Message))."
    }
    if ($response.RawContentLength -gt $script:MaxManifestBytes) { Fail "Release manifest is too large." }
    if ($response.Content -is [byte[]]) {
        $text = [Text.Encoding]::UTF8.GetString($response.Content)
    } else {
        $text = [string]$response.Content
    }
    if ($text.Length -gt $script:MaxManifestBytes) { Fail "Release manifest is too large." }
    try {
        return $text | ConvertFrom-Json
    } catch {
        Fail "Release manifest is not valid JSON."
    }
}

function Read-UserPath {
    $raw = [Environment]::GetEnvironmentVariable('Path', 'User')
    if ($null -eq $raw) { return @() }
    return @($raw -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
}

function Update-UserPath([string]$Directory, [bool]$Add) {
    $entries = Read-UserPath
    $kept = @()
    $present = $false
    foreach ($entry in $entries) {
        $clean = $entry.TrimEnd('\', '/')
        if ($clean.Equals($Directory, [StringComparison]::OrdinalIgnoreCase)) {
            $present = $true
        } else {
            $kept += $entry
        }
    }
    if ($Add) {
        if ($present) { return }
        $kept += $Directory
    } elseif (-not $present) {
        return
    }
    [Environment]::SetEnvironmentVariable('Path', ($kept -join ';'), 'User')
}

function Remove-OwnedInstall([string]$SupportDir, [string]$ReceiptPath) {
    if (-not (Test-Path -LiteralPath $ReceiptPath)) {
        Write-Output "No Bloodshot install receipt found at $ReceiptPath."
        return
    }
    $receipt = Get-Content -LiteralPath $ReceiptPath -Raw | ConvertFrom-Json
    if ($receipt.app -ne 'bloodshot' -or $receipt.artifact -ne 'cli' -or $receipt.method -ne 'direct') {
        Fail "The receipt at $ReceiptPath is not a Bloodshot direct install receipt."
    }
    $root = Get-FullPath ([string]$receipt.root)
    if (Test-Path -LiteralPath $root) {
        Assert-UserDirectory $root
        $names = @('bloodshot.exe', 'wgpu_native.dll', 'LICENSE', 'THIRD-PARTY-NOTICES.md', 'FFmpeg-LICENSE.txt')
        foreach ($pattern in @('avcodec-*.dll', 'avformat-*.dll', 'avutil-*.dll', 'avfilter-*.dll', 'avdevice-*.dll',
                'swscale-*.dll', 'swresample-*.dll', 'zlib*.dll', 'vcruntime140*.dll', 'msvcp140*.dll',
                'concrt140*.dll', 'vccorlib140*.dll')) {
            foreach ($item in @(Get-ChildItem -LiteralPath $root -Filter $pattern -File -ErrorAction SilentlyContinue)) {
                $names += $item.Name
            }
        }
        foreach ($name in ($names | Select-Object -Unique)) {
            $path = Join-Path $root $name
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            }
        }
        $left = @(Get-ChildItem -LiteralPath $root -Force -ErrorAction SilentlyContinue)
        if ($left.Count -eq 0) { Remove-Item -LiteralPath $root -Force -ErrorAction SilentlyContinue }
        if (-not $NoPathUpdate -and -not ($env:BLOODSHOT_NO_PATH_UPDATE)) {
            Update-UserPath -Directory $root -Add $false
        }
    }
    Remove-Item -LiteralPath $ReceiptPath -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $SupportDir) {
        $left = @(Get-ChildItem -LiteralPath $SupportDir -Force -ErrorAction SilentlyContinue)
        if ($left.Count -eq 0) { Remove-Item -LiteralPath $SupportDir -Force -ErrorAction SilentlyContinue }
    }
    Write-Output 'Removed Bloodshot.'
}

if ($Help) {
    Show-Usage
    return
}

# ---------------------------------------------------------------- environment checks

if (-not [Environment]::Is64BitOperatingSystem -or -not [Environment]::Is64BitProcess) {
    Fail 'Bloodshot supports Windows x64 only.'
}
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
    Fail 'Bloodshot supports Windows x64 only.'
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Fail 'Install Bloodshot as your user, not from an elevated PowerShell.'
}
if ($PSVersionTable.PSVersion.Major -lt 5 -or ($PSVersionTable.PSVersion.Major -eq 5 -and $PSVersionTable.PSVersion.Minor -lt 1)) {
    Fail 'Bloodshot installation requires Windows PowerShell 5.1 or PowerShell 7.'
}
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$origin = $script:Origin
if ($env:BLOODSHOT_RELEASE_BASE_URL) { $origin = $env:BLOODSHOT_RELEASE_BASE_URL }
$origin = $origin.TrimEnd('/')
if (-not $origin.StartsWith('https://', [StringComparison]::OrdinalIgnoreCase)) {
    Fail 'BLOODSHOT_RELEASE_BASE_URL must be an https URL.'
}

if (-not $Channel) {
    if ($env:BLOODSHOT_INSTALL_CHANNEL) { $Channel = $env:BLOODSHOT_INSTALL_CHANNEL } else { $Channel = 'stable' }
}
if ($Channel -ne 'stable' -and $Channel -ne 'dev') {
    Fail 'BLOODSHOT_INSTALL_CHANNEL must be stable or dev.'
}

$supportDir = Join-Path $env:LOCALAPPDATA 'bloodshot'
$receiptPath = Join-Path $supportDir 'install.json'
if ($Uninstall) {
    Assert-UserDirectory $supportDir
    Remove-OwnedInstall -SupportDir $supportDir -ReceiptPath $receiptPath
    return
}

if (-not $InstallDir) {
    if ($env:BLOODSHOT_INSTALL_DIR) { $InstallDir = $env:BLOODSHOT_INSTALL_DIR } else {
        $InstallDir = Join-Path $env:LOCALAPPDATA 'Programs\bloodshot'
    }
}
$installRoot = Get-FullPath $InstallDir
$noPath = $NoPathUpdate -or [bool]$env:BLOODSHOT_NO_PATH_UPDATE

if (Test-Path -LiteralPath $installRoot) { Assert-UserDirectory $installRoot }
if (Test-Path -LiteralPath $supportDir) { Assert-UserDirectory $supportDir }

# ---------------------------------------------------------------- manifest and archive

$manifestUrl = "$origin/bloodshot/cli/$Channel.json"
$manifest = Read-Manifest $manifestUrl
if ([int]$manifest.schema -ne 1 -or $manifest.app -ne 'bloodshot' -or $manifest.artifact -ne 'cli' -or $manifest.channel -ne $Channel) {
    Fail "$manifestUrl is not the Bloodshot cli $Channel manifest."
}
$version = [string]$manifest.release.version
$targetName = 'windows-x64'
$targetProp = $manifest.release.targets.PSObject.Properties[$targetName]
if ($null -eq $targetProp -or $null -eq $targetProp.Value) {
    Fail "Bloodshot $version has no $targetName build."
}
$target = $targetProp.Value
$urlPath = [string]$target.url
$bytes = [long]$target.size
$sha256 = [string]$target.sha256
if ($bytes -le 0 -or $bytes -gt $script:MaxArchiveBytes) { Fail 'Release has an invalid size.' }
if ($sha256 -notmatch '^[0-9a-f]{64}$') { Fail 'Release has an invalid checksum.' }
if ($urlPath -notmatch '^/release/bloodshot/files/[0-9a-f]{64}/[A-Za-z0-9._-]+$') {
    Fail 'Release names an unexpected file URL.'
}
$hostOrigin = $origin
if ($hostOrigin.EndsWith('/release', [StringComparison]::OrdinalIgnoreCase)) {
    $hostOrigin = $hostOrigin.Substring(0, $hostOrigin.Length - '/release'.Length)
}
$archiveUrl = "$hostOrigin$urlPath"
if (-not $archiveUrl.StartsWith('https://', [StringComparison]::OrdinalIgnoreCase)) {
    Fail 'Release archive URL must be https.'
}

$temporary = Join-Path $env:TEMP ("bloodshot-install-" + [Guid]::NewGuid().ToString('N'))
$extractDir = Join-Path $temporary 'extract'
$archive = Join-Path $temporary ("bloodshot-$version.zip")
try {
    New-Item -ItemType Directory -Path $extractDir -Force | Out-Null
    Invoke-Download -Url $archiveUrl -OutFile $archive -TimeoutSec 300
    $actualBytes = (Get-Item -LiteralPath $archive).Length
    if ($actualBytes -ne $bytes) { Fail 'Downloaded archive size does not match the manifest.' }
    if ((Get-Sha256Hex $archive) -ne $sha256) { Fail 'Downloaded archive checksum does not match the manifest.' }

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $hasExe = $false
    $hasWgpu = $false
    $entries = 0
    $zip = [System.IO.Compression.ZipFile]::OpenRead($archive)
    try {
        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName
            if (-not (Test-BundleEntry $name)) { Fail "Unexpected entry '$name' in the Windows release archive." }
            $dest = Join-Path $extractDir $name
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $dest, $true)
            $entries++
            if ($name -ceq 'bloodshot.exe') { $hasExe = $true }
            if ($name -ceq 'wgpu_native.dll') { $hasWgpu = $true }
        }
    } finally {
        if ($zip) { $zip.Dispose() }
    }
    if ($entries -eq 0) { Fail 'Windows release archive is empty.' }
    if (-not $hasExe) { Fail 'Windows release archive is missing bloodshot.exe.' }
    if (-not $hasWgpu) { Fail 'Windows release archive is missing wgpu_native.dll.' }
    foreach ($pattern in @('avcodec-*.dll', 'avformat-*.dll', 'avutil-*.dll', 'swscale-*.dll', 'swresample-*.dll')) {
        if (@(Get-ChildItem -LiteralPath $extractDir -Filter $pattern -File).Count -eq 0) {
            Fail "Windows release archive is missing $pattern."
        }
    }

    # ------------------------------------------------------------ install

    Ensure-UserDirectory $installRoot
    Ensure-UserDirectory $supportDir
    $installRoot = Get-FullPath (Get-Item -LiteralPath $installRoot).FullName
    foreach ($file in @(Get-ChildItem -LiteralPath $extractDir -File | Sort-Object Name)) {
        $dest = Join-Path $installRoot $file.Name
        try {
            [IO.File]::Copy($file.FullName, $dest, $true)
        } catch {
            Fail "Could not install $($file.Name) to $installRoot (close any running Bloodshot process and retry): $($_.Exception.Message)"
        }
    }
    $receipt = [ordered]@{
        app      = 'bloodshot'
        artifact = 'cli'
        channel  = $Channel
        method   = 'direct'
        root     = $installRoot
    } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($receiptPath, $receipt, [Text.UTF8Encoding]::new($false))
    if (-not $noPath) {
        Update-UserPath -Directory $installRoot -Add $true
        if ($env:Path -notlike "*$installRoot*") { $env:Path = "$installRoot;$env:Path" }
    }
    Write-Output "Installed Bloodshot $version ($Channel) to $installRoot."
    if ($noPath) {
        Write-Output "Add $installRoot to PATH to run bloodshot from any shell."
    } else {
        Write-Output 'Open a new terminal, then run: bloodshot --version'
    }
} finally {
    if (Test-Path -LiteralPath $temporary) {
        Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
    }
}
