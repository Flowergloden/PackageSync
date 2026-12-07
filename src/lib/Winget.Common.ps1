#Requires -Version 5.1
<#
  Winget.Common.ps1 - shared winget plumbing for PakageSync.
  Windows PowerShell 5.1 compatible: no PS7-only syntax.

  $script:WingetSuccessfulInstallExitCodes:
    winget install exit codes that mean installation completed successfully.
    0x8A150109 wraps installer exit 3010 (success, reboot required).

  $script:WingetSatisfiedExitCodes:
    winget "install" exit codes that mean the package is already satisfied
    (already installed / no applicable upgrade). The B-side apply flows
    (todo 12 / todo 13) treat these as idempotent success and ONLY READ this
    constant - it is the single source of truth (Momus r4-M3).

    OBSERVED (winget v1.29.290, QA 2026-09-04, todo 13):
      `winget install --manifest <dir>` on an already-installed package does
      NOT return a non-zero "already installed" code. Verified scenarios:
        * same-version reinstall (7zip.7zip 26.02 installed, 26.02 manifest)
          -> exit 0, winget re-runs the installer (repair) and reports success
        * older-version manifest (26.01 manifest while 26.02 installed)
          -> exit 0, winget runs the installer regardless
      The classic `winget install --id` path DOES return a non-zero
      "no applicable upgrade" code (observed -1978335189 / 0x8A15002B), but
      the apply flows use --manifest exclusively, so that code is NOT added.
      Conclusion: @(0) is the complete satisfied set for the --manifest path;
      the satisfied branch below is kept as a defensive extension point for
      future winget versions that may return dedicated satisfied codes.

  Resolve-OSyncWingetExePath:
    Prefers the current user's App Execution Alias resolved by
    `Get-Command winget`.  Launching the versioned binary directly from
    C:\Program Files\WindowsApps can fail with Access Denied in a normal
    (non-elevated) A-side shell even though winget is installed.  When the
    alias is unavailable (for example under SYSTEM), the resolver falls back
    to the newest versioned package binary under
    C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe.
    Returns $null and writes a warning when neither form is found.
#>

$script:WingetSuccessfulInstallExitCodes = @(
    0,
    -1978334967 # 0x8A150109: installer returned 3010 (success, reboot required)
)

$script:WingetSatisfiedExitCodes = @(0)

# `winget list --id <Id> --exact --scope <scope>` on an ABSENT package exits
# with this code (OBSERVED winget v1.29.380 on this machine, both scopes):
# output is the localized "no installed package found" line (e.g. Chinese
# 找不到与输入条件匹配的已安装程序包。) and exit -1978335212
# (0x8A150014 NO_PACKAGES_FOUND per the house hex convention). The installed
# scope classifier treats ONLY this non-zero code as a reliable "absent";
# every other non-zero exit or a timeout makes the whole query unreliable.
$script:WingetListNoPackagesFoundExitCode = -1978335212

function Get-OSyncWingetExecutionAliasPath {
    <#
      Returns the App Execution Alias path exposed by the current Windows
      identity, when one is available.  Restrict the accepted path to the
      WindowsApps alias directory so an unrelated winget.exe earlier on PATH
      cannot silently replace the App Installer binary used by PakageSync.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $commands = @(Get-Command winget -CommandType Application -All -ErrorAction SilentlyContinue)
    foreach ($command in $commands) {
        if ($null -eq $command) { continue }

        $candidate = $null
        foreach ($propertyName in @('Source', 'Path', 'Definition')) {
            $property = $command.PSObject.Properties[$propertyName]
            if ($null -ne $property -and -not [string]::IsNullOrWhiteSpace([string]$property.Value)) {
                $candidate = [string]$property.Value
                break
            }
        }
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }

        try {
            $candidate = [System.IO.Path]::GetFullPath($candidate)
        }
        catch {
            continue
        }

        # Do not accept the versioned package path here: that is exactly the
        # path which can be denied to a non-elevated A-side shell.  The
        # resolver below still uses it as the fallback for identities without
        # an alias (notably SYSTEM tasks).
        if ($candidate -notmatch '(?i)\\Microsoft\\WindowsApps\\winget\.exe$') { continue }
        if ($candidate -match '(?i)\\Program Files\\WindowsApps\\') { continue }
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }

        return $candidate
    }

    return $null
}

function Resolve-OSyncWingetExePath {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    # Prefer the per-user App Execution Alias.  The alias is the supported
    # launch surface for an interactive A-side user and avoids the WindowsApps
    # ACL failure that occurs when ProcessStartInfo targets the package binary
    # directly.
    $alias = Get-OSyncWingetExecutionAliasPath
    if (-not [string]::IsNullOrWhiteSpace($alias)) {
        return $alias
    }

    # App Installer ships winget.exe inside the versioned package folder and
    # the package can be updated in place, so pick the newest version folder.
    # This is primarily the SYSTEM/non-interactive fallback where the current
    # identity has no per-user App Execution Alias.
    $pattern = Join-Path $env:ProgramFiles 'WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe'
    $items = @(Get-Item -Path $pattern -ErrorAction SilentlyContinue)
    if ($items.Count -eq 0) {
        Write-Warning "Resolve-OSyncWingetExePath: no winget.exe found matching '$pattern'."
        return $null
    }

    $entries = foreach ($item in $items) {
        $version = $null
        if ($item.Directory.Name -match '^Microsoft\.DesktopAppInstaller_(\d+(\.\d+)+)_.*$') {
            try {
                $version = [version]$Matches[1]
            }
            catch {
                $version = $null
            }
        }
        [pscustomobject]@{ FullName = $item.FullName; Version = $version }
    }

    $best = $entries |
        Sort-Object -Property @{ Expression = { $_.Version } } -Descending |
        Select-Object -First 1
    if ($null -eq $best) {
        Write-Warning "Resolve-OSyncWingetExePath: could not rank winget.exe candidates under '$pattern'."
        return $null
    }
    return $best.FullName
}

function Test-OSyncWingetNeedsUserScope {
    <#
    .SYNOPSIS
    Detects whether a downloaded manifest set must be installed with user scope.

    .DESCRIPTION
    MSIX/AppX installers cannot be installed with --scope machine.  Some
    traditional installers are also explicitly marked Scope: user (for
    example, a user-only NSIS package), and winget rejects those when the
    machine scope is forced.  Keep this decision in shared winget plumbing so
    export and apply use the same rule.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageDir
    )

    if (-not [System.IO.Directory]::Exists($PackageDir)) { return $false }

    $yamls = @(Get-ChildItem -LiteralPath $PackageDir -Filter '*.yaml' -File -ErrorAction SilentlyContinue)
    $userScopePattern = '(?im)^\s*Scope:\s*user\s*$'
    $msixPattern = '(?im)^\s*InstallerType:\s*(msix|appx)\b'

    foreach ($yaml in $yamls) {
        $text = [System.IO.File]::ReadAllText($yaml.FullName, [System.Text.Encoding]::UTF8)
        if ($text -match $userScopePattern -or $text -match $msixPattern) {
            return $true
        }
    }
    return $false
}

function Test-OSyncWingetDownloadRetryable {
    <#
    .SYNOPSIS
    Returns true for transient winget download failures worth retrying.

    .DESCRIPTION
    Deterministic selection failures (version not found / no applicable
    installer) are deliberately excluded. The retry set is limited to
    download/service failures that can clear after a network or service blip.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $false)]
        [int]$ExitCode = 0,

        [Parameter(Mandatory = $false)]
        [switch]$TimedOut
    )

    if ($TimedOut) { return $false }
    return ($ExitCode -in @(
        -1978335224, # 0x8A150008 APPINSTALLER_CLI_ERROR_DOWNLOAD_FAILED
        -1978335125, # 0x8A15006B APPINSTALLER_CLI_ERROR_DOWNLOAD_DEPENDENCIES
        -1978335123, # 0x8A15006D APPINSTALLER_CLI_ERROR_SERVICE_UNAVAILABLE
        -1978335098  # 0x8A150086 APPINSTALLER_CLI_ERROR_INSTALLER_ZERO_BYTE_FILE
    ))
}
function Get-OSyncWingetDownloadFailureReason {
    <#
    .SYNOPSIS
    Maps a winget download result to an actionable report reason.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $false)]
        [int]$ExitCode = 0,

        [Parameter(Mandatory = $false)]
        [switch]$TimedOut,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Output = ''
    )

    if ($TimedOut) { return 'timeout' }
    switch ($ExitCode) {
        -1978335123 { return 'winget service unavailable' }
        -1978335224 { return 'installer download failed' }
        -1978335216 { return 'no applicable installer' }
        -1978335209 { return 'version not found' }
    }
    if ($Output -match '(?i)no applicable installer|找不到适用的安装程序') {
        return 'no applicable installer'
    }
    if ($Output -match '(?i)no manifest found|找不到匹配的版本') {
        return 'version not found'
    }
    return 'download failed'
}
function Test-OSyncWingetNoApplicableInstaller {
    <#
    .SYNOPSIS
    Identifies winget's "no applicable installer" result.

    .DESCRIPTION
    The exit code is stable for the observed winget CLI, while the output is
    retained as a locale-tolerant fallback because winget can render native
    errors as localized text.  This is intentionally narrower than a generic
    download failure: only this result is eligible for the machine-to-user
    retry used by the exporter.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $false)]
        [int]$ExitCode = 0,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Output = ''
    )

    if ($ExitCode -eq -1978335216) { return $true }
    return ($Output -match '(?i)no applicable installer|找不到适用的安装程序')
}

function Test-OSyncWingetDependencyInstallerMissing {
    <#
    .SYNOPSIS
    Identifies winget's "dependency has no suitable installer" download
    failure - the DEPENDENCY-level sibling of
    Test-OSyncWingetNoApplicableInstaller.

    .DESCRIPTION
    OBSERVED (winget v1.29.380, export 2026-12-07): `winget download
    --scope user` for a package whose manifest pins a machine-only
    dependency (e.g. Microsoft.VCRedist.2015+.x64 14.52.37029.0) fails
    during dependency resolution BEFORE the package installer itself is
    downloaded:

        No suitable installer found for manifest
        Microsoft.VCRedist.2015+.x64 with version 14.52.37029.0

    with exit code -1978334972 (0x8A150104). The scope filter is applied
    to the dependency set too, so the machine-only dependency finds no
    installer at user scope. The main package's own "no applicable
    installer" text (Test-OSyncWingetNoApplicableInstaller) does NOT
    match this output, so without this detector the user->machine retry
    never fires for these packages.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $false)]
        [int]$ExitCode = 0,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Output = ''
    )

    if ($ExitCode -eq -1978334972) { return $true }
    return ($Output -match '(?i)no suitable installer found for manifest|找不到.{0,8}程序包清单.{0,8}安装程序')
}

function Test-OSyncWingetIsPortable {
    <#
    .SYNOPSIS
    Returns true when a package directory's *.yaml declares a portable installer.

    .DESCRIPTION
    winget expresses portable packaging as `InstallerType: portable`, or as an
    archive installer (`InstallerType: zip`) whose nested payload is portable
    (`NestedInstallerType: portable`).  Both forms are matched at any
    indentation, mirroring Test-OSyncWingetNeedsUserScope's line-based scan.

    This drives the user->machine escalation whitelist (-IsPortable on
    Test-OSyncWingetNeedsMachineScopeRetry), so the gate is deliberately
    narrow: every non-portable installer type (wix/msi/exe/inno/burn/
    nullsoft/msix/appx/...) returns $false.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageDir
    )

    if (-not [System.IO.Directory]::Exists($PackageDir)) { return $false }

    $yamls = @(Get-ChildItem -LiteralPath $PackageDir -Filter '*.yaml' -File -ErrorAction SilentlyContinue)
    $portablePattern = '(?im)^\s*(?:InstallerType|NestedInstallerType):\s*portable\b'

    foreach ($yaml in $yamls) {
        $text = [System.IO.File]::ReadAllText($yaml.FullName, [System.Text.Encoding]::UTF8)
        if ($text -match $portablePattern) { return $true }
    }
    return $false
}

function Resolve-OSyncWingetScopeProbe {
    <#
    .SYNOPSIS
    Classifies ONE `winget list --id <Id> --exact --scope <scope>` probe
    result into present / absent / multiple / unknown.

    .DESCRIPTION
    Reliability rules (winget-user-first-scope-migration):
      - timeout                                  -> unknown (unreliable)
      - exit 0, 1 exact-ID row                 -> present
      - exit 0, 0 exact-ID rows                -> absent (defensive; a row
                                                  count, never locale text)
      - exit 0, >1 exact-ID rows               -> multiple (same ID listed
                                                  several times in one scope)
      - exit 0x8A150014 (-1978335212, OBSERVED
        v1.29.380: "no installed package found",
        any display language)                  -> absent
      - any OTHER non-zero exit                -> unknown (unreliable)

    Any 'unknown' MUST NOT feed a destructive decision - the caller treats
    it as attention-required/deferred.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        $Result,

        [Parameter(Mandatory = $true)]
        [string]$PackageId
    )

    if ($null -eq $Result -or [bool]$Result.TimedOut) { return 'unknown' }

    if ([int]$Result.ExitCode -ne 0) {
        if ([int]$Result.ExitCode -eq $script:WingetListNoPackagesFoundExitCode) {
            return 'absent'
        }
        return 'unknown'
    }

    $output = [string]$Result.Output
    if ([string]::IsNullOrWhiteSpace($output)) { return 'absent' }

    # Count LINES carrying the exact ID. Line-based matching (split first)
    # is used instead of a multiline `$`-anchored regex because winget writes
    # CRLF to a redirected pipe and a `(?m)...[^\r\n]*$` pattern can never
    # match a CRLF-terminated row (the \r is not consumable before $).
    # OBSERVED consequence of the regex form: every installed package read
    # as 'absent' even though the probe exited 0 with the ID row present.
    $idPattern = '(?<![A-Za-z0-9])' + [regex]::Escape($PackageId) + '(?![A-Za-z0-9])'
    $rows = 0
    foreach ($line in ($output -split "\r?\n")) {
        if ([regex]::IsMatch($line, $idPattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
            $rows++
        }
    }
    if ($rows -gt 1) { return 'multiple' }
    if ($rows -eq 1) { return 'present' }
    return 'absent'
}

function Get-OSyncWingetInstalledScope {
    <#
    .SYNOPSIS
    Authoritative per-package installed-scope detection: two exact
    `winget list --id <Id> --exact --scope <user|machine>` probes (v1.29.380
    supports --scope on list) merged into one classification.

    .DESCRIPTION
    Returns { Id, Status, User, Machine, UserExitCode, MachineExitCode,
    UserTimedOut, MachineTimedOut } where Status is one of:
      user          - exactly one exact-ID row in the user view, none in machine
      machine       - the reverse
      both          - exactly one row in EACH scope (never auto-uninstalled)
      not-installed - both views reliably empty
      multiple      - >1 exact-ID row in either scope (same-scope multi-instance)
      unknown       - either probe timed out or failed with an unexpected
                      exit code - NO destructive decision may be taken

    The probes deliberately do NOT pass --source. winget nevertheless opens
    configured sources before its local installed catalog; when that makes a
    probe unreliable, Get-OSyncWingetLocalCatalogScopes reads exact winget or
    manifest ARP identities, or the manifest's AppX family identity, without a
    remote source. Failure of both paths remains unknown - never an inferred
    absence.

    This detector does not consult PakageSync state.
    -UserQueryResult / -MachineQueryResult are test seams: pass synthetic
    probe results to exercise the merge logic without a real winget. Supplying
    either seam also disables the local-catalog fallback for that call.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$WingetExe,

        [Parameter(Mandatory = $true)]
        [string]$PackageId,

        [Parameter(Mandatory = $false)]
        [string]$PackageDir = '',

        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 30000,

        # Test seams (skip the real probe for that scope when supplied).
        [Parameter(Mandatory = $false)]
        $UserQueryResult = $null,

        [Parameter(Mandatory = $false)]
        $MachineQueryResult = $null
    )

    if ($null -eq $UserQueryResult) {
        $UserQueryResult = Invoke-OSyncWingetInstall -WingetExe $WingetExe -Arguments @(
            'list', '--id', $PackageId, '--exact', '--scope', 'user',
            '--accept-source-agreements', '--disable-interactivity'
        ) -TimeoutMs $TimeoutMs
    }
    if ($null -eq $MachineQueryResult) {
        $MachineQueryResult = Invoke-OSyncWingetInstall -WingetExe $WingetExe -Arguments @(
            'list', '--id', $PackageId, '--exact', '--scope', 'machine',
            '--accept-source-agreements', '--disable-interactivity'
        ) -TimeoutMs $TimeoutMs
    }

    $user = Resolve-OSyncWingetScopeProbe -Result $UserQueryResult -PackageId $PackageId
    $machine = Resolve-OSyncWingetScopeProbe -Result $MachineQueryResult -PackageId $PackageId
    $originalUserExitCode = [int]$UserQueryResult.ExitCode
    $originalMachineExitCode = [int]$MachineQueryResult.ExitCode
    $localCatalogFallbackUsed = $false
    $localCatalogError = $null

    if (($user -eq 'unknown' -or $machine -eq 'unknown') -and
        -not $PSBoundParameters.ContainsKey('UserQueryResult') -and
        -not $PSBoundParameters.ContainsKey('MachineQueryResult')) {
        $local = Get-OSyncWingetLocalCatalogScopes -WingetExe $WingetExe -PackageId $PackageId -PackageDir $PackageDir
        if ($local.Reliable) {
            $localCatalogFallbackUsed = $true
            $UserQueryResult = [pscustomobject]@{
                ExitCode = 0
                TimedOut = $false
                Output   = ((@($PackageId) * [int]$local.UserCount) -join "`r`n")
            }
            $MachineQueryResult = [pscustomobject]@{
                ExitCode = 0
                TimedOut = $false
                Output   = ((@($PackageId) * [int]$local.MachineCount) -join "`r`n")
            }
            $user = Resolve-OSyncWingetScopeProbe -Result $UserQueryResult -PackageId $PackageId
            $machine = Resolve-OSyncWingetScopeProbe -Result $MachineQueryResult -PackageId $PackageId
        }
        else {
            $localCatalogError = [string]$local.Error
        }
    }

    $status = 'not-installed'
    if ($user -eq 'unknown' -or $machine -eq 'unknown') {
        $status = 'unknown'
    }
    elseif ($user -eq 'multiple' -or $machine -eq 'multiple') {
        $status = 'multiple'
    }
    elseif ($user -eq 'present' -and $machine -eq 'present') { $status = 'both' }
    elseif ($user -eq 'present') { $status = 'user' }
    elseif ($machine -eq 'present') { $status = 'machine' }

    return [pscustomobject]@{
        Id             = $PackageId
        Status         = $status
        User           = $user
        Machine        = $machine
        UserExitCode   = $originalUserExitCode
        MachineExitCode = $originalMachineExitCode
        UserTimedOut   = [bool]$UserQueryResult.TimedOut
        MachineTimedOut = [bool]$MachineQueryResult.TimedOut
        LocalCatalogFallback = $localCatalogFallbackUsed
        LocalCatalogError = $localCatalogError
    }
}

function Test-OSyncWingetNeedsMachineScopeRetry {
    <#
    .SYNOPSIS
    Returns true when a failed USER-scope winget install is worth retrying
    once with MACHINE scope (the user-first escalation whitelist).

    .DESCRIPTION
    Only an explicit scope-error whitelist may escalate a failed user attempt
    to one machine retry; a preferred machine attempt never falls back to user:

        ALL packages:
            -1978335216  0x8A150010  no applicable installer (the user-scope
                                       manifest set has no user installer)
            -2147024891  0x80070005  E_ACCESSDENIED (needs HKLM/Program Files)

        PORTABLE packages only (-IsPortable):
            -1978335150  0x8A150052  PORTABLE_INSTALL_FAILED
            -1978335148  0x8A150054  PORTABLE_PACKAGE_ALREADY_EXISTS
            -1978335145  0x8A150057  PORTABLE_UNINSTALL_FAILED

    The signed exit code is the primary signal; a locale-tolerant text
    fallback recognises the same conditions when winget renders localized
    prose. Deterministic failures (version not found / download failed /
    generic installer 1603) are deliberately NOT matched - retrying those
    with machine scope would only add a second meaningless failure.

    CALLER GATES (not handled here): the caller must separately refuse the
    machine retry for user-only manifests (Test-OSyncWingetNeedsUserScope:
    explicit `Scope: user` or MSIX/AppX) and apply the portable set via
    Test-OSyncWingetIsPortable before passing -IsPortable.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $false)]
        [int]$ExitCode = 0,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Output = '',

        [Parameter(Mandatory = $false)]
        [switch]$IsPortable
    )

    if ($ExitCode -in @(
            -1978335216, # 0x8A150010 no applicable installer
            -2147024891  # 0x80070005 E_ACCESSDENIED
        )) {
        return $true
    }

    if ($IsPortable -and ($ExitCode -in @(
                -1978335150, # 0x8A150052 PORTABLE_INSTALL_FAILED
                -1978335148, # 0x8A150054 PORTABLE_PACKAGE_ALREADY_EXISTS
                -1978335145  # 0x8A150057 PORTABLE_UNINSTALL_FAILED
            ))) {
        return $true
    }

    if ([string]::IsNullOrWhiteSpace($Output)) { return $false }

    # No applicable installer (English / Chinese) or an explicit hex code.
    if ($Output -match '(?i)no applicable installer|找不到适用的安装程序|0x8a150010') { return $true }
    # Access denied (English / Chinese) or an explicit hex code.
    if ($Output -match '(?i)access is denied|拒绝访问|0x80070005') { return $true }
    if ($IsPortable -and $Output -match '(?i)0x8a150052|0x8a150054|0x8a150057') { return $true }

    return $false
}

function Test-OSyncWingetPortableBrokenStateError {
    <#
    .SYNOPSIS
    True when a failed winget install signals a portable-class BROKEN /
    PARTIAL state that justifies ONE best-effort cleanup before the
    whitelisted machine retry (design "健康迁移与残破状态清理分离").

    .DESCRIPTION
    Narrowly the three portable codes - 0x8A150052 PORTABLE_INSTALL_FAILED,
    0x8A150054 PORTABLE_PACKAGE_ALREADY_EXISTS, 0x8A150057
    PORTABLE_UNINSTALL_FAILED - plus their locale-tolerant hex text. A
    no-applicable-installer or access-denied failure does NOT clean up: there
    is no proven partial portable payload, and a healthy installed package
    must never be touched without an explicit migration confirmation.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $false)]
        [int]$ExitCode = 0,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Output = ''
    )

    if ($ExitCode -in @(
            -1978335150, # 0x8A150052 PORTABLE_INSTALL_FAILED
            -1978335148, # 0x8A150054 PORTABLE_PACKAGE_ALREADY_EXISTS
            -1978335145  # 0x8A150057 PORTABLE_UNINSTALL_FAILED
        )) {
        return $true
    }
    if ([string]::IsNullOrWhiteSpace($Output)) { return $false }
    return [bool]($Output -match '(?i)0x8a150052|0x8a150054|0x8a150057')
}
