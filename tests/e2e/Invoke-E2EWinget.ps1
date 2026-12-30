#Requires -Version 5.1
<#
  Invoke-E2EWinget.ps1 - todo 20: bootstrap + winget E2E incl. SYSTEM-context
  verification (ab-one-way-sync). Windows PowerShell 5.1 compatible: no PS7-only
  syntax. UTF-8 WITH BOM.

  Drives the REAL product chain on A (simulating B) against an ISOLATED test
  landing (cloned configs) and asserts:

    1. Bootstrap (spec 1): the fixture runtime-winget (pinned Python/Node lines
       - already installed on A, taking the satisfied/idempotent path - plus
       the 7zip.7zip@26.06 fresh-install probe in the winget category) runs the
       full Install-OfflineBootstrap flow; the Add-AppxPackage step idempotently
       skips (version gates).
    2. SYSTEM bootstrap smoke (spec 2): a TEMPORARY SYSTEM-principal task
       re-runs the bootstrap (self-heal context, isolated -ToolLandingRoot)
       - idempotent. A smoke failure is recorded in evidence + QA limitation
       notes file and does NOT block completion (Oracle r7-9).
    3. SYSTEM winget apply (spec 3): a TEMPORARY SYSTEM-principal task runs
       Invoke-OfflineApply -Category winget installing the fixture package
       7zip.7zip@26.06 (real fresh-install probe) -> install success asserted
       (install dir + winget list + state) -> second run idempotent (round
       skip + lib-level satisfied re-run). NOTE (winget-user-first-scope-
       migration): the PRODUCTION default is the admin User principal; the
       SYSTEM run here is an EXPLICIT compatibility probe only.
    4. A second repository generation changes one YAML only. The delta work
       copy must hard-link unchanged payloads, fall back to repo for a missing
       baseline installer, report exact copy bytes, pass full verification and
       preserve the satisfied install result.
    5. OFFLINE SIMULATION (spec 4): an outbound firewall BLOCK rule for
       winget.exe (loopback exempt) is created; FIRST the block is proven
       effective (`winget source update` FAILS under the rule - anti-vacuous,
       Oracle m-3), THEN the manifest install is re-run and asserted SUCCESS,
       then the rule is deleted.
    6. If the SYSTEM path fails, the admin-User principal (the PRODUCTION
       DEFAULT per winget-user-first-scope-migration: Register-SyncTasks
       -Role B without -PackagesTaskPrincipal) is exercised instead and the
       conclusion is recorded in evidence + QA limitation notes file.
    7. Registration contract check runs UNCONDITIONALLY on the main path and
       covers BOTH default User (S4U/Highest) and explicit SYSTEM
       (ServiceAccount/Highest). Register-SyncTasks -Role B hardcodes the
       production task names; before touching them their exact XML is exported
       to the landing backup dir. They are restored from XML in the outer
       finally ONLY if this run touched them - never blindly unregistered.

  HYGIENE (plan MUST NOT):
    - NEVER touches D:\OfflineRepo (hard config guard).
    - NEVER triggers the production 'PakageSync-Export' task.
    - NEVER writes C:\PakageSync (or .new/.old): all bootstrap calls pass
      -ToolLandingRoot under $LandingRoot; apply rounds use the lib QA
      -LandingRoot seam (non-existent isolated path) instead of the hardcoded
      C:\PakageSync launcher; C:\PakageSync family snapshot is asserted unchanged.
    - NEVER edits repo README.md: limitation notes are appended to
      <LandingRoot>\qa-limitations.md and the evidence log; README.md hash is
      asserted unchanged.
    - A's winget settings are restored at the end: every admin_settings file
      under C:\ProgramData\Microsoft\WinGet\<SID>\... is snapshotted BEFORE and
      restored byte-identical AFTER (path set + SHA256 verified, incl. S-1-5-18).
    - SYSTEM context only inside temporary tasks; QA temp tasks/rules are
      cleaned up in the outer finally, which runs BEFORE $overall, the exit
      code and the atomic DoneFile are written.
    - Full Pester regression is opt-in (-RunFullRegression, default off).
    - The fixture package 7zip.7zip@26.06 is NEVER uninstalled automatically
      by this QA (winget-user-first-scope-migration: tests must not uninstall
      real packages on their own). Manual cleanup when desired:
      `winget uninstall --id 7zip.7zip -e --version 26.06`. Any pre-existing
      7-Zip version is left untouched.
    - NON-8788 httpPort in the cloned configs (parallel todo-23 squats 8788);
      non-4873 verdaccioPort (todo-21 uses non-4873).

  Requires elevation. When launched without an admin token the script
  self-relaunches via Start-Process -Verb RunAs (this machine auto-elevates
  without a UAC prompt: ConsentPromptBehaviorAdmin=0).

  All output goes to the evidence file and a done marker - nothing meaningful
  is written to stdout, because the parent launches this detached and polls
  the done file (the whole E2E is ~30-40 min).

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File <repo>\tests\e2e\Invoke-E2EWinget.ps1
        [-LandingRoot <dir>] [-EvidencePath <file>] [-DoneFile <file>] [-KeepArtifacts] [-SkipNodeProbe]
        [-RunFullRegression]
#>

[CmdletBinding()]
param(
    # Isolated test area (cloned configs + repo + staging + state + runs).
    # Defaults to $env:TEMP\osync-e2e-20-<UTC stamp>.
    [string]$LandingRoot,

    # Evidence log path. Defaults to <repo>\.omo\evidence\task-20-ab-one-way-sync.log.
    [string]$EvidencePath,

    # Completion marker written at the very end (polled by the parent).
    [string]$DoneFile,

    # Keep all temp artifacts (default: the landing dir is deleted at the end).
    [switch]$KeepArtifacts,

    # Skip the Node satisfied-path probe and omit Node from the runtime fixture.
    [switch]$SkipNodeProbe,

    # Opt-in: run the full Invoke-Pester tests\ regression under PS 5.1 and pwsh 7.
    [switch]$RunFullRegression
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# ---------------------------------------------------------------------------
# shared script-scope state
# ---------------------------------------------------------------------------
$script:PassCount = 0
$script:FailCount = 0
$script:FindingsCount = 0
$script:EvidenceSeeded = $false
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:Utf8Bom = New-Object System.Text.UTF8Encoding($true)
$script:Repo = ''
$script:RepoRoot = ''
$script:StagingRoot = ''
$script:StateDir = ''
$script:ConfigB = ''
$script:ConfigA = ''
$script:WingetExe = ''
$script:HttpPort = 0
$script:VerdaccioPort = 0
$script:AVerdaccioPort = 0
$script:ExportedAtUtc = ''
$script:BlockRuleName = 'PakageSync-QA20-BlockWingetOut'
$script:ApplyTaskName = 'PakageSync-Apply-QA20'
$script:SmokeTaskName = 'PakageSync-BootstrapSmoke-QA20'
$script:SettingsBackupDir = ''
$script:SettingsBackupIndex = @()
$script:SevenZipInstalledByQa = $false
$script:SevenZipWasPresent = $false
$preQaSevenZip = 'C:\Program Files\7-Zip\7z.exe'
if (Test-Path -LiteralPath $preQaSevenZip -PathType Leaf) {
    try { $script:SevenZipWasPresent = ([string](Get-Item -LiteralPath $preQaSevenZip).VersionInfo.FileVersion).StartsWith('26.06') } catch { }
}
$script:CleanupDone = $false
$script:LandingRoot = ''
$script:EvidencePath = ''
$script:ReportNotesPath = ''
$script:MainFailed = $false
$script:ProdApplyTasksTouched = $false
$script:ProdApplyTaskBackup = @{}
$script:CPakageSnapshotBefore = $null
$script:ReadmeHashBefore = ''

# ---------------------------------------------------------------------------
# evidence + assertion helpers
# ---------------------------------------------------------------------------
function Write-Evidence {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Msg
    )
    if (-not $script:EvidenceSeeded) {
        $dir = Split-Path -Parent $script:EvidencePath
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir -PathType Container)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        # Seed with BOM (PS 5.1 misreads BOM-less UTF-8 as ANSI).
        [System.IO.File]::WriteAllText($script:EvidencePath, '', $script:Utf8Bom)
        $script:EvidenceSeeded = $true
    }
    [System.IO.File]::AppendAllText($script:EvidencePath, $Msg + [Environment]::NewLine, $script:Utf8NoBom)
}

function Assert-E2E {
    param(
        [Parameter(Mandatory = $true)][bool]$Condition,
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Detail = ''
    )
    if ($Condition) {
        $script:PassCount++
        Write-Evidence ("PASS: {0} {1}" -f $Name, $Detail)
    }
    else {
        $script:FailCount++
        Write-Evidence ("FAIL: {0} {1}" -f $Name, $Detail)
    }
}

function Assert-E2EFatal {
    param(
        [Parameter(Mandatory = $true)][bool]$Condition,
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Detail = ''
    )
    Assert-E2E -Condition $Condition -Name $Name -Detail $Detail
    if (-not $Condition) { throw "FATAL: $Name" }
}

# Records an EXPECTED environment finding (e.g. the SYSTEM-context bootstrap
# smoke failure or the SYSTEM-context install hang). Findings are counted
# separately from failures: the spec explicitly makes them non-blocking when
# the conclusion is recorded (evidence + README) and the fallback path passes.
function Assert-E2EFinding {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Detail = ''
    )
    $script:FindingsCount++
    Write-Evidence ("FINDING: {0} {1}" -f $Name, $Detail)
}

# ---------------------------------------------------------------------------
# generic helpers
# ---------------------------------------------------------------------------
function ConvertFrom-E2EJson {
    param([Parameter(Mandatory = $true)][string]$Text)
    # ConvertFrom-Json has NO -Depth parameter (that is ConvertTo-Json only);
    # fixture-size JSON is far below the PS 5.1 JavaScriptSerializer caps.
    return ($Text | ConvertFrom-Json)
}

function Test-PortFree {
    param([Parameter(Mandatory = $true)][int]$Port)
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
    try { $l.Start(); return $true }
    catch { return $false }
    finally { $l.Stop() }
}

function Get-EFreePort {
    param([Parameter(Mandatory = $true)][int]$Start)
    foreach ($p in $Start..($Start + 25)) {
        if (Test-PortFree -Port $p) { return $p }
    }
    return $Start
}

# Runs a native exe with a hard timeout via ProcessStartInfo (PS 5.1-safe
# ExitCode - Start-Process -PassThru ExitCode is always $null under 5.1
# without -Wait, and -Wait cannot combine with redirects in all cases).
function Invoke-NativeCli {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 600000
    )
    $argString = (($Arguments | ForEach-Object {
        if ($_ -match '\s' -and -not ($_.StartsWith('"') -and $_.EndsWith('"'))) {
            '"' + $_ + '"'
        }
        else { $_ }
    }) -join ' ')

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $argString
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    $exited = $proc.WaitForExit($TimeoutMs)
    $exitCode = -1
    $timedOut = $false
    if ($exited) { $exitCode = $proc.ExitCode }
    else {
        $timedOut = $true
        try { $proc.Kill(); $proc.WaitForExit(10000) } catch { }
    }
    $outText = ''; $errText = ''
    try { $outText = $outTask.Result } catch { }
    try { $errText = $errTask.Result } catch { }
    return [pscustomobject]@{ ExitCode = $exitCode; TimedOut = $timedOut; Output = ($outText + $errText) }
}

# Runs winget.exe (the resolved WindowsApps full path) with a hard timeout.
function Invoke-WingetCli {
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 600000
    )
    return (Invoke-NativeCli -FilePath $script:WingetExe -Arguments $Arguments -TimeoutMs $TimeoutMs)
}

# Launches a child process (default: Windows PowerShell 5.1 powershell.exe;
# -ExePath lets callers run pwsh.exe for real). Driver is elevated so the
# child inherits elevation (no RunAs, which allows redirects). Stdout/stderr
# are read asynchronously and the wait has a hard timeout. Returns exit code
# (-1 on timeout).
function Invoke-ChildRun {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $false)][AllowEmptyString()][string]$File = '',
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Args,
        [Parameter(Mandatory = $true)][string]$OutLog,
        [Parameter(Mandatory = $true)][string]$ErrLog,
        [Parameter(Mandatory = $false)][string]$WorkingDirectory = '',
        [Parameter(Mandatory = $false)][string]$ExePath = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'),
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 600000,
        # When set, runs '-Command <command text>' from $Args (joined by space);
        # never combines -File with -Command and never duplicates -NoProfile.
        [switch]$CommandOnly
    )
    $resolvedExe = $ExePath
    if ([string]::IsNullOrWhiteSpace($resolvedExe)) { throw "Invoke-ChildRun '$Name': ExePath is null/empty." }
    if (-not (Test-Path -LiteralPath $resolvedExe -PathType Leaf)) {
        $cmd = Get-Command $resolvedExe -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) { $resolvedExe = $cmd.Source }
    }
    if (-not (Test-Path -LiteralPath $resolvedExe -PathType Leaf)) {
        throw "Invoke-ChildRun '$Name': ExePath '$ExePath' could not be resolved to an executable file."
    }

    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden')
    if ($CommandOnly) {
        $cmdText = ($Args -join ' ').Trim()
        if ([string]::IsNullOrWhiteSpace($cmdText)) { throw "Invoke-ChildRun '$Name': -CommandOnly requires non-empty command text in Args." }
        $argList += '-Command'
        $argList += ('"{0}"' -f ($cmdText -replace '"', '\"'))
    }
    else {
        if ([string]::IsNullOrWhiteSpace($File)) { throw "Invoke-ChildRun '$Name': File is required unless -CommandOnly is used." }
        $argList += '-File'
        $argList += ('"{0}"' -f $File)
        foreach ($a in $Args) { $argList += $a }
    }
    Write-Evidence "  command: $resolvedExe $($argList -join ' ')"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $resolvedExe
    $psi.Arguments = ($argList -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) { $psi.WorkingDirectory = $WorkingDirectory }
    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $exited = $proc.WaitForExit($TimeoutMs)
    $exitCode = -1
    if ($exited) {
        $exitCode = $proc.ExitCode
    }
    else {
        Write-Evidence "  child '$Name' TIMED OUT after $TimeoutMs ms - killing process tree (PID $($proc.Id))"
        try { $null = & taskkill.exe /PID $proc.Id /T /F 2>&1 } catch { }
        try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
        $null = $proc.WaitForExit(10000)
    }
    $outText = ''; $errText = ''
    try { $outText = $outTask.Result } catch { }
    try { $errText = $errTask.Result } catch { }
    if (-not $exited) { $errText = ($errText + "`r`nTIMEOUT: Invoke-ChildRun '$Name' exceeded $TimeoutMs ms").Trim() }
    try { [System.IO.File]::WriteAllText($OutLog, $outText, $script:Utf8NoBom) } catch { }
    try { [System.IO.File]::WriteAllText($ErrLog, $errText, $script:Utf8NoBom) } catch { }
    return [int]$exitCode
}

# Appends the tail of a run log (if present) to the evidence.
function Write-RunLogTail {
    param([Parameter(Mandatory = $true)][string]$Path, [int]$Lines = 40)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    $all = @(Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue)
    if ($all.Count -eq 0) { return }
    $tail = @($all | Select-Object -Last $Lines)
    Write-Evidence "  --- $([System.IO.Path]::GetFileName($Path)) tail (last $($tail.Count) of $($all.Count)) ---"
    foreach ($line in $tail) { Write-Evidence "    $line" }
}

function Format-Integrity {
    param($R)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("integrity.Overall: $($R.Overall)")
    foreach ($e in $R.Categories.GetEnumerator()) {
        $s = $e.Value
        $lines.Add(("  category {0}: {1}" -f $e.Key, $s.Status))
        if ($s.MissingFiles.Count -gt 0) { $lines.Add(("    missing: {0}" -f ($s.MissingFiles -join ', '))) }
        if ($s.CorruptFiles.Count -gt 0) { $lines.Add(("    corrupt: {0}" -f ($s.CorruptFiles -join ', '))) }
    }
    return ($lines -join [Environment]::NewLine)
}

function Get-IndexExportedAtUtc {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $idxPath = Join-Path $RepoRoot 'index.json'
    if (-not (Test-Path -LiteralPath $idxPath -PathType Leaf)) { return $null }
    $idx = ConvertFrom-E2EJson -Text ([System.IO.File]::ReadAllText($idxPath))
    return [string]$idx.exportedAtUtc
}

# ---------------------------------------------------------------------------
# winget settings snapshot / restore (HYGIENE)
# ---------------------------------------------------------------------------
function Get-AdminSettingsFiles {
    # Every admin_settings file under C:\ProgramData\Microsoft\WinGet\<SID>\...
    # (the admin-context path settings\pkg\Microsoft.DesktopAppInstaller\ and
    # the SYSTEM-context path settings\win\defaultState\ - todo-12/13 learnings).
    return @(Get-ChildItem -LiteralPath 'C:\ProgramData\Microsoft\WinGet' -Recurse -Filter 'admin_settings' -File -ErrorAction SilentlyContinue)
}

function Backup-AdminSettings {
    $script:SettingsBackupDir = Join-Path $script:LandingRoot 'backup\winget-settings'
    New-Item -ItemType Directory -Path $script:SettingsBackupDir -Force | Out-Null
    $files = @(Get-AdminSettingsFiles)
    $script:SettingsBackupIndex = @()
    $n = 0
    foreach ($f in $files) {
        $n++
        $dest = Join-Path $script:SettingsBackupDir ("{0}-admin_settings" -f $n)
        Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
        $script:SettingsBackupIndex += [pscustomobject]@{ Original = $f.FullName; Backup = $dest }
        Write-Evidence "winget admin_settings snapshot: $($f.FullName) -> $dest"
    }
    Write-Evidence "winget admin_settings pre-QA count: $($files.Count) (LocalManifestFiles admin-context enabled=$($files.Count -gt 0))"
}

function Restore-AdminSettings {
    # Delete every current admin_settings file, then restore the pre-QA ones
    # byte-identical (a file that did not exist before stays deleted). Errors
    # are recorded and fail the verification instead of being swallowed.
    $errMsgs = New-Object System.Collections.Generic.List[string]
    $current = @(Get-AdminSettingsFiles)
    foreach ($f in $current) {
        try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop }
        catch { $errMsgs.Add("delete '$($f.FullName)' failed: $($_.Exception.Message)"); Write-Evidence "admin_settings delete error: $($_.Exception.Message)" }
    }
    foreach ($entry in $script:SettingsBackupIndex) {
        try {
            $dir = Split-Path -Parent $entry.Original
            if (-not (Test-Path -LiteralPath $dir -PathType Container)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Copy-Item -LiteralPath $entry.Backup -Destination $entry.Original -Force -ErrorAction Stop
        }
        catch { $errMsgs.Add("restore '$($entry.Original)' failed: $($_.Exception.Message)"); Write-Evidence "admin_settings restore error: $($_.Exception.Message)" }
    }
    $after = @(Get-AdminSettingsFiles)
    $expectedPaths = @($script:SettingsBackupIndex | ForEach-Object { $_.Original } | Sort-Object -Unique)
    $actualPaths = @($after | ForEach-Object { $_.FullName } | Sort-Object -Unique)
    $pathsMatch = ($expectedPaths.Count -eq $actualPaths.Count)
    if ($pathsMatch) {
        for ($i = 0; $i -lt $expectedPaths.Count; $i++) {
            if (-not [string]::Equals($expectedPaths[$i], $actualPaths[$i], [StringComparison]::OrdinalIgnoreCase)) { $pathsMatch = $false; break }
        }
    }
    $hashesOk = $true
    foreach ($entry in $script:SettingsBackupIndex) {
        try {
            if (-not (Test-Path -LiteralPath $entry.Original -PathType Leaf)) { $hashesOk = $false; break }
            $origHash = (Get-FileHash -LiteralPath $entry.Original -Algorithm SHA256 -ErrorAction Stop).Hash
            $bakHash = (Get-FileHash -LiteralPath $entry.Backup -Algorithm SHA256 -ErrorAction Stop).Hash
            if ($origHash -ne $bakHash) { $hashesOk = $false; break }
        }
        catch { $hashesOk = $false; $errMsgs.Add("hash check failed: $($_.Exception.Message)"); break }
    }
    $restored = ($pathsMatch -and $hashesOk -and $errMsgs.Count -eq 0)
    Assert-E2E $restored 'winget admin_settings restored to pre-QA state (path set + per-file SHA256)' "(before=$($script:SettingsBackupIndex.Count) after=$($after.Count) pathsMatch=$pathsMatch hashesOk=$hashesOk errors=$($errMsgs.Count))"
}

# ---------------------------------------------------------------------------
# scheduled task helpers (SYSTEM context)
# ---------------------------------------------------------------------------
function Register-QaTask {
    param(
        [Parameter(Mandatory = $true)][string]$TaskName,
        [Parameter(Mandatory = $true)][string]$WrapperPath,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory,
        # NOTE: the parameter is named TaskPrincipal (NOT Principal) - a
        # $Principal parameter + a $principal local assignment collide
        # case-insensitively and the [ValidateSet] attribute on the parameter
        # then breaks the New-ScheduledTaskPrincipal assignment with a
        # ValidationMetadataException (observed in QA).
        [Parameter(Mandatory = $false)][ValidateSet('SYSTEM', 'User')][string]$TaskPrincipal = 'User'
    )
    try {
        if (-not (Test-Path -LiteralPath $WorkingDirectory -PathType Container)) {
            New-Item -ItemType Directory -Path $WorkingDirectory -Force | Out-Null
        }
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -WorkingDirectory $WorkingDirectory -Argument ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $WrapperPath)
        if ($TaskPrincipal -eq 'SYSTEM') {
            $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        }
        else {
            $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Highest
        }
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew
        # Single registration attempt (no blind re-register masking a first failure),
        # then condition-poll (500 ms, 15 s deadline) until the task is Ready.
        Register-ScheduledTask -TaskName $TaskName -Action $action -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
        $readyDeadline = (Get-Date).AddSeconds(15)
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        while ((Get-Date) -lt $readyDeadline -and ($null -eq $task -or $task.State -ne 'Ready')) {
            Start-Sleep -Milliseconds 500
            $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        }
        if ($null -eq $task -or $task.State -ne 'Ready') {
            throw "Register-QaTask: '$TaskName' did not reach Ready state within 15 s (state=$($task.State))."
        }
        Write-Evidence "registered '$TaskName': State=$($task.State) Principal=$($task.Principal.UserId)/$($task.Principal.LogonType)/$($task.Principal.RunLevel)"
        Write-Evidence "  Action: $($task.Actions[0].Execute) $($task.Actions[0].Arguments)"
        return $task
    }
    catch {
        Write-Evidence "Register-QaTask '$TaskName' FAILED at: $($_.InvocationInfo.PositionMessage)"
        Write-Evidence "Register-QaTask '$TaskName' exception: $($_.Exception.Message)"
        throw
    }
}

function Run-QaTaskAndWait {
    # Waits until the task started AND finished within the deadline. When
    # -ExpectedResultPath is given, any stale result from a previous round is
    # deleted BEFORE starting and a freshly regenerated file is required.
    # On timeout stops the task and returns TimedOut=$true with LastTaskResult=$null.
    param(
        [Parameter(Mandatory = $true)][string]$TaskName,
        [Parameter(Mandatory = $false)][int]$TimeoutMinutes = 20,
        [Parameter(Mandatory = $false)][string]$ExpectedResultPath = ''
    )
    $useResultFile = -not [string]::IsNullOrWhiteSpace($ExpectedResultPath)
    if ($useResultFile) {
        if (-not $ExpectedResultPath.StartsWith($script:LandingRoot, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Run-QaTaskAndWait: ExpectedResultPath '$ExpectedResultPath' is outside test LandingRoot '$script:LandingRoot'."
        }
        if (Test-Path -LiteralPath $ExpectedResultPath -PathType Leaf) {
            Remove-Item -LiteralPath $ExpectedResultPath -Force -ErrorAction Stop
        }
    }
    $preInfo = Get-ScheduledTaskInfo -TaskName $TaskName
    $startUtc = [datetime]::UtcNow
    Start-ScheduledTask -TaskName $TaskName
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $taskResult = $null
    $info = $null
    $timedOut = $true
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 5
        $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -eq $info) { continue }
        $started = ($info.LastRunTime -gt $preInfo.LastRunTime)
        $finished = ($info.LastTaskResult -notin @(267008, 267009))
        if ($started -and $finished) {
            $taskResult = $info.LastTaskResult
            $timedOut = $false
            break
        }
    }
    if ($null -ne $info) {
        Write-Evidence "task '$TaskName' LastRunTime=$($info.LastRunTime.ToString('o')) LastTaskResult=$taskResult timedOut=$timedOut"
    }
    else {
        Write-Evidence "task '$TaskName' info never became available; LastTaskResult=$taskResult timedOut=$timedOut"
    }
    if ($timedOut) {
        try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue } catch { }
        try { $null = & schtasks.exe /End /TN $TaskName 2>&1 } catch { }
        Stop-QaTaskProcesses
        return [pscustomobject]@{ LastTaskResult = $null; TimedOut = $true; ResultFresh = $false }
    }
    $fresh = $true
    if ($useResultFile) {
        $fresh = $false
        if (Test-Path -LiteralPath $ExpectedResultPath -PathType Leaf) {
            $lw = (Get-Item -LiteralPath $ExpectedResultPath).LastWriteTimeUtc
            $fresh = ($lw -ge $startUtc.AddSeconds(-5))
        }
        if (-not $fresh) { Write-Evidence "task '$TaskName' finished WITHOUT freshly writing '$ExpectedResultPath' (stale/missing result rejected)" }
    }
    return [pscustomobject]@{ LastTaskResult = $taskResult; TimedOut = $false; ResultFresh = $fresh }
}

function Unregister-QaTask {
    param([Parameter(Mandatory = $true)][string]$TaskName)
    if ($TaskName -in @('PakageSync-Apply-Packages', 'PakageSync-Apply-Dotfiles', 'PakageSync-Export')) {
        throw "Unregister-QaTask: protected production task '$TaskName' must only be restored via Restore-ProductionApplyTasks."
    }
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
        Write-Evidence "unregistered '$TaskName'"
    }
}

function Save-ProductionApplyTaskBackup {
    param([Parameter(Mandatory = $true)][string]$BackupDir)
    New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
    $script:ProdApplyTaskBackup = @{}
    foreach ($name in @('PakageSync-Apply-Packages', 'PakageSync-Apply-Dotfiles')) {
        if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
            $xml = Export-ScheduledTask -TaskName $name -ErrorAction Stop
            $script:ProdApplyTaskBackup[$name] = $xml
            [System.IO.File]::WriteAllText((Join-Path $BackupDir ($name + '.xml')), $xml, $script:Utf8Bom)
        }
        else {
            $script:ProdApplyTaskBackup[$name] = $null
        }
    }
    $presentCount = @($script:ProdApplyTaskBackup.Values | Where-Object { -not [string]::IsNullOrEmpty($_) }).Count
    Write-Evidence "production apply task XML backup saved under $BackupDir ($presentCount existed before QA)"
}

function Restore-ProductionApplyTasks {
    # Only touches the two production apply task names when THIS run actually
    # invoked Register-SyncTasks (ProdApplyTasksTouched). Unregisters the QA
    # registration and restores the pre-run XML (or absence). Idempotent.
    if (-not $script:ProdApplyTasksTouched) {
        Write-Evidence "production apply tasks were not touched by this run - leaving them untouched"
        return
    }
    $ok = $true
    foreach ($name in @('PakageSync-Apply-Packages', 'PakageSync-Apply-Dotfiles')) {
        try {
            if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
                Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction Stop
            }
            $origXml = $script:ProdApplyTaskBackup[$name]
            $wantPresent = (-not [string]::IsNullOrEmpty($origXml))
            if ($wantPresent) {
                Register-ScheduledTask -TaskName $name -Xml $origXml -Force -ErrorAction Stop | Out-Null
            }
            $after = (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue)
            if (($null -ne $after) -ne $wantPresent) { $ok = $false }
        }
        catch {
            $ok = $false
            Write-Evidence "restore of production task '$name' failed: $($_.Exception.Message)"
        }
    }
    Assert-E2E $ok 'production apply tasks restored from pre-QA XML (or absent if originally absent)'
    if ($ok) { $script:ProdApplyTasksTouched = $false }
}

function Stop-QaTaskProcesses {
    # Kills any leftover QA task wrapper/entry processes. A hung SYSTEM apply
    # leaves its HTTP server's HTTP.sys prefix registration behind, which
    # blocks the next apply on the same port (observed in QA).
    $landingFilter = [WildcardPattern]::Escape($script:LandingRoot)
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object {
            ($_.CommandLine -like '*osync-e2e-20*' -or $_.CommandLine -like "*$landingFilter*") -and (
                $_.CommandLine -like '*sys-apply*' -or
                $_.CommandLine -like '*bootstrap-smoke*' -or
                $_.CommandLine -like '*invoke-entry-isolated*' -or
                $_.CommandLine -like '*Invoke-OfflineApply*' -or
                $_.CommandLine -like '*Install-OfflineBootstrap*')
        })
    foreach ($p in $procs) {
        Write-Evidence "killing leftover QA task process PID=$($p.ProcessId): $($p.CommandLine)"
        $null = & taskkill.exe /PID $p.ProcessId /T /F 2>&1
    }
}

function Wait-PortFree {
    param(
        [Parameter(Mandatory = $true)][int]$Port,
        [Parameter(Mandatory = $false)][int]$TimeoutSeconds = 90
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline -and -not (Test-PortFree -Port $Port)) { Start-Sleep -Seconds 2 }
    return (Test-PortFree -Port $Port)
}

# ---------------------------------------------------------------------------
# firewall rule helpers (offline simulation)
# ---------------------------------------------------------------------------
function New-WingetBlockRule {
    # Outbound BLOCK for winget.exe only. Loopback is exempt from Windows
    # Firewall filtering by design, so the local HTTP installer source
    # (127.0.0.1:<httpPort>) stays reachable while all real outbound traffic
    # of winget.exe is dropped.
    New-NetFirewallRule -DisplayName $script:BlockRuleName -Direction Outbound -Action Block -Program $script:WingetExe -Profile Any -ErrorAction Stop | Out-Null
    Write-Evidence "firewall BLOCK rule created: '$script:BlockRuleName' -> Program=$script:WingetExe (loopback exempt)"
}

function Remove-WingetBlockRule {
    if (Get-NetFirewallRule -DisplayName $script:BlockRuleName -ErrorAction SilentlyContinue) {
        Remove-NetFirewallRule -DisplayName $script:BlockRuleName -ErrorAction Stop
        Write-Evidence "firewall BLOCK rule deleted: '$script:BlockRuleName'"
    }
}

# ---------------------------------------------------------------------------
# 7zip fixture helpers
# ---------------------------------------------------------------------------
function Get-7Zip2606Installed {
    # Evidence: install dir (machine-scope 26.06 lands at C:\Program Files\7-Zip
    # with 7z.exe FileVersion 26.06). The winget list output is RECORDED only:
    # its columns are localized and the 'available' column shows 26.06 even
    # when only 19.00 is installed, so it cannot be asserted reliably.
    $dirOk = $false
    $sevenZipExe = 'C:\Program Files\7-Zip\7z.exe'
    if (Test-Path -LiteralPath $sevenZipExe -PathType Leaf) {
        try {
            $v = (Get-Item -LiteralPath $sevenZipExe).VersionInfo.FileVersion
            if ($null -ne $v -and ([string]$v).StartsWith('26.06')) { $dirOk = $true }
        }
        catch { }
    }
    $list = Invoke-WingetCli -Arguments @('list', '--id', '7zip.7zip', '-e')
    return [pscustomobject]@{ DirOk = $dirOk; ListOutput = $list.Output }
}

function Uninstall-7Zip2606 {
    $r = Invoke-WingetCli -Arguments @('uninstall', '--id', '7zip.7zip', '-e', '--version', '26.06', '--accept-source-agreements', '--disable-interactivity') -TimeoutMs 300000
    Write-Evidence "uninstall 7zip 26.06: exit=$($r.ExitCode) timedOut=$($r.TimedOut)"
    Write-Evidence ($r.Output.Trim())
    return ($r.ExitCode -eq 0 -and -not $r.TimedOut)
}

function Get-ToolLandingSnapshot {
    # Read-only snapshot of a directory (existence, top-level count, recursive
    # file count and newest file LastWriteTimeUtc ticks). Used to prove
    # C:\PakageSync (and .new/.old) were never modified by this E2E.
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        return [pscustomobject]@{ Path = $Path; Exists = $false; TopCount = 0; FileCount = 0; MaxWriteTicksUtc = [long]0 }
    }
    $top = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue)
    $files = @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue)
    $maxTicks = [long]0
    foreach ($f in $files) { if ($f.LastWriteTimeUtc.Ticks -gt $maxTicks) { $maxTicks = $f.LastWriteTimeUtc.Ticks } }
    return [pscustomobject]@{ Path = $Path; Exists = $true; TopCount = $top.Count; FileCount = $files.Count; MaxWriteTicksUtc = $maxTicks }
}

function Get-CPakageFamilySnapshot {
    return @(foreach ($p in @('C:\PakageSync', 'C:\PakageSync.new', 'C:\PakageSync.old')) { Get-ToolLandingSnapshot -Path $p })
}

function Write-E2EDoneFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][int]$ExitCode
    )
    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $tmp = $Path + '.tmp.' + $PID
    [System.IO.File]::WriteAllText($tmp, ("EXIT={0}`r`n" -f $ExitCode), $script:Utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

# ---------------------------------------------------------------------------
# QA limitation notes -> evidence report file (NEVER repo README.md)
# ---------------------------------------------------------------------------
function Add-E2ELimitationNote {
    param([Parameter(Mandatory = $true)][string]$Text)
    $notesPath = $script:ReportNotesPath
    if ([string]::IsNullOrWhiteSpace($notesPath)) { $notesPath = Join-Path $script:LandingRoot 'qa-limitations.md' }
    $dir = Split-Path -Parent $notesPath
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $marker = ($Text -split '[:：]', 2)[0]
    $nl = [Environment]::NewLine
    $existing = if (Test-Path -LiteralPath $notesPath -PathType Leaf) { [System.IO.File]::ReadAllText($notesPath) } else { "# QA limitation notes (todo 20)$nl$nl" }
    if ($existing.Contains($marker)) {
        Write-Evidence "QA limitation note already recorded in $notesPath ($marker)"
        return
    }
    [System.IO.File]::WriteAllText($notesPath, ($existing.TrimEnd() + $nl + $nl + "- " + $Text + $nl), $script:Utf8Bom)
    Write-Evidence "QA limitation note appended to $notesPath (repo README.md NOT modified): $Text"
}

# ---------------------------------------------------------------------------
# main flow
# ---------------------------------------------------------------------------

# --- detect repo root: <repo>\tests\e2e\<this> -> <repo> ---
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

# --- self-elevation ---
$isAdmin = (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    $argStr = ''
    foreach ($k in $PSBoundParameters.Keys) {
        $v = $PSBoundParameters[$k]
        if ($v -is [switch]) { if ($v) { $argStr += " -$k" } }
        else { $argStr += " -$k `"$($v -replace '"', '\"')`"" }
    }
    $relaunch = Start-Process -FilePath 'powershell.exe' `
        -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" {1}' -f $MyInvocation.MyCommand.Path, $argStr) `
        -Verb RunAs -Wait -PassThru
    exit [int]$relaunch.ExitCode
}

# --- defaults ---
if ([string]::IsNullOrWhiteSpace($LandingRoot)) {
    $LandingRoot = Join-Path $env:TEMP ("osync-e2e-20-" + [datetime]::UtcNow.ToString('yyyyMMddTHHmmss'))
}
if ([string]::IsNullOrWhiteSpace($EvidencePath)) {
    $EvidencePath = Join-Path $repo '.omo\evidence\task-20-ab-one-way-sync.log'
}
if ([string]::IsNullOrWhiteSpace($DoneFile)) {
    $DoneFile = Join-Path $env:TEMP 'osync-e2e-20.done'
}

$script:Repo = $repo
$script:LandingRoot = $LandingRoot
$script:EvidencePath = $EvidencePath
$script:RepoRoot = Join-Path $LandingRoot 'repo'
$script:StagingRoot = Join-Path $LandingRoot 'staging'
$script:StateDir = Join-Path $LandingRoot 'state'
$script:ConfigB = Join-Path $LandingRoot 'config\packagesync.json'
$script:ConfigA = Join-Path $LandingRoot 'config\export-a.json'
$script:ReportNotesPath = Join-Path $LandingRoot 'qa-limitations.md'
$runsDir = Join-Path $LandingRoot 'runs'
$wrapperDir = Join-Path $LandingRoot 'wrapper'
$toolLandingAdmin = Join-Path $LandingRoot 'tool-landing-admin'
$toolLandingSmoke = Join-Path $LandingRoot 'tool-landing-smoke'

# Remove any stale completion marker / prior default evidence before running.
if (Test-Path -LiteralPath $DoneFile -PathType Leaf) {
    Remove-Item -LiteralPath $DoneFile -Force -ErrorAction Stop
}
if (-not [string]::IsNullOrWhiteSpace($EvidencePath) -and (Test-Path -LiteralPath $EvidencePath -PathType Leaf)) {
    Remove-Item -LiteralPath $EvidencePath -Force -ErrorAction Stop
}

try {
    Write-Evidence "===== todo 20 E2E bootstrap+winget start: $([datetime]::UtcNow.ToString('o')) ====="
    Write-Evidence "repo root (module source): $repo"
    Write-Evidence "landing root: $LandingRoot"
    Write-Evidence "evidence: $EvidencePath"
    Write-Evidence "elevated: $isAdmin"
    Write-Evidence "D:\OfflineRepo exists (must stay untouched): $(Test-Path -LiteralPath 'D:\OfflineRepo')"
    $prodTaskPresent = $null -ne (Get-ScheduledTask -TaskName 'PakageSync-Export' -ErrorAction SilentlyContinue)
    Write-Evidence "production task 'PakageSync-Export' exists (must stay untriggered): $prodTaskPresent"

    # Pre-run read-only baselines: C:\PakageSync family + repo README.md hash.
    $script:CPakageSnapshotBefore = Get-CPakageFamilySnapshot
    $readmePath = Join-Path $repo 'README.md'
    $script:ReadmeHashBefore = if (Test-Path -LiteralPath $readmePath -PathType Leaf) { (Get-FileHash -LiteralPath $readmePath -Algorithm SHA256 -ErrorAction Stop).Hash } else { '<absent>' }
    foreach ($s in $script:CPakageSnapshotBefore) {
        Write-Evidence "pre-QA $($s.Path) snapshot: Exists=$($s.Exists) TopCount=$($s.TopCount) FileCount=$($s.FileCount) MaxWriteTicksUtc=$($s.MaxWriteTicksUtc)"
    }

    # --- dirs ---
    foreach ($d in @('config', 'repo', 'staging', 'state', 'runs', 'wrapper', 'backup')) {
        New-Item -ItemType Directory -Path (Join-Path $LandingRoot $d) -Force | Out-Null
    }

    # --- normalize to LONG path form (8.3 short-form gotcha, todo-18) ---
    $script:LandingRoot = (Get-Item -LiteralPath $script:LandingRoot).FullName
    $script:RepoRoot = (Get-Item -LiteralPath $script:RepoRoot).FullName
    $script:StagingRoot = (Get-Item -LiteralPath $script:StagingRoot).FullName
    $script:StateDir = (Get-Item -LiteralPath $script:StateDir).FullName
    $script:ConfigB = Join-Path $script:LandingRoot 'config\packagesync.json'
    $script:ConfigA = Join-Path $script:LandingRoot 'config\export-a.json'
    $script:ReportNotesPath = Join-Path $script:LandingRoot 'qa-limitations.md'
    $runsDir = Join-Path $script:LandingRoot 'runs'
    $wrapperDir = Join-Path $script:LandingRoot 'wrapper'
    $toolLandingAdmin = Join-Path $script:LandingRoot 'tool-landing-admin'
    $toolLandingSmoke = Join-Path $script:LandingRoot 'tool-landing-smoke'
    Assert-E2EFatal ($toolLandingAdmin.StartsWith($script:LandingRoot, [StringComparison]::OrdinalIgnoreCase) -and $toolLandingSmoke.StartsWith($script:LandingRoot, [StringComparison]::OrdinalIgnoreCase)) 'isolated ToolLandingRoot dirs live under LandingRoot'
    Write-Evidence "normalized landing root: $script:LandingRoot"

    # --- winget.exe resolution (elevated glob) ---
    $wingetCandidates = @(Get-ChildItem -LiteralPath 'C:\Program Files\WindowsApps' -Filter 'Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe' -ErrorAction SilentlyContinue)
    if ($wingetCandidates.Count -eq 0) {
        $wingetCandidates = @(Get-Item -Path 'C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe' -ErrorAction SilentlyContinue)
    }
    Assert-E2EFatal ($wingetCandidates.Count -gt 0) 'winget.exe resolvable (elevated glob)'
    $script:WingetExe = ($wingetCandidates | Sort-Object Name -Descending | Select-Object -First 1).FullName
    Write-Evidence "winget.exe: $script:WingetExe"
    $wgVer = Invoke-WingetCli -Arguments @('--version')
    Write-Evidence "winget version: $($wgVer.Output.Trim()) (exit $($wgVer.ExitCode))"

    # --- ports: NON-8788 httpPort (parallel todo-23 squats 8788), non-4873
    # verdaccioPort (todo-21 uses non-4873) ---
    $script:HttpPort = Get-EFreePort -Start 8791
    $script:VerdaccioPort = Get-EFreePort -Start 4899
    $script:AVerdaccioPort = Get-EFreePort -Start 4901
    Write-Evidence "QA ports: httpPort=$script:HttpPort verdaccioPort=$script:VerdaccioPort npm.aVerdaccioPort=$script:AVerdaccioPort"

    # --- clone + retarget the configs (never edits the real configs) ---
    $srcConfigA = Join-Path $repo 'config\packagesync.json'
    $cfgA = Get-Content -LiteralPath $srcConfigA -Raw -Encoding UTF8 | ConvertFrom-Json
    $cfgA.repoRoot = $script:RepoRoot
    $cfgA.stagingRoot = $script:StagingRoot
    $cfgA.stateDir = Join-Path $script:LandingRoot 'state-a'
    $cfgA.httpPort = $script:HttpPort
    $cfgA.verdaccioPort = $script:VerdaccioPort
    $cfgA.npm.aVerdaccioPort = $script:AVerdaccioPort
    $cfgA.categories.winget = $true
    $cfgA.categories.pip = $false
    $cfgA.categories.npm = $false
    $cfgA.categories.dotfiles = $false
    [System.IO.File]::WriteAllText($script:ConfigA, ($cfgA | ConvertTo-Json -Depth 10), $script:Utf8Bom)

    $srcConfigB = Join-Path $repo 'config\packagesync.b.json'
    $cfgB = Get-Content -LiteralPath $srcConfigB -Raw -Encoding UTF8 | ConvertFrom-Json
    $cfgB.repoRoot = $script:RepoRoot
    $cfgB.stagingRoot = $script:StagingRoot
    $cfgB.stateDir = $script:StateDir
    $cfgB.httpPort = $script:HttpPort
    $cfgB.verdaccioPort = $script:VerdaccioPort
    $cfgB.npm.aVerdaccioPort = $script:AVerdaccioPort
    $cfgB.categories.winget = $true
    $cfgB.categories.pip = $false
    $cfgB.categories.npm = $false
    $cfgB.categories.dotfiles = $false
    [System.IO.File]::WriteAllText($script:ConfigB, ($cfgB | ConvertTo-Json -Depth 10), $script:Utf8Bom)
    Write-Evidence "cloned configs: A=$script:ConfigA B=$script:ConfigB"

    # --- import the module for integrity/config checks (read-only) ---
    Import-Module (Join-Path $repo 'src\OfflineSync.psd1') -Force

    # --- config guards ---
    $cA = Get-OSyncConfig -Path $script:ConfigA
    $cB = Get-OSyncConfig -Path $script:ConfigB
    Assert-E2EFatal ($cA.role -eq 'A') 'cloned export config role is A' "(got '$($cA.role)')"
    Assert-E2EFatal ($cB.role -eq 'B') 'cloned B config role is B' "(got '$($cB.role)')"
    Assert-E2EFatal ($cA.repoRoot -ne 'D:\OfflineRepo') 'cloned config NEVER points at D:\OfflineRepo'
    Assert-E2EFatal ($cA.repoRoot.StartsWith($script:LandingRoot, [StringComparison]::OrdinalIgnoreCase)) 'cloned config repoRoot lives under the landing dir' "($($cA.repoRoot))"
    Assert-E2EFatal ($cB.repoRoot.StartsWith($script:LandingRoot, [StringComparison]::OrdinalIgnoreCase)) 'cloned B config repoRoot lives under the landing dir' "($($cB.repoRoot))"

    # --- place the fixture manifests inside the test TOOL root ---
    # config.paths.* are tool-root-relative INPUT manifests (pathfix): they
    # resolve against <LandingRoot> where the cloned configs live.
    Copy-Item -LiteralPath (Join-Path $repo 'manifests') -Destination (Join-Path $script:LandingRoot 'manifests') -Recurse -Force
    $fixtureWinget = @('# Minimal isolated E2E install and delta probe; production manifests are not modified.', '7zip.7zip@26.06')
    $fixtureWingetPath = Join-Path $script:LandingRoot 'manifests\winget-packages.txt'
    [System.IO.File]::WriteAllText($fixtureWingetPath, (($fixtureWinget -join "`r`n") + "`r`n"), $script:Utf8NoBom)
    Write-Evidence "small package fixture: winget-packages.txt = $($fixtureWinget -join ' | ')"
    Assert-E2EFatal (Test-Path -LiteralPath $fixtureWingetPath -PathType Leaf) 'fixture winget whitelist staged under the test tool root'

    # Fixture runtime-winget.txt: pinned Python/Node lines - already installed
    # on A, taking the satisfied/idempotent path. ENVIRONMENT FACT: A tracks
    # Node under the CURRENT channel Id OpenJS.NodeJS (26.7.0), NOT
    # OpenJS.NodeJS.LTS (24.19.0 - the config default pin targets the LTS
    # channel and is NOT install-satisfied on A). The fixture therefore pins
    # OpenJS.NodeJS@26.7.0 so the satisfied path is real (same semantics as
    # the Python pin which matches the config default).
    $fixtureRuntime = @(
        '# Runtime bootstrap winget entries - consumed by the B-side bootstrap (todo 10/12).',
        '# QA fixture (todo 20): pinned to the versions INSTALLED on A so the bootstrap',
        '# takes the satisfied/idempotent path. NOTE: A tracks Node under the CURRENT',
        '# channel Id OpenJS.NodeJS (26.7.0), not OpenJS.NodeJS.LTS (24.19.0) - the',
        '# config default pin targets the LTS channel and is NOT install-satisfied on A.',
        'Python.Python.3.12@3.12.10'
    )
    if (-not $SkipNodeProbe) { $fixtureRuntime += 'OpenJS.NodeJS@26.7.0' }
    [System.IO.File]::WriteAllText((Join-Path $script:LandingRoot 'manifests\runtime-winget.txt'), (($fixtureRuntime -join "`n") + "`n"), $script:Utf8NoBom)
    Write-Evidence "fixture runtime-winget.txt written (SkipNodeProbe=$SkipNodeProbe): $($fixtureRuntime -join ' | ')"

    # --- snapshot A's winget settings (HYGIENE: restore at the end) ---
    Backup-AdminSettings

    # =====================================================================
    # PROBE: Node same-version --manifest install (satisfied path de-risk)
    # =====================================================================
    if (-not $SkipNodeProbe) {
    Write-Evidence ""
    Write-Evidence "=== PROBE: OpenJS.NodeJS@26.7.0 same-version --manifest install (satisfied path) ==="
    $probeDir = Join-Path $script:LandingRoot 'probe-node'
    New-Item -ItemType Directory -Path $probeDir -Force | Out-Null
    $dl = Invoke-WingetCli -Arguments @('download', '--id', 'OpenJS.NodeJS', '-e', '-v', '26.7.0', '--scope', 'machine', '--architecture', 'x64', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity', '--download-directory', ('"{0}"' -f $probeDir)) -TimeoutMs 600000
    Write-Evidence "probe download: exit=$($dl.ExitCode) timedOut=$($dl.TimedOut)"
    Write-Evidence ($dl.Output.Trim())
    Assert-E2EFatal ($dl.ExitCode -eq 0 -and -not $dl.TimedOut) 'probe: winget download OpenJS.NodeJS@26.7.0 OK'
    $probeYamls = @(Get-ChildItem -LiteralPath $probeDir -Recurse -Filter '*.yaml' -File -ErrorAction SilentlyContinue)
    Assert-E2EFatal ($probeYamls.Count -gt 0) 'probe: Node manifest YAML downloaded'
    $probeStaging = Join-Path $script:LandingRoot 'probe-node-staging'
    New-Item -ItemType Directory -Path $probeStaging -Force | Out-Null
    foreach ($y in $probeYamls) { Copy-Item -LiteralPath $y.FullName -Destination (Join-Path $probeStaging $y.Name) -Force }
    $probeInstall = Invoke-WingetCli -Arguments @('install', '--manifest', ('"{0}"' -f $probeStaging), '--scope', 'machine', '--architecture', 'x64', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity') -TimeoutMs 600000
    Write-Evidence "probe install --manifest: exit=$($probeInstall.ExitCode) timedOut=$($probeInstall.TimedOut)"
    Write-Evidence ($probeInstall.Output.Trim())
    $nodeStillOk = Invoke-WingetCli -Arguments @('list', '--id', 'OpenJS.NodeJS', '-e')
    Write-Evidence "probe post-state winget list OpenJS.NodeJS: $($nodeStillOk.Output.Trim())"
    if ($probeInstall.ExitCode -eq 0 -and -not $probeInstall.TimedOut) {
        Assert-E2E $true 'probe: Node same-version --manifest install exit 0 (satisfied path verified)' "(exit $($probeInstall.ExitCode))"
    }
    else {
        # Environment divergence: the Node line cannot take the satisfied path.
        # Drop it from the fixture (Python stays) and record the finding.
        Assert-E2E $false 'probe: Node same-version --manifest install exit 0' "(exit $($probeInstall.ExitCode)) - Node line dropped from the fixture, recorded"
        $fixtureRuntime = @(
            '# Runtime bootstrap winget entries - consumed by the B-side bootstrap (todo 10/12).',
            '# QA fixture (todo 20): Python pinned to the installed version (satisfied path).',
            '# Node line DROPPED: OpenJS.NodeJS@26.7.0 same-version --manifest install returned',
            "# exit $($probeInstall.ExitCode) - the satisfied path could not be verified on A.",
            'Python.Python.3.12@3.12.10'
        )
        [System.IO.File]::WriteAllText((Join-Path $script:LandingRoot 'manifests\runtime-winget.txt'), (($fixtureRuntime -join "`n") + "`n"), $script:Utf8NoBom)
        Write-Evidence "fixture runtime-winget.txt rewritten WITHOUT the Node line"
    }
    }
    else {
        Write-Evidence "SKIP: Node download/install probe and Node runtime fixture (-SkipNodeProbe)"
    }

    # =====================================================================
    # FIXTURE EXPORT: real Export-OfflineRepo (winget + runtime only)
    # =====================================================================
    Write-Evidence ""
    Write-Evidence "=== FIXTURE EXPORT: Export-OfflineRepo -Category winget,runtime (elevated child, cloned config) ==="
    # NPM_CONFIG_REGISTRY override = documented todo-11 workaround (the user
    # npmrc points at the operator's no-uplink Verdaccio; the runtime export's
    # portable-verdaccio npm install needs the real registry).
    $env:NPM_CONFIG_REGISTRY = 'https://registry.npmjs.org/'
    $exportOut = Join-Path $runsDir 'export.out.log'
    $exportErr = Join-Path $runsDir 'export.err.log'
    # Single export run: first failure fails the E2E immediately (no until-pass retry).
    $t0 = Get-Date
    $codeExport = Invoke-ChildRun -Name export -File (Join-Path $repo 'src\Export-OfflineRepo.ps1') `
        -Args @('-ConfigPath', ('"{0}"' -f $script:ConfigA), '-Category', 'winget') `
        -OutLog $exportOut -ErrLog $exportErr -TimeoutMs 3600000
    if ($codeExport -ne 0) {
        Write-Evidence "export run exit code (non-zero, no retry): $codeExport"
        Write-RunLogTail -Path $exportOut
        Write-RunLogTail -Path $exportErr
        $genDir = Get-ChildItem -LiteralPath $script:StagingRoot -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d{8}T\d{6}Z$' } | Sort-Object Name -Descending | Select-Object -First 1
        if ($null -ne $genDir) {
            $rp = Join-Path $genDir.FullName 'export-report.json'
            if (Test-Path -LiteralPath $rp -PathType Leaf) {
                Write-Evidence "--- export-report.json (failed run) ---"
                Write-Evidence ([System.IO.File]::ReadAllText($rp))
            }
        }
        $logDir = Join-Path $script:RepoRoot 'logs'
        if (Test-Path -LiteralPath $logDir -PathType Container) {
            $jsonl = Get-ChildItem -LiteralPath $logDir -Filter '*.jsonl' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ($null -ne $jsonl) {
                Write-Evidence "--- export JSONL log tail: $($jsonl.Name) ---"
                $all = @(Get-Content -LiteralPath $jsonl.FullName -ErrorAction SilentlyContinue)
                foreach ($line in @($all | Select-Object -Last 25)) { Write-Evidence "    $line" }
            }
        }
    }
    $el = (Get-Date) - $t0
    Write-Evidence "export final exit code: $codeExport (elapsed $([int]$el.TotalMinutes) min $($el.Seconds) s)"
    Write-RunLogTail -Path $exportOut
    Write-RunLogTail -Path $exportErr
    Assert-E2EFatal ($codeExport -eq 0) 'fixture export exits 0' "(got $codeExport)"

    $integrity = Test-OSyncRepoIntegrity -RepoRoot $script:RepoRoot
    Write-Evidence "--- fixture repo integrity ---"
    Write-Evidence (Format-Integrity -R $integrity)
    Assert-E2EFatal ($integrity.Overall -eq 'OK') 'fixture repo integrity Overall = OK' "(got '$($integrity.Overall)')"
    $allCatOk = $true
    foreach ($e in $integrity.Categories.GetEnumerator()) { if ($e.Value.Status -ne 'OK') { $allCatOk = $false } }
    Assert-E2EFatal $allCatOk 'fixture repo all categories OK'
    $script:ExportedAtUtc = Get-IndexExportedAtUtc -RepoRoot $script:RepoRoot
    Assert-E2EFatal ($script:ExportedAtUtc -match '^\d{8}T\d{6}Z$') 'fixture index exportedAtUtc format' "(got '$script:ExportedAtUtc')"
    Write-Evidence "fixture index exportedAtUtc: $script:ExportedAtUtc"

    # fixture content assertions: 7zip probe + runtime entries present
    $pkg7z = Join-Path $script:RepoRoot 'winget\7zip.7zip'
    $pkgPy = Join-Path $script:RepoRoot 'winget\Python.Python.3.12'
    $pkgNode = Join-Path $script:RepoRoot 'winget\OpenJS.NodeJS'
    Assert-E2EFatal (Test-Path -LiteralPath $pkg7z -PathType Container) 'fixture winget\7zip.7zip present (fresh-install probe)'
    Assert-E2EFatal (Test-Path -LiteralPath $pkgPy -PathType Container) 'fixture winget\Python.Python.3.12 present (runtime satisfied)'
    if ($SkipNodeProbe) {
        Assert-E2E (-not (Test-Path -LiteralPath $pkgNode)) 'Node runtime payload omitted by -SkipNodeProbe'
    }
    else {
        Assert-E2EFatal (Test-Path -LiteralPath $pkgNode -PathType Container) 'fixture winget\OpenJS.NodeJS present (runtime satisfied)'
    }
    $packagesTxt = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'winget\packages.txt'))
    Write-Evidence "fixture winget\packages.txt: $packagesTxt"
    Assert-E2E ($packagesTxt -match '7zip\.7zip') 'fixture packages.txt contains the 7zip probe'
    $runtimeTxt = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'runtime\runtime-winget.txt'))
    Write-Evidence "fixture runtime\runtime-winget.txt: $runtimeTxt"

    # =====================================================================
    # FIXTURE ADJUSTMENT (documented finding): restore the Node installer's
    # ORIGINAL filename.
    # The export renames the installer to the YAML stem
    # (Node.js_26.7.0_Machine_X64_wix_zh-CN.msi). VERIFIED BY PROBE: the Node
    # MSI's same-version REPAIR fails with 1603 (Wix4RollbackInternetShortcuts
    # action, return value 3) when the installer filename differs from the
    # original (node-v26.7.0-x64.msi); with the original filename the repair
    # succeeds (exit 0). The A-side satisfied-path simulation therefore
    # restores the original filename + rewrites the InstallerUrl + recomputes
    # winget\files.json + index.json. Impact: the real-B FIRST bootstrap
    # (fresh install) is expected to be unaffected (the failing action only
    # runs in the repair/remove sequence); a real-B RE-bootstrap with a
    # pre-existing Node would hit the same 1603 - recorded as a known
    # limitation (README L16).
    # =====================================================================
    $nodeDir = Join-Path $script:RepoRoot 'winget\OpenJS.NodeJS'
    $nodeMsi = Get-ChildItem -LiteralPath $nodeDir -Filter '*.msi' -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $nodeMsi -and $nodeMsi.Name -ne 'node-v26.7.0-x64.msi') {
        Write-Evidence "fixture adjustment: Node installer '$($nodeMsi.Name)' -> 'node-v26.7.0-x64.msi' (original filename; the renamed MSI breaks the same-version repair - 1603, verified by probe)"
        Rename-Item -LiteralPath $nodeMsi.FullName -NewName 'node-v26.7.0-x64.msi' -Force
        $nodeYaml = Get-ChildItem -LiteralPath $nodeDir -Filter '*.yaml' -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $nodeYaml) {
            $yamlText = [System.IO.File]::ReadAllText($nodeYaml.FullName)
            $yamlText = $yamlText -replace 'Node\.js_26\.7\.0_Machine_X64_wix_zh-CN\.msi', 'node-v26.7.0-x64.msi'
            [System.IO.File]::WriteAllText($nodeYaml.FullName, $yamlText, $script:Utf8NoBom)
            Write-Evidence "fixture adjustment: Node YAML InstallerUrl rewritten to the original filename"
        }
        New-OSyncFilesManifest -Dir (Join-Path $script:RepoRoot 'winget') | Out-Null
        Publish-OSyncIndex -StagingDir $script:RepoRoot | Out-Null
        $script:ExportedAtUtc = Get-IndexExportedAtUtc -RepoRoot $script:RepoRoot
        Write-Evidence "fixture adjustment: winget\files.json + index.json recomputed (exportedAtUtc=$script:ExportedAtUtc)"
        $integrityAdj = Test-OSyncRepoIntegrity -RepoRoot $script:RepoRoot
        Write-Evidence "--- fixture integrity after the Node filename adjustment ---"
        Write-Evidence (Format-Integrity -R $integrityAdj)
        Assert-E2EFatal ($integrityAdj.Overall -eq 'OK') 'fixture integrity OK after the Node filename adjustment'
        Add-E2ELimitationNote -Text 'Node MSI 同名修复限制（todo-20 QA）：导出会把安装器改名为 YAML 主干名（如 Node.js_26.7.0_Machine_X64_wix_zh-CN.msi）；实测该改名后的 Node MSI 在"同版本已装"的修复路径上以 1603 失败（Wix4RollbackInternetShortcuts 动作返回 3），原名（node-v26.7.0-x64.msi）则成功——B 端首次引导（全新安装）预期不受影响（失败动作仅在修复/卸载序列运行），但 B 端对已装 Node 的重复引导会命中同一 1603，属部署期验证项。'
    }
    elseif ($SkipNodeProbe) {
        Write-Evidence "SKIP: Node installer filename adjustment (-SkipNodeProbe)"
    }
    else {
        Write-Evidence "fixture adjustment: Node installer already uses the original filename - no adjustment needed"
    }

    # =====================================================================
    # SPEC 1: bootstrap (admin context, elevated) - satisfied path + probe
    # =====================================================================
    Write-Evidence ""
    Write-Evidence "=== SPEC 1: bootstrap (Install-OfflineBootstrap, elevated admin) ==="
    $bootOut = Join-Path $runsDir 'bootstrap.out.log'
    $bootErr = Join-Path $runsDir 'bootstrap.err.log'
    $t0 = Get-Date
    $codeBoot = Invoke-ChildRun -Name bootstrap -File (Join-Path $repo 'src\Install-OfflineBootstrap.ps1') `
        -Args @('-ConfigPath', ('"{0}"' -f $script:ConfigB), '-ToolLandingRoot', ('"{0}"' -f $toolLandingAdmin), '-WingetSettingsTaskName', 'PakageSync-WingetSettings-QA20', '-VerdaccioTaskName', 'PakageSync-Verdaccio-QA20') `
        -OutLog $bootOut -ErrLog $bootErr -TimeoutMs 3600000
    $el = (Get-Date) - $t0
    Write-Evidence "bootstrap exit code: $codeBoot (elapsed $([int]$el.TotalMinutes) min $($el.Seconds) s)"
    Write-RunLogTail -Path $bootOut
    Write-RunLogTail -Path $bootErr
    Assert-E2EFatal ($codeBoot -eq 0) 'bootstrap (admin) exits 0' "(got $codeBoot)"
    Assert-E2EFatal (Test-Path -LiteralPath $toolLandingAdmin -PathType Container) 'bootstrap landed tool copy at isolated -ToolLandingRoot (not C:\PakageSync)' "($toolLandingAdmin)"

    $sysStatePath = Join-Path $script:StateDir 'state\system-state.json'
    Assert-E2EFatal (Test-Path -LiteralPath $sysStatePath -PathType Leaf) 'system-state.json created'
    $sysState = ConvertFrom-E2EJson -Text ([System.IO.File]::ReadAllText($sysStatePath))
    Write-Evidence "system-state: bootstrapped=$($sysState.bootstrapped) wingetExePath=$($sysState.wingetExePath)"
    Assert-E2EFatal ($true -eq $sysState.bootstrapped) 'bootstrap set bootstrapped=true'
    $bootText = [System.IO.File]::ReadAllText($bootOut)
    Assert-E2E ($bootText -match '\[1-appinstaller\].*detect-only') 'bootstrap step 1: App Installer detect-only path completed'
    Assert-E2E ($bootText -match '\[3-runtime-winget\].*installed/satisfied') 'bootstrap step 3: runtime winget installs satisfied path' '(Python; Node when enabled)'
    Assert-E2E ($bootText -match '\[2-localmanifest\]') 'bootstrap step 2: LocalManifestFiles both contexts handled'

    # =====================================================================
    # SPEC 2: SYSTEM bootstrap idempotency smoke (self-heal context)
    # =====================================================================
    Write-Evidence ""
    Write-Evidence "=== SPEC 2: SYSTEM bootstrap idempotency smoke (temp SYSTEM task) ==="
    $smokeLog = Join-Path $runsDir 'bootstrap-smoke.log'
    $smokeResult = Join-Path $runsDir 'bootstrap-smoke.result.json'
    $smokeWrapper = Join-Path $wrapperDir 'bootstrap-smoke.ps1'
    $smokeBody = @'
#Requires -Version 5.1
# SYSTEM-context bootstrap idempotency smoke (written by Invoke-E2EWinget.ps1).
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$log = '__SMOKE_LOG__'
$result = '__SMOKE_RESULT__'
$utf8 = New-Object System.Text.UTF8Encoding($false)
function W([string]$m) { [System.IO.File]::AppendAllText($log, ("[{0}] {1}{2}" -f (Get-Date).ToString('o'), $m, [Environment]::NewLine), $utf8) }
try {
    W '=== SYSTEM bootstrap smoke start ==='
    $entry = '__BOOTSTRAP_ENTRY__'
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $entry -ConfigPath '__CONFIG_B__' -ToolLandingRoot '__TOOL_LANDING__' -WingetSettingsTaskName 'PakageSync-WingetSettings-QA20b' -VerdaccioTaskName 'PakageSync-Verdaccio-QA20b' 2>&1 | Out-String
    $exit = $LASTEXITCODE
    $ErrorActionPreference = $prevEap
    W "bootstrap smoke exit=$exit"
    W ($out.Trim())
    [System.IO.File]::WriteAllText($result, (@{ exit = $exit; output = $out } | ConvertTo-Json -Depth 3), (New-Object System.Text.UTF8Encoding($true)))
    W '=== SYSTEM bootstrap smoke end ==='
    exit $exit
}
catch {
    W "bootstrap smoke FATAL: $($_.Exception.Message)"
    try { [System.IO.File]::WriteAllText($result, (@{ fatal = $_.Exception.Message } | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($true))) } catch { }
    exit 1
}
'@
    $smokeBody = $smokeBody.Replace('__SMOKE_LOG__', $smokeLog)
    $smokeBody = $smokeBody.Replace('__SMOKE_RESULT__', $smokeResult)
    $smokeBody = $smokeBody.Replace('__BOOTSTRAP_ENTRY__', (Join-Path $repo 'src\Install-OfflineBootstrap.ps1'))
    $smokeBody = $smokeBody.Replace('__CONFIG_B__', $script:ConfigB)
    $smokeBody = $smokeBody.Replace('__TOOL_LANDING__', $toolLandingSmoke)
    [System.IO.File]::WriteAllText($smokeWrapper, $smokeBody, $script:Utf8Bom)
    Write-Evidence "bootstrap smoke wrapper written: $smokeWrapper"

    $smokeTask = Register-QaTask -TaskName $script:SmokeTaskName -WrapperPath $smokeWrapper -WorkingDirectory (Join-Path $script:StateDir 'work') -TaskPrincipal 'SYSTEM'
    Assert-E2EFatal ($smokeTask.State -in @('Ready', 'Running')) 'SYSTEM bootstrap smoke task registered and Ready'
    $smokeRun = Run-QaTaskAndWait -TaskName $script:SmokeTaskName -TimeoutMinutes 20 -ExpectedResultPath $smokeResult
    $smokeResultCode = $smokeRun.LastTaskResult
    Write-RunLogTail -Path $smokeLog
    $smokeOk = $false
    if (-not $smokeRun.TimedOut -and $smokeRun.ResultFresh -and (Test-Path -LiteralPath $smokeResult -PathType Leaf)) {
        $smokeJson = ConvertFrom-E2EJson -Text ([System.IO.File]::ReadAllText($smokeResult))
        Write-Evidence "bootstrap smoke result JSON: exit=$($smokeJson.exit) fatal=$($smokeJson.fatal)"
        $smokeOk = (($null -eq $smokeJson.fatal) -and ($smokeJson.exit -eq 0))
    }
    if ($smokeOk) {
        Assert-E2E $true 'SYSTEM bootstrap smoke: idempotent re-run exit 0 (self-heal context)' "(task result $smokeResultCode, timedOut=$($smokeRun.TimedOut))"
    }
    else {
        # Smoke failure: record evidence + QA limitation note, does NOT
        # block completion (Oracle r7-9 / Momus m4).
        Assert-E2EFinding 'SYSTEM bootstrap smoke: SYSTEM-context bootstrap re-run failed (Add-AppxPackage 0x80073CF9 under SYSTEM) - recorded as known limitation, does not block completion' "(task result $smokeResultCode, timedOut=$($smokeRun.TimedOut))"
        Add-E2ELimitationNote -Text 'SYSTEM 自愈 bootstrap 幂等冒烟在 A 机 QA 中失败（todo-20）：临时 SYSTEM 任务重跑 bootstrap 在步骤 1 失败（Add-AppxPackage 在 SYSTEM 上下文被拒，0x80073CF9——本地系统账户不允许执行部署 Add 操作）；该自动路径仍仅作自愈兜底，手动 bootstrap 是受支持路径（详见 task-20 evidence）。'
    }

    # =====================================================================
    # SPEC 3: SYSTEM winget apply (temp SYSTEM task) - install + idempotent
    # =====================================================================
    Write-Evidence ""
    Write-Evidence "=== SPEC 3: SYSTEM winget apply (temp SYSTEM task, 7zip.7zip@26.06 fresh-install probe) ==="
    # Isolated entry runner: runs the product Invoke-OSyncApply orchestrator
    # with a NON-EXISTENT -LandingRoot under $LandingRoot so self-refresh of
    # C:\PakageSync is skipped (same QA seam as FailureMatrix). Directly running
    # src\Invoke-OfflineApply.ps1 would default -LandingRoot to C:\PakageSync and
    # self-refresh the real tool landing, so it is never invoked directly here.
    $entryRunner = Join-Path $wrapperDir 'invoke-entry-isolated.ps1'
    $entryRunnerBody = @'
#Requires -Version 5.1
param(
    [Parameter(Mandatory = $true)][string]$ModulePath,
    [Parameter(Mandatory = $true)][string]$ConfigPath,
    [Parameter(Mandatory = $true)][string]$ResultJsonPath,
    [Parameter(Mandatory = $true)][string]$SelfRefreshLanding
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$utf8 = New-Object System.Text.UTF8Encoding($false)
try {
    Import-Module $ModulePath -Force
    $cfg = Get-OSyncConfig -Path $ConfigPath
    $stateDir = [string]$cfg.stateDir
    New-Item -ItemType Directory -Path (Join-Path $stateDir 'run') -Force | Out-Null
    if (-not (Test-OSyncAcquireBootstrapLock -StateDir $stateDir -TimeoutSeconds 60)) {
        Write-Output 'Invoke-OfflineApply: another apply/bootstrap holds lock - skipping this run.'
        [System.IO.File]::WriteAllText($ResultJsonPath, (@{ outcome = 'skipped'; skipReason = 'apply.lock held'; wingetStatus = ''; wingetMessage = ''; generation = '' } | ConvertTo-Json -Depth 5), $utf8)
        exit 0
    }
    try {
        $r = Invoke-OSyncApply -Config $cfg -Category @('winget') -NonInteractive -VerdaccioTaskName 'PakageSync-Verdaccio-QA20' -WingetSettingsTaskName 'PakageSync-WingetSettings-QA20' -LandingRoot $SelfRefreshLanding
        $wStatus = ''; $wMsg = ''
        if ($null -ne $r.categories -and $r.categories.Contains('winget')) {
            $wStatus = [string]$r.categories['winget'].status
            $wMsg = [string]$r.categories['winget'].message
        }
        $genStr = if ($null -ne $r.generation) { [string]$r.generation } else { '' }
        Write-Output ("Invoke-OfflineApply: mode={0} outcome={1}" -f $r.mode, $r.outcome)
        if (-not [string]::IsNullOrWhiteSpace($r.skipReason)) { Write-Output ("  skip: {0}" -f $r.skipReason) }
        if (-not [string]::IsNullOrWhiteSpace($r.error)) { Write-Output ("  error: {0}" -f $r.error) }
        Write-Output ("  [winget] {0}: {1}" -f $wStatus, $wMsg)
        Write-Output ("  generation: {0}" -f $genStr)
        $summary = [pscustomobject]@{
            outcome = [string]$r.outcome
            skipReason = [string]$r.skipReason
            wingetStatus = $wStatus
            wingetMessage = $wMsg
            generation = $genStr
        }
        [System.IO.File]::WriteAllText($ResultJsonPath, ($summary | ConvertTo-Json -Depth 5), $utf8)
        if ($r.outcome -eq 'failed' -or $r.outcome -eq 'deferred') { exit 1 }
        exit 0
    }
    finally {
        Remove-OSyncBootstrapLock -StateDir $stateDir
    }
}
catch {
    Write-Output ("Invoke-OfflineApply: FATAL: " + $_.Exception.Message)
    try { [System.IO.File]::WriteAllText($ResultJsonPath, (@{ outcome = 'failed'; skipReason = ''; wingetStatus = 'failed'; wingetMessage = $_.Exception.Message; generation = ''; fatal = $_.Exception.Message } | ConvertTo-Json -Depth 5), $utf8) } catch { }
    exit 1
}
'@
    [System.IO.File]::WriteAllText($entryRunner, $entryRunnerBody, $script:Utf8Bom)

    $applyLog = Join-Path $runsDir 'sys-apply.log'
    $applyResult = Join-Path $runsDir 'sys-apply.result.json'
    $entrySummaryJson = Join-Path $runsDir 'sys-apply.entry.json'
    $selfRefreshLanding = Join-Path $script:LandingRoot 'self-refresh-isolated-target'
    Assert-E2EFatal (-not (Test-Path -LiteralPath $selfRefreshLanding)) 'self-refresh QA target stays non-existent (self-refresh always skipped)'
    $applyWrapper = Join-Path $wrapperDir 'sys-apply.ps1'
    $applyBody = @'
#Requires -Version 5.1
# SYSTEM/User-context winget apply wrapper (written by Invoke-E2EWinget.ps1).
# Runs the isolated orchestrator entry runner and then a direct lib-level apply
# on the newest verified generation. Writes a fresh result JSON per run.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$log = '__APPLY_LOG__'
$result = '__APPLY_RESULT__'
$entryJson = '__ENTRY_JSON__'
$utf8 = New-Object System.Text.UTF8Encoding($false)
function W([string]$m) { [System.IO.File]::AppendAllText($log, ("[{0}] {1}{2}" -f (Get-Date).ToString('o'), $m, [Environment]::NewLine), $utf8) }
try {
    W '=== apply task start ==='
    if (Test-Path -LiteralPath $entryJson -PathType Leaf) { Remove-Item -LiteralPath $entryJson -Force -ErrorAction Stop }
    $cfgPath = '__CONFIG_B__'
    $stateDir = '__STATE_DIR__'
    $wingetExe = '__WINGET_EXE__'
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $entryOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File '__ENTRY_RUNNER__' -ModulePath '__MODULE__' -ConfigPath $cfgPath -ResultJsonPath $entryJson -SelfRefreshLanding '__SELF_REFRESH_LANDING__' 2>&1 | Out-String
    $entryExit = $LASTEXITCODE
    $ErrorActionPreference = $prevEap
    W "entry exit=$entryExit"
    W ($entryOut.Trim())
    $entryOutcome = ''; $skipReason = ''; $entryWingetStatus = ''; $entryWingetMessage = ''
    if (Test-Path -LiteralPath $entryJson -PathType Leaf) {
        $es = $entryJson | Get-Content -Raw | ConvertFrom-Json
        $entryOutcome = [string]$es.outcome; $skipReason = [string]$es.skipReason
        $entryWingetStatus = [string]$es.wingetStatus; $entryWingetMessage = [string]$es.wingetMessage
    }
    Import-Module '__MODULE__' -Force
    $cfg = Get-OSyncConfig -Path $cfgPath
    $gen = Get-OSyncApplyNewestVerifiedGeneration -StateDir $stateDir
    if ($null -ne $gen) { W "newest verified generation: $($gen.Path)" } else { W 'newest verified generation: <none>' }
    $libOk = 0; $libSat = 0; $libSkip = 0; $libFail = 0; $libErr = ''
    if ($null -ne $gen) {
        try {
            $lib = Invoke-OSyncWingetApply -WorkDir $gen.Path -Config $cfg -NonInteractive
            $libOk = @($lib.ok).Count; $libSat = @($lib.satisfied).Count; $libSkip = @($lib.skipped).Count; $libFail = @($lib.failed).Count
            W "lib apply: ok=$libOk satisfied=$libSat skipped=$libSkip failed=$libFail"
        }
        catch {
            $libErr = $_.Exception.Message
            W "lib apply THREW: $libErr"
        }
    }
    else {
        W 'no verified generation found - lib apply skipped'
    }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $list = (& $wingetExe list --id 7zip.7zip -e 2>&1 | Out-String)
    $ErrorActionPreference = $prevEap
    W "winget list 7zip:`n$list"
    $obj = [pscustomobject]@{
        entryExit = $entryExit; entryOutcome = $entryOutcome; skipReason = $skipReason
        entryWingetStatus = $entryWingetStatus; entryWingetMessage = $entryWingetMessage
        libOk = $libOk; libSatisfied = $libSat; libSkipped = $libSkip; libFailed = $libFail
        libError = $libErr; generation = $(if ($null -ne $gen) { $gen.Path } else { '' }); wingetList = $list
        writtenAtUtc = [datetime]::UtcNow.ToString('o')
    }
    [System.IO.File]::WriteAllText($result, ($obj | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($true)))
    W '=== apply task end ==='
    exit 0
}
catch {
    W "apply task FATAL: $($_.Exception.Message)"
    try { [System.IO.File]::WriteAllText($result, (@{ fatal = $_.Exception.Message } | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($true))) } catch { }
    exit 1
}
'@
    $applyBody = $applyBody.Replace('__APPLY_LOG__', $applyLog)
    $applyBody = $applyBody.Replace('__APPLY_RESULT__', $applyResult)
    $applyBody = $applyBody.Replace('__ENTRY_JSON__', $entrySummaryJson)
    $applyBody = $applyBody.Replace('__ENTRY_RUNNER__', $entryRunner)
    $applyBody = $applyBody.Replace('__SELF_REFRESH_LANDING__', $selfRefreshLanding)
    $applyBody = $applyBody.Replace('__CONFIG_B__', $script:ConfigB)
    $applyBody = $applyBody.Replace('__STATE_DIR__', $script:StateDir)
    $applyBody = $applyBody.Replace('__WINGET_EXE__', $script:WingetExe)
    $applyBody = $applyBody.Replace('__MODULE__', (Join-Path $repo 'src\OfflineSync.psd1'))
    [System.IO.File]::WriteAllText($applyWrapper, $applyBody, $script:Utf8Bom)
    Write-Evidence "apply wrapper written: $applyWrapper"

    $applyTask = Register-QaTask -TaskName $script:ApplyTaskName -WrapperPath $applyWrapper -WorkingDirectory (Join-Path $script:StateDir 'work') -TaskPrincipal 'SYSTEM'
    Assert-E2EFatal ($applyTask.State -in @('Ready', 'Running')) 'SYSTEM apply task registered and Ready'

    # --- run A: fresh install (SYSTEM principal) ---
    Write-Evidence ""
    Write-Evidence "--- SYSTEM apply RUN A: fresh install of 7zip.7zip@26.06 ---"
    $runA = Run-QaTaskAndWait -TaskName $script:ApplyTaskName -TimeoutMinutes 13 -ExpectedResultPath $applyResult
    Write-RunLogTail -Path $applyLog
    $sysOk = $false
    if (-not $runA.TimedOut -and $runA.ResultFresh -and (Test-Path -LiteralPath $applyResult -PathType Leaf)) {
        $sysJson = ConvertFrom-E2EJson -Text ([System.IO.File]::ReadAllText($applyResult))
        Write-Evidence "SYSTEM apply result JSON: entryExit=$($sysJson.entryExit) entryOutcome=$($sysJson.entryOutcome) libOk=$($sysJson.libOk) libSatisfied=$($sysJson.libSatisfied) libSkipped=$($sysJson.libSkipped) libFailed=$($sysJson.libFailed) libError=$($sysJson.libError)"
        $sysOk = (($null -eq $sysJson.fatal) -and ($sysJson.entryExit -eq 0) -and (([int]$sysJson.libOk + [int]$sysJson.libSatisfied + [int]$sysJson.libSkipped) -ge 1) -and ([int]$sysJson.libFailed -eq 0))
    }
    $applyPrincipal = 'SYSTEM'
    if ($sysOk) {
        Assert-E2E $true 'SYSTEM apply run A: entry exit 0 + lib success/satisfied/state-match' "(task result $($runA.LastTaskResult))"
    }
    else {
        # SYSTEM path FAILED: admin-User principal (production default) below.
        Assert-E2EFinding 'SYSTEM apply run A: SYSTEM-context winget install did not succeed cleanly - admin-User principal (production default) exercised below' "(task result $($runA.LastTaskResult) timedOut=$($runA.TimedOut))"
        Add-E2ELimitationNote -Text 'SYSTEM 上下文 winget 安装失败（todo-20 QA 结论）：A 机上 SYSTEM 主体执行 `winget install --manifest` 在"Starting package install..."处挂起（未生成 msiexec、无安装日志；直接 msiexec 在 SYSTEM 下可正常安装，挂起点在 winget 的安装器执行环节）——SYSTEM 主体 apply 路径在本机不可用；自 winget-user-first-scope-migration 起，packages 任务默认主体为执行注册的管理员 User（S4U/Highest），SYSTEM 仅作显式运维选项（`Register-SyncTasks -Role B -PackagesTaskPrincipal SYSTEM`）。'
        Unregister-QaTask -TaskName $script:ApplyTaskName
        Stop-QaTaskProcesses
        $portFreed = Wait-PortFree -Port $script:HttpPort
        Assert-E2EFatal $portFreed 'HTTP port freed after stopping the failed SYSTEM task' "(port $script:HttpPort)"
        $applyTask2 = Register-QaTask -TaskName $script:ApplyTaskName -WrapperPath $applyWrapper -WorkingDirectory (Join-Path $script:StateDir 'work') -TaskPrincipal 'User'
        Assert-E2EFatal ($applyTask2.State -in @('Ready', 'Running')) 'User-principal apply task registered and Ready (fallback)'
        $applyPrincipal = 'User'
        Write-Evidence ""
        Write-Evidence "--- FALLBACK RUN A2: fresh install of 7zip.7zip@26.06 (User principal, S4U) ---"
        $runA2 = Run-QaTaskAndWait -TaskName $script:ApplyTaskName -TimeoutMinutes 20 -ExpectedResultPath $applyResult
        Write-RunLogTail -Path $applyLog
        $userOk = $false
        if (-not $runA2.TimedOut -and $runA2.ResultFresh -and (Test-Path -LiteralPath $applyResult -PathType Leaf)) {
            $userJson = ConvertFrom-E2EJson -Text ([System.IO.File]::ReadAllText($applyResult))
            Write-Evidence "User apply result JSON: entryExit=$($userJson.entryExit) libOk=$($userJson.libOk) libSatisfied=$($userJson.libSatisfied) libSkipped=$($userJson.libSkipped) libFailed=$($userJson.libFailed) libError=$($userJson.libError)"
            $userOk = (($null -eq $userJson.fatal) -and ($userJson.entryExit -eq 0) -and (([int]$userJson.libOk + [int]$userJson.libSatisfied + [int]$userJson.libSkipped) -ge 1) -and ([int]$userJson.libFailed -eq 0))
        }
        Assert-E2EFatal $userOk 'User-principal fallback apply: install succeeds (S4U admin)' "(task result $($runA2.LastTaskResult) timedOut=$($runA2.TimedOut))"
    }

    # --- UNCONDITIONAL registration contract check (both User default and
    # explicit SYSTEM, independent of whether SYSTEM apply run A passed) ---
    # Register-SyncTasks.ps1 -Role B has NO custom task-name parameter: it
    # overwrites 'PakageSync-Apply-Packages' and 'PakageSync-Apply-Dotfiles'.
    # Backup their exact XML BEFORE touching them; restore in outer finally.
    Write-Evidence ""
    Write-Evidence "=== Register-SyncTasks -Role B registration contract (DEFAULT User + explicit SYSTEM) ==="
    Save-ProductionApplyTaskBackup -BackupDir (Join-Path $script:LandingRoot 'backup\tasks')
    $script:ProdApplyTasksTouched = $true

    Write-Evidence "--- Register-SyncTasks -Role B DEFAULT principal (admin User, S4U/Highest - production default) ---"
    $regOut = Join-Path $runsDir 'register-user.out.log'
    $regErr = Join-Path $runsDir 'register-user.err.log'
    $codeReg = Invoke-ChildRun -Name register-user -File (Join-Path $repo 'src\Register-SyncTasks.ps1') `
        -Args @('-Role', 'B', '-ConfigPath', ('"{0}"' -f $script:ConfigB)) `
        -OutLog $regOut -ErrLog $regErr -TimeoutMs 300000
    Write-Evidence "Register-SyncTasks -Role B (default principal) exit: $codeReg"
    Write-RunLogTail -Path $regOut
    Write-RunLogTail -Path $regErr
    Assert-E2EFatal ($codeReg -eq 0) 'Register-SyncTasks -Role B (default) registers the packages tasks' "(exit $codeReg)"
    $pkgTask = Get-ScheduledTask -TaskName 'PakageSync-Apply-Packages' -ErrorAction SilentlyContinue
    Assert-E2EFatal ($null -ne $pkgTask) 'PakageSync-Apply-Packages registered (default principal)'
    Write-Evidence "PakageSync-Apply-Packages principal: $($pkgTask.Principal.UserId)/$($pkgTask.Principal.LogonType)/$($pkgTask.Principal.RunLevel)"
    Assert-E2E ($pkgTask.Principal.LogonType -eq 'S4U') 'default packages task uses S4U logon (admin User)'
    Assert-E2E ($pkgTask.Principal.RunLevel -eq 'Highest') 'default packages task runs Highest'
    $defaultAction = $pkgTask.Actions[0].Arguments
    Assert-E2E ($defaultAction -match 'NonInteractive') 'default packages task action pins -NonInteractive' "($defaultAction)"
    Assert-E2E ($defaultAction.Contains($script:ConfigB)) 'default packages task action points at isolated QA ConfigB' "($defaultAction)"
    Assert-E2EFatal ($null -ne (Get-ScheduledTask -TaskName 'PakageSync-Apply-Dotfiles' -ErrorAction SilentlyContinue)) 'PakageSync-Apply-Dotfiles registered (default)'

    # Do NOT execute <stateDir>\bin\launch-apply.ps1: it hardcodes C:\PakageSync
    # self-healing. Instead, run the same task name under its registered S4U User
    # principal with its Action temporarily pointed at our isolated QA wrapper.
    $qaOverrideAction = New-ScheduledTaskAction -Execute 'powershell.exe' -WorkingDirectory (Join-Path $script:StateDir 'work') -Argument ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $applyWrapper)
    Set-ScheduledTask -TaskName 'PakageSync-Apply-Packages' -Action $qaOverrideAction -ErrorAction Stop | Out-Null
    Write-Evidence "temporarily pointed PakageSync-Apply-Packages action at isolated QA wrapper for the real task run (launcher never invoked)"
    $regRun = Run-QaTaskAndWait -TaskName 'PakageSync-Apply-Packages' -TimeoutMinutes 20 -ExpectedResultPath $applyResult
    Assert-E2E (-not $regRun.TimedOut -and $regRun.LastTaskResult -eq 0) 'default packages task runs non-interactively (LastTaskResult 0, not timed out)' "(result $($regRun.LastTaskResult) timedOut=$($regRun.TimedOut))"
    Assert-E2E ($regRun.ResultFresh) 'default packages task run produced a fresh apply result file'

    Write-Evidence "--- Register-SyncTasks -Role B -PackagesTaskPrincipal SYSTEM (explicit opt-in) ---"
    $regSysOut = Join-Path $runsDir 'register-system.out.log'
    $regSysErr = Join-Path $runsDir 'register-system.err.log'
    $codeRegSys = Invoke-ChildRun -Name register-system -File (Join-Path $repo 'src\Register-SyncTasks.ps1') `
        -Args @('-Role', 'B', '-ConfigPath', ('"{0}"' -f $script:ConfigB), '-PackagesTaskPrincipal', 'SYSTEM') `
        -OutLog $regSysOut -ErrLog $regSysErr -TimeoutMs 300000
    Write-Evidence "Register-SyncTasks -Role B -PackagesTaskPrincipal SYSTEM exit: $codeRegSys"
    Assert-E2EFatal ($codeRegSys -eq 0) 'explicit SYSTEM registration succeeds' "(exit $codeRegSys)"
    $pkgTaskSys = Get-ScheduledTask -TaskName 'PakageSync-Apply-Packages' -ErrorAction SilentlyContinue
    Assert-E2EFatal ($null -ne $pkgTaskSys) 'PakageSync-Apply-Packages registered (SYSTEM)'
    Write-Evidence "SYSTEM packages task principal: $($pkgTaskSys.Principal.UserId)/$($pkgTaskSys.Principal.LogonType)/$($pkgTaskSys.Principal.RunLevel)"
    Assert-E2E ($pkgTaskSys.Principal.UserId -eq 'SYSTEM') 'explicit SYSTEM packages task principal is SYSTEM'
    Assert-E2E ($pkgTaskSys.Principal.LogonType -eq 'ServiceAccount') 'explicit SYSTEM packages task uses ServiceAccount logon'
    Assert-E2E ($pkgTaskSys.Principal.RunLevel -eq 'Highest') 'explicit SYSTEM packages task runs Highest'

    # Restore pre-QA production tasks right here (and again in finally if needed).
    Restore-ProductionApplyTasks
    $restoredAbsentOk = $true
    if ($null -eq $script:ProdApplyTaskBackup['PakageSync-Apply-Packages'] -and $null -ne (Get-ScheduledTask -TaskName 'PakageSync-Apply-Packages' -ErrorAction SilentlyContinue)) { $restoredAbsentOk = $false }
    Assert-E2E $restoredAbsentOk 'QA-created registration-verification tasks removed / originals restored before continuing'

    # install evidence: install dir + winget list + state
    $seven = Get-7Zip2606Installed
    Write-Evidence "7zip 26.06 evidence: installDir=$($seven.DirOk)"
    Write-Evidence "7zip winget list output: $($seven.ListOutput.Trim())"
    Assert-E2EFatal $seven.DirOk '7zip 26.06 install dir evidence (C:\Program Files\7-Zip\7z.exe 26.06)'
    $script:SevenZipInstalledByQa = (-not $script:SevenZipWasPresent)
    $sysState2 = ConvertFrom-E2EJson -Text ([System.IO.File]::ReadAllText($sysStatePath))
    Write-Evidence "system-state lastApplied.winget=$($sysState2.lastApplied.winget) (expected $script:ExportedAtUtc)"
    Assert-E2EFatal ($sysState2.lastApplied.winget -eq $script:ExportedAtUtc) 'state.lastApplied.winget stamped with the fixture generation'

    # --- run B: idempotent (round skip + lib-level satisfied re-run) ---
    Write-Evidence ""
    Write-Evidence "--- apply RUN B: second run idempotent (Satisfied path, principal=$applyPrincipal) ---"
    $runB = Run-QaTaskAndWait -TaskName $script:ApplyTaskName -TimeoutMinutes 20 -ExpectedResultPath $applyResult
    Write-RunLogTail -Path $applyLog
    $sysB = $null
    if (-not $runB.TimedOut -and $runB.ResultFresh -and (Test-Path -LiteralPath $applyResult -PathType Leaf)) {
        $sysB = ConvertFrom-E2EJson -Text ([System.IO.File]::ReadAllText($applyResult))
        Write-Evidence "apply run B result JSON: entryExit=$($sysB.entryExit) entryOutcome=$($sysB.entryOutcome) skipReason=$($sysB.skipReason) libOk=$($sysB.libOk) libSatisfied=$($sysB.libSatisfied) libFailed=$($sysB.libFailed)"
    }
    # Per-round result JSON (not cumulative log text) proves THIS round skipped.
    $entrySkipped = ($null -ne $sysB -and $null -eq $sysB.fatal -and -not $runB.TimedOut -and $sysB.entryExit -eq 0 -and $sysB.entryOutcome -eq 'skipped' -and ([string]$sysB.skipReason -like 'nothing pending*'))
    Assert-E2E $entrySkipped 'apply run B: entry round skipped (nothing pending - idempotent)' "(task result $($runB.LastTaskResult) timedOut=$($runB.TimedOut))"
    $libSatisfiedB = ($null -ne $sysB -and $null -eq $sysB.fatal -and (([int]$sysB.libOk + [int]$sysB.libSatisfied + [int]$sysB.libSkipped) -ge 1) -and ([int]$sysB.libFailed -eq 0))
    Assert-E2E $libSatisfiedB 'apply run B: lib-level satisfied/state-match re-run succeeds' "(libOk=$($sysB.libOk) libSatisfied=$($sysB.libSatisfied) libSkipped=$($sysB.libSkipped) libFailed=$($sysB.libFailed))"

    # --- delta generation: one YAML changes; unchanged files are hard-linked,
    # and one deliberately missing baseline installer exercises repo fallback ---
    Write-Evidence ""
    Write-Evidence "--- apply RUN DELTA: one 7zip YAML changes, unchanged files reused with repo fallback ---"
    $deltaYaml = Get-ChildItem -LiteralPath $pkg7z -Filter '*.yaml' -File | Select-Object -First 1
    Assert-E2EFatal ($null -ne $deltaYaml) 'delta fixture: 7zip YAML exists'
    [System.IO.File]::AppendAllText($deltaYaml.FullName, "# DeltaProbe $([guid]::NewGuid().ToString('N'))`r`n", $script:Utf8NoBom)
    $deltaBaseWinget = Join-Path $script:StateDir "work\$($sysState2.lastApplied.winget)\winget"
    $deltaBase7Zip = Join-Path $deltaBaseWinget '7zip.7zip'
    $deltaFallbackFile = Get-ChildItem -LiteralPath $deltaBase7Zip -File |
        Where-Object { $_.Extension -in @('.msi', '.exe', '.msix', '.appx') } | Select-Object -First 1
    Assert-E2EFatal ($null -ne $deltaFallbackFile) 'delta fixture: unchanged baseline installer exists for fallback probe'
    $deltaFallbackName = $deltaFallbackFile.Name
    $deltaFallbackBytes = $deltaFallbackFile.Length
    Remove-Item -LiteralPath $deltaFallbackFile.FullName -Force
    Write-Evidence "delta fallback probe: removed unchanged baseline installer '$($deltaFallbackFile.FullName)' ($deltaFallbackBytes bytes); repo content remains unchanged"
    New-OSyncFilesManifest -Dir (Join-Path $script:RepoRoot 'winget') | Out-Null
    Publish-OSyncIndex -StagingDir $script:RepoRoot | Out-Null
    $deltaExportedAt = Get-IndexExportedAtUtc -RepoRoot $script:RepoRoot
    # Publish-OSyncIndex stamps second-resolution UtcNow internally: condition-poll
    # (200 ms, 15 s deadline) until index.json timestamp strictly exceeds baseline.
    $deltaTsDeadline = (Get-Date).AddSeconds(15)
    while ([string]::CompareOrdinal([string]$deltaExportedAt, [string]$script:ExportedAtUtc) -le 0 -and (Get-Date) -lt $deltaTsDeadline) {
        Start-Sleep -Milliseconds 200
        Publish-OSyncIndex -StagingDir $script:RepoRoot | Out-Null
        $deltaExportedAt = Get-IndexExportedAtUtc -RepoRoot $script:RepoRoot
    }
    Assert-E2EFatal ([string]::CompareOrdinal([string]$deltaExportedAt, [string]$script:ExportedAtUtc) -gt 0) 'delta index exportedAtUtc advanced beyond baseline (condition-polled)' "($($script:ExportedAtUtc) -> $deltaExportedAt)"
    $deltaFilesJson = Join-Path $script:RepoRoot 'winget\files.json'
    $deltaManifest = ConvertFrom-E2EJson -Text ([System.IO.File]::ReadAllText($deltaFilesJson))
    $deltaPayloadCount = @($deltaManifest.PSObject.Properties).Count
    $expectedDeltaRepoBytes = (Get-Item -LiteralPath $deltaYaml.FullName).Length + $deltaFallbackBytes + (Get-Item -LiteralPath $deltaFilesJson).Length
    $runDelta = Run-QaTaskAndWait -TaskName $script:ApplyTaskName -TimeoutMinutes 20 -ExpectedResultPath $applyResult
    Write-RunLogTail -Path $applyLog
    $sysDelta = $null
    if (-not $runDelta.TimedOut -and $runDelta.ResultFresh -and (Test-Path -LiteralPath $applyResult -PathType Leaf)) {
        $sysDelta = ConvertFrom-E2EJson -Text ([System.IO.File]::ReadAllText($applyResult))
        Write-Evidence "apply delta result JSON: entryExit=$($sysDelta.entryExit) entryOutcome=$($sysDelta.entryOutcome) libOk=$($sysDelta.libOk) libSatisfied=$($sysDelta.libSatisfied) libSkipped=$($sysDelta.libSkipped) libFailed=$($sysDelta.libFailed) generation=$($sysDelta.generation)"
    }
    Assert-E2EFatal (-not $runDelta.TimedOut -and $runDelta.LastTaskResult -eq 0 -and $null -ne $sysDelta -and $null -eq $sysDelta.fatal -and $sysDelta.entryExit -eq 0 -and $sysDelta.entryOutcome -eq 'ok') 'delta apply entry exits 0 and applied the new generation' "(task result $($runDelta.LastTaskResult) timedOut=$($runDelta.TimedOut))"
    Assert-E2E ((([int]$sysDelta.libOk + [int]$sysDelta.libSatisfied + [int]$sysDelta.libSkipped) -ge 1) -and ([int]$sysDelta.libFailed -eq 0)) 'delta generation preserves the existing satisfied/state-match install result'
    $deltaCopyPlanPath = Join-Path ([string]$sysDelta.generation) 'copy-plan.json'
    Assert-E2EFatal (Test-Path -LiteralPath $deltaCopyPlanPath -PathType Leaf) 'delta copy-plan.json written'
    $deltaCopyPlan = ConvertFrom-E2EJson -Text ([System.IO.File]::ReadAllText($deltaCopyPlanPath))
    Write-Evidence "delta winget plan: mode=$($deltaCopyPlan.winget.mode) repoCopied=$($deltaCopyPlan.winget.stats.repoCopiedFiles)/$($deltaCopyPlan.winget.stats.repoCopiedBytes) hardLinked=$($deltaCopyPlan.winget.stats.hardLinkedFiles)/$($deltaCopyPlan.winget.stats.hardLinkedBytes) baselineCopied=$($deltaCopyPlan.winget.stats.baselineCopiedFiles)"
    Assert-E2E ($deltaCopyPlan.winget.mode -eq 'delta') 'winget plan mode=delta'
    Assert-E2E ($deltaCopyPlan.winget.baseExportedAtUtc -eq $sysState2.lastApplied.winget) 'delta uses the actual lastApplied verified baseline'
    Assert-E2E ($deltaCopyPlan.winget.stats.repoCopiedFiles -eq 3) 'delta copies only changed YAML, missing baseline installer and current files.json from repo'
    Assert-E2E ($deltaCopyPlan.winget.stats.repoCopiedBytes -eq $expectedDeltaRepoBytes) 'delta repoCopiedBytes equals the two payload files plus current files.json' "(actual=$($deltaCopyPlan.winget.stats.repoCopiedBytes) expected=$expectedDeltaRepoBytes)"
    Assert-E2E ($deltaCopyPlan.winget.stats.hardLinkedFiles -eq ($deltaPayloadCount - 2)) 'all other unchanged winget payloads are hard-linked from the verified baseline'
    Assert-E2E ($deltaCopyPlan.winget.stats.reusedFiles -eq ($deltaPayloadCount - 2)) 'missing baseline file is not counted as reused'
    Assert-E2E ($deltaCopyPlan.winget.stats.deletedFiles -eq 0) 'delta plan has no unexpected deletions'
    $deltaFallbackTarget = Join-Path ([string]$sysDelta.generation) "winget\7zip.7zip\$deltaFallbackName"
    Assert-E2E (Test-Path -LiteralPath $deltaFallbackTarget -PathType Leaf) 'repo fallback restores the missing baseline installer into the complete work copy'
    Assert-E2E ((Get-OSyncFileSha256 -Path $deltaFallbackTarget) -eq (Get-OSyncFileSha256 -Path (Join-Path $pkg7z $deltaFallbackName))) 'repo fallback installer matches the published SHA256'
    $deltaVerified = Test-OSyncApplyWorkCopy -Bw ([string]$sysDelta.generation)
    Assert-E2E $deltaVerified 'delta work copy passes the existing full per-file hash verification'
    $deltaState = ConvertFrom-E2EJson -Text ([System.IO.File]::ReadAllText($sysStatePath))
    Assert-E2E ($deltaState.lastApplied.winget -eq $deltaExportedAt) 'delta success advances lastApplied to the new generation'
    $script:ExportedAtUtc = $deltaExportedAt

    # --- fixture package retained (NEVER auto-uninstalled by this QA;
    # winget-user-first-scope-migration) ---
    Write-Evidence ""
    Write-Evidence "fixture 7zip 26.06 LEFT INSTALLED (manual cleanup: winget uninstall --id 7zip.7zip -e --version 26.06)"
    $script:SevenZipInstalledByQa = $false

    # =====================================================================
    # SPEC 4: OFFLINE SIMULATION (outbound BLOCK rule for winget.exe)
    # =====================================================================
    Write-Evidence ""
    Write-Evidence "=== SPEC 4: OFFLINE SIMULATION (outbound BLOCK rule for winget.exe, loopback exempt) ==="
    New-WingetBlockRule

    # anti-vacuous: if winget source update exits 0 without timeout, the block
    # did NOT demonstrably cut outbound traffic (environment premise unmet) -
    # record an explicit FAIL (never PASS) and a limitation note.
    Write-Evidence "--- anti-vacuous: winget source update under the block rule ---"
    $srcUpd = Invoke-WingetCli -Arguments @('source', 'update') -TimeoutMs 300000
    Write-Evidence "winget source update under block: exit=$($srcUpd.ExitCode) timedOut=$($srcUpd.TimedOut)"
    Write-Evidence ($srcUpd.Output.Trim())
    if (($srcUpd.ExitCode -ne 0) -or $srcUpd.TimedOut) {
        Assert-E2E $true 'anti-vacuous: winget source update FAILS under the block rule' "(exit $($srcUpd.ExitCode), timedOut=$($srcUpd.TimedOut))"
    }
    else {
        Assert-E2E $false 'anti-vacuous: offline block environment precondition (winget source update must fail under block rule)' "(exit=$($srcUpd.ExitCode), timedOut=$false - firewall rule ineffective or winget failure-swallowing; offline premise could NOT be verified)"
        Add-E2ELimitationNote -Text '离线模拟限制（todo-20 QA）：winget source update 在出站阻断规则下仍返回 0（winget.exe 打包应用 WFP 豁免或 source update 吞错），离线阻断前提未在本环境得到防空转验证，该离线关键场景判为失败并记录于此。'
    }

    # manifest install under the block: reset the QA state's 7zip record and
    # lastApplied marker so THIS round cannot skip by state-match - winget must
    # actually run install --manifest against the loopback HTTP server while the
    # block rule is active. Assert public round outcome + winget category status
    # + entryExit + no task timeout + state record (never libSkipped/libSatisfied).
    Write-Evidence "--- apply RUN C: manifest install under the block rule (forced real winget apply, principal=$applyPrincipal) ---"
    $cBOffline = Get-OSyncConfig -Path $script:ConfigB
    $wsOffline = Get-OSyncState -Category 'winget' -Config $cBOffline
    $pkgKeysToRemove = @($wsOffline['winget'].Keys | Where-Object { [string]$_ -ieq '7zip.7zip' })
    foreach ($k in $pkgKeysToRemove) { $wsOffline['winget'].Remove($k) }
    $wsOffline.lastApplied['winget'] = '20200101T000000Z'
    Save-OSyncState -Category 'winget' -State $wsOffline -Config $cBOffline | Out-Null
    Write-Evidence "reset QA winget state record for 7zip.7zip (removed keys: $($pkgKeysToRemove.Count)) and lastApplied to 20200101T000000Z so run C executes a real install"

    $runC = Run-QaTaskAndWait -TaskName $script:ApplyTaskName -TimeoutMinutes 20 -ExpectedResultPath $applyResult
    Write-RunLogTail -Path $applyLog
    $sysC = $null
    if (-not $runC.TimedOut -and $runC.ResultFresh -and (Test-Path -LiteralPath $applyResult -PathType Leaf)) {
        $sysC = ConvertFrom-E2EJson -Text ([System.IO.File]::ReadAllText($applyResult))
        Write-Evidence "apply run C result JSON: entryExit=$($sysC.entryExit) entryOutcome=$($sysC.entryOutcome) entryWingetStatus=$($sysC.entryWingetStatus) libOk=$($sysC.libOk) libSatisfied=$($sysC.libSatisfied) libSkipped=$($sysC.libSkipped) libFailed=$($sysC.libFailed) libError=$($sysC.libError)"
    }
    $cBAfter = Get-OSyncConfig -Path $script:ConfigB
    $stAfterC = Get-OSyncState -Category 'winget' -Config $cBAfter
    $pkgRecorded = $false
    foreach ($pk in @($stAfterC['winget'].Keys)) {
        if ([string]$pk -ieq '7zip.7zip') {
            $rec = $stAfterC['winget'][$pk]
            if ($null -ne $rec -and ([string]$rec['version']).StartsWith('26.06')) { $pkgRecorded = $true }
        }
    }
    $stateStampOk = ([string]$stAfterC.lastApplied.winget -eq [string]$script:ExportedAtUtc)
    # (the wrapper's post-entry lib call is expected to state-match/skip AFTER the
    # entry round already installed the package - so assert on the entry round's
    # public outcome/status + lib failure-free check + state record, never libSkipped)
    $offlineOk = (-not $runC.TimedOut -and $runC.ResultFresh -and $runC.LastTaskResult -eq 0 -and
        $null -ne $sysC -and $null -eq $sysC.fatal -and $sysC.entryExit -eq 0 -and
        $sysC.entryOutcome -eq 'ok' -and $sysC.entryWingetStatus -eq 'ok' -and
        ([int]$sysC.libFailed -eq 0) -and
        $pkgRecorded -and $stateStampOk)
    Assert-E2E $offlineOk 'offline simulation: manifest install SUCCEEDS under the block rule (real round apply + state record)' "(task result $($runC.LastTaskResult) timedOut=$($runC.TimedOut) entryExit=$($sysC.entryExit) entryOutcome=$($sysC.entryOutcome) wingetStatus=$($sysC.entryWingetStatus) pkgRecorded=$pkgRecorded stateStampOk=$stateStampOk)"
    $script:SevenZipInstalledByQa = (-not $script:SevenZipWasPresent)

    # delete the rule
    Remove-WingetBlockRule
    Assert-E2EFatal ($null -eq (Get-NetFirewallRule -DisplayName $script:BlockRuleName -ErrorAction SilentlyContinue)) 'firewall BLOCK rule deleted'

    # --- fixture package retained (NEVER auto-uninstalled by this QA) ---
    Write-Evidence "fixture 7zip 26.06 LEFT INSTALLED after offline verification (manual cleanup only)"

    # =====================================================================
    # FULL PESTER REGRESSION (opt-in via -RunFullRegression, both shells)
    # =====================================================================
    if ($RunFullRegression) {
        Write-Evidence ""
        Write-Evidence "=== FULL PESTER REGRESSION (RunFullRegression, PS 5.1 + pwsh 7) ==="
        $runnerBody = @'
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$pesterDirs = @(Get-Module -Name Pester -ListAvailable | Where-Object { $_.Version -ge [version]'5.0.0' } | Sort-Object Version -Descending | ForEach-Object { $_.ModuleBase }) + @((Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell\Modules\Pester\5.9.1'))
foreach ($pd in $pesterDirs) { if ((Test-Path -LiteralPath (Join-Path $pd 'Pester.psd1')) -and (Test-Path -LiteralPath (Join-Path $pd 'Pester.ps1'))) { Import-Module (Join-Path $pd 'Pester.psd1') -Force; break } }
Write-Output ("PSMAJOR=" + $PSVersionTable.PSVersion.Major)
try {
    $r = Invoke-Pester -Path '__TESTS_DIR__' -PassThru
    Write-Output ("Passed=" + $r.PassedCount + " Failed=" + $r.FailedCount)
    if ($r.FailedCount -gt 0 -or $r.PassedCount -le 0) { exit 1 } else { exit 0 }
}
catch {
    Write-Error ("PESTER FATAL: " + $_.Exception.Message)
    exit 1
}
'@
        $runnerBody = $runnerBody.Replace('__TESTS_DIR__', (Join-Path $repo 'tests'))
        $runner51 = Join-Path $runsDir 'run-pester-51.ps1'
        $runner7 = Join-Path $runsDir 'run-pester-7.ps1'
        [System.IO.File]::WriteAllText($runner51, $runnerBody, $script:Utf8Bom)
        [System.IO.File]::WriteAllText($runner7, $runnerBody, $script:Utf8Bom)

        $ps51Exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $pester51Out = Join-Path $runsDir 'pester-51.out.log'
        $pester51Err = Join-Path $runsDir 'pester-51.err.log'
        $t0 = Get-Date
        $codeP51 = Invoke-ChildRun -Name pester51 -ExePath $ps51Exe -File $runner51 `
            -Args @() -OutLog $pester51Out -ErrLog $pester51Err -WorkingDirectory $repo -TimeoutMs 5400000
        $el = (Get-Date) - $t0
        Write-Evidence "Pester PS 5.1 child exit: $codeP51 (elapsed $([int]$el.TotalMinutes) min $($el.Seconds) s)"
        Write-RunLogTail -Path $pester51Out -Lines 15
        Write-RunLogTail -Path $pester51Err -Lines 10
        $p51Text = ''
        if (Test-Path -LiteralPath $pester51Out -PathType Leaf) { $p51Text = [System.IO.File]::ReadAllText($pester51Out) }
        $m51 = [regex]::Match($p51Text, 'Passed=(\d+)\s+Failed=(\d+)')
        $pm51 = [regex]::Match($p51Text, 'PSMAJOR=(\d+)')
        Assert-E2E ($codeP51 -eq 0) 'Pester full suite child process exits 0 under powershell.exe 5.1' "(exit $codeP51)"
        Assert-E2E ($pm51.Success -and [int]$pm51.Groups[1].Value -eq 5) 'Pester 5.1 child confirmed PSMAJOR=5' "(match=$($pm51.Value))"
        Assert-E2E ($m51.Success -and [int]$m51.Groups[2].Value -eq 0 -and [int]$m51.Groups[1].Value -gt 0) 'Pester full suite green under powershell.exe 5.1 (Failed=0, Passed>0)' "(match=$($m51.Value))"

        $pwshCmd = Get-Command pwsh.exe -ErrorAction SilentlyContinue
        if ($null -eq $pwshCmd) { $pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue }
        $pwshExe = if ($null -ne $pwshCmd) { [string]$pwshCmd.Source } else { '' }
        Assert-E2EFatal (-not [string]::IsNullOrWhiteSpace($pwshExe) -and (Test-Path -LiteralPath $pwshExe -PathType Leaf)) 'pwsh resolved to an existing executable path' "(got '$pwshExe')"
        $pester7Out = Join-Path $runsDir 'pester-7.out.log'
        $pester7Err = Join-Path $runsDir 'pester-7.err.log'
        $t0 = Get-Date
        $codeP7 = Invoke-ChildRun -Name pester7 -ExePath $pwshExe -File $runner7 `
            -Args @() -OutLog $pester7Out -ErrLog $pester7Err -WorkingDirectory $repo -TimeoutMs 5400000
        $el = (Get-Date) - $t0
        Write-Evidence "Pester pwsh 7 child exit: $codeP7 (exe=$pwshExe, elapsed $([int]$el.TotalMinutes) min $($el.Seconds) s)"
        Write-RunLogTail -Path $pester7Out -Lines 15
        Write-RunLogTail -Path $pester7Err -Lines 10
        $p7Text = ''
        if (Test-Path -LiteralPath $pester7Out -PathType Leaf) { $p7Text = [System.IO.File]::ReadAllText($pester7Out) }
        $m7 = [regex]::Match($p7Text, 'Passed=(\d+)\s+Failed=(\d+)')
        $pm7 = [regex]::Match($p7Text, 'PSMAJOR=(\d+)')
        Assert-E2E ($codeP7 -eq 0) 'Pester full suite child process exits 0 under pwsh 7' "(exit $codeP7)"
        Assert-E2E ($pm7.Success -and [int]$pm7.Groups[1].Value -eq 7) 'Pester pwsh 7 child confirmed PSMAJOR=7' "(match=$($pm7.Value))"
        Assert-E2E ($m7.Success -and [int]$m7.Groups[2].Value -eq 0 -and [int]$m7.Groups[1].Value -gt 0) 'Pester full suite green under pwsh 7 (Failed=0, Passed>0)' "(match=$($m7.Value))"
    }
    else {
        Write-Evidence "SKIP: full Pester regression (default off; pass -RunFullRegression to enable)"
    }
}
catch {
    $script:MainFailed = $true
    $script:FailCount++
    $err = $_.Exception.Message
    Write-Evidence "E2E FATAL: $err"
    Write-Evidence "E2E FATAL TYPE: $($_.Exception.GetType().FullName)"
    Write-Evidence "E2E FATAL STACK: $($_.ScriptStackTrace)"
}
finally {
    # -----------------------------------------------------------------------
    # HYGIENE cleanup + restore assertions - ALWAYS runs BEFORE result/DoneFile.
    # Production task names are NEVER unconditionally unregistered: they are
    # restored from pre-run XML only when $script:ProdApplyTasksTouched is true.
    # -----------------------------------------------------------------------
    Write-Evidence ""
    Write-Evidence "=== HYGIENE CLEANUP / RESTORE ==="

    try { Remove-WingetBlockRule } catch { Assert-E2E $false 'cleanup: firewall block rule removal threw' "($($_.Exception.Message))" }
    Assert-E2E ($null -eq (Get-NetFirewallRule -DisplayName $script:BlockRuleName -ErrorAction SilentlyContinue)) 'cleanup: firewall BLOCK rule absent'

    if ($script:ProdApplyTasksTouched) {
        try { Restore-ProductionApplyTasks } catch { Assert-E2E $false 'cleanup: production apply task restore threw' "($($_.Exception.Message))"; $script:ProdApplyTasksTouched = $false }
    }
    else {
        Write-Evidence "production apply tasks not touched (or already restored) - no Unregister-ScheduledTask issued on them"
    }

    $qaTaskNames = @($script:ApplyTaskName, $script:SmokeTaskName, 'PakageSync-WingetSettings-QA20', 'PakageSync-WingetSettings-QA20b', 'PakageSync-Verdaccio-QA20', 'PakageSync-Verdaccio-QA20b')
    foreach ($qaName in $qaTaskNames) {
        try { Unregister-QaTask -TaskName $qaName } catch { Assert-E2E $false "cleanup: QA task '$qaName' unregister threw" "($($_.Exception.Message))" }
    }
    try { Stop-QaTaskProcesses } catch { Write-Evidence "cleanup: Stop-QaTaskProcesses note: $($_.Exception.Message)" }
    $leftoverQaTasks = @($qaTaskNames | Where-Object { $null -ne (Get-ScheduledTask -TaskName $_ -ErrorAction SilentlyContinue) })
    Assert-E2E ($leftoverQaTasks.Count -eq 0) 'cleanup: all QA tasks unregistered' "(leftover=$($leftoverQaTasks -join ','))"

    if ($script:SevenZipInstalledByQa) {
        Write-Evidence "cleanup: fixture 7zip 26.06 left installed (NEVER auto-uninstalled by this QA; manual: winget uninstall --id 7zip.7zip -e --version 26.06)"
    }

    # Restore A's winget admin_settings (even if main flow aborted before try).
    if ($null -ne $script:SettingsBackupDir -and $script:SettingsBackupDir -ne '' -and (Test-Path -LiteralPath $script:SettingsBackupDir)) {
        try { Restore-AdminSettings } catch { Assert-E2E $false 'cleanup: admin_settings restore threw' "($($_.Exception.Message))" }
    }

    # C:\PakageSync family and repo README.md must be byte/metadata-unchanged.
    try {
        $afterSnap = Get-CPakageFamilySnapshot
        $snapOk = ($null -ne $script:CPakageSnapshotBefore -and @($script:CPakageSnapshotBefore).Count -eq $afterSnap.Count)
        if ($snapOk) {
            for ($i = 0; $i -lt $afterSnap.Count; $i++) {
                $b = $script:CPakageSnapshotBefore[$i]; $a = $afterSnap[$i]
                if ($b.Path -ne $a.Path -or $b.Exists -ne $a.Exists) { $snapOk = $false; break }
                if ($b.Exists -and ($b.TopCount -ne $a.TopCount -or $b.FileCount -ne $a.FileCount -or $b.MaxWriteTicksUtc -ne $a.MaxWriteTicksUtc)) { $snapOk = $false; break }
            }
        }
        foreach ($s in $afterSnap) {
            Write-Evidence "post-QA $($s.Path) snapshot: Exists=$($s.Exists) TopCount=$($s.TopCount) FileCount=$($s.FileCount) MaxWriteTicksUtc=$($s.MaxWriteTicksUtc)"
        }
        Assert-E2E $snapOk 'C:\PakageSync (.new/.old) family snapshot unchanged (existence + file counts + max write time)'
    }
    catch {
        Assert-E2E $false 'C:\PakageSync snapshot comparison succeeded' "($($_.Exception.Message))"
    }

    try {
        $readmePath = Join-Path $script:Repo 'README.md'
        $readmeHashAfter = if (Test-Path -LiteralPath $readmePath -PathType Leaf) { (Get-FileHash -LiteralPath $readmePath -Algorithm SHA256 -ErrorAction Stop).Hash } else { '<absent>' }
        Assert-E2E ($readmeHashAfter -eq $script:ReadmeHashBefore) 'repo README.md unchanged (SHA256)'
    }
    catch {
        Assert-E2E $false 'repo README.md hash check succeeded' "($($_.Exception.Message))"
    }

    if (-not $KeepArtifacts) {
        Write-Evidence "self-cleanup: removing landing dir $LandingRoot"
        try {
            $null = & icacls.exe $LandingRoot /reset /T /C 2>&1
            Get-ChildItem -LiteralPath $LandingRoot -Recurse -Force -File -ErrorAction SilentlyContinue |
                Where-Object { $_.IsReadOnly } | ForEach-Object { $_.IsReadOnly = $false }
            Remove-Item -LiteralPath $LandingRoot -Recurse -Force -ErrorAction SilentlyContinue
            Assert-E2E (-not (Test-Path -LiteralPath $LandingRoot)) 'landing dir removed in cleanup' "($LandingRoot)"
        }
        catch {
            Assert-E2E $false 'landing dir cleanup succeeded' "($($_.Exception.Message))"
        }
    }
    else {
        Write-Evidence "KeepArtifacts set - landing dir retained: $LandingRoot"
    }
    Write-Evidence "===== todo 20 E2E end: $([datetime]::UtcNow.ToString('o')) ====="
}

# ---------------------------------------------------------------------------
# wrap-up: runs AFTER finally cleanup and its assertions complete.
# ---------------------------------------------------------------------------
$overall = ($script:FailCount -eq 0) -and (-not $script:MainFailed)
$exitCode = 1
if ($overall) { $exitCode = 0 }
Write-Evidence ""
Write-Evidence "===== E2E RESULT: $(if ($overall) { 'PASS' } else { 'FAIL' }) (pass=$script:PassCount fail=$script:FailCount findings=$script:FindingsCount) ====="
try {
    Write-E2EDoneFile -Path $DoneFile -ExitCode $exitCode
}
catch {
    Write-Error "failed to write DoneFile '$DoneFile': $($_.Exception.Message)"
    exit 1
}
exit $exitCode