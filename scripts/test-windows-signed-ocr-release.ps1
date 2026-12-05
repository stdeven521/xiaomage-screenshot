#Requires -Version 7.2
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$tempDirectory = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$fixtureName = 'snow-ocr-signing-' + [guid]::NewGuid().ToString('N')
$fixture = Join-Path $tempDirectory $fixtureName
$scripts = Join-Path $fixture 'scripts'
$build = Join-Path $fixture 'build'
$cache = Join-Path $fixture 'artifacts'
$pinDirectory = Join-Path $fixture 'snow_shot/packaging'
$cargoDirectory = Join-Path $fixture 'snow-crates/crates/snow-ocr-process'
$workerDirectory = Join-Path $build 'cargo/x86_64-pc-windows-msvc/release'
$worker = Join-Path $workerDirectory 'snow-ocr-process.exe'
$archiveName = 'snow-ocr-runtime-1.2.0-windows-x64.zip'
$descriptorName = 'snow-shot-ocr-asset-manifest-windows-x64.json'

try {
    $null = New-Item -ItemType Directory -Path $scripts, $cache, $pinDirectory, $cargoDirectory, $workerDirectory -Force
    foreach ($name in 'prepare-snow-shot-ocr-runtime.ps1', 'snow-shot-ocr-release-runtime.ps1', 'snow-shot-ocr-native-validation.ps1') {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $scripts
    }
    $prepare = Join-Path $scripts 'prepare-snow-shot-ocr-runtime.ps1'
    $pin = Join-Path $pinDirectory 'snow-shot-ocr-asset-manifest.json'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../snow_shot/packaging/snow-shot-ocr-asset-manifest.json') -Destination $pin
    Set-Content -LiteralPath (Join-Path $cargoDirectory 'Cargo.toml') -Value 'version = "1.2.0"'
    Set-Content -LiteralPath (Join-Path $build 'CMakeCache.txt') -Value @(
        'SNOW_WINDOWS_ARCHITECTURE:STRING=x64', 'VCPKG_TARGET_TRIPLET:STRING=x64-windows-static')
    # Headers for a fixture x64 PE. The test never executes these bytes.
    $bytes = [byte[]]::new(128)
    [BitConverter]::GetBytes([uint16]0x5a4d).CopyTo($bytes, 0)
    [BitConverter]::GetBytes([uint32]64).CopyTo($bytes, 0x3c)
    [BitConverter]::GetBytes([uint32]0x4550).CopyTo($bytes, 64)
    [BitConverter]::GetBytes([uint16]0x8664).CopyTo($bytes, 68)
    [IO.File]::WriteAllBytes($worker, $bytes)
    $sourceHash = (Get-FileHash -LiteralPath $worker).Hash.ToLowerInvariant()
    Set-Content -LiteralPath (Join-Path $scripts 'snow-build-environment.ps1') -Value @'
function Get-SnowWindowsHostArchitecture { if ($AllowUnsigned) { 'arm64' } else { 'x64' } }
function Get-SnowWindowsTarget {
    [pscustomobject]@{ ReleasePreset = 'fixture'; HostArchitecture = (Get-SnowWindowsHostArchitecture)
        Platform = 'windows-x64'; RustTarget = 'x86_64-pc-windows-msvc'; Triplet = 'x64-windows-static' }
}
function Set-SnowBuildEnvironment {}
function Get-Command([string]$Name) {
    if ($Name -ne 'dumpbin.exe') { throw "Unexpected tool: $Name" }
    [pscustomobject]@{ Source = { $global:LASTEXITCODE = 0 } }
}
'@
    Set-Content -LiteralPath (Join-Path $scripts 'windows-code-signing.ps1') -Value @'
function Initialize-WindowsCodeSigning {}
function Invoke-WindowsCodeSigning([string]$Path) {
    [IO.File]::AppendAllText($Path, 'fixture-signature')
    Set-Alias -Name $Path -Value Invoke-FixtureWorker -Scope 1
}
function Invoke-FixtureWorker {
    if ($args[0] -cne '--version' -or -not [IO.File]::ReadAllText($stagedWorker).EndsWith('fixture-signature')) {
        throw 'Native probe must run on the signed staging copy.'
    }
    $global:LASTEXITCODE = 0
    'snow-ocr-process 1.2.0 windows-x86_64 protocol 7'
}
'@

    $null = & $prepare -BuildDirectory $build -SkipBuild -AllowUnsigned
    $legacy = Get-Content -Raw -LiteralPath (Join-Path $build $descriptorName) | ConvertFrom-Json
    $upstream = "https://www.modelscope.cn/models/mgchao/SnowShotOCR/resolve/master/runtime/1.2.0/windows-x64/$archiveName"
    if ($legacy.runtime.archive.url -cne $upstream -or $legacy.runtime.files[0].sha256 -cne $sourceHash) {
        throw 'Unsigned preparation must retain the upstream URL and unmodified worker.'
    }
    $marker = Join-Path $cache "$archiveName.published.sha256"
    Set-Content -LiteralPath $marker -Value $legacy.runtime.archive.sha256
    $markerHash = (Get-FileHash -LiteralPath $marker).Hash
    $null = & $prepare -BuildDirectory $build -SkipBuild
    $release = Join-Path $build 'personal-ocr-v1.2.0-windows-x64'
    $signed = Get-Content -Raw -LiteralPath (Join-Path $release $descriptorName) | ConvertFrom-Json
    $report = Get-Content -Raw -LiteralPath (Join-Path $release 'snow-ocr-runtime-1.2.0-windows-x64.manifest.json') | ConvertFrom-Json
    $forkUrl = "https://github.com/stdeven521/xiaomage-screenshot/releases/download/personal-ocr-v1.2.0/$archiveName"
    $signedArchive = Join-Path $release $archiveName
    $expectedBytes = [byte[]]($bytes + [Text.Encoding]::UTF8.GetBytes('fixture-signature'))
    $expectedHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($expectedBytes)).ToLowerInvariant()
    $archiveHash = (Get-FileHash -LiteralPath $signedArchive).Hash.ToLowerInvariant()
    if ($signed.runtime.archive.url -cne $forkUrl -or $report.UploadUrl -cne $forkUrl -or -not $report.NativeValidation.Passed -or
        $signed.runtime.files[0].sha256 -cne $expectedHash -or $report.Files[0].sha256 -cne $expectedHash -or
        $signed.runtime.archive.sha256 -cne $archiveHash -or $report.Archive.sha256 -cne $archiveHash -or
        (Get-Content -LiteralPath "$signedArchive.sha256") -cne "$archiveHash  $archiveName") {
        throw 'Signed release must pin the signed, native-probed worker and final ZIP under the fork URL.'
    }
    foreach ($unchanged in (Join-Path $build $archiveName), (Join-Path $cache $archiveName)) {
        if ((Get-FileHash -LiteralPath $unchanged).Hash.ToLowerInvariant() -cne $legacy.runtime.archive.sha256) {
            throw "Signed preparation overwrote the unsigned archive: $unchanged"
        }
    }
    if ((Get-FileHash -LiteralPath $marker).Hash -cne $markerHash -or (Get-FileHash -LiteralPath $worker).Hash -ine $sourceHash) {
        throw 'Signed preparation modified the upstream published marker or build output.'
    }
    foreach ($failure in 'artifacts already exist', 'release is already pinned') {
        if ($failure -eq 'release is already pinned') { Copy-Item -LiteralPath (Join-Path $release $descriptorName) -Destination $pin -Force }
        try { $null = & $prepare -BuildDirectory $build -SkipBuild; throw 'Duplicate preparation succeeded.' }
        catch { if ($_.Exception.Message -notlike "*$failure*") { throw } }
        if ((Get-FileHash -LiteralPath $signedArchive).Hash -ine $archiveHash) { throw 'Duplicate preparation replaced the signed ZIP.' }
    }
    Write-Output 'Windows signed OCR release checks passed.'
} finally {
    $actual = [IO.Path]::GetFullPath($fixture)
    if ([IO.Path]::GetDirectoryName($actual).TrimEnd('\') -ine $tempDirectory.TrimEnd('\') -or
        [IO.Path]::GetFileName($actual) -cne $fixtureName) { throw 'Unsafe test cleanup path.' }
    if (Test-Path -LiteralPath $actual) { Remove-Item -LiteralPath $actual -Recurse -Force }
}
