# Shared by the Full and Mini packaging entry points. The archive and decoder
# remain build artifacts; neither is part of the installed ownership manifest.
. (Join-Path $PSScriptRoot 'snow-shot-installer-payload.ps1')

function New-SnowShotNsisSigningConfig {
    param([Parameter(Mandatory)][string]$Compiler, [Parameter(Mandatory)][string]$Directory)

    # CPack's Unicode installer stub loads these 32-bit NSIS plugins even when
    # it installs x64 or ARM64 applications. Override only the copies embedded
    # by this build, leaving the developer's NSIS installation intact.
    $pluginSource = Join-Path (Split-Path -Parent $Compiler) 'Plugins/x86-unicode'
    $pluginDirectory = Join-Path $Directory 'plugins'
    $null = New-Item -ItemType Directory -Path $pluginDirectory
    foreach ($plugin in @('InstallOptions', 'LangDLL', 'StartMenu', 'System', 'UserInfo')) {
        Copy-Item -LiteralPath (Join-Path $pluginSource "$plugin.dll") -Destination $pluginDirectory
    }
    Protect-WindowsCodeSigningTree -Path $pluginDirectory
    $env:SNOW_NSIS_SIGNED_PLUGIN_DIR = (Get-Item -LiteralPath $pluginDirectory).FullName
    $directives = @('!addplugindir /x86-unicode "$%SNOW_NSIS_SIGNED_PLUGIN_DIR%"') + @(Get-WindowsNsisSigningDirectives)
    # The bracket argument preserves both NSIS environment lookups and quotes.
    return "`nstring(PREPEND CPACK_NSIS_DEFINES [==[$($directives -join "`n")`n]==])`n"
}

function Invoke-SnowShotNsisBuild {
    param([string]$Config, [string]$BuildDirectory, [string]$WorkDirectory,
          [string]$InstallerName, [switch]$VerifySignature)

    $candidate = Join-Path $WorkDirectory $InstallerName
    $destination = Join-Path $BuildDirectory $InstallerName
    if ([IO.Path]::GetFullPath($candidate) -eq [IO.Path]::GetFullPath($destination)) {
        throw 'NSIS needs a scratch directory separate from the final installer directory.'
    }
    # Discard scratch output from any interrupted build. Keep the last release
    # available until CPack, both signing callbacks and validation have succeeded.
    foreach ($file in @($candidate, "$candidate.sha256")) {
        if (Test-Path -LiteralPath $file -PathType Leaf) { Remove-Item -LiteralPath $file -Force }
    }
    Push-Location -LiteralPath $BuildDirectory
    try {
        & cpack --config $Config -G NSIS -C Release | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "NSIS packaging failed for $InstallerName (exit $LASTEXITCODE)." }
    } finally { Pop-Location }
    if ($VerifySignature) { Assert-WindowsCodeSignature -Path $candidate }
    $hash = (Get-FileHash -LiteralPath $candidate -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
    $checksum = (Get-Content -LiteralPath "$candidate.sha256" -Raw -ErrorAction Stop).Trim()
    if ($checksum -notmatch "^$hash\s+\*?$([regex]::Escape($InstallerName))$") {
        throw "The generated installer checksum does not match $InstallerName."
    }
    return [pscustomobject]@{ Path = $candidate; Sha256 = $hash; Bytes = (Get-Item -LiteralPath $candidate).Length }
}

function New-SnowShotNsisPayload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BuildDirectory,
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][string]$Archive,
        [ValidateSet('x64', 'arm64')][string]$Architecture = 'x64',
        [string]$Extractor
    )

    $cache = Get-Content -LiteralPath (Join-Path $BuildDirectory 'CMakeCache.txt')
    if ($cache -notcontains 'SNOW_SHOT_USE_7Z_PAYLOAD:BOOL=ON') {
        return [pscustomobject]@{ CPackDefinitions = ''; Report = $null }
    }
    $encoders = @($cache | ForEach-Object {
        if ($_ -match '^SNOW_SHOT_PAYLOAD_ENCODER:FILEPATH=(.+)$') { $Matches[1] }
    })
    if ($encoders.Count -ne 1 -or -not (Test-Path -LiteralPath $encoders[0] -PathType Leaf)) {
        throw 'The configured installer payload encoder is unavailable. Configure the release build again.'
    }
    if (-not $Extractor) {
        $Extractor = Join-Path $BuildDirectory 'installer-payload/Release/snow-shot-payload-extractor.exe'
    }
    if (-not (Test-Path -LiteralPath $Extractor -PathType Leaf)) {
        throw "The installer payload extractor was not built: $Extractor. Build snow-shot-payload-extractor before packaging with -SkipBuild."
    }
    $payload = New-SnowShotInstallerPayload -Stage $Stage -Archive $Archive `
        -Architecture $Architecture -Encoder $encoders[0]
    $defines = [ordered]@{
        SNOW_SHOT_PAYLOAD_ARCHIVE = [IO.Path]::GetFullPath($payload.Archive)
        SNOW_SHOT_PAYLOAD_EXTRACTOR = [IO.Path]::GetFullPath($Extractor)
        SNOW_SHOT_PAYLOAD_SHA256 = $payload.Sha256
    }
    $lines = foreach ($name in $defines.Keys) {
        $value = [string]$defines[$name]
        if ($value -match '["\r\n]') { throw "Unsupported character in installer payload definition: $name" }
        # File source operands are consumed at compile time; NSIS's runtime
        # dollar escaping would change the actual filename here.
        '!define {0} "{1}"' -f $name, $value
    }
    $definitions = "`n" + ($lines -join "`n") + "`n"
    # Bracket quoting preserves NSIS variables and native Windows paths in CMake.
    $equals = '='
    while ($definitions.Contains("]$equals]")) { $equals += '=' }
    # Headers use these definitions to share one embedded archive between the
    # legacy-upgrade bootstrap and the main installation section.
    $cmake = "`nstring(PREPEND CPACK_NSIS_DEFINES [$equals[$definitions]$equals])`n"
    return [pscustomobject]@{
        CPackDefinitions = $cmake
        Report = [ordered]@{
            Format = '7z'
            Bytes = $payload.Bytes
            Sha256 = $payload.Sha256
            Methods = $payload.Methods
            EncoderVersion = $payload.EncoderVersion
            EncoderSha256 = $payload.EncoderSha256
            FileCount = $payload.FileCount
            UnpackedBytes = $payload.UnpackedBytes
            ExtractorBytes = (Get-Item -LiteralPath $Extractor).Length
            ExtractorSha256 = (Get-FileHash -LiteralPath $Extractor -Algorithm SHA256).Hash.ToLowerInvariant()
        }
    }
}
