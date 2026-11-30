#Requires -Version 5.1
<#
  WingetApply.ps1 - B-side winget apply (method A: local HTTP + winget install --manifest).
  Windows PowerShell 5.1 compatible: no PS7-only syntax.

  Invoke-OSyncWingetApply -WorkDir <validated work copy root> -Config
    Reads <WorkDir>\winget\packages.txt, excludes the runtime IDs listed in
    <WorkDir>\runtime\runtime-winget.txt (runtime entries belong to the
    bootstrap, todo 12 - read from the WORK COPY, never from the A-side
    manifests), starts the local HTTP server on config.httpPort, and installs
    each remaining package with:

        winget install --manifest <WorkDir>\winget\<Id>\ --scope <scope>
            --architecture <arch> --accept-package-agreements
            --accept-source-agreements --disable-interactivity

    --manifest receives the manifest-set DIRECTORY (not a single YAML). The
    InstallerUrl inside the YAML MUST be an HTTP URL served by the local
    server - passing file paths to --manifest is known to fail
    (PackageSync.md:25, winget-cli#4361).

    OBSERVED (winget v1.29.290, QA 2026-09-04): `winget install --manifest
    <dir>` scans the directory and tries to parse EVERY file as a manifest.
    The todo-6 export layout puts the installer NEXT TO the YAML in
    <WorkDir>\winget\<Id>\ - winget then chokes on the binary installer
    ("[YAML:Reader] control characters are not allowed") and aborts with
    0x8a150004. Subdirectories in the manifest path are rejected too
    ("Subdirectory not supported in manifest path"). The apply therefore
    stages a manifest-ONLY flat directory per package (all *.yaml copied,
    installers left in the work copy for the HTTP server) and passes THAT to
    --manifest. The work copy itself stays pristine.

  EXIT-CODE POLICY (this todo owns the constant, see Winget.Common.ps1):
      $script:WingetSuccessfulInstallExitCodes -> success (including reboot required)
      $script:WingetSatisfiedExitCodes         -> already satisfied
          (already installed / no applicable upgrade) -> idempotent success
      anything else                             -> recorded in failed,
          processing continues with the next package

    winget source auto-update failures are logged only, never blocking: the
    full install output is captured and logged regardless of the exit code.

    After all packages the HTTP server is stopped (finally). If any package
    failed, an Error-level log is written and a terminating error is thrown
    (the non-zero aggregate exit). The caller (todo 17 orchestrator) treats a
    thrown error as "category failed" and continues with the other categories.

    Returns the report object on full success:
      { category, wingetExe, wingetExeVersion, ok, satisfied, skipped, failed, packagesTxt }
    ok entries:           { Id, Version, Sha256, ExitCode, Scope, ScopeEscalated,
                            ScopeAttempts = @(@{Scope,ExitCode},...) }
        (Scope is the ACTUAL installed scope; ScopeEscalated=$true only when
        a user-scope attempt failed with a whitelisted scope error and the
        machine-scope retry was executed through the elevation executor)
    satisfied entries:    { Id, Version, Sha256, ExitCode, Scope, ScopeEscalated, ScopeAttempts }
    skipped entries:      { Id, Version, Sha256, Reason='state-match' }
        (P2 incremental: state record EXACTLY matches the work copy manifest
        and winget list confirms that the package is still installed)
    failed entries:       { Id, ExitCode, Output, ScopeAttempts = [...] }
        (always retains every attempt with its scope and exit code)

  PORT-COUPLING GUARD (Oracle r7-4): the InstallerUrl port is baked in at
  A-side export time and the B config must never override it. Every rewritten
  YAML under <WorkDir>\winget\ is scanned; if ANY InstallerUrl /
  InstallerFallbackUrls port differs from config.httpPort the function fails
  fast BEFORE the HTTP server is started.

  winget.exe is RE-DERIVED every run via Resolve-OSyncWingetExePath - a path
  read back from state is never executed (Oracle r3-B1). -WingetExePath is a
  test seam only (same contract as Export-OSyncWinget).

  USER-FIRST SCOPE (winget-user-first-scope-migration): regular packages are
  installed with --scope user FIRST (the removed config.winget.scope key is
  never read; manifests declaring Scope: user or MSIX/AppX are naturally
  user-scope anyway). Only the explicit scope-error whitelist may escalate
  the single retry to --scope machine:
    - ALL packages: no applicable installer (0x8A150010) and access denied
      (0x80070005);
    - PORTABLE packages only: 0x8A150052 / 0x8A150054 / 0x8A150057.
  The machine attempt ALWAYS runs through the unified elevation executor
  (Invoke-OSyncWingetElevated): an elevated process runs winget directly, an
  interactive non-elevated process uses `sudo --inline`, a non-interactive
  non-elevated process refuses (no UAC gamble). A first-attempt success
  never retries. Best-effort cleanup (Invoke-OSyncWingetBestEffortCleanup)
  runs ONLY for portable-class partial failures (052/054/057), never for
  no-applicable-installer, never on the first-attempt success path, and its
  failure never blocks the whitelisted retry. Healthy-package migration is a
  separate confirmed path (design #5/#6), never an automatic cleanup.
  ok entries: { Id, Version, Sha256, ExitCode, Scope, ScopeEscalated,
               ScopeAttempts = @(@{Scope,ExitCode},...) }
  The legacy ScopeFallback field is gone; ScopeEscalated=$true marks a
  user->machine escalation.
#>

<#
.SYNOPSIS
    Scans every rewritten manifest YAML under <WorkDir>\winget\ and returns the
    first InstallerUrl / InstallerFallbackUrls value whose port differs from
    -HttpPort. Returns $null when every URL is coupled to -HttpPort.
#>
function Get-OSyncWingetPortMismatch {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$WorkDir,

        [Parameter(Mandatory = $true)]
        [int]$HttpPort
    )

    $wingetDir = Join-Path $WorkDir 'winget'
    if (-not (Test-Path -LiteralPath $wingetDir -PathType Container)) {
        # Nothing to check; the per-package loop reports missing directories.
        return $null
    }

    $yamls = @(Get-ChildItem -LiteralPath $wingetDir -Recurse -Filter '*.yaml' -File -ErrorAction SilentlyContinue)
    foreach ($yaml in $yamls) {
        $text = [System.IO.File]::ReadAllText($yaml.FullName, [System.Text.Encoding]::UTF8)
        $urls = @(Get-OSyncWingetYamlUrls -Text $text)
        foreach ($url in $urls) {
            $uri = $null
            if ([System.Uri]::TryCreate($url, [System.UriKind]::Absolute, [ref]$uri)) {
                if ($uri.Port -ne $HttpPort) {
                    return $url
                }
            }
            else {
                # An unparseable URL cannot prove coupling - treat as mismatch.
                return $url
            }
        }
    }
    return $null
}

<#
.SYNOPSIS
    Extracts PackageVersion and the first InstallerSha256 from a manifest YAML
    for the state record (state.winget[<id>] = { version, sha256 }).
#>
function Get-OSyncWingetManifestInfo {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$YamlPath
    )

    $text = [System.IO.File]::ReadAllText($YamlPath, [System.Text.Encoding]::UTF8)
    $version = $null
    $sha256 = $null

    foreach ($rawLine in [regex]::Split($text, "\n")) {
        $line = $rawLine.TrimEnd("`r")
        if ($null -eq $version -and $line -match '^PackageVersion:\s*(.+)$') {
            $version = $Matches[1].Trim().Trim('"').Trim("'")
        }
        if ($null -eq $sha256 -and $line -match '^\s*InstallerSha256:\s*([0-9a-fA-F]{64})\s*$') {
            $sha256 = $Matches[1].ToLowerInvariant()
        }
        if ($null -ne $version -and $null -ne $sha256) { break }
    }

    return [pscustomobject]@{
        PackageVersion  = $version
        InstallerSha256 = $sha256
    }
}


<#
.SYNOPSIS
    Runs one `winget install` invocation with a hard timeout.

.DESCRIPTION
    Uses [System.Diagnostics.Process] + ProcessStartInfo instead of
    Start-Process: under Windows PowerShell 5.1, Start-Process with
    -RedirectStandardOutput/-RedirectStandardError returns a Process object
    whose ExitCode property is ALWAYS $null (PowerShell issue #3028), which
    would silently turn every install into a "failed" record. ProcessStartInfo
    populates ExitCode correctly on both PS 5.1 and pwsh 7. Redirected streams
    also dodge the PS 5.1 native-stderr EAP=Stop crash (learnings.md).
#>
function Invoke-OSyncWingetInstall {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$WingetExe,

        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 600000
    )

    # Build the command line: quote any argument that contains whitespace and
    # is not already quoted (the manifest directory arrives pre-quoted).
    $argString = (($Arguments | ForEach-Object {
        if ($_ -match '\s' -and -not ($_.StartsWith('"') -and $_.EndsWith('"'))) {
            '"' + $_ + '"'
        }
        else {
            $_
        }
    }) -join ' ')

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $WingetExe
    $psi.Arguments = $argString
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    $proc = [System.Diagnostics.Process]::Start($psi)

    # Drain both pipes concurrently so a chatty winget cannot deadlock on a
    # full pipe buffer while we wait.
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    $exited = $proc.WaitForExit($TimeoutMs)
    $exitCode = -1
    $timedOut = $false
    if ($exited) {
        $exitCode = $proc.ExitCode
    }
    else {
        $timedOut = $true
        try {
            $proc.Kill()
            $proc.WaitForExit(10000)
        }
        catch {
            # Process may have exited between WaitForExit and Kill.
        }
    }

    $outText = ''
    $errText = ''
    try {
        $outText = $outTask.Result
    }
    catch {
        $outText = ''
    }
    try {
        $errText = $errTask.Result
    }
    catch {
        $errText = ''
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        TimedOut = $timedOut
        Output   = ($outText + $errText)
    }
}

<#
.SYNOPSIS
    Returns $true when the current process holds an administrator token
    (machine-scope winget operations may run in-process).

.DESCRIPTION
    Read-only identity probe, safe in any context. Split into its own
    function so unit tests can Mock the elevation state; nothing caches the
    result because a single apply round may observe different states across
    process boundaries (direct run vs sudo --inline child).
#>
function Test-OSyncProcessElevated {
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
        return [bool]$principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    catch {
        return $false
    }
}

<#
.SYNOPSIS
    Unified elevation executor for machine-scope winget operations
    (the whitelisted user->machine install retry and confirmed machine
    uninstall/migration steps).

.DESCRIPTION
    Exactly one execution boundary, so argument escaping, UAC gating and the
    report fields cannot drift between call sites (design decision 2):

      - Already elevated (admin token, e.g. the packages task running as
        admin User / RunLevel Highest) -> winget runs DIRECTLY in this
        process; sudo is never invoked.
      - Interactive but NOT elevated    -> `sudo --inline "<absolute winget>"
        <args...>` via Windows sudo (v1.0.1 verified: inline mode preserves
        the working directory and propagates the child exit code; the
        elevation stays the SAME admin User, never SYSTEM).
      - NonInteractive and NOT elevated -> throws an actionable error and
        NEVER calls sudo (a UAC prompt no one can see would hang the round).

    The whole result (stdout+stderr, exit code, timeout) reuses the
    Invoke-OSyncWingetInstall shape, so callers classify outcomes with the
    existing exit-code policy. -SudoExe is a test seam for a fake sudo.
#>
function Invoke-OSyncWingetElevated {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$WingetExe,

        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 600000,

        # Set when the caller already knows the operation is user-scope only;
        # then no elevation is consulted at all.
        [Parameter(Mandatory = $false)]
        [switch]$NoElevationRequired,

        # Scheduled-task semantics: refuse any UAC-dependent path.
        [Parameter(Mandatory = $false)]
        [switch]$NonInteractive,

        # Test seam: path to a fake sudo.exe; production resolves `sudo`.
        [Parameter(Mandatory = $false)]
        [string]$SudoExe = 'sudo'
    )

    if ($NoElevationRequired -or (Test-OSyncProcessElevated)) {
        return Invoke-OSyncWingetInstall -WingetExe $WingetExe -Arguments $Arguments -TimeoutMs $TimeoutMs
    }

    if ($NonInteractive) {
        throw ('Invoke-OSyncWingetElevated: a machine-scope winget operation requires elevation, but this session is non-interactive and not elevated. ' +
               'Re-run from an elevated shell, or let the scheduled packages task (admin User / Highest) perform it. sudo was NOT invoked - an unseen UAC prompt would hang the round.')
    }

    $sudoPath = $SudoExe
    if ($SudoExe -ieq 'sudo') {
        $sudoCommand = Get-Command sudo -CommandType Application -ErrorAction SilentlyContinue
        if ($null -eq $sudoCommand -or [string]::IsNullOrWhiteSpace([string]$sudoCommand.Source)) {
            throw 'Invoke-OSyncWingetElevated: interactive machine-scope operation needs elevation and Windows sudo is not available on this machine (install App Installer sudo or run elevated).'
        }
        $sudoPath = [string]$sudoCommand.Source
    }

    # sudo --inline "<absolute winget path>" <winget args...> - the winget
    # path is quoted because C:\Program Files\... carries whitespace; the
    # winget args keep their own quoting built by Invoke-OSyncWingetInstall.
    $sudoArgs = @('--inline', ('"{0}"' -f $WingetExe)) + $Arguments
    return Invoke-OSyncWingetInstall -WingetExe $sudoPath -Arguments $sudoArgs -TimeoutMs $TimeoutMs
}

<#
.SYNOPSIS
    Builds the per-package scope-migration confirmation prompt text
    (design #6: ID, old/new scope and the explicit no-backup warning).

.DESCRIPTION
    Pure text builder so the wording is unit-testable without a console.
#>
function Get-OSyncWingetMigrationPromptText {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $true)][string]$InstalledScope,
        [Parameter(Mandatory = $true)][string]$TargetScope
    )

    return ("winget package {0}: installed scope is '{1}' but the target scope is '{2}'.`n" +
            'Uninstalling the old scope and reinstalling in the new scope may LOSE the application configuration and user data (no backup or migration is performed).`n' +
            'Migrate now? [y/N]') -f $Id, $InstalledScope, $TargetScope
}

<#
.SYNOPSIS
    Interactive migration consent: asks per package, default answer is
    DECLINE. Only an explicit 'y'/'yes' confirms.

.DESCRIPTION
    Split from the decision logic (Resolve-OSyncWingetMigrationDecision) so
    unit tests can Mock this boundary instead of driving Read-Host.
#>
function Request-OSyncWingetMigrationConsent {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $true)][string]$InstalledScope,
        [Parameter(Mandatory = $true)][string]$TargetScope
    )

    $text = Get-OSyncWingetMigrationPromptText -Id $Id -InstalledScope $InstalledScope -TargetScope $TargetScope
    $answer = Read-Host -Prompt $text
    if ([string]::IsNullOrWhiteSpace($answer)) { return $false }
    return [bool]($answer.Trim() -match '^(?i)y(es)?$')
}

<#
.SYNOPSIS
    Pure migration-decision mapping (unit-testable):
      confirmed - healthy installed scope differs from the target AND the
                  operator explicitly confirmed;
      declined  - interactive round, operator answered no / empty;
      deferred  - non-interactive round (scheduled task): never prompts,
                  never uninstalls;
      ambiguous - both/multiple/unknown detection: never auto-uninstalls.
#>
function Resolve-OSyncWingetMigrationDecision {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('user', 'machine', 'not-installed', 'both', 'multiple', 'unknown')]
        [string]$InstalledStatus,

        [Parameter(Mandatory = $false)]
        [switch]$NonInteractive,

        [Parameter(Mandatory = $false)]
        [bool]$Consent = $false
    )

    if ($InstalledStatus -in @('both', 'multiple', 'unknown')) { return 'ambiguous' }
    if ($InstalledStatus -eq 'not-installed') { return 'confirmed' }
    if ($NonInteractive) { return 'deferred' }
    if ($Consent) { return 'confirmed' }
    return 'declined'
}

<#
.SYNOPSIS
    Executes ONE confirmed scope migration (design #6): exact-scope uninstall
    of the old scope, fresh post-uninstall re-query, target-scope install,
    then a two-sided re-query. Returns the migration entry.

.DESCRIPTION
    Gate semantics:
      - traditional ARP packages uninstall by their exact scoped product code
        so offline source resolution is not involved; packages without an ARP
        product code retain the exact-ID uninstall path;
      - uninstall runs through the elevation executor (a MACHINE uninstall
        needs elevation; a USER uninstall passes -NoElevationRequired);
      - after a successful uninstall exit code the old scope MUST read
        'not-installed' on a FRESH query (the round cache is bypassed) -
        old-scope still present, both, multiple or unknown STOPS the
        migration BEFORE any install;
      - the target install reuses Invoke-OSyncWingetInstallAttempt (machine
        target elevates);
      - success requires: install exit ok AND target present AND old scope
        gone; only then the state record is written (with the actual scope);
      - an install failure after a successful uninstall is reported
        explicitly as the intermediate state (old removed, new failed) and
        writes NO success state.
#>
function Invoke-OSyncWingetScopeMigration {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)][string]$WingetExe,
        [Parameter(Mandatory = $true)]$Entry,
        [Parameter(Mandatory = $true)][string]$ManifestDir,
        [Parameter(Mandatory = $true)][string]$OldScope,
        [Parameter(Mandatory = $true)][string]$TargetScope,
        [Parameter(Mandatory = $true)][string]$Architecture,
        [Parameter(Mandatory = $true)]$Config,

        # Manifest YAML of the work copy (for the success state record).
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [string]$YamlPath = $null,

        # Scheduled-task semantics propagated into the elevated target install.
        [Parameter(Mandatory = $false)]
        [switch]$NonInteractive
    )

    $productCode = Get-OSyncWingetInstalledProductCode -PackageId $Entry.Id -Scope $OldScope
    if (-not [string]::IsNullOrWhiteSpace($productCode)) {
        $uninstallArgs = @(
            'uninstall', '--product-code', $productCode, '--scope', $OldScope,
            '--accept-source-agreements', '--disable-interactivity'
        )
        $uninstallTarget = "product-code $productCode"
    }
    else {
        $uninstallArgs = @(
            'uninstall', '--id', $Entry.Id, '--exact', '--scope', $OldScope,
            '--accept-source-agreements', '--disable-interactivity'
        )
        $uninstallTarget = "id $($Entry.Id)"
    }
    Write-OSyncLog -Category 'winget' -Level 'Info' `
        -Message ("Migrating {0}: uninstalling scope '{1}' ({2})" -f $Entry.Id, $OldScope, $uninstallTarget) `
        -Data @{ Id = $Entry.Id; OldScope = $OldScope; TargetScope = $TargetScope; UninstallTarget = $uninstallTarget } -Config $Config | Out-Null

    if ($OldScope -eq 'machine') {
        $uninstall = Invoke-OSyncWingetElevated -WingetExe $WingetExe -Arguments $uninstallArgs
    }
    else {
        $uninstall = Invoke-OSyncWingetElevated -WingetExe $WingetExe -Arguments $uninstallArgs -NoElevationRequired
    }
    $uninstallAttempt = [pscustomobject]@{
        Scope    = $OldScope
        ExitCode = $uninstall.ExitCode
        TimedOut = [bool]$uninstall.TimedOut
    }

    # Post-uninstall FRESH query (round cache bypassed by design).
    $post = Get-OSyncWingetInstalledScope -WingetExe $WingetExe -PackageId $Entry.Id -PackageDir $ManifestDir
    if ($uninstall.TimedOut -or $uninstall.ExitCode -ne 0 -or $post.Status -ne 'not-installed') {
        return [pscustomobject]@{
            Id             = $Entry.Id
            InstalledScope = $OldScope
            TargetScope    = $TargetScope
            ScopeMigration = 'failed'
            UninstallAttempt = $uninstallAttempt
            Message        = ("uninstall of scope '{0}' did not complete (exit {1}, post-status {2}) - target scope NOT installed" -f $OldScope, $uninstall.ExitCode, $post.Status)
        }
    }

    # Uninstall verified - install the target scope.
    $install = Invoke-OSyncWingetInstallAttempt -WingetExe $WingetExe -ManifestDir $ManifestDir `
        -Scope $TargetScope -Architecture $Architecture -Entry $Entry -Config $Config `
        -Elevate:($TargetScope -eq 'machine') -NonInteractive:$NonInteractive

    # Two-sided FRESH re-query: target present AND old scope gone.
    $verify = Get-OSyncWingetInstalledScope -WingetExe $WingetExe -PackageId $Entry.Id -PackageDir $ManifestDir
    if ($install.Outcome -eq 'ok' -and $verify.Status -eq $TargetScope) {
        $info = $null
        if (-not [string]::IsNullOrWhiteSpace($YamlPath) -and (Test-Path -LiteralPath $YamlPath -PathType Leaf)) {
            $info = Get-OSyncWingetManifestInfo -YamlPath $YamlPath
        }
        if ($null -ne $info) {
            Add-OSyncStateRecord -Category 'winget' -Name $Entry.Id `
                -Version $info.PackageVersion -Sha256 $info.InstallerSha256 -Scope $TargetScope -Config $Config | Out-Null
        }
        return [pscustomobject]@{
            Id             = $Entry.Id
            InstalledScope = $OldScope
            TargetScope    = $TargetScope
            ScopeMigration = 'completed'
            UninstallAttempt = $uninstallAttempt
            ExitCode       = $install.ExitCode
            Version        = $(if ($null -ne $info) { $info.PackageVersion } else { $null })
            Sha256         = $(if ($null -ne $info) { $info.InstallerSha256 } else { $null })
            Message        = 'migration completed and verified'
        }
    }

    if ($install.Outcome -eq 'ok') {
        $message = ("target install exited 0 but the verification query reports '{0}' (expected '{1}') - NOT recording success state" -f $verify.Status, $TargetScope)
    }
    else {
        $message = "old scope uninstalled but the target-scope install FAILED (exit $($install.ExitCode)) - the package is temporarily ABSENT; next round reinstalls the target scope"
    }
    return [pscustomobject]@{
        Id             = $Entry.Id
        InstalledScope = $OldScope
        TargetScope    = $TargetScope
        ScopeMigration = 'failed'
        UninstallAttempt = $uninstallAttempt
        ExitCode       = $install.ExitCode
        Message        = $message
    }
}

function Get-OSyncWingetWhatIfScopePlan {
    <#
    .SYNOPSIS
    READ-ONLY per-package scope plan for the apply WhatIf report
    (winget-user-first-scope-migration design #4): the same live two-probe
    detection the real round uses, run against the repository package list,
    WITHOUT any prompt, uninstall, install or sudo call.

    .DESCRIPTION
    Returns one entry per manifest package: @{ Id; Status; Action } where
    Action is a human-readable plan line:
      user          -> already in the target scope;
      machine       -> would migrate machine->user (requires interactive confirmation);
      not-installed -> would install (user-first);
      both/multiple/unknown -> attention, no automatic action.
    Returns $null when winget.exe cannot be resolved (the WhatIf report then
    notes the scope plan is unavailable).
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $false)][string]$WingetExePath
    )

    $packagesTxt = Join-Path $RepoRoot 'winget\packages.txt'
    if (-not (Test-Path -LiteralPath $packagesTxt -PathType Leaf)) { return @() }

    $entries = @(Read-OSyncWingetList -Path $packagesTxt)
    $runtimeTxt = Join-Path $RepoRoot 'runtime\runtime-winget.txt'
    if (Test-Path -LiteralPath $runtimeTxt -PathType Leaf) {
        $runtimeIds = @(Read-OSyncWingetList -Path $runtimeTxt | ForEach-Object { $_.Id.ToLowerInvariant() })
        $entries = @($entries | Where-Object { $runtimeIds -notcontains $_.Id.ToLowerInvariant() })
    }
    if ($entries.Count -eq 0) { return @() }

    $wingetExe = $WingetExePath
    if ([string]::IsNullOrWhiteSpace($wingetExe)) { $wingetExe = Resolve-OSyncWingetExePath }
    if ([string]::IsNullOrWhiteSpace($wingetExe)) { return $null }

    $plan = @()
    foreach ($entry in $entries) {
        $detection = Get-OSyncWingetInstalledScope -WingetExe $wingetExe -PackageId $entry.Id -PackageDir (Join-Path $RepoRoot ('winget\{0}' -f $entry.Id))
        $action = switch ($detection.Status) {
            'user' { 'already in target scope (user)' }
            'machine' { 'WOULD MIGRATE machine -> user (requires interactive confirmation; configuration/data are NOT backed up)' }
            'not-installed' { 'WOULD INSTALL (user-first)' }
            default { "ATTENTION ($($detection.Status)): no automatic uninstall/install - manual review required" }
        }
        $plan += [pscustomobject]@{ Id = $entry.Id; Status = $detection.Status; Action = $action }
    }
    return $plan
}

function Get-OSyncWingetStateDrift {
    <#
    .SYNOPSIS
    STRUCTURED WINGET DRIFT (winget-user-first-scope-migration): for every
    state-recorded package, runs the live two-probe installed-scope query
    (Get-OSyncWingetInstalledScope) and returns the packages whose live state
    is NOT 'user' - the target scope for regular packages.

    .DESCRIPTION
    Returned entries: @{ Id; Status } with Status in:
      not-installed - recorded but absent (must reinstall);
      machine       - healthy machine-only install (scope drift -> confirmed
                      migration decision in the apply round);
      both/multiple/unknown - ambiguous: never auto-uninstalled, never
                      claimed in sync; the category stays pending.
    EVERY entry invalidates the state-match / same-generation NO-OP /
    content-equivalent skips. A winget that cannot be resolved conservatively
    reports ALL recorded packages as 'unknown' drift.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$WorkDir,

        [Parameter(Mandatory = $true)]
        $Config,

        [Parameter(Mandatory = $false)]
        [string]$WingetExePath
    )

    $state = Get-OSyncState -Category 'winget' -Config $Config
    $records = $state['winget']
    if ($null -eq $records -or $records -isnot [System.Collections.IDictionary] -or $records.Count -eq 0) { return @() }

    $packagesTxt = Join-Path $WorkDir 'winget\packages.txt'
    if (-not (Test-Path -LiteralPath $packagesTxt -PathType Leaf)) {
        throw "Get-OSyncWingetStateDrift: packages.txt not found: $packagesTxt"
    }

    $entries = @(Read-OSyncWingetList -Path $packagesTxt)
    $runtimeTxt = Join-Path $WorkDir 'runtime\runtime-winget.txt'
    if (Test-Path -LiteralPath $runtimeTxt -PathType Leaf) {
        $runtimeIds = @(Read-OSyncWingetList -Path $runtimeTxt | ForEach-Object { $_.Id.ToLowerInvariant() })
        $entries = @($entries | Where-Object { $runtimeIds -notcontains $_.Id.ToLowerInvariant() })
    }

    $recordedEntries = @()
    foreach ($entry in $entries) {
        foreach ($key in $records.Keys) {
            if ([string]::Equals([string]$key, $entry.Id, [System.StringComparison]::OrdinalIgnoreCase)) {
                $recordedEntries += $entry
                break
            }
        }
    }
    if ($recordedEntries.Count -eq 0) { return @() }

    $wingetExe = $WingetExePath
    if ([string]::IsNullOrWhiteSpace($wingetExe)) {
        $wingetExe = Resolve-OSyncWingetExePath
    }
    if ([string]::IsNullOrWhiteSpace($wingetExe)) {
        # Conservative: without a winget to query, no recorded package can
        # prove it is in sync.
        return @($recordedEntries | ForEach-Object { [pscustomobject]@{ Id = $_.Id; Status = 'unknown' } })
    }

    $drift = @()
    foreach ($entry in $recordedEntries) {
        $detection = Get-OSyncWingetInstalledScope -WingetExe $wingetExe -PackageId $entry.Id -PackageDir (Join-Path $WorkDir ('winget\{0}' -f $entry.Id))
        if ($detection.Status -ne 'user') {
            $drift += [pscustomobject]@{ Id = $entry.Id; Status = $detection.Status }
        }
    }
    return $drift
}

<#
.SYNOPSIS
    Strips inline PackageDependencies from a YAML manifest string so winget
    does not try to resolve them against an unavailable source in an offline
    B-end. The caller is responsible for installing the extracted dependencies
    via the normal packages.txt ordering.

.DESCRIPTION
    winget's --skip-dependencies flag has been observed to be ineffective at
    suppressing source resolution for packages that declare a Dependencies
    section in their manifest YAML.  This function performs a text-level
    removal of the top-level Dependencies block and returns the cleaned YAML
    together with the list of extracted PackageIdentifier strings.
#>
function Remove-OSyncWingetDependencies {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, ValueFromPipeline = $true)]
        [string]$YamlText
    )

    $deps = @()
    $eol = if ($YamlText.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = $YamlText -split $eol

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^(\s*)Dependencies:') {
            $depIndent = $Matches[1].Length

            # Collect child lines that are MORE indented than the Dependencies
            # line.  The block ends at the next non-empty line whose indent is
            # <= depIndent (sibling or ancestor key, or end of file).  Empty
            # lines are skipped so they never cut the block short.
            $j = $i + 1
            while ($j -lt $lines.Count) {
                $childLine = $lines[$j]
                if ($childLine -match '^(\s*)\S') {
                    $childIndent = $Matches[1].Length
                    if ($childIndent -le $depIndent) { break }
                    # Extract PackageIdentifier from list entries.
                    if ($childLine -match 'PackageIdentifier:\s+(\S+)') {
                        $deps += $Matches[1]
                    }
                }
                # Empty lines (no non-whitespace content) stay inside the block.
                $j++
            }

            # Remove lines [$i .. $j-1] (the Dependencies line + its children).
            $keep = @()
            if ($i -gt 0) { $keep += $lines[0..($i - 1)] }
            if ($j -lt $lines.Count) { $keep += $lines[$j..($lines.Count - 1)] }
            $YamlText = $keep -join $eol
            break   # only the first Dependencies block
        }
    }

    return [pscustomobject]@{
        CleanYaml    = $YamlText
        Dependencies = $deps
    }
}

<#
.SYNOPSIS
    Stages a manifest-ONLY flat directory for one package.

.DESCRIPTION
    winget v1.29.290 rejects non-YAML files AND subdirectories in the
    --manifest path (observed in QA). The export layout keeps the installer
    next to the YAML, so this function copies every *.yaml (recursively,
    flattened) into <StagingRoot>\<Id>\ and returns that path. The installers
    stay in the work copy where the HTTP server serves them. On a filename
    collision the later file is prefixed with its immediate parent directory
    name so no manifest is lost.

    Additionally, each YAML is scanned for a top-level Dependencies section.
    If found, the section is stripped from the staged copy and the dependency
    PackageIdentifiers are written to the log.  winget's --skip-dependencies
    flag has been shown to be ineffective, so text-level removal is required
    to prevent offline source-resolution failures.
#>
function New-OSyncWingetManifestStaging {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageDir,

        [Parameter(Mandatory = $true)]
        [string]$StagingRoot
    )

    $staging = Join-Path $StagingRoot ([System.IO.Path]::GetFileName($PackageDir))
    if (Test-Path -LiteralPath $staging) {
        Remove-Item -Recurse -Force -LiteralPath $staging
    }
    New-Item -ItemType Directory -Path $staging -Force | Out-Null

    $used = @{}
    # Do NOT recurse: Dependencies\ subdirectory contains YAMLs for OTHER
    # PackageIdentifiers. Flattening them into staging causes winget to see
    # multiple PackageIdentifiers in the same --manifest directory and reject
    # the entire manifest set (observed: 0x8A150004).
    $yamls = @(Get-ChildItem -LiteralPath $PackageDir -Filter '*.yaml' -File -ErrorAction SilentlyContinue)
    foreach ($yaml in $yamls) {
        $name = $yaml.Name
        if ($used.ContainsKey($name.ToLowerInvariant())) {
            $parent = Split-Path -Leaf (Split-Path -Parent $yaml.FullName)
            $name = '{0}_{1}' -f $parent, $name
        }
        $used[$name.ToLowerInvariant()] = $true

        # Read YAML and strip inline PackageDependencies (winget's
        # --skip-dependencies is ineffective — text-level removal is required
        # to prevent offline source-resolution failures).
        $text = [System.IO.File]::ReadAllText($yaml.FullName, [System.Text.Encoding]::UTF8)
        $result = Remove-OSyncWingetDependencies -YamlText $text
        # Note: we deliberately avoid logging here because
        # New-OSyncWingetManifestStaging does NOT carry a -Config parameter,
        # and adding one would require updating every caller.  The caller
        # (Invoke-OSyncWingetApply) logs the install attempt where the
        # operator can inspect it, and any missing dependencies show up as
        # later failures in the apply report.
        [System.IO.File]::WriteAllText((Join-Path $staging $name), $result.CleanYaml, [System.Text.Encoding]::UTF8)
    }
    return $staging
}

<#
.SYNOPSIS
    Classifies a raw winget install result into ok / satisfied / timedout / failed.

.DESCRIPTION
    Pure mapping helper so the first attempt and the reactive scope-fallback
    retry share a single classification rule. The ordering matches the original
    inline logic: success codes win over satisfied codes (0 appears in BOTH
    constant sets and must be reported as ok).
#>
function Get-OSyncWingetInstallOutcome {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $false)]
        [int]$ExitCode = 0,

        [Parameter(Mandatory = $false)]
        [switch]$TimedOut
    )

    if ($TimedOut) { return 'timedout' }
    if ($script:WingetSuccessfulInstallExitCodes -contains $ExitCode) { return 'ok' }
    if ($script:WingetSatisfiedExitCodes -contains $ExitCode) { return 'satisfied' }
    return 'failed'
}

<#
.SYNOPSIS
    Runs one `winget install --manifest ... --scope <Scope> ...` attempt.

.DESCRIPTION
    Owns the whole single-attempt path: build the --scope arguments, invoke
    Invoke-OSyncWingetInstall (or the elevation executor for -Elevate),
    truncate the captured output to the last 15 lines, and classify the
    result. The user-first attempt and the whitelisted machine retry both
    call this helper, so the argument set, the tail truncation and the
    classification cannot drift between the two paths.
#>
function Invoke-OSyncWingetInstallAttempt {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$WingetExe,

        [Parameter(Mandatory = $true)]
        [string]$ManifestDir,

        [Parameter(Mandatory = $true)]
        [string]$Scope,

        [Parameter(Mandatory = $true)]
        [string]$Architecture,

        [Parameter(Mandatory = $true)]
        $Entry,

        [Parameter(Mandatory = $true)]
        $Config,

        # Machine-scope attempts MUST go through the unified elevation
        # executor (direct when elevated, `sudo --inline` when interactive,
        # refused when non-interactive). User-scope attempts never elevate.
        [Parameter(Mandatory = $false)]
        [switch]$Elevate,

        # Scheduled-task semantics propagated into the elevation executor.
        [Parameter(Mandatory = $false)]
        [switch]$NonInteractive
    )

    # --skip-dependencies: when a YAML declares PackageDependencies, winget
    # unconditionally resolves them against the configured source, which fails
    # hard in an offline B-end (no source available).  We control the install
    # order ourselves via packages.txt, so telling winget to skip its own
    # dependency resolution is both safer and reliable.
    $installArgs = @(
        'install',
        '--manifest', ('"{0}"' -f $ManifestDir),
        '--scope', $Scope,
        '--architecture', $Architecture,
        '--accept-package-agreements',
        '--accept-source-agreements',
        '--disable-interactivity',
        '--skip-dependencies'
    )

    Write-OSyncLog -Category 'winget' -Level 'Info' `
        -Message ("Installing winget package {0} from manifest set {1} (scope={2})" -f $Entry.Id, $ManifestDir, $Scope) `
        -Data @{ Id = $Entry.Id; Version = $Entry.Version; ManifestDir = $ManifestDir; Scope = $Scope } -Config $Config | Out-Null

    if ($Elevate) {
        $raw = Invoke-OSyncWingetElevated -WingetExe $WingetExe -Arguments $installArgs -NonInteractive:$NonInteractive
        $result = [pscustomobject]@{ ExitCode = $raw.ExitCode; TimedOut = [bool]$raw.TimedOut; Output = [string]$raw.Output }
    }
    else {
        $result = Invoke-OSyncWingetInstall -WingetExe $WingetExe -Arguments $installArgs
    }

    # winget source auto-update failures are logged, never blocking: the full
    # output tail is captured so an offline B still leaves a diagnostic trail.
    $tail = ''
    if (-not [string]::IsNullOrWhiteSpace($result.Output)) {
        $tailLines = @($result.Output -split "`n")
        $tail = (($tailLines | Select-Object -Last 15) -join "`n").Trim()
    }

    return [pscustomobject]@{
        Scope     = $Scope
        ExitCode  = $result.ExitCode
        TimedOut  = [bool]$result.TimedOut
        Outcome   = (Get-OSyncWingetInstallOutcome -ExitCode $result.ExitCode -TimedOut:$result.TimedOut)
        Tail      = $tail
        RawOutput = [string]$result.Output
    }
}

<#
.SYNOPSIS
    Reads winget's Uninstall ARP entries (read-only) for product-code lookup.

.DESCRIPTION
    Scans the machine (64/32-bit views) and current-user Uninstall hives for
    subkeys carrying a WinGetPackageIdentifier value and returns one row per
    entry as { Key, WinGetPackageIdentifier, Scope }. Reading the registry
    normally needs no elevation, so this is safe to call on the failure path.
#>
function Get-OSyncWingetUninstallEntries {
    [CmdletBinding()]
    [OutputType([object[]])]
    param()

    $roots = @(
        [pscustomobject]@{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = 'machine' },
        [pscustomobject]@{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = 'machine' },
        [pscustomobject]@{ Path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = 'user' }
    )

    $entries = @()
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root.Path)) { continue }
        $keys = @(Get-ChildItem -LiteralPath $root.Path -ErrorAction SilentlyContinue)
        foreach ($key in $keys) {
            $props = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
            if ($null -eq $props) { continue }
            $idProp = $props.PSObject.Properties['WinGetPackageIdentifier']
            if ($null -eq $idProp) { continue }
            $entries += [pscustomobject]@{
                Key                     = $key.PSChildName
                WinGetPackageIdentifier = [string]$idProp.Value
                Scope                   = $root.Scope
            }
        }
    }
    return $entries
}

<#
.SYNOPSIS
    Returns the ARP subkey name (product code) registered for a winget package Id.

.DESCRIPTION
    Matches WinGetPackageIdentifier equal to -PackageId (case-insensitive) and
    returns that subkey's name, or $null when the package has no ARP entry.
    When -Scope is supplied, only the matching user/machine view is eligible.
    -UninstallEntries is a test seam: pass a synthetic registry snapshot
    (rows of { Key, WinGetPackageIdentifier, Scope }) to exercise the matching
    logic without touching the real registry.
#>
function Get-OSyncWingetInstalledProductCode {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageId,

        [Parameter(Mandatory = $false)]
        [ValidateSet('user', 'machine')]
        [string]$Scope,

        [Parameter(Mandatory = $false)]
        [object[]]$UninstallEntries
    )

    if ($PSBoundParameters.ContainsKey('UninstallEntries')) {
        $entries = @($UninstallEntries)
    }
    else {
        $entries = @(Get-OSyncWingetUninstallEntries)
    }

    foreach ($entry in $entries) {
        if ($null -eq $entry) { continue }
        if ($PSBoundParameters.ContainsKey('Scope') -and -not [string]::Equals([string]$entry.Scope, $Scope, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if ([string]::Equals([string]$entry.WinGetPackageIdentifier, $PackageId, [System.StringComparison]::OrdinalIgnoreCase)) {
            return [string]$entry.Key
        }
    }
    return $null
}

<#
.SYNOPSIS
    Best-effort removal of a broken/partial winget install before the
    whitelisted machine-scope retry.

.DESCRIPTION
    Only invoked for portable-class partial failures (0x8A150052/054/057,
    see Test-OSyncWingetPortableBrokenStateError) - never for healthy
    packages, never for no-applicable-installer/access-denied triggers, and
    never as a migration substitute (design "健康迁移与残破状态清理分离").
    Prefers `uninstall --product-code <GUID>` (the offline B has no source, so
    `--id` may fail to resolve).  The product code comes from a read-only ARP
    scan; when it cannot be found the call falls back to `--id <PackageId>`.
    The whole operation is best-effort: every failure (including the expected
    repeat of the same access-denied error) is swallowed and only logged, so
    the caller always proceeds with the machine retry.
#>
function Invoke-OSyncWingetBestEffortCleanup {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$WingetExe,

        [Parameter(Mandatory = $true)]
        [string]$PackageId,

        [Parameter(Mandatory = $true)]
        $Config
    )

    try {
        $productCode = Get-OSyncWingetInstalledProductCode -PackageId $PackageId
        if (-not [string]::IsNullOrWhiteSpace($productCode)) {
            $cleanupArgs = @('uninstall', '--product-code', $productCode, '--accept-source-agreements', '--disable-interactivity')
            $cleanupTarget = "product-code $productCode"
        }
        else {
            $cleanupArgs = @('uninstall', '--id', $PackageId, '--accept-source-agreements', '--disable-interactivity')
            $cleanupTarget = "id $PackageId"
        }

        Write-OSyncLog -Category 'winget' -Level 'Info' `
            -Message ("winget package {0}: best-effort cleanup before user-scope retry ({1})" -f $PackageId, $cleanupTarget) `
            -Data @{ Id = $PackageId; CleanupTarget = $cleanupTarget } -Config $Config | Out-Null

        $result = Invoke-OSyncWingetInstall -WingetExe $WingetExe -Arguments $cleanupArgs
        Write-OSyncLog -Category 'winget' -Level 'Info' `
            -Message ("winget package {0}: cleanup finished (exit {1}) - continuing regardless" -f $PackageId, $result.ExitCode) `
            -Data @{ Id = $PackageId; ExitCode = $result.ExitCode; TimedOut = [bool]$result.TimedOut } -Config $Config | Out-Null
        return $result
    }
    catch {
        Write-OSyncLog -Category 'winget' -Level 'Warning' `
            -Message ("winget package {0}: cleanup threw ({1}) - continuing regardless" -f $PackageId, $_.Exception.Message) `
            -Config $Config | Out-Null
        return $null
    }
}

<#
.SYNOPSIS
    Applies every non-runtime winget package from a validated work copy.

.DESCRIPTION
    See the file header for the full contract. Returns the report object on
    full success; throws a terminating error when any package failed (the
    non-zero aggregate exit).
#>
function Invoke-OSyncWingetApply {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$WorkDir,

        [Parameter(Mandatory = $true)]
        $Config,

        # Test seam: unit tests inject a fake winget; production re-derives
        # the real winget.exe via Resolve-OSyncWingetExePath every run.
        [Parameter(Mandatory = $false)]
        [string]$WingetExePath,

        # Scheduled-task semantics (design #8): NEVER prompt and NEVER run a
        # UAC-dependent path; packages needing confirmation are deferred.
        [Parameter(Mandatory = $false)]
        [switch]$NonInteractive
    )

    $workFull = [System.IO.Path]::GetFullPath($WorkDir)
    if (-not [System.IO.Directory]::Exists($workFull)) {
        throw "Invoke-OSyncWingetApply: work copy root does not exist: $workFull"
    }

    $packagesTxt = Join-Path $workFull 'winget\packages.txt'
    if (-not (Test-Path -LiteralPath $packagesTxt -PathType Leaf)) {
        throw "Invoke-OSyncWingetApply: packages.txt not found in work copy: $packagesTxt"
    }

    $httpPort = [int]$Config.httpPort
    $arch = [string]$Config.winget.architecture

    # winget.exe RE-DERIVED this run - never a path read back from state.
    if (-not [string]::IsNullOrWhiteSpace($WingetExePath)) {
        $wingetExe = $WingetExePath
    }
    else {
        $wingetExe = Resolve-OSyncWingetExePath
        if ($null -eq $wingetExe) {
            throw 'Invoke-OSyncWingetApply: winget.exe not found under C:\Program Files\WindowsApps (App Installer not installed?).'
        }
    }

    # Port-coupling guard BEFORE the server starts (fail-fast, Oracle r7-4).
    $mismatch = Get-OSyncWingetPortMismatch -WorkDir $workFull -HttpPort $httpPort
    if ($null -ne $mismatch) {
        throw ("Invoke-OSyncWingetApply: port-coupling guard failed - rewritten InstallerUrl '{0}' uses a port different from config.httpPort ({1}). The URL port is baked in at A-side export time and the B config must never override it." -f $mismatch, $httpPort)
    }

    # Read packages.txt and exclude runtime IDs (read from the WORK COPY).
    $entries = @(Read-OSyncWingetList -Path $packagesTxt)
    $runtimeTxt = Join-Path $workFull 'runtime\runtime-winget.txt'
    $runtimeIds = @()
    if (Test-Path -LiteralPath $runtimeTxt -PathType Leaf) {
        $runtimeIds = @(Read-OSyncWingetList -Path $runtimeTxt | ForEach-Object { $_.Id.ToLowerInvariant() })
    }
    else {
        Write-OSyncLog -Category 'winget' -Level 'Warning' `
            -Message "runtime-winget.txt not found in work copy ($runtimeTxt) - no runtime exclusions applied" `
            -Config $Config | Out-Null
    }
    $toInstall = @($entries | Where-Object { $runtimeIds -notcontains $_.Id.ToLowerInvariant() })

    # winget version for the report. EAP is scoped to Continue around the
    # native call: PS 5.1 turns native stderr into a terminating
    # NativeCommandError under EAP=Stop (learnings.md).
    $wingetVersion = ''
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $versionOutput = & $wingetExe '--version' 2>&1 | Out-String
        $wingetVersion = $versionOutput.Trim()
    }
    catch {
        $wingetVersion = '(unknown)'
    }
    finally {
        $ErrorActionPreference = $prevEap
    }

    if ($toInstall.Count -eq 0) {
        Write-OSyncLog -Category 'winget' -Level 'Info' `
            -Message 'winget apply: no packages to install (packages.txt empty or all entries are runtime-excluded)' `
            -Data @{ packages = $entries.Count; excluded = $runtimeIds.Count } -Config $Config | Out-Null
        return [pscustomobject]@{
            category        = 'winget'
            wingetExe       = $wingetExe
            wingetExeVersion = $wingetVersion
            status          = 'ok'
            ok              = @()
            satisfied       = @()
            skipped         = @()
            failed          = @()
            migrations      = @()
            packagesTxt     = $packagesTxt
        }
    }

    # INCREMENTAL (P2): skip a package only when its state record EXACTLY
    # matches the work copy manifest AND the live scope query confirms it.
    # LIVE SCOPE DETECTION (design #4) runs FIRST for every package and is
    # authoritative: state, version/SHA256 and presence all feed one decision.
    # machine-only installs need a confirmed migration; both/multiple/unknown
    # are attention-deferred and NEVER auto-uninstalled.
    $applyState = Get-OSyncState -Category 'winget' -Config $Config
    $wingetRecords = $applyState['winget']
    if ($null -eq $wingetRecords -or $wingetRecords -isnot [System.Collections.IDictionary]) {
        $wingetRecords = @{}
    }

    $scopeDetections = @{}
    $pendingInstall = @()
    $migrationPending = @()
    $skipped = @()
    $migrations = @()
    foreach ($entry in $toInstall) {
        $pkgDir = Join-Path $workFull ('winget\{0}' -f $entry.Id)
        $yamls = @(Get-ChildItem -LiteralPath $pkgDir -Filter '*.yaml' -File -ErrorAction SilentlyContinue)
        $info = $null
        if ($yamls.Count -gt 0) {
            $info = Get-OSyncWingetManifestInfo -YamlPath $yamls[0].FullName
        }

        # Live scope detection (cached for the whole round).
        $detectKey = $entry.Id.ToLowerInvariant()
        if (-not $scopeDetections.ContainsKey($detectKey)) {
            $scopeDetections[$detectKey] = Get-OSyncWingetInstalledScope -WingetExe $wingetExe -PackageId $entry.Id -PackageDir $pkgDir
        }
        $detection = $scopeDetections[$detectKey]

        # Case-insensitive key scan (bulletproof across JSON round-trips;
        # the package count is tiny so a linear scan is fine).
        $record = $null
        foreach ($k in $wingetRecords.Keys) {
            if ([string]::Equals([string]$k, $entry.Id, [System.StringComparison]::OrdinalIgnoreCase)) {
                $record = $wingetRecords[$k]
                break
            }
        }

        $isMatch = ($null -ne $info) -and
                   ($null -ne $info.PackageVersion) -and
                   ($null -ne $info.InstallerSha256) -and
                   ($null -ne $record) -and
                   ($record -is [System.Collections.IDictionary]) -and
                   ([string]::Equals([string]$record['version'], [string]$info.PackageVersion, [System.StringComparison]::OrdinalIgnoreCase)) -and
                   ([string]::Equals(([string]$record['sha256']).ToLowerInvariant(), [string]$info.InstallerSha256, [System.StringComparison]::Ordinal))

        # Target scope decision (design #5): every regular package targets
        # user first. A healthy machine-only install must migrate (confirmed).
        if ($detection.Status -eq 'machine') {
            $migrationPending += [pscustomobject]@{ Entry = $entry; Detection = $detection; Info = $info; YamlPath = $(if ($yamls.Count -gt 0) { $yamls[0].FullName } else { $null }) }
            continue
        }
        if ($detection.Status -in @('both', 'multiple', 'unknown')) {
            $decision = Resolve-OSyncWingetMigrationDecision -InstalledStatus $detection.Status -NonInteractive:$NonInteractive
            $detail = $detection.Status
            if ($detection.Status -eq 'unknown') {
                $detail = ("unknown (user-probe exit {0} timedOut={1}; machine-probe exit {2} timedOut={3}) - probe unreliable" -f
                    $detection.UserExitCode, $detection.UserTimedOut, $detection.MachineExitCode, $detection.MachineTimedOut)
            }
            $migrations += [pscustomobject]@{
                Id             = $entry.Id
                InstalledScope = $detection.Status
                TargetScope    = 'user'
                ScopeMigration = $decision
                UninstallAttempt = $null
                Message        = ("live scope query returned '{0}' - never auto-uninstalling; manual attention required" -f $detail)
            }
            Write-OSyncLog -Category 'winget' -Level 'Warning' `
                -Message ("winget package {0}: scope query '{1}' - migration deferred (attention required)" -f $entry.Id, $detail) `
                -Data @{ Id = $entry.Id; Status = $detection.Status; UserExitCode = $detection.UserExitCode; MachineExitCode = $detection.MachineExitCode; UserTimedOut = $detection.UserTimedOut; MachineTimedOut = $detection.MachineTimedOut } -Config $Config | Out-Null
            continue
        }

        # user / not-installed: the normal path.
        if ($isMatch -and $detection.Status -eq 'user') {
            $skipped += [pscustomobject]@{
                Id      = $entry.Id
                Version = $info.PackageVersion
                Sha256  = $info.InstallerSha256
                Reason  = 'state-match'
            }
            Write-OSyncLog -Category 'winget' -Level 'Info' `
                -Message ("winget package {0}@{1} already applied and still installed at user scope (state match) - install skipped" -f $entry.Id, $info.PackageVersion) `
                -Data @{ Id = $entry.Id; Version = $info.PackageVersion; Sha256 = $info.InstallerSha256 } -Config $Config | Out-Null
            continue
        }
        if ($isMatch) {
            Write-OSyncLog -Category 'winget' -Level 'Warning' `
                -Message ("winget package {0}@{1} has a matching state record but is not installed at user scope - reinstalling" -f $entry.Id, $info.PackageVersion) `
                -Data @{ Id = $entry.Id; Version = $info.PackageVersion; Sha256 = $info.InstallerSha256 } -Config $Config | Out-Null
        }
        $pendingInstall += $entry
    }

    # Pre-server migration consent (design #6): prompt per package BEFORE any
    # server/install work; empty input and anything but an explicit yes are a
    # DECLINE. Non-interactive rounds never prompt - everything defers.
    $confirmedMigrations = @()
    foreach ($mp in $migrationPending) {
        $consent = $false
        if (-not $NonInteractive) {
            $consent = Request-OSyncWingetMigrationConsent -Id $mp.Entry.Id -InstalledScope 'machine' -TargetScope 'user'
        }
        $decision = Resolve-OSyncWingetMigrationDecision -InstalledStatus 'machine' -NonInteractive:$NonInteractive -Consent:$consent
        if ($decision -eq 'confirmed') {
            $confirmedMigrations += $mp
            Write-OSyncLog -Category 'winget' -Level 'Info' `
                -Message ("winget package {0}: scope migration machine -> user CONFIRMED" -f $mp.Entry.Id) `
                -Data @{ Id = $mp.Entry.Id; OldScope = 'machine'; TargetScope = 'user' } -Config $Config | Out-Null
        }
        else {
            $migrations += [pscustomobject]@{
                Id             = $mp.Entry.Id
                InstalledScope = 'machine'
                TargetScope    = 'user'
                ScopeMigration = $decision
                UninstallAttempt = $null
                Message        = if ($decision -eq 'declined') { 'scope migration declined by operator (default)' } else { 'non-interactive round - migration deferred for manual confirmation' }
            }
            Write-OSyncLog -Category 'winget' -Level 'Warning' `
                -Message ("winget package {0}: scope migration machine -> user {1}" -f $mp.Entry.Id, $decision) `
                -Data @{ Id = $mp.Entry.Id; ScopeMigration = $decision } -Config $Config | Out-Null
        }
    }

    if ($pendingInstall.Count -eq 0 -and $confirmedMigrations.Count -eq 0) {
        $openMigrations = @($migrations | Where-Object { $_.ScopeMigration -ne 'completed' })
        Write-OSyncLog -Category 'winget' -Level 'Info' `
            -Message ("winget apply: all {0} package(s) already applied (state match); {1} migration decision(s) open - HTTP server not started" -f $skipped.Count, $openMigrations.Count) `
            -Data @{ skipped = $skipped.Count; openMigrations = $openMigrations.Count } -Config $Config | Out-Null
        return [pscustomobject]@{
            category        = 'winget'
            wingetExe       = $wingetExe
            wingetExeVersion = $wingetVersion
            status          = $(if ($openMigrations.Count -gt 0) { 'deferred' } else { 'ok' })
            ok              = @()
            satisfied       = @()
            skipped         = $skipped
            failed          = @()
            migrations      = $migrations
            packagesTxt     = $packagesTxt
        }
    }

    $server = $null
    $ok = @()
    $satisfied = @()
    $failed = @()

    # Manifest staging root (B-local, cleaned every run). winget rejects
    # non-YAML files and subdirectories in the --manifest path, so each
    # package gets a manifest-only flat staging dir (see file header).
    $stagingRoot = Join-Path (Join-Path $Config.stateDir 'run') 'winget-manifests'
    if (Test-Path -LiteralPath $stagingRoot) {
        Remove-Item -Recurse -Force -LiteralPath $stagingRoot
    }

    try {
        $server = Start-OSyncHttpServer -Root $workFull -Port $httpPort
        Write-OSyncLog -Category 'winget' -Level 'Info' `
            -Message ("winget apply: HTTP server started on port {0} serving {1}" -f $httpPort, $workFull) `
            -Data @{ Port = $httpPort; Root = $workFull } -Config $Config | Out-Null

        foreach ($entry in $pendingInstall) {
            $pkgDir = Join-Path $workFull ('winget\{0}' -f $entry.Id)

            # The package directory must contain at least one manifest YAML.
            $yamls = @(Get-ChildItem -LiteralPath $pkgDir -Filter '*.yaml' -File -ErrorAction SilentlyContinue)
            if ($yamls.Count -eq 0) {
                $failure = [pscustomobject]@{
                    Id       = $entry.Id
                    ExitCode = -1
                    Output   = 'no manifest YAML found in package directory'
                }
                $failed += $failure
                Write-OSyncLog -Category 'winget' -Level 'Warning' `
                    -Message ("winget apply FAILED for {0}: no manifest YAML in {1} - recorded, continuing" -f $entry.Id, $pkgDir) `
                    -Data $failure -Config $Config | Out-Null
                continue
            }

            # Manifest-ONLY flat staging dir (installers stay in the work copy
            # where the HTTP server serves them).
            $manifestDir = New-OSyncWingetManifestStaging -PackageDir $pkgDir -StagingRoot $stagingRoot

            # Portable gate for the user->machine escalation whitelist.
            $isPortable = Test-OSyncWingetIsPortable -PackageDir $pkgDir

            # USER-FIRST: every regular package installs with --scope user
            # first. Manifests declaring Scope: user / MSIX/AppX are naturally
            # user-scope and additionally never escalate (gate below).
            $first = Invoke-OSyncWingetInstallAttempt -WingetExe $wingetExe -ManifestDir $manifestDir `
                -Scope 'user' -Architecture $arch -Entry $entry -Config $Config

            if ($first.Outcome -eq 'timedout') {
                $failure = [pscustomobject]@{
                    Id            = $entry.Id
                    ExitCode      = -1
                    Output        = 'winget install timed out'
                    ScopeAttempts = @([pscustomobject]@{ Scope = 'user'; ExitCode = -1 })
                }
                $failed += $failure
                Write-OSyncLog -Category 'winget' -Level 'Warning' `
                    -Message ("winget install TIMED OUT for {0} - recorded, continuing" -f $entry.Id) `
                    -Data $failure -Config $Config | Out-Null
                continue
            }

            # Whitelisted escalation: user attempt failed with an explicit
            # scope error AND the manifest does not itself forbid machine
            # scope (explicit Scope: user, or MSIX/AppX).
            $needsEscalation =
                ($first.Outcome -eq 'failed') -and
                -not (Test-OSyncWingetNeedsUserScope -PackageDir $pkgDir) -and
                (Test-OSyncWingetNeedsMachineScopeRetry -ExitCode $first.ExitCode -Output $first.RawOutput -IsPortable:$isPortable)

            $final = $first
            $scopeEscalated = $false

            if ($needsEscalation) {
                # Healthy-package gate (design #5): a machine retry is a
                # MIGRATION when a healthy user install already exists - it
                # needs explicit confirmation and must NEVER be swallowed by
                # the best-effort cleanup path.
                $detectKey2 = $entry.Id.ToLowerInvariant()
                $liveDet = $(if ($scopeDetections.ContainsKey($detectKey2)) { $scopeDetections[$detectKey2] } else { $null })
                if ($null -ne $liveDet -and $liveDet.Status -eq 'user') {
                    $consent = $false
                    if (-not $NonInteractive) {
                        $consent = Request-OSyncWingetMigrationConsent -Id $entry.Id -InstalledScope 'user' -TargetScope 'machine'
                    }
                    $decision = Resolve-OSyncWingetMigrationDecision -InstalledStatus 'user' -NonInteractive:$NonInteractive -Consent:$consent
                    if ($decision -eq 'confirmed') {
                        $yamlsNow = @(Get-ChildItem -LiteralPath $pkgDir -Filter '*.yaml' -File -ErrorAction SilentlyContinue)
                        $migManifestDir = New-OSyncWingetManifestStaging -PackageDir $pkgDir -StagingRoot $stagingRoot
                        $migEntry = Invoke-OSyncWingetScopeMigration -WingetExe $wingetExe -Entry $entry `
                            -ManifestDir $migManifestDir -OldScope 'user' -TargetScope 'machine' `
                            -Architecture $arch -Config $Config -YamlPath $(if ($yamlsNow.Count -gt 0) { $yamlsNow[0].FullName } else { $null }) `
                            -NonInteractive:$NonInteractive
                        $migrations += $migEntry
                        if ($migEntry.ScopeMigration -eq 'completed') {
                            $ok += [pscustomobject]@{
                                Id             = $entry.Id
                                Version        = $migEntry.Version
                                Sha256         = $migEntry.Sha256
                                ExitCode       = $migEntry.ExitCode
                                Scope          = 'machine'
                                ScopeEscalated = $true
                                ScopeAttempts  = $attemptsReport
                                InstalledScope = 'user'
                                TargetScope    = 'machine'
                                ScopeMigration = 'completed'
                            }
                        }
                        else {
                            $failure = [pscustomobject]@{
                                Id            = $entry.Id
                                ExitCode      = $(if ($null -ne $migEntry.ExitCode) { $migEntry.ExitCode } else { -1 })
                                Output        = $migEntry.Message
                                ScopeAttempts = $attemptsReport
                            }
                            $failed += $failure
                            Write-OSyncLog -Category 'winget' -Level 'Warning' `
                                -Message ("winget package {0}: scope migration user -> machine FAILED - {1}" -f $entry.Id, $migEntry.Message) `
                                -Data $failure -Config $Config | Out-Null
                        }
                    }
                    else {
                        $migrations += [pscustomobject]@{
                            Id             = $entry.Id
                            InstalledScope = 'user'
                            TargetScope    = 'machine'
                            ScopeMigration = $decision
                            UninstallAttempt = $null
                            Message        = if ($decision -eq 'declined') { 'scope migration declined by operator (default)' } else { 'non-interactive round - migration deferred for manual confirmation' }
                        }
                        Write-OSyncLog -Category 'winget' -Level 'Warning' `
                            -Message ("winget package {0}: healthy user install present; machine escalation treated as migration and {1}" -f $entry.Id, $decision) `
                            -Data @{ Id = $entry.Id; ScopeMigration = $decision } -Config $Config | Out-Null
                    }
                    continue
                }

                $scopeEscalated = $true
                Write-OSyncLog -Category 'winget' -Level 'Warning' `
                    -Message ("winget package {0}: user-scope install failed (exit {1}) - escalating once to machine scope" -f $entry.Id, $first.ExitCode) `
                    -Data @{ Id = $entry.Id; FirstExitCode = $first.ExitCode; FirstScope = 'user'; NextScope = 'machine' } -Config $Config | Out-Null

                # Best-effort cleanup of a partial portable state ONLY: never
                # for no-applicable-installer / access-denied, never on a
                # first-attempt success, and a cleanup failure never blocks
                # the whitelisted machine retry.
                if (Test-OSyncWingetPortableBrokenStateError -ExitCode $first.ExitCode -Output $first.RawOutput) {
                    $null = Invoke-OSyncWingetBestEffortCleanup -WingetExe $wingetExe -PackageId $entry.Id -Config $Config
                }

                # The machine attempt ALWAYS goes through the unified
                # elevation executor (direct when elevated, sudo --inline when
                # interactive, refused when non-interactive). An executor
                # refusal (e.g. non-interactive + not elevated) is recorded as
                # an actionable failure and the round continues.
                try {
                    $final = Invoke-OSyncWingetInstallAttempt -WingetExe $wingetExe -ManifestDir $manifestDir `
                        -Scope 'machine' -Architecture $arch -Entry $entry -Config $Config -Elevate `
                        -NonInteractive:$NonInteractive
                }
                catch {
                    $failure = [pscustomobject]@{
                        Id            = $entry.Id
                        ExitCode      = -1
                        Output        = $_.Exception.Message
                        ScopeAttempts = @([pscustomobject]@{ Scope = 'user'; ExitCode = $first.ExitCode })
                    }
                    $failed += $failure
                    Write-OSyncLog -Category 'winget' -Level 'Warning' `
                        -Message ("winget package {0}: machine escalation REFUSED - {1}" -f $entry.Id, $_.Exception.Message) `
                        -Data $failure -Config $Config | Out-Null
                    continue
                }
            }

            $attemptsReport = @([pscustomobject]@{ Scope = $first.Scope; ExitCode = $first.ExitCode })
            if ($scopeEscalated) {
                $attemptsReport += [pscustomobject]@{ Scope = $final.Scope; ExitCode = $final.ExitCode }
            }

            if ($final.Outcome -eq 'ok') {
                $info = Get-OSyncWingetManifestInfo -YamlPath $yamls[0].FullName
                $ok += [pscustomobject]@{
                    Id             = $entry.Id
                    Version        = $info.PackageVersion
                    Sha256         = $info.InstallerSha256
                    ExitCode       = $final.ExitCode
                    Scope          = $final.Scope
                    ScopeEscalated = $scopeEscalated
                    ScopeAttempts  = $attemptsReport
                }
                Add-OSyncStateRecord -Category 'winget' -Name $entry.Id `
                    -Version $info.PackageVersion -Sha256 $info.InstallerSha256 -Scope $final.Scope -Config $Config | Out-Null
                $rebootRequired = ($final.ExitCode -eq -1978334967)
                Write-OSyncLog -Category 'winget' -Level 'Info' `
                    -Message ("winget package {0} installed (exit {1}, scope={2}{3}{4})" -f $entry.Id, $final.ExitCode, $final.Scope, $(if ($scopeEscalated) { ', scope escalation from user to machine' } else { '' }), $(if ($rebootRequired) { ', reboot required' } else { '' })) `
                    -Data @{ Id = $entry.Id; Version = $info.PackageVersion; Sha256 = $info.InstallerSha256; ExitCode = $final.ExitCode; Scope = $final.Scope; ScopeEscalated = $scopeEscalated; ScopeAttempts = $attemptsReport; RebootRequired = $rebootRequired } -Config $Config | Out-Null
            }
            elseif ($final.Outcome -eq 'satisfied') {
                $info = Get-OSyncWingetManifestInfo -YamlPath $yamls[0].FullName
                $satisfied += [pscustomobject]@{
                    Id             = $entry.Id
                    Version        = $info.PackageVersion
                    Sha256         = $info.InstallerSha256
                    ExitCode       = $final.ExitCode
                    Scope          = $final.Scope
                    ScopeEscalated = $scopeEscalated
                    ScopeAttempts  = $attemptsReport
                }
                Add-OSyncStateRecord -Category 'winget' -Name $entry.Id `
                    -Version $info.PackageVersion -Sha256 $info.InstallerSha256 -Scope $final.Scope -Config $Config | Out-Null
                Write-OSyncLog -Category 'winget' -Level 'Info' `
                    -Message ("winget package {0} already satisfied (exit {1}, scope={2}) - idempotent success" -f $entry.Id, $final.ExitCode, $final.Scope) `
                    -Data @{ Id = $entry.Id; Version = $info.PackageVersion; Sha256 = $info.InstallerSha256; ExitCode = $final.ExitCode; Scope = $final.Scope; ScopeEscalated = $scopeEscalated; ScopeAttempts = $attemptsReport } -Config $Config | Out-Null
            }
            else {
                # 0x800700C7 = ERROR_INSTALL_SUSPEND / operation cancelled by
                # user. Common when running under a non-interactive / S4U User
                # principal: the MSI installer triggers a UAC prompt that times
                # out because no user is present to confirm it. Log a clear
                # hint so the operator knows this is not a networking error.
                $uacHint = ''
                if ($final.ExitCode -eq -2147023673) {
                    $uacHint = ' (0x800700C7 = installation cancelled by user - likely UAC prompt timeout; the scheduled packages task runs elevated, or rerun interactively)'
                }
                $failure = [pscustomobject]@{
                    Id            = $entry.Id
                    ExitCode      = $final.ExitCode
                    Output        = $final.Tail
                    ScopeAttempts = $attemptsReport
                }
                $failed += $failure
                Write-OSyncLog -Category 'winget' -Level 'Warning' `
                    -Message ("winget install FAILED for {0} (exit {1}, scope={2}){3} - recorded, continuing" -f $entry.Id, $final.ExitCode, $final.Scope, $uacHint) `
                    -Data $failure -Config $Config | Out-Null
            }
        }

        # Confirmed migrations (machine -> user, prompted before the server
        # started): exact-scope uninstall, verify, install user, re-verify.
        foreach ($mp in $confirmedMigrations) {
            $pkgDir = Join-Path $workFull ('winget\{0}' -f $mp.Entry.Id)
            $migManifestDir = New-OSyncWingetManifestStaging -PackageDir $pkgDir -StagingRoot $stagingRoot
            $migEntry = Invoke-OSyncWingetScopeMigration -WingetExe $wingetExe -Entry $mp.Entry `
                -ManifestDir $migManifestDir -OldScope 'machine' -TargetScope 'user' `
                -Architecture $arch -Config $Config -YamlPath $mp.YamlPath -NonInteractive:$NonInteractive
            $migrations += $migEntry
            if ($migEntry.ScopeMigration -eq 'completed') {
                $ok += [pscustomobject]@{
                    Id             = $mp.Entry.Id
                    Version        = $migEntry.Version
                    Sha256         = $migEntry.Sha256
                    ExitCode       = $migEntry.ExitCode
                    Scope          = 'user'
                    ScopeEscalated = $false
                    ScopeAttempts  = @()
                    InstalledScope = 'machine'
                    TargetScope    = 'user'
                    ScopeMigration = 'completed'
                }
                Write-OSyncLog -Category 'winget' -Level 'Info' `
                    -Message ("winget package {0}: scope migration machine -> user completed" -f $mp.Entry.Id) `
                    -Data @{ Id = $mp.Entry.Id } -Config $Config | Out-Null
            }
            else {
                $failure = [pscustomobject]@{
                    Id            = $mp.Entry.Id
                    ExitCode      = $(if ($null -ne $migEntry.ExitCode) { $migEntry.ExitCode } else { -1 })
                    Output        = $migEntry.Message
                    ScopeAttempts = @()
                }
                $failed += $failure
                Write-OSyncLog -Category 'winget' -Level 'Warning' `
                    -Message ("winget package {0}: scope migration machine -> user FAILED - {1}" -f $mp.Entry.Id, $migEntry.Message) `
                    -Data $failure -Config $Config | Out-Null
            }
        }
    }
    finally {
        if ($null -ne $server) {
            Stop-OSyncHttpServer -Handle $server
            Write-OSyncLog -Category 'winget' -Level 'Info' `
                -Message 'winget apply: HTTP server stopped' -Config $Config | Out-Null
        }
    }

    $openMigrationsFinal = @($migrations | Where-Object { $_.ScopeMigration -notin @('completed', 'failed') })
    Write-OSyncLog -Category 'winget' -Level 'Info' `
        -Message ("winget apply round done: {0} ok, {1} satisfied, {2} skipped, {3} failed, {4} migration decision(s) open" -f $ok.Count, $satisfied.Count, $skipped.Count, $failed.Count, $openMigrationsFinal.Count) `
        -Data @{ ok = $ok.Count; satisfied = $satisfied.Count; skipped = $skipped.Count; failed = $failed.Count; openMigrations = $openMigrationsFinal.Count } -Config $Config | Out-Null

    if ($failed.Count -gt 0) {
        $ids = ($failed | ForEach-Object { $_.Id }) -join ', '
        throw ("Invoke-OSyncWingetApply: {0} package(s) failed to install or migrate: {1}" -f $failed.Count, $ids)
    }

    return [pscustomobject]@{
        category        = 'winget'
        wingetExe       = $wingetExe
        wingetExeVersion = $wingetVersion
        status          = $(if ($openMigrationsFinal.Count -gt 0) { 'deferred' } else { 'ok' })
        ok              = $ok
        satisfied       = $satisfied
        skipped         = $skipped
        failed          = $failed
        migrations      = $migrations
        packagesTxt     = $packagesTxt
    }
}