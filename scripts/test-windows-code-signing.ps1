[CmdletBinding()]
param([string]$CMake = 'cmake.exe')

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'windows-code-signing.ps1')
. (Join-Path $PSScriptRoot 'snow-shot-nsis-payload.ps1')

function Require([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Require-Failure([scriptblock]$Action, [string]$Message) {
    try { & $Action } catch { return }
    throw $Message
}

$testThumbprint = '0123456789ABCDEF0123456789ABCDEF01234567'
$vendorThumbprint = 'FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF'
$certFixture = [pscustomobject]@{
    Thumbprint = $testThumbprint
    HasPrivateKey = $true
    NotBefore = [datetime]::Now.AddDays(-1)
    NotAfter = [datetime]::Now.AddDays(1)
    EnhancedKeyUsageList = @([pscustomobject]@{ ObjectId = '1.3.6.1.5.5.7.3.3' })
}

# The only certificate available to this test is an in-memory fixture.
function Get-Item {
    [CmdletBinding()]
    param([string]$LiteralPath)
    if ($LiteralPath -like 'Cert:*') {
        Require ($LiteralPath -ieq "Cert:\CurrentUser\My\$testThumbprint") 'Unexpected certificate selection.'
        return $certFixture
    }
    Microsoft.PowerShell.Management\Get-Item @PSBoundParameters
}

function Get-AuthenticodeSignature {
    [CmdletBinding()]
    param([Alias('FilePath')][string]$LiteralPath)
    $name = [IO.Path]::GetFileName($LiteralPath)
    $status = 'NotSigned'
    $signer = $null
    $timestamp = $null
    if ($name -eq 'vendor.dll') {
        $status = 'Valid'
        $signer = [pscustomobject]@{ Thumbprint = $vendorThumbprint }
    } elseif ($name -eq 'damaged.exe') {
        $status = 'HashMismatch'
    } elseif (@(Get-Content -LiteralPath $toolLog | Where-Object {
        $_ -like 'sign *' -and $_.Contains($LiteralPath)
    }).Count -gt 0) {
        $status = 'Valid'
        $signer = if ($name -eq 'wrong-publisher.exe') { [pscustomobject]@{Thumbprint = $vendorThumbprint} } else { $certFixture }
        if ($name -ne 'untimestamped.exe') { $timestamp = [pscustomobject]@{ Thumbprint = $vendorThumbprint } }
    }
    [pscustomobject]@{
        Status = $status
        SignatureType = $(if ($status -eq 'Valid') { 'Authenticode' } else { 'None' })
        SignerCertificate = $signer
        TimeStamperCertificate = $timestamp
        StatusMessage = $status
    }
}

$temporaryDirectory = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$testLeaf = 'snow signing ' + [guid]::NewGuid().ToString('N')
$testRoot = Join-Path $temporaryDirectory $testLeaf
$savedEnvironment = @{}
$fixtureVariables = @('SNOW_SIGN_CERT_SHA1', 'SNOW_SIGN_TIMESTAMP_URL', 'SNOW_SIGNTOOL_PATH',
    'SNOW_SIGN_HELPER', 'SNOW_SIGN_POWERSHELL', 'SNOW_TEST_TOOL_LOG', 'SNOW_TEST_SIGN_RESULT',
    'SNOW_TEST_NSIS_LOG', 'SNOW_TEST_NSIS_REJECT', 'SNOW_NSIS_SIGNED_PLUGIN_DIR')
foreach ($name in $fixtureVariables) {
    $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    [Environment]::SetEnvironmentVariable($name, $null, 'Process')
}
try {
    $null = New-Item -ItemType Directory -Path $testRoot
    $toolLog = Join-Path $testRoot 'tool calls.txt'
    $env:SNOW_TEST_TOOL_LOG = $toolLog
    $env:SNOW_TEST_SIGN_RESULT = '0'
    $env:SNOW_SIGNTOOL_PATH = Join-Path $testRoot 'mock signtool.cmd'
    $null = New-Item -ItemType File -Path $toolLog
    Set-Content -LiteralPath $env:SNOW_SIGNTOOL_PATH -Encoding ascii -Value @'
@echo off
>>"%SNOW_TEST_TOOL_LOG%" echo %*
exit /b %SNOW_TEST_SIGN_RESULT%
'@
    $env:SNOW_SIGN_TIMESTAMP_URL = 'https://timestamp.invalid/'
    Require-Failure { Initialize-WindowsCodeSigning } 'Missing signing identity must fail.'
    $env:SNOW_SIGN_CERT_SHA1 = $testThumbprint
    $certFixture.HasPrivateKey = $false
    Require-Failure { Initialize-WindowsCodeSigning } 'Signing identity without a private key must fail.'
    $certFixture.HasPrivateKey = $true
    $env:SNOW_SIGN_TIMESTAMP_URL = ''
    Require-Failure { Initialize-WindowsCodeSigning } 'Missing timestamp URL must fail.'
    $env:SNOW_SIGN_TIMESTAMP_URL = 'https://timestamp.invalid/'
    Initialize-WindowsCodeSigning
    Require ($env:SNOW_SIGN_HELPER -ieq (Join-Path $PSScriptRoot 'windows-code-signing.ps1')) (
        'NSIS must invoke the same helper as the package script.')

    $stage = Join-Path $testRoot 'staged payload'
    $bin = Join-Path $stage 'bin'
    $null = New-Item -ItemType Directory -Path $bin -Force
    foreach ($name in 'app.exe', 'plugin.dll', 'vendor.dll', 'model.bin') {
        Set-Content -LiteralPath (Join-Path $bin $name) -Value $name
    }
    Protect-WindowsCodeSigningTree -Path $stage
    $signCalls = @(Get-Content -LiteralPath $toolLog | Where-Object { $_ -like 'sign *' })
    Require ($signCalls.Count -eq 2) 'Only the two unsigned binaries should be signed.'
    foreach ($name in 'app.exe', 'plugin.dll') {
        $signCall = @($signCalls | Where-Object { $_.Contains((Join-Path $bin $name)) })
        Require ($signCall.Count -eq 1) "Expected one signing operation for $name."
        foreach ($argument in "/sha1 $testThumbprint", '/fd SHA256', '/tr https://timestamp.invalid/', '/td SHA256') {
            Require ($signCall[0] -like "*$argument*") "Signing command omitted $argument."
        }
    }
    Require ((Get-Content -LiteralPath $toolLog -Raw) -match '(?m)^verify /pa .*vendor\.dll') (
        'Existing vendor signatures must also pass embedded signature verification.')
    foreach ($name in 'wrong-publisher.exe', 'untimestamped.exe', 'damaged.exe') {
        $file = Join-Path $testRoot $name
        Set-Content -LiteralPath $file -Value $name
        if ($name -eq 'damaged.exe') {
            $badStage = Join-Path $testRoot 'invalid stage'
            $null = New-Item -ItemType Directory -Path $badStage
            Copy-Item -LiteralPath $file -Destination $badStage
            Require-Failure { Protect-WindowsCodeSigningTree -Path $badStage } 'A bad existing signature must fail.'
            Require (-not ((Get-Content -LiteralPath $toolLog -Raw).Contains((Join-Path $badStage $name)))) (
                'Damaged files must not be re-signed.')
        } else {
            Require-Failure { Invoke-WindowsCodeSigning -Path $file } "Signing should reject $name."
        }
    }
    $env:SNOW_TEST_SIGN_RESULT = '1'
    $file = Join-Path $testRoot 'signing-failure.exe'
    Set-Content -LiteralPath $file -Value 'fixture'
    Require-Failure { Invoke-WindowsCodeSigning -Path $file } 'An error from SignTool must abort the release.'

    $ocr = Join-Path $testRoot 'snow-ocr-process.exe'
    Set-Content -LiteralPath $ocr -Value 'pinned native runtime'
    $ocrDigest = (Get-FileHash -LiteralPath $ocr).Hash
    Require-Failure { Assert-WindowsEmbeddedSignature -Path $ocr } 'Unsigned pinned OCR must be rejected.'
    $env:SNOW_TEST_SIGN_RESULT = '0'
    Assert-WindowsEmbeddedSignature -Path $ocr
    Require ($ocrDigest -ceq (Get-FileHash -LiteralPath $ocr).Hash -and
        @(Get-Content -LiteralPath $toolLog | Where-Object { $_ -like 'sign *' -and $_.Contains($ocr) }).Count -eq 0) (
        'Verifying pinned OCR must never sign or alter its bytes.')

    $nsis = Get-Command makensis.exe -ErrorAction SilentlyContinue
    $nsisPath = if ($nsis) { $nsis.Source } else { Join-Path ${env:ProgramFiles(x86)} 'NSIS/makensis.exe' }
    if (-not (Test-Path -LiteralPath $nsisPath -PathType Leaf)) { throw 'Installer signing tests require NSIS.' }
    $cmakePath = (Get-Command $CMake -CommandType Application -ErrorAction Stop).Source
    $cpackPath = Join-Path (Split-Path -Parent $cmakePath) 'cpack.exe'
    & {
        $env:SNOW_SIGN_HELPER = Join-Path $testRoot 'record sign request.ps1'
        $env:SNOW_TEST_NSIS_LOG = Join-Path $testRoot 'nsis calls.txt'
        Set-Content -LiteralPath $env:SNOW_SIGN_HELPER -Value @'
param([Parameter(Mandatory)][string]$SignFile)
$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $SignFile -PathType Leaf)) { exit 2 }
Add-Content -LiteralPath $env:SNOW_TEST_NSIS_LOG -Value $SignFile
if ($env:SNOW_TEST_NSIS_REJECT) { exit 3 }
[IO.File]::AppendAllText($SignFile, 'fixture-finalization-marker')
'@
        $inputs = Join-Path $testRoot 'signed NSIS inputs'
        $signingConfig = New-SnowShotNsisSigningConfig -Compiler $nsisPath -Directory $inputs
        $plugins = @(Get-ChildItem -LiteralPath $env:SNOW_NSIS_SIGNED_PLUGIN_DIR -Filter '*.dll')
        foreach ($plugin in $plugins) {
            Require (@(Get-Content -LiteralPath $toolLog | Where-Object {
                $_ -like 'sign *' -and $_.Contains($plugin.FullName) }).Count -eq 1) "Expected a signed copy of $($plugin.Name)."
            [IO.File]::AppendAllText($plugin.FullName, "fixture-plugin-$($plugin.Name)-marker")
        }
        $extractor = Join-Path $inputs 'signed extractor.exe'
        $extractorMarker = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($extractor, $extractorMarker)
        Set-Content -LiteralPath (Join-Path $inputs 'CMakeCache.txt') -Value @(
            'SNOW_SHOT_USE_7Z_PAYLOAD:BOOL=ON', "SNOW_SHOT_PAYLOAD_ENCODER:FILEPATH=$nsisPath")
        # Only the external 7z encoder is stubbed. The actual helper selects and fingerprints the extractor.
        function New-SnowShotInstallerPayload {
            param($Stage, $Archive, $Architecture, $Encoder)
            [IO.File]::WriteAllText($Archive, 'fixture archive')
            [pscustomobject]@{ Archive = $Archive; Sha256 = (Get-FileHash -LiteralPath $Archive).Hash }
        }
        $payload = New-SnowShotNsisPayload -BuildDirectory $inputs -Stage $stage -Architecture x64 `
            -Archive (Join-Path $inputs 'payload.7z') -Extractor $extractor
        Require ($payload.Report.ExtractorSha256 -ieq (Get-FileHash -LiteralPath $extractor).Hash) (
            'The release manifest must describe the embedded extractor.')
        $build = Join-Path $testRoot 'build'
        $fixture = Join-Path $PSScriptRoot '../snow_shot/tests/installer_packaging'
        & $cmakePath -S $fixture -B $build | Out-Null
        Require ($LASTEXITCODE -eq 0) 'Could not configure the shared installer fixture.'
        $config = Join-Path $build 'CPackConfig.cmake'
        Add-Content -LiteralPath $config -Value @(
            'set(CPACK_PACKAGE_FILE_NAME "signed-fixture")'
            'set(CPACK_PACKAGE_CHECKSUM SHA256)'
            'set(CPACK_NSIS_COMPRESSOR "zlib")'
            $payload.CPackDefinitions
            $signingConfig
            'string(PREPEND CPACK_NSIS_DEFINES "SetCompress off\n")'
            'string(APPEND CPACK_NSIS_DEFINES "\nSetCompress off\n")'
        )
        & $cpackPath --config $config -G NSIS -B $build | Out-Null
        Require ($LASTEXITCODE -eq 0) 'CPack must accept the release signing configuration.'
        $installer = Join-Path $build 'signed-fixture.exe'
        $binary = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($installer))
        Require ($binary.EndsWith('fixture-finalization-marker')) 'CPack must publish the finalized installer.'
        Require ($binary.Contains($extractorMarker)) 'The installer must embed the selected release extractor.'
        foreach ($plugin in $plugins) {
            Require ($binary.Contains("fixture-plugin-$($plugin.Name)-marker")) (
                "NSIS must embed the staged, signed copy of $($plugin.Name).")
        }
        $digest = (Get-FileHash -LiteralPath $installer).Hash
        Require ((Get-Content -LiteralPath "$installer.sha256" -Raw) -match "^$digest\s") (
            'CPack must calculate its checksum after the installer signing callback.')
        $requests = @(Get-Content -LiteralPath $env:SNOW_TEST_NSIS_LOG)
        Require ($requests.Count -eq 2 -and $requests[0] -ne $requests[1] -and
            [IO.Path]::GetFileName($requests[1]) -ieq 'signed-fixture.exe') 'NSIS must sign the uninstaller first.'
        $env:SNOW_TEST_NSIS_REJECT = '1'
        & $cpackPath --config $config -G NSIS -B $build 2>&1 | Out-Null
        Require ($LASTEXITCODE -ne 0) 'CPack must abort if the signing callback fails.'
    }
    Write-Host 'Windows code-signing checks passed.'
} finally {
    foreach ($name in $fixtureVariables) {
        [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process')
    }
    if (Test-Path -LiteralPath $testRoot) {
        $resolved = (Resolve-Path -LiteralPath $testRoot).Path
        Require ([IO.Path]::GetDirectoryName($resolved) -ieq $temporaryDirectory.TrimEnd('\') -and
            [IO.Path]::GetFileName($resolved) -ceq $testLeaf) 'Unexpected signing test cleanup path.'
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
