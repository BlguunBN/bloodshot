# verify-windows.ps1 -Dir <dir>: verifies the unsigned Windows x64 CLI zip digest,
# its strict member allowlist, bundled runtime DLLs, delay-load imports, and that the
# extracted binary runs with only System32 and Windows on PATH.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Dir
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Fail([string]$Message) {
    throw "verify-windows: $Message"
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

function Test-BundleEntry([string]$Name) {
    if ($Name -ceq 'bloodshot.exe' -or $Name -ceq 'LICENSE' -or $Name -ceq 'THIRD-PARTY-NOTICES.md' -or $Name -ceq 'FFmpeg-LICENSE.txt') {
        return $true
    }
    if (-not $Name.EndsWith('.dll', [StringComparison]::Ordinal)) { return $false }
    if ($Name.Contains('/') -or $Name.Contains('\') -or $Name.Contains('..')) { return $false }
    $prefixes = @('wgpu_native.dll', 'avcodec-', 'avformat-', 'avutil-', 'avfilter-', 'avdevice-',
        'swscale-', 'swresample-', 'zlib', 'vcruntime140', 'msvcp140', 'concrt140', 'vccorlib140')
    foreach ($prefix in $prefixes) {
        if ($Name.StartsWith($prefix, [StringComparison]::Ordinal)) { return $true }
    }
    return $false
}

if (-not $env:BLOODSHOT_VERSION) { Fail 'Set BLOODSHOT_VERSION.' }
if (-not $env:EXPECTED_SHA) { Fail 'Set EXPECTED_SHA.' }
$version = [string]$env:BLOODSHOT_VERSION
$expected = ([string]$env:EXPECTED_SHA).ToLowerInvariant()
$zipPath = Join-Path $Dir "bloodshot-$version-windows-x64.zip"
if (-not (Test-Path -LiteralPath $zipPath -PathType Leaf)) { Fail "Missing $zipPath" }

$actual = Get-Sha256Hex $zipPath
if ($actual -ne $expected) { Fail "Windows zip digest mismatch (got $actual, expected $expected)." }

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$entries = New-Object System.Collections.Generic.List[string]
$archive = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
try {
    foreach ($entry in $archive.Entries) {
        $name = $entry.FullName
        if (-not (Test-BundleEntry $name)) { Fail "Unexpected entry '$name' in the Windows release archive." }
        if ($entries.Contains($name)) { Fail "Duplicate entry '$name' in the Windows release archive." }
        $entries.Add($name)
    }
} finally {
    if ($archive) { $archive.Dispose() }
}
foreach ($required in @('bloodshot.exe', 'wgpu_native.dll', 'LICENSE', 'THIRD-PARTY-NOTICES.md', 'FFmpeg-LICENSE.txt', 'vcruntime140.dll')) {
    if (-not $entries.Contains($required)) { Fail "Windows release archive is missing $required." }
}
foreach ($pattern in @('avcodec-*.dll', 'avformat-*.dll', 'avutil-*.dll', 'swscale-*.dll', 'swresample-*.dll')) {
    $found = @($entries | Where-Object { $_ -like $pattern })
    if ($found.Count -eq 0) { Fail "Windows release archive is missing $pattern." }
}

$temporary = Join-Path $env:TEMP ("bloodshot-verify-" + [Guid]::NewGuid().ToString('N'))
$extract = Join-Path $temporary 'extract'
$solo = Join-Path $temporary 'solo'
try {
    New-Item -ItemType Directory -Path $extract, $solo -Force | Out-Null
    $tar = Join-Path $env:WINDIR 'System32\tar.exe'
    if (-not (Test-Path -LiteralPath $tar)) { Fail "Missing System32 tar.exe at $tar." }
    & $tar -xf $zipPath -C $extract
    if ($LASTEXITCODE -ne 0) { Fail 'System32 tar.exe failed to extract the Windows zip.' }
    foreach ($name in $entries) {
        if (-not (Test-Path -LiteralPath (Join-Path $extract $name) -PathType Leaf)) { Fail "Extracted archive is missing $name." }
    }
    $left = @(Get-ChildItem -LiteralPath $extract -Force | Where-Object { -not $entries.Contains($_.Name) })
    if ($left.Count -ne 0) { Fail 'Extracted archive contains unexpected files.' }

    # Delay-load verification: runtime DLLs must never be eager imports of bloodshot.exe.
    $readobj = ''
    foreach ($candidate in @('C:\Program Files\LLVM\bin\llvm-readobj.exe', (Join-Path $env:WINDIR 'System32\llvm-readobj.exe'))) {
        if (Test-Path -LiteralPath $candidate) { $readobj = $candidate; break }
    }
    if (-not $readobj) {
        $cmd = Get-Command llvm-readobj.exe -ErrorAction SilentlyContinue
        if ($cmd) { $readobj = $cmd.Source }
    }
    if (-not $readobj) { Fail 'llvm-readobj.exe was not found for the DelayImport check.' }
    $exe = Join-Path $extract 'bloodshot.exe'
    $output = & $readobj --coff-imports $exe
    if ($LASTEXITCODE -ne 0) { Fail 'llvm-readobj --coff-imports failed.' }
    $section = ''
    $eager = @()
    $delayed = @()
    foreach ($line in $output) {
        $text = [string]$line
        if ($text -match '^DelayImport \{') { $section = 'delay'; continue }
        if ($text -match '^Import \{') { $section = 'eager'; continue }
        if ($text -match '^\}') { $section = ''; continue }
        if ($section -ne '' -and $text -match '^\s+Name:\s*(\S+)\s*$') {
            $dll = $Matches[1].ToLowerInvariant()
            if ($section -eq 'eager') { $eager += $dll } else { $delayed += $dll }
        }
    }
    foreach ($dll in $eager) {
        if ($dll -eq 'wgpu_native.dll' -or $dll -match '^(avcodec|avformat|avutil|avfilter|avdevice|swscale|swresample|zlib)') {
            Fail "bloodshot.exe eagerly imports $dll (expected DelayImport)."
        }
    }
    if ($delayed -notcontains 'wgpu_native.dll') { Fail 'bloodshot.exe does not delay-load wgpu_native.dll.' }
    if (-not ($delayed | Where-Object { $_ -like 'avcodec-*' })) { Fail 'bloodshot.exe does not delay-load avcodec.' }

    # Clean PATH: only System32 and Windows are visible to the binary.
    $savedPath = $env:PATH
    try {
        $env:PATH = "$env:WINDIR\System32;$env:WINDIR"
        $got = (& $exe --version | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $got -ne "bloodshot $version") {
            Fail "bloodshot --version returned '$got', expected 'bloodshot $version'."
        }
        $helpOut = & $exe --help
        if ($LASTEXITCODE -ne 0) { Fail 'bloodshot --help failed with only System32 on PATH.' }
        $helpText = ($helpOut | Out-String)
        if ($helpText.Length -lt 20) { Fail 'bloodshot --help printed no usage text.' }
        $probeRaw = (& $exe probe --json | Out-String)
        if ($LASTEXITCODE -ne 0) { Fail 'bloodshot probe --json failed with only System32 on PATH.' }
        try {
            $probe = $probeRaw | ConvertFrom-Json
        } catch {
            Fail 'bloodshot probe --json did not print JSON.'
        }
        if ($null -eq $probe) { Fail 'bloodshot probe --json returned no document.' }

        Copy-Item -LiteralPath $exe -Destination (Join-Path $solo 'bloodshot.exe')
        $soloOut = (& (Join-Path $solo 'bloodshot.exe') --version | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $soloOut -ne "bloodshot $version") {
            Fail "solo bloodshot.exe --version returned '$soloOut', expected 'bloodshot $version'."
        }
    } finally {
        $env:PATH = $savedPath
    }
    Write-Output "Verified Windows zip $actual ($($entries.Count) files, $version)."
} finally {
    if (Test-Path -LiteralPath $temporary) {
        Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
    }
}
