param([string]$SignFile)

function Initialize-WindowsCodeSigning {
    $thumbprint = $env:SNOW_SIGN_CERT_SHA1 -replace '\s', ''
    if ($thumbprint -notmatch '^[A-Fa-f0-9]{40}$') {
        throw 'Set SNOW_SIGN_CERT_SHA1 to the thumbprint of your Windows code signing certificate in CurrentUser\My.'
    }
    $cert = Get-Item -LiteralPath "Cert:\CurrentUser\My\$thumbprint" -ErrorAction SilentlyContinue
    if (-not $cert -or -not $cert.HasPrivateKey) {
        throw "Could not find certificate $thumbprint with its private key in CurrentUser\My."
    }
    $now = Get-Date
    if ($cert.NotBefore -gt $now -or $cert.NotAfter -lt $now -or
        '1.3.6.1.5.5.7.3.3' -notin @($cert.EnhancedKeyUsageList | ForEach-Object ObjectId)) {
        throw "Certificate $thumbprint must be currently valid for Code Signing."
    }
    $timestampUrl = $null
    if (-not [Uri]::TryCreate($env:SNOW_SIGN_TIMESTAMP_URL, [UriKind]::Absolute, [ref]$timestampUrl) -or
        $timestampUrl.Scheme -notin @('http', 'https')) {
        throw 'Set SNOW_SIGN_TIMESTAMP_URL to the RFC 3161 timestamp URL supplied by your signing provider.'
    }

    $toolPath = $env:SNOW_SIGNTOOL_PATH
    if (-not $toolPath) {
        $command = Get-Command signtool.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) {
            $toolPath = $command.Source
        } else {
            $kitsRoot = Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots' `
                -Name 'KitsRoot10' -ErrorAction SilentlyContinue
            if ($kitsRoot) {
                $arch = [System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString().ToLowerInvariant()
                $sdkDirs = Get-ChildItem -LiteralPath (Join-Path $kitsRoot 'bin') -Directory -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' } | Sort-Object { [version]$_.Name } -Descending
                foreach ($sdk in $sdkDirs) {
                    $candidate = Join-Path $sdk.FullName "$arch\signtool.exe"
                    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                        $toolPath = $candidate
                        break
                    }
                }
            }
        }
    }
    if (-not $toolPath -or -not (Test-Path -LiteralPath $toolPath -PathType Leaf)) {
        throw 'Install the Windows SDK Signing Tools, or set SNOW_SIGNTOOL_PATH to signtool.exe.'
    }

    $env:SNOW_SIGNTOOL_PATH = (Get-Item -LiteralPath $toolPath -ErrorAction Stop).FullName
    $env:SNOW_SIGN_CERT_SHA1 = $cert.Thumbprint
    $env:SNOW_SIGN_HELPER = $PSCommandPath
    $env:SNOW_SIGN_POWERSHELL = Join-Path $PSHOME $(if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' })
}

function Assert-WindowsEmbeddedSignature {
    param([Parameter(Mandatory)][string]$Path, [switch]$RequireTimestamp)
    # Omitting /a excludes catalogs specific to the build host. /tw makes a missing timestamp a warning (exit 2).
    $arguments = @('verify', '/pa')
    if ($RequireTimestamp) { $arguments += '/tw' }
    & $env:SNOW_SIGNTOOL_PATH @arguments $Path | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "SignTool verification failed for $Path (exit $LASTEXITCODE)." }
}

function Assert-WindowsCodeSignature {
    param([Parameter(Mandatory)][string]$Path)
    Assert-WindowsEmbeddedSignature -Path $Path -RequireTimestamp
    $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    if ($signature.SignatureType -eq 'Catalog') {
        # PowerShell prefers a matching catalog even if the PE has a different embedded signer.
        # The embedded signature and timestamp have already been verified by SignTool above.
        $embeddedCert = [System.Security.Cryptography.X509Certificates.X509Certificate]::CreateFromSignedFile($Path)
        try {
            if ($embeddedCert.GetCertHashString() -ne $env:SNOW_SIGN_CERT_SHA1) {
                throw "Unexpected embedded signer on $Path. Expected $env:SNOW_SIGN_CERT_SHA1."
            }
        } finally { $embeddedCert.Dispose() }
        return
    }
    if ($signature.Status -ne 'Valid' -or $signature.SignatureType -ne 'Authenticode' -or
        $signature.SignerCertificate.Thumbprint -ne $env:SNOW_SIGN_CERT_SHA1 -or -not $signature.TimeStamperCertificate) {
        throw "Expected a trusted, timestamped embedded signature from $env:SNOW_SIGN_CERT_SHA1 on $Path."
    }
}

function Invoke-WindowsCodeSigning {
    param([Parameter(Mandatory)][string]$Path)
    $filePath = (Get-Item -LiteralPath $Path -ErrorAction Stop).FullName
    & $env:SNOW_SIGNTOOL_PATH sign /s My /sha1 $env:SNOW_SIGN_CERT_SHA1 /fd SHA256 `
        /tr $env:SNOW_SIGN_TIMESTAMP_URL /td SHA256 $filePath | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "SignTool signing failed for $filePath (exit $LASTEXITCODE)." }
    Assert-WindowsCodeSignature -Path $filePath
}

function Protect-WindowsCodeSigningTree {
    param([Parameter(Mandatory)][string]$Path)
    $binaries = Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction Stop |
        Where-Object { $_.Extension -in @('.exe', '.dll') }
    foreach ($binary in $binaries) {
        $signature = Get-AuthenticodeSignature -LiteralPath $binary.FullName -ErrorAction Stop
        if ($signature.Status -eq 'NotSigned') {
            Invoke-WindowsCodeSigning -Path $binary.FullName
        } elseif ($signature.Status -eq 'Valid') {
            Assert-WindowsEmbeddedSignature -Path $binary.FullName
        } else {
            throw "Invalid signature on $($binary.FullName): $($signature.StatusMessage)"
        }
    }
}

function Get-WindowsNsisSigningDirectives {
    # Keep paths out of the NSIS source. makensis expands %1 and the shell reads the inherited variables.
    $command = '"%SNOW_SIGN_POWERSHELL%" -NoLogo -NoProfile -NonInteractive -File "%SNOW_SIGN_HELPER%" -SignFile "%1"'
    "!uninstfinalize '$command' = 0"
    "!finalize '$command' = 0"
}

if ($MyInvocation.InvocationName -ne '.' -and $PSBoundParameters.ContainsKey('SignFile')) {
    $ErrorActionPreference = 'Stop'
    Initialize-WindowsCodeSigning
    Invoke-WindowsCodeSigning -Path $SignFile
}
