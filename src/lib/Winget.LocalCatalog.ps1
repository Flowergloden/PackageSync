#Requires -Version 5.1

function Get-OSyncWingetLocalCatalogScopes {
    <#
    .SYNOPSIS
      Reads the same local installation records used by winget without opening
      a configured source. Used only when the CLI list probes are unreliable.
    .DESCRIPTION
      Traditional installers are matched only by winget's own exact
      WinGetPackageIdentifier ARP metadata. MSIX/AppX packages are matched by
      PackageFamilyName from the staged manifest. Any unreadable or incomplete
      metadata fails closed; it is never treated as proof of absence.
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
        $isMsix = $false
        if (-not [string]::IsNullOrWhiteSpace($PackageDir) -and [System.IO.Directory]::Exists($PackageDir)) {
            $yamls = @(Get-ChildItem -LiteralPath $PackageDir -Filter '*.yaml' -File -ErrorAction Stop)
            foreach ($yaml in $yamls) {
                $text = [System.IO.File]::ReadAllText($yaml.FullName, [System.Text.Encoding]::UTF8)
                if ($text -match '(?im)^\s*(?:-\s+)?InstallerType:\s*(msix|appx)\b') { $isMsix = $true }
                foreach ($match in [regex]::Matches($text, '(?im)^\s*PackageFamilyName:\s*([^\s#]+)\s*$')) {
                    $familyNames += $match.Groups[1].Value.Trim()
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
                    $idProp = $props.PSObject.Properties['WinGetPackageIdentifier']
                    if ($null -eq $idProp) { continue }
                    $entries += [pscustomobject]@{
                        WinGetPackageIdentifier = [string]$idProp.Value
                        Scope = $root.Scope
                    }
                }
            }
        }

        $userCount = 0
        $machineCount = 0
        foreach ($entry in $entries) {
            if (-not [string]::Equals([string]$entry.WinGetPackageIdentifier, $PackageId, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            if ([string]$entry.Scope -eq 'user') { $userCount++ }
            elseif ([string]$entry.Scope -eq 'machine') { $machineCount++ }
            else { throw "Local entry for '$PackageId' has no reliable scope." }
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
