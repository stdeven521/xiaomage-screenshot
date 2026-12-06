param([string]$StoreIdentityFileForCMake)

function Read-SnowMsixIdentity {
    param([string]$Path = (Join-Path $PSScriptRoot '../snow_shot/packaging/msix/store-identity.json'),
        [switch]$AllowUnconfigured)
    $identity = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    $fields = @('Name', 'Publisher', 'PublisherDisplayName', 'PackageFamilyName', 'StoreId')
    foreach ($name in $fields) {
        if (-not $identity.PSObject.Properties[$name] -or $identity.$name -isnot [string]) {
            throw "Missing or invalid Store identity field $name in $Path."
        }
    }
    $missing = @($fields | Where-Object { [string]::IsNullOrWhiteSpace($identity.$_) })
    if ($AllowUnconfigured -and $missing.Count -eq $fields.Count) { return $null }
    if ($missing.Count) {
        throw "Copy the personal app's Product identity from Partner Center into $Path or pass -IdentityPath. Missing: $($missing -join ', ')."
    }
    if ($identity.Name -cnotmatch '^[A-Za-z0-9.-]{3,50}$' -or
        $identity.Publisher -notmatch '^CN=\S' -or $identity.Publisher.Length -gt 8192 -or
        $identity.PublisherDisplayName.Length -gt 256 -or
        $identity.PackageFamilyName -cnotmatch ('^' + [regex]::Escape($identity.Name) + '_[a-z0-9]{13}$') -or
        $identity.StoreId -cnotmatch '^[A-Z0-9]{12}$') { throw 'Invalid Microsoft Store identity.' }
    if ($identity.Name -eq 'SnowApps.SnowShot' -or $identity.StoreId -eq '9NRTJ1GBX69V' -or
        $identity.Publisher -eq 'CN=E1F3693C-C740-4D31-B5DA-7520890E22DC') {
        throw 'Use the personal app identity assigned by Partner Center. The upstream Snow Shot identity cannot be used for this package.'
    }
    # Windows derives its 13-character publisher ID from the first 64 bits of
    # SHA-256 over the exact UTF-16LE publisher string, encoded most-significant bit first.
    $digest = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::Unicode.GetBytes($identity.Publisher))
    $bits = (($digest[0..7] | ForEach-Object { [Convert]::ToString($_, 2).PadLeft(8, '0') }) -join '') + '0'
    $alphabet = '0123456789abcdefghjkmnpqrstvwxyz'
    $publisherId = -join $(for ($i = 0; $i -lt 65; $i += 5) { $alphabet[[Convert]::ToInt32($bits.Substring($i, 5), 2)] })
    if ($identity.PackageFamilyName -cne "$($identity.Name)_$publisherId") {
        throw 'PackageFamilyName must match the package Name and Publisher assigned by Partner Center.'
    }
    return $identity
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    (Read-SnowMsixIdentity -Path $StoreIdentityFileForCMake).PackageFamilyName
}
