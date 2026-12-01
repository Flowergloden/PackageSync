#Requires -Version 5.1

function Test-OSyncWingetLocalIdentityValue {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $false)][AllowEmptyString()][string]$Value = '',
        [Parameter(Mandatory = $false)][object[]]$Candidates = @()
    )

    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    foreach ($candidate in $Candidates) {
        if ([string]::Equals($Value.Trim(), ([string]$candidate).Trim(), [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function ConvertFrom-OSyncWingetYamlScalar {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $false)][AllowEmptyString()][string]$Value = '')

    $scalar = $Value.Trim()
    if ($scalar.Length -ge 2 -and $scalar[0] -eq "'" -and $scalar[$scalar.Length - 1] -eq "'") {
        return $scalar.Substring(1, $scalar.Length - 2).Replace("''", "'")
    }
    if ($scalar.Length -ge 2 -and $scalar[0] -eq '"' -and $scalar[$scalar.Length - 1] -eq '"') {
        return $scalar.Substring(1, $scalar.Length - 2)
    }
    return ([regex]::Replace($scalar, '\s+#.*$', '')).Trim()
}

function Get-OSyncWingetLocalCatalogScopes {
    <#
    .SYNOPSIS
      Reads the same local installation records used by winget without opening
      a configured source. Used only when the CLI list probes are unreliable.
    .DESCRIPTION
      Traditional installers are matched by winget's exact
      WinGetPackageIdentifier ARP metadata when present, or by exact ProductCode
      and AppsAndFeaturesEntries identities from the staged manifest. MSIX/AppX
      packages are matched by PackageFamilyName. Unreadable metadata or a
      traditional package with no usable local identity fails closed; it is
      never treated as proof of absence.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)][string]$WingetExe,
        [Parameter(Mandatory = $true)][string]$PackageId,
        [Parameter(Mandatory = $false)][string]$PackageDir = '',
        [Parameter(Mandatory = $false)][object[]]$InstalledEntries,
        [Parameter(Mandatory = $false)][object[]]$AppxPackages
    )

    try {
        $familyNames = @()
        $productCodes = @()
        $displayNames = @()
        $publishers = @()
        $displayVersions = @()
        $isMsix = $false
        if (-not [string]::IsNullOrWhiteSpace($PackageDir) -and [System.IO.Directory]::Exists($PackageDir)) {
            $yamls = @(Get-ChildItem -LiteralPath $PackageDir -Filter '*.yaml' -File -ErrorAction Stop)
            foreach ($yaml in $yamls) {
                $text = [System.IO.File]::ReadAllText($yaml.FullName, [System.Text.Encoding]::UTF8)
                if ($text -match '(?im)^\s*(?:-\s+)?InstallerType:\s*(msix|appx)\b') { $isMsix = $true }
                foreach ($match in [regex]::Matches($text, '(?im)^\s*PackageFamilyName:\s*([^\s#]+)\s*$')) {
                    $familyNames += $match.Groups[1].Value.Trim()
                }
                foreach ($match in [regex]::Matches($text, '(?im)^\s*(?:-\s+)?ProductCode:\s*([^\s#]+)\s*$')) {
                    $productCodes += (ConvertFrom-OSyncWingetYamlScalar $match.Groups[1].Value)
                }
                foreach ($match in [regex]::Matches($text, '(?im)^\s*(?:-\s+)?DisplayName:\s*(.+?)\s*$')) {
                    $displayNames += (ConvertFrom-OSyncWingetYamlScalar $match.Groups[1].Value)
                }
                foreach ($match in [regex]::Matches($text, '(?im)^\s*(?:-\s+)?Publisher:\s*(.+?)\s*$')) {
                    $publishers += (ConvertFrom-OSyncWingetYamlScalar $match.Groups[1].Value)
                }
                foreach ($match in [regex]::Matches($text, '(?im)^\s*(?:-\s+)?(?:DisplayVersion|PackageVersion):\s*(.+?)\s*$')) {
                    $displayVersions += (ConvertFrom-OSyncWingetYamlScalar $match.Groups[1].Value)
                }
            }
        }

        if ($isMsix) {
            $familyNames = @($familyNames | Sort-Object -Unique)
            if ($familyNames.Count -eq 0) {
                throw "MSIX/AppX manifest for '$PackageId' has no PackageFamilyName; installed scope cannot be verified locally."
            }

            $userCount = 0
            foreach ($familyName in $familyNames) {
                if ($PSBoundParameters.ContainsKey('AppxPackages')) {
                    $userCount += @($AppxPackages | Where-Object {
                        [string]::Equals([string]$_.PackageFamilyName, $familyName, [System.StringComparison]::OrdinalIgnoreCase)
                    }).Count
                }
                else {
                    $userCount += @(Get-AppxPackage -PackageFamilyName $familyName -ErrorAction Stop).Count
                }
            }
            return [pscustomobject]@{
                Reliable     = $true
                UserCount    = $userCount
                MachineCount = 0
                Error        = $null
            }
        }

        if ($PSBoundParameters.ContainsKey('InstalledEntries')) {
            $entries = @($InstalledEntries)
        }
        else {
            $roots = @(
                [pscustomobject]@{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = 'machine' },
                [pscustomobject]@{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = 'machine' },
                [pscustomobject]@{ Path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = 'user' }
            )
            $entries = @()
            foreach ($root in $roots) {
                if (-not (Test-Path -LiteralPath $root.Path -ErrorAction Stop)) { continue }
                $keys = @(Get-ChildItem -LiteralPath $root.Path -ErrorAction Stop)
                foreach ($key in $keys) {
                    $props = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction Stop
                    $entries += [pscustomobject]@{
                        Key                     = $key.PSChildName
                        WinGetPackageIdentifier = [string]$props.WinGetPackageIdentifier
                        DisplayName             = [string]$props.DisplayName
                        DisplayVersion          = [string]$props.DisplayVersion
                        Publisher               = [string]$props.Publisher
                        Scope                   = $root.Scope
                    }
                }
            }
        }

        $userCount = 0
        $machineCount = 0
        foreach ($entry in $entries) {
            $wingetId = [string]$entry.WinGetPackageIdentifier
            $isMatch = [string]::Equals($wingetId, $PackageId, [System.StringComparison]::OrdinalIgnoreCase)
            if (-not $isMatch -and [string]::IsNullOrWhiteSpace($wingetId)) {
                $arpKey = [string]$entry.Key
                if ([string]::IsNullOrWhiteSpace($arpKey)) { $arpKey = [string]$entry.ProductCode }
                $isMatch = Test-OSyncWingetLocalIdentityValue -Value $arpKey -Candidates $productCodes
                if (-not $isMatch -and (Test-OSyncWingetLocalIdentityValue -Value ([string]$entry.DisplayName) -Candidates $displayNames)) {
                    $publisherMatch = Test-OSyncWingetLocalIdentityValue -Value ([string]$entry.Publisher) -Candidates $publishers
                    $versionMatch = Test-OSyncWingetLocalIdentityValue -Value ([string]$entry.DisplayVersion) -Candidates $displayVersions
                    $isMatch = $publisherMatch -or $versionMatch
                }
            }
            if (-not $isMatch) { continue }
            if ([string]$entry.Scope -eq 'user') { $userCount++ }
            elseif ([string]$entry.Scope -eq 'machine') { $machineCount++ }
            else { throw "Local entry for '$PackageId' has no reliable scope." }
        }

        $hasManifestIdentity = $productCodes.Count -gt 0 -or $displayNames.Count -gt 0
        if ($userCount -eq 0 -and $machineCount -eq 0 -and -not $hasManifestIdentity) {
            throw "Traditional manifest for '$PackageId' has no exact ARP identity and no WinGetPackageIdentifier match; absence cannot be inferred locally."
        }

        return [pscustomobject]@{
            Reliable     = $true
            UserCount    = $userCount
            MachineCount = $machineCount
            Error        = $null
        }
    }
    catch {
        return [pscustomobject]@{
            Reliable     = $false
            UserCount    = 0
            MachineCount = 0
            Error        = $_.Exception.Message
        }
    }
}
