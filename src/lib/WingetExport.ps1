#Requires -Version 5.1
<#
  WingetExport.ps1 - A-side winget whitelist download + YAML InstallerUrl rewrite.
  Windows PowerShell 5.1 compatible: no PS7-only syntax.

  OBSERVED `winget download` ON-DISK LAYOUT (winget v1.29.290, observed 2026-09-03
  on this machine; captured golden fixture in tests\fixtures\winget\README.txt):

    * `winget download --download-directory <dir> ...` writes the selected
      installer(s) AND one generated manifest YAML per installer FLAT into
      <dir>. winget does NOT create a package-Id subfolder of its own, so this
      library passes a PER-PACKAGE directory (<staging>\winget\<Id>) as
      --download-directory.
    * Generated YAML filename pattern (real observed example):
          7-Zip_26.02_Machine_X64_wix_zh-CN.yaml
      i.e. <PackageName>_<Version>_<Scope(Machine|User)>_<Arch>_<InstallerType>_<Locale>.yaml
      The downloaded installer file has the SAME STEM with its real extension:
          7-Zip_26.02_Machine_X64_wix_zh-CN.msi
      The installer stem is NOT derived from the original InstallerUrl filename
      (winget renames the file); it is always the YAML's sibling with the same stem.
    * The generated YAML is a MERGED manifest (ManifestType: merged) with an
      Installers: list; each installer node carries its own InstallerUrl: and
      InstallerSha256:.
    * Package dependencies are downloaded into a Dependencies\ SUBDIRECTORY of
      the download-directory, each dependency installer getting its own
      generated YAML next to it (winget-cli PR #3376 + #3448). The rewrite
      below therefore walks ALL *.yaml recursively, INCLUDING Dependencies\
      subfolders. `--skip-dependencies` exists but is NOT passed: B needs the
      dependency installers too.

  URL contract (matches PackageSync.md method A and src\lib\HttpServer.ps1):
      http://<httpBind>:<httpPort>/winget/<Id>/<rel-path-from-Id-dir>
    - forward slashes only,
    - every URL-path segment percent-encoded via Uri.EscapeDataString
      (space -> %20, '#' -> %23, '+' -> %2B, ...); the HttpListener server
      percent-decodes before resolving (Oracle m-1).
    - InstallerSha256 is NEVER touched (B-side hash verification depends on it).
#>

function ConvertTo-OSyncUrlPathSegment {
    <#
    .SYNOPSIS
    Percent-encodes ONE URL-path segment (RFC 3986 unreserved characters kept).

    .DESCRIPTION
    Uri.EscapeDataString encodes space, '#', '+', '%' and every other
    non-unreserved character while leaving A-Z a-z 0-9 - . _ ~ alone. The
    HttpListener side decodes with Uri.UnescapeDataString before path
    resolution, so the two are symmetric (Oracle m-1).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Segment
    )

    return [Uri]::EscapeDataString($Segment)
}

function Get-OSyncWingetLocalUrl {
    <#
    .SYNOPSIS
    Builds the localhost URL for one installer file inside a package directory.

    .DESCRIPTION
    Format: http://<HttpBind>:<HttpPort>/winget/<Id>/<segments>
    Backslashes in RelativePath are normalized to forward slashes and every
    path segment is percent-encoded individually (slashes stay slashes).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RelativePath,

        [Parameter(Mandatory = $true)]
        [string]$Id,

        [Parameter(Mandatory = $true)]
        [string]$HttpBind,

        [Parameter(Mandatory = $true)]
        [int]$HttpPort
    )

    $forward = $RelativePath -replace '\\', '/'
    $encodedSegments = @($forward -split '/') | ForEach-Object {
        ConvertTo-OSyncUrlPathSegment -Segment $_
    }
    $encodedId = ConvertTo-OSyncUrlPathSegment -Segment $Id

    return ('http://{0}:{1}/winget/{2}/{3}' -f $HttpBind, $HttpPort, $encodedId, ($encodedSegments -join '/'))
}

function Get-OSyncWingetInstallerPath {
    <#
    .SYNOPSIS
    Maps a generated manifest YAML to its on-disk installer file.

    .DESCRIPTION
    Per the observed layout, the installer is the YAML's sibling file with the
    SAME STEM (filename without extension) and any extension other than .yaml.
    Returns $null when no such file exists.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$YamlPath
    )

    $dir = Split-Path -Parent $YamlPath
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($YamlPath)

    $candidates = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object {
        $_.Extension -cne '.yaml' -and
        [System.IO.Path]::GetFileNameWithoutExtension($_.FullName) -ceq $stem
    } | Sort-Object -Property Name)

    if ($candidates.Count -eq 0) {
        return $null
    }
    return $candidates[0].FullName
}

function Get-OSyncWingetYamlUrls {
    <#
    .SYNOPSIS
    Extracts every URL written under InstallerUrl: and InstallerFallbackUrls:
    keys (including every list item) from a manifest YAML text.

    .DESCRIPTION
    Line-based state machine: a plain `InstallerFallbackUrls:` key starts a
    block whose `- <url>` list items are collected until the first non-list
    line. Flow-style `InstallerFallbackUrls: [a, b]` is handled as well.
    No other keys (IconUrl, DocumentUrl, PackageUrl, ...) are touched.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Text
    )

    $urls = @()
    $inFallback = $false

    # Split on LF keeping empty trailing entries ([regex]::Split does not
    # swallow them the way the -split operator does).
    foreach ($rawLine in [regex]::Split($Text, "\n")) {
        $line = $rawLine.TrimEnd("`r")

        if ($inFallback) {
            if ($line -match '^\s*-\s+(\S.*?)\s*$') {
                $urls += $Matches[1]
                continue
            }
            $inFallback = $false
        }

        # Flow-style sequence: InstallerFallbackUrls: [url1, url2]
        if ($line -match '^\s*InstallerFallbackUrls:\s*\[(.*)\]\s*$') {
            $inner = $Matches[1].Trim()
            if ($inner.Length -gt 0) {
                foreach ($part in ($inner -split ',')) {
                    $u = $part.Trim().Trim('"').Trim("'")
                    if ($u.Length -gt 0) {
                        $urls += $u
                    }
                }
            }
            continue
        }

        # Block-style sequence start: InstallerFallbackUrls:
        if ($line -match '^\s*InstallerFallbackUrls:\s*$') {
            $inFallback = $true
            continue
        }

        # Plain scalar: InstallerUrl: <value> (may be single/double quoted).
        if ($line -match '^\s*InstallerUrl:\s+(.+)$') {
            $val = $Matches[1].Trim()
            if ($val.Length -ge 2 -and
                (($val[0] -eq '"' -and $val[$val.Length - 1] -eq '"') -or
                 ($val[0] -eq "'" -and $val[$val.Length - 1] -eq "'"))) {
                $val = $val.Substring(1, $val.Length - 2)
            }
            $urls += $val
        }
    }

    return $urls
}

function Test-OSyncWingetYamlNoLeak {
    <#
    .SYNOPSIS
    Leak assertion: every InstallerUrl: / InstallerFallbackUrls: value in the
    YAML must point at 127.0.0.1 or localhost, else returns $false.

    .DESCRIPTION
    Enforced at export time (fatal) and in Pester unit tests. The export is
    considered broken when any installer URL would reach the internet - B is
    an air-gapped machine and such a URL can never be served locally.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Text
    )

    $urls = @(Get-OSyncWingetYamlUrls -Text $Text)
    $offenders = @($urls | Where-Object { $_ -notmatch '^https?://(127\.0\.0\.1|localhost)(:\d+)?(/|$)' })

    if ($offenders.Count -gt 0) {
        Write-Warning ("Test-OSyncWingetYamlNoLeak: {0} installer URL(s) do not point at 127.0.0.1/localhost: {1}" -f $offenders.Count, ($offenders -join ' | '))
        return $false
    }
    return $true
}

function ConvertTo-OSyncWingetYamlContent {
    <#
    .SYNOPSIS
    Rewrites every InstallerUrl: scalar value and every InstallerFallbackUrls:
    list item in one manifest YAML to the localhost URL of its on-disk
    installer, and returns the rewritten text.

    .DESCRIPTION
    Mapping rule (observed layout): the YAML's installer is the sibling file
    with the same stem. Its path relative to the package Id directory becomes
    the URL path (forward slashes, percent-encoded segments). ALL URLs in the
    file are replaced with that one local URL (winget's generated merged
    manifest references exactly one downloaded installer per YAML - PR #3448).
    InstallerSha256 and every other key are left byte-identical.

    Throws when no sibling installer exists - a manifest that cannot be mapped
    to a locally served file must fail loudly instead of shipping an external
    URL (leak guard).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$YamlPath,

        [Parameter(Mandatory = $true)]
        [string]$IdDir,

        [Parameter(Mandatory = $true)]
        [string]$Id,

        [Parameter(Mandatory = $true)]
        [string]$HttpBind,

        [Parameter(Mandatory = $true)]
        [int]$HttpPort
    )

    $installer = Get-OSyncWingetInstallerPath -YamlPath $YamlPath
    if ($null -eq $installer) {
        throw "ConvertTo-OSyncWingetYamlContent: no on-disk installer file found next to manifest '$YamlPath' (expected a sibling with the same stem). Refusing to rewrite."
    }

    # Relative path from the Id directory (PS 5.1 has no [IO.Path]::GetRelativePath).
    $idDirFull = [System.IO.Path]::GetFullPath($IdDir).TrimEnd('\') + '\'
    $installerFull = [System.IO.Path]::GetFullPath($installer)
    if (-not $installerFull.StartsWith($idDirFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "ConvertTo-OSyncWingetYamlContent: installer '$installerFull' is outside the package directory '$idDirFull'."
    }
    $relativePath = $installerFull.Substring($idDirFull.Length)

    $localUrl = Get-OSyncWingetLocalUrl -RelativePath $relativePath -Id $Id -HttpBind $HttpBind -HttpPort $HttpPort

    $text = [System.IO.File]::ReadAllText($YamlPath, [System.Text.Encoding]::UTF8)
    # winget writes CRLF; keep whatever the file uses.
    $newline = "`n"
    if ($text.Contains("`r`n")) {
        $newline = "`r`n"
    }

    $outLines = @()
    $inFallback = $false
    foreach ($rawLine in [regex]::Split($text, "\n")) {
        $line = $rawLine.TrimEnd("`r")

        if ($inFallback) {
            # Fallback list item: '- <url>' - continue the block and rewrite.
            if ($line -match '^(\s*-\s+)(\S.*?)\s*$') {
                $line = $Matches[1] + $localUrl
                $outLines += $line
                continue
            }
            $inFallback = $false
        }

        # Flow-style sequence: InstallerFallbackUrls: [url1, url2]
        if ($line -match '^(\s*InstallerFallbackUrls:\s*\[)(.*)(\]\s*)$') {
            $inner = $Matches[2].Trim()
            if ($inner.Length -gt 0) {
                $parts = @($inner -split ',')
                $rewritten = @()
                foreach ($part in $parts) {
                    $u = $part.Trim()
                    $quote = ''
                    if ($u.Length -ge 2 -and (($u[0] -eq '"' -and $u[$u.Length - 1] -eq '"') -or ($u[0] -eq "'" -and $u[$u.Length - 1] -eq "'"))) {
                        $quote = $u[0].ToString()
                    }
                    $rewritten += ($quote + $localUrl + $quote)
                }
                $line = $Matches[1] + ($rewritten -join ', ') + $Matches[3]
            }
            $outLines += $line
            continue
        }

        # Block-style sequence start: InstallerFallbackUrls:
        if ($line -match '^\s*InstallerFallbackUrls:\s*$') {
            $inFallback = $true
            $outLines += $line
            continue
        }

        # Plain scalar: InstallerUrl: <value> (quotes preserved, value replaced).
        $m = [regex]::Match($line, '^(\s*InstallerUrl:\s*)(.+)$')
        if ($m.Success) {
            $val = $m.Groups[2].Value.Trim()
            $quote = ''
            if ($val.Length -ge 2 -and (($val[0] -eq '"' -and $val[$val.Length - 1] -eq '"') -or ($val[0] -eq "'" -and $val[$val.Length - 1] -eq "'"))) {
                $quote = $val[0].ToString()
            }
            $line = $m.Groups[1].Value + $quote + $localUrl + $quote
        }

        $outLines += $line
    }

    # [regex]::Split above keeps trailing empty entries, so a trailing newline
    # in the source is represented by a final '' element and the join restores
    # it exactly - no extra newline may be appended here.
    $rewritten = $outLines -join $newline

    # Write back UTF-8 WITH BOM (PS 5.1 / winget both handle BOM fine).
    [System.IO.File]::WriteAllText($YamlPath, $rewritten, (New-Object System.Text.UTF8Encoding($true)))

    return $rewritten
}

function Get-OSyncWingetPackagesTxtContent {
    <#
    .SYNOPSIS
    Renders the packages.txt content: only IDs that downloaded successfully
    this round (failed packages must not enter the B-side install list,
    Oracle r7-10). Entries use Id[@version] [user|machine]; the optional
    OkScopes map records the actual successful download scope so B receives
    an actionable target even when a user-first attempt escalated to machine.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)]
        $ParsedList,

        # NOT mandatory: PS 5.1 refuses to bind an empty array to a mandatory
        # [string[]] parameter ("Cannot bind argument ... because it is an
        # empty array"), and an all-failed export round legitimately passes
        # zero ok IDs.
        [Parameter(Mandatory = $false)]
        [string[]]$OkIds = @(),

        [Parameter(Mandatory = $false)]
        [System.Collections.IDictionary]$OkScopes
    )

    $lines = @()
    foreach ($entry in @($ParsedList)) {
        if ($OkIds -contains $entry.Id) {
            $line = [string]$entry.Id
            if ($null -ne $entry.Version -and $entry.Version.Trim().Length -gt 0) {
                $line += ('@{0}' -f $entry.Version)
            }
            $scope = [string]$entry.Scope
            $key = $entry.Id.ToLowerInvariant()
            if ($null -ne $OkScopes -and $OkScopes.Contains($key)) {
                $scope = [string]$OkScopes[$key]['Scope']
            }
            if ($scope -match '^(?i:user|machine)$') {
                $line += (' {0}' -f $scope.ToLowerInvariant())
            }
            $lines += $line
        }
    }
    return $lines
}

function Invoke-OSyncWingetDownload {
    <#
    .SYNOPSIS
    Runs one `winget download` invocation with a hard timeout (unattended
    export must not hang forever on a stalled ISV host).

    .DESCRIPTION
    Uses [System.Diagnostics.Process] + ProcessStartInfo instead of
    Start-Process: under Windows PowerShell 5.1, Start-Process with
    -RedirectStandardOutput/-RedirectStandardError returns a Process object
    whose ExitCode property is ALWAYS $null (PowerShell issue #3028), which
    would silently turn every download into a "failed" record. ProcessStartInfo
    populates ExitCode correctly on both PS 5.1 and pwsh 7.

    Both pipes are consumed line-by-line via DataReceived events handled by
    the compiled OSyncStreamPump helper (a scriptblock handler is NOT an
    option: the events fire on threadpool threads without a PowerShell
    runspace and would crash the process). Every line is appended to an
    in-memory buffer (trimmed to the tail before being returned for the
    export report); when -Echo is on, lines are ALSO forwarded to the
    console, throttled to one per 250ms and collapsed at CR so winget's
    CR-redrawn progress bars produce a steady trickle instead of a screen
    flood. On timeout the process is killed and TimedOut is set.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$WingetExe,

        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 900000,

        # Forward a throttled live view of the winget output to the console.
        [Parameter(Mandatory = $false)]
        [bool]$Echo = $false
    )

    # Build the command line: quote any argument that contains whitespace and
    # is not already quoted (the download-directory arrives pre-quoted).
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
    # winget writes UTF-8 to a redirected pipe regardless of the console
    # codepage (verified empirically: '已找到' arrives as E5 B7 B2...). The
    # default reader encoding is the console output codepage (e.g. GBK/936),
    # which mojibake's that into '宸叉壘鍒' - pin both streams to UTF-8.
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = [System.Diagnostics.Process]::Start($psi)

    # Drain both pipes via DataReceived events so a chatty winget cannot
    # deadlock on a full pipe buffer while we wait. The events fire on
    # threadpool threads WITHOUT a PowerShell runspace, so a scriptblock
    # handler would crash the process ("no Runspace available") - the
    # handler is a compiled C# pump (OSyncStreamPump) instead, with all
    # shared state lock-guarded and console output via Console.WriteLine.
    if (-not ('OSyncStreamPump' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Text;

public sealed class OSyncStreamPump
{
    private readonly StringBuilder _buffer = new StringBuilder();
    private readonly object _sync = new object();
    private readonly bool _echo;
    private DateTime _lastEcho = DateTime.MinValue;
    private bool _echoDead;

    public OSyncStreamPump(bool echo) { _echo = echo; }

    public void Attach(Process p)
    {
        p.OutputDataReceived += OnData;
        p.ErrorDataReceived += OnData;
        p.BeginOutputReadLine();
        p.BeginErrorReadLine();
    }

    private void OnData(object sender, DataReceivedEventArgs e)
    {
        if (e.Data == null) return;
        lock (_sync) { _buffer.AppendLine(e.Data); }
        if (!_echo || _echoDead) return;
        // winget redraws progress bars with CR: forward only the segment
        // after the last CR, and at most one line per 250ms.
        string text = e.Data;
        int cr = text.LastIndexOf('\r');
        if (cr >= 0) text = text.Substring(cr + 1);
        text = text.Trim();
        if (text.Length == 0) return;
        bool due = false;
        lock (_sync)
        {
            DateTime now = DateTime.UtcNow;
            if ((now - _lastEcho).TotalMilliseconds >= 250) { _lastEcho = now; due = true; }
        }
        if (due)
        {
            try { Console.WriteLine("  winget: " + text); }
            catch (System.IO.IOException) { _echoDead = true; }
        }
    }

    public string GetOutput()
    {
        lock (_sync) { return _buffer.ToString(); }
    }
}
'@
    }
    $pump = New-Object OSyncStreamPump($Echo)
    $pump.Attach($proc)

    $exited = $proc.WaitForExit($TimeoutMs)
    $exitCode = -1
    $timedOut = $false
    if ($exited) {
        # Parameterless WaitForExit also waits for the async event pump to
        # deliver the final buffered lines before the buffer is read.
        $proc.WaitForExit()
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

    return [pscustomobject]@{
        ExitCode = $exitCode
        TimedOut = $timedOut
        Output   = $pump.GetOutput()
    }
}

function Invoke-OSyncWingetDownloadWithRetry {
    <#
    .SYNOPSIS
    Runs a winget download with bounded retries for transient failures.

    .DESCRIPTION
    Mirrors Invoke-OSyncDownload's policy: 3 attempts total with 5s and 15s
    backoff. Only transient winget download/service exit codes are retried;
    deterministic selection errors such as version-not-found and
    no-applicable-installer return immediately so the caller can handle them.
    The per-package directory is cleared before every retry to prevent a
    partial first attempt from contaminating the next one.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$WingetExe,

        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [Parameter(Mandatory = $true)]
        [string]$DownloadDir,

        [Parameter(Mandatory = $true)]
        [string]$Id,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Version = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Scope = '',

        [Parameter(Mandatory = $false)]
        [bool]$Echo = $false,

        [Parameter(Mandatory = $false)]
        $Config,

        [Parameter(Mandatory = $false)]
        [int[]]$RetryDelays = @(5, 15)
    )

    $attempt = 1
    $totalAttempts = $RetryDelays.Count + 1
    $outputs = @()

    while ($true) {
        $result = Invoke-OSyncWingetDownload -WingetExe $WingetExe -Arguments $Arguments -Echo $Echo
        if (-not [string]::IsNullOrWhiteSpace([string]$result.Output)) {
            $outputs += ("[attempt {0}/{1}]`n{2}" -f $attempt, $totalAttempts, ([string]$result.Output).Trim())
        }

        $retryable = Test-OSyncWingetDownloadRetryable `
            -ExitCode $result.ExitCode -TimedOut:$result.TimedOut
        if ($result.ExitCode -eq 0 -or -not $retryable -or $attempt -ge $totalAttempts) {
            return [pscustomobject]@{
                ExitCode = $result.ExitCode
                TimedOut = $result.TimedOut
                Output   = ($outputs -join "`n")
                Attempts = $attempt
            }
        }

        $delay = $RetryDelays[$attempt - 1]
        $reason = Get-OSyncWingetDownloadFailureReason `
            -ExitCode $result.ExitCode -TimedOut:$result.TimedOut -Output $result.Output
        Write-OSyncLog -Category 'winget' -Level 'Warning' `
            -Message ("winget download attempt {0} of {1} failed for {2}@{3} (scope={4}, exit {5}, {6}) - retrying in {7}s" -f $attempt, $totalAttempts, $Id, $Version, $Scope, $result.ExitCode, $reason, $delay) `
            -Data @{ Id = $Id; Version = $Version; Scope = $Scope; Attempt = $attempt; TotalAttempts = $totalAttempts; ExitCode = $result.ExitCode; Reason = $reason; RetryDelaySeconds = $delay } `
            -Config $Config | Out-Null

        Start-Sleep -Seconds $delay
        if (Test-Path -LiteralPath $DownloadDir) {
            Remove-Item -Recurse -Force -LiteralPath $DownloadDir
        }
        New-Item -ItemType Directory -Path $DownloadDir -Force | Out-Null
        $attempt++
    }
}
function Get-OSyncLatestSuccessfulExport {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$StagingRoot
    )

    if ([string]::IsNullOrWhiteSpace($StagingRoot) -or
        -not (Test-Path -LiteralPath $StagingRoot -PathType Container)) {
        return $null
    }
    $generations = @(Get-ChildItem -LiteralPath $StagingRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\d{8}T\d{6}Z$' } |
        Sort-Object Name -Descending)
    foreach ($generation in $generations) {
        $reportPath = Join-Path $generation.FullName 'export-report.json'
        if (-not (Test-Path -LiteralPath $reportPath -PathType Leaf)) { continue }
        try {
            $report = ConvertFrom-RcJson -Text ([System.IO.File]::ReadAllText($reportPath))
            if ($null -eq $report -or $report -isnot [System.Collections.IDictionary] -or
                -not $report.ContainsKey('success') -or $true -ne [bool]$report['success']) {
                continue
            }
            if ($report.ContainsKey('stagingDir') -and -not [string]::IsNullOrWhiteSpace([string]$report['stagingDir'])) {
                $reported = [System.IO.Path]::GetFullPath([string]$report['stagingDir']).TrimEnd('\')
                $candidate = [System.IO.Path]::GetFullPath($generation.FullName).TrimEnd('\')
                if (-not [string]::Equals($reported, $candidate, [System.StringComparison]::OrdinalIgnoreCase)) {
                    continue
                }
            }
            return $generation.FullName
        }
        catch {
            continue
        }
    }
    return $null
}

function Copy-OSyncWingetReusedPackageLocalFirst {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]$Entry,
        [Parameter(Mandatory = $true)][string]$PkgStagingDir,
        [Parameter(Mandatory = $true)]$Config
    )

    $roots = @()
    $stagingRootProp = $Config.PSObject.Properties['stagingRoot']
    if ($null -ne $stagingRootProp -and -not [string]::IsNullOrWhiteSpace([string]$stagingRootProp.Value)) {
        $local = Get-OSyncLatestSuccessfulExport -StagingRoot ([string]$stagingRootProp.Value)
        if (-not [string]::IsNullOrWhiteSpace($local)) { $roots += $local }
    }
    $repoRoot = [string]$Config.repoRoot
    if ($roots -notcontains $repoRoot) { $roots += $repoRoot }

    foreach ($root in $roots) {
        $candidateConfig = $Config | Select-Object -Property *
        $candidateConfig.repoRoot = $root
        try {
            if (Copy-OSyncWingetReusedPackage -Entry $Entry -PkgStagingDir $PkgStagingDir -Config $candidateConfig) {
                return $true
            }
        }
        catch {
            Write-OSyncLog -Category 'winget' -Level 'Warning' `
                -Message ("reuse source '{0}' failed for {1} ({2}) - trying the next source" -f $root, $Entry.Id, $_.Exception.Message) `
                -Data @{ Id = $Entry.Id; ReuseRoot = $root; Error = $_.Exception.Message } -Config $Config | Out-Null
        }
        if (Test-Path -LiteralPath $PkgStagingDir) {
            Remove-Item -LiteralPath $PkgStagingDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    return $false
}

function Copy-OSyncWingetReusedPackage {
    <#
    .SYNOPSIS
    Incremental export: reuses a pinned entry from the selected local/repo
    source when it provably matches, skipping `winget download`.

    .DESCRIPTION
    All five gates must pass, otherwise the caller falls back to a real
    download (the fail-safe direction - reuse never ships anything the
    download path would not have produced):

      1. PIN     - the whitelist entry is pinned (Id@version). Unpinned
                   entries track "latest at export time" and always download.
      2. PRESENT - <repoRoot>\winget\<Id>\ and <repoRoot>\winget\files.json
                   both exist (first-ever run has nothing to reuse).
      3. INTACT  - every file of this package listed in the PREVIOUS
                   generation's files.json still exists with matching
                   bytes/sha256. Reuse must never carry a corrupted repo
                   payload forward into the next generation.
      4. VERSION - every TOP-LEVEL manifest YAML (Dependencies\ YAMLs belong
                   to OTHER packages and are excluded here) declares
                   PackageVersion == the pinned version.
      5. COUPLED - every InstallerUrl/InstallerFallbackUrls value still
                   points at the CURRENT httpBind:httpPort. The URL endpoint
                   is baked into the YAML at rewrite time, so a config
                   port/bind change since the last export forces a real
                   re-download (the rewrite stamps the new endpoint).

    On success the previous package directory is copied verbatim into
    -PkgStagingDir (already rewritten, already leak-asserted) and $true is
    returned. The staging files.json + index.json + Test-OSyncRepoIntegrity
    pipeline downstream is unchanged - the trust-root chain is identical
    whether the payload was downloaded or reused.

    Depends on ConvertFrom-RcJson / Get-RcSha256 (RepoContract.ps1) and
    Get-OSyncWingetYamlUrls (this file) - all loaded by OfflineSync.psm1 at
    runtime; Pester tests dot-source RepoContract.ps1 explicitly.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        $Entry,

        [Parameter(Mandatory = $true)]
        [string]$PkgStagingDir,

        [Parameter(Mandatory = $true)]
        $Config
    )

    # Gate 1: PIN.
    if ($null -eq $Entry.Version -or $Entry.Version.Trim().Length -eq 0) {
        return $false
    }

    # Gate 2: PRESENT.
    $repoWingetDir = Join-Path ([string]$Config.repoRoot) 'winget'
    $prevPkgDir = Join-Path $repoWingetDir $Entry.Id
    $prevFilesJson = Join-Path $repoWingetDir 'files.json'
    if (-not (Test-Path -LiteralPath $prevPkgDir -PathType Container)) { return $false }
    if (-not (Test-Path -LiteralPath $prevFilesJson -PathType Leaf)) { return $false }

    $manifest = $null
    try {
        $manifest = ConvertFrom-RcJson -Text ([System.IO.File]::ReadAllText($prevFilesJson))
    }
    catch {
        return $false
    }
    if ($null -eq $manifest -or -not ($manifest -is [System.Collections.IDictionary])) { return $false }

    # Gate 3: INTACT - per-file bytes + sha256 against the previous
    # generation's files.json (keys are '<Id>/<rel>' with forward slashes,
    # relative to the winget category dir).
    $idPrefix = ($Entry.Id + '/')
    $pkgRelPaths = @()
    foreach ($key in $manifest.Keys) {
        if (([string]$key).StartsWith($idPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $pkgRelPaths += [string]$key
        }
    }
    if ($pkgRelPaths.Count -eq 0) { return $false }

    foreach ($rel in $pkgRelPaths) {
        $meta = $manifest[$rel]
        $file = Join-Path $repoWingetDir $rel
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $false }
        if ($meta -is [System.Collections.IDictionary] -and $meta.ContainsKey('bytes')) {
            if ((Get-Item -LiteralPath $file -Force).Length -ne [int64]$meta['bytes']) { return $false }
        }
        if ($meta -is [System.Collections.IDictionary] -and $meta.ContainsKey('sha256')) {
            if ((Get-RcSha256 -Path $file) -ne [string]$meta['sha256']) { return $false }
        }
    }

    # Gates 4+5: VERSION (top-level YAMLs only) and COUPLED (every YAML).
    $prevPkgFull = [System.IO.Path]::GetFullPath($prevPkgDir).TrimEnd('\')
    $urlPrefix = ('http://{0}:{1}/' -f [string]$Config.httpBind, [int]$Config.httpPort)
    $yamls = @(Get-ChildItem -LiteralPath $prevPkgDir -Recurse -Filter '*.yaml' -File -ErrorAction SilentlyContinue)
    if ($yamls.Count -eq 0) { return $false }

    foreach ($yaml in $yamls) {
        $text = [System.IO.File]::ReadAllText($yaml.FullName, [System.Text.Encoding]::UTF8)

        $isTopLevel = ([System.IO.Path]::GetFullPath((Split-Path -Parent $yaml.FullName)).TrimEnd('\') -eq $prevPkgFull)
        if ($isTopLevel) {
            $m = [regex]::Match($text, '(?m)^PackageVersion:\s*(.+?)\s*$')
            if (-not $m.Success) { return $false }
            $prevVersion = $m.Groups[1].Value.Trim().Trim('"').Trim("'")
            if (-not [string]::Equals($prevVersion, $Entry.Version.Trim(), [System.StringComparison]::OrdinalIgnoreCase)) {
                return $false
            }
        }

        foreach ($url in @(Get-OSyncWingetYamlUrls -Text $text)) {
            if (-not $url.StartsWith($urlPrefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
        }
    }

    Copy-Item -LiteralPath $prevPkgDir -Destination $PkgStagingDir -Recurse -Force
    return $true
}

function Get-OSyncWingetPreviousExportReport {
    <#
    .SYNOPSIS
    Reads the LOCAL previous successful winget export report
    (<stagingRoot>\<gen>\reports\winget-export-report.json), or $null when
    there is none. The shared repo is never consulted: it does not publish
    per-category reports, so its payloads carry no scope provenance.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Config
    )

    $stagingRootProp = $Config.PSObject.Properties['stagingRoot']
    if ($null -eq $stagingRootProp -or [string]::IsNullOrWhiteSpace([string]$stagingRootProp.Value)) {
        return $null
    }
    $generation = Get-OSyncLatestSuccessfulExport -StagingRoot ([string]$stagingRootProp.Value)
    if ([string]::IsNullOrWhiteSpace($generation)) { return $null }
    $reportPath = Join-Path $generation 'reports\winget-export-report.json'
    if (-not (Test-Path -LiteralPath $reportPath -PathType Leaf)) { return $null }
    try {
        $report = ConvertFrom-RcJson -Text ([System.IO.File]::ReadAllText($reportPath))
        if ($null -eq $report -or $report -isnot [System.Collections.IDictionary]) { return $null }
        return $report
    }
    catch {
        return $null
    }
}

function Get-OSyncWingetReuseProvenance {
    <#
    .SYNOPSIS
    Scope provenance for a reuse candidate: proves from the LOCAL previous
    export report (-Report, read once per round by the caller) that this
    package's ScopeAttempts began with the requested scope and states the
    recorded actual Scope. Returns @{ Scope; ScopeAttempts } or $null when
    unprovable.

    .DESCRIPTION
    Unprovable covers: no local report, an old report without the
    Scope/ScopeAttempts fields, attempts that did not START with the requested
    scope, or a recorded Scope that is not among the attempts. Those candidates
    fall back to a real download - one conservative re-download per package;
    the new success generation then restores reuse.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        $Report,

        [Parameter(Mandatory = $true)]
        [string]$Id,

        [Parameter(Mandatory = $false)]
        [ValidateSet('user', 'machine')]
        [string]$PreferredScope = 'user'
    )

    if ($null -eq $Report) { return $null }

    $entry = $null
    foreach ($listName in @('ok', 'reused')) {
        if (-not $report.ContainsKey($listName)) { continue }
        $list = @($report[$listName])
        foreach ($item in $list) {
            if ($null -ne $item -and $item -is [System.Collections.IDictionary] -and
                [string]::Equals([string]$item['Id'], $Id, [System.StringComparison]::OrdinalIgnoreCase)) {
                $entry = $item
                break
            }
        }
        if ($null -ne $entry) { break }
    }
    if ($null -eq $entry) { return $null }

    $scope = [string]$entry['Scope']
    $attempts = @($entry['ScopeAttempts'] | ForEach-Object { [string]$_ })
    if ([string]::IsNullOrWhiteSpace($scope) -or $attempts.Count -eq 0) { return $null }
    # The attempts must start with the requested scope; the recorded actual
    # scope must be one of the attempts actually performed.
    if ($attempts[0] -ine $PreferredScope) { return $null }
    if ($attempts -notcontains $scope) { return $null }

    return [pscustomobject]@{ Scope = $scope; ScopeAttempts = $attempts }
}

function Export-OSyncWinget {
    <#
    .SYNOPSIS
    Downloads every whitelist entry with `winget download` into
    <StagingDir>\winget\<Id>\, rewrites every manifest YAML (including
    Dependencies\ subfolders) to serve installers from
    http://<httpBind>:<httpPort>/winget/<Id>/..., enforces the leak assertion,
    and writes <StagingDir>\winget\packages.txt with ONLY the successful IDs.

    .DESCRIPTION
    INCREMENTAL (P1): a PINNED entry whose previous payload passes every gate
    is copied from the latest successful local export, with <repoRoot> as the
    fallback source, instead of being re-downloaded. Reused IDs are reported in
    the report's reused array (with the provenance Scope/ScopeAttempts) and
    count as ok for packages.txt. A reuse-check failure in both sources falls
    back to a real download.

    TARGET SCOPE: every regular package prefers the A-side installed scope in
    its list entry; legacy unscoped entries start with user. Only a failed user
    attempt with "no applicable installer" (and a manifest that does not forbid
    machine scope) triggers ONE machine retry, after clearing the partial
    first-attempt directory. A first-attempt success never retries. The removed
    config.winget.scope key is never read. ok/reused entries carry the actual
    Scope and ScopeAttempts; failures keep ScopeAttempts too.

    Per-package download failures (non-zero exit, timeout, no manifest
    downloaded - including UA-403 blocks and nonexistent versions) are
    recorded in the report's failed array and processing CONTINUES with the
    next package. Transient download/service failures get 3 attempts total
    with 5s and 15s backoff. A rewrite/leak-assertion failure is a
    tool bug, not a per-package condition, and throws the whole export.

    Returns the export report object and writes it locally to
    <StagingDir>\reports\winget-export-report.json, outside the category manifest.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $ParsedList,

        [Parameter(Mandatory = $true)]
        [string]$StagingDir,

        [Parameter(Mandatory = $true)]
        $Config,

        # Test seam: unit tests inject a fake winget; production resolves
        # the real winget.exe via Resolve-OSyncWingetExePath.
        [Parameter(Mandatory = $false)]
        [string]$WingetExePath
    )

    $entries = @($ParsedList)
    if ($entries.Count -eq 0) {
        throw 'Export-OSyncWinget: ParsedList is empty - nothing to export.'
    }

    if (-not [string]::IsNullOrWhiteSpace($WingetExePath)) {
        $wingetExe = $WingetExePath
    }
    else {
        $wingetExe = Resolve-OSyncWingetExePath
        if ($null -eq $wingetExe) {
            throw 'Export-OSyncWinget: winget.exe not found under C:\Program Files\WindowsApps (App Installer not installed?).'
        }
    }

    $wingetDir = Join-Path $StagingDir 'winget'
    New-Item -ItemType Directory -Path $wingetDir -Force | Out-Null

    # Regular packages prefer their per-entry A-side installed scope. Legacy
    # unscoped entries start user and may retry machine once for the explicit
    # no-applicable-installer result. config.winget.scope is never read.
    $arch = [string]$Config.winget.architecture
    $httpBind = [string]$Config.httpBind
    $httpPort = [int]$Config.httpPort
    # Optional explicit proxy for `winget download` (winget's downloaders
    # ignore the per-user PAC script, so ISV hosts that need the proxy fail
    # without it). Absent/empty keeps winget's default behaviour.
    $wingetProxy = ''
    if ($null -ne $Config.winget -and $Config.winget.PSObject.Properties['proxy'] -and
        -not [string]::IsNullOrWhiteSpace([string]$Config.winget.proxy)) {
        $wingetProxy = ([string]$Config.winget.proxy).Trim()
    }

    $okIds = @{}
    $okScopes = @{}
    $failed = @()
    $reused = @()

    $wingetVersion = ''
    try {
        $versionOutput = & $wingetExe '--version' 2>&1 | Out-String
        $wingetVersion = $versionOutput.Trim()
    }
    catch {
        $wingetVersion = '(unknown)'
    }

    # Read the LOCAL previous report ONCE per round; it backs both the reuse
    # provenance gate and the reused-entry scope reporting.
    $prevReport = Get-OSyncWingetPreviousExportReport -Config $Config

    foreach ($entry in $entries) {
        $pkgDir = Join-Path $wingetDir $entry.Id
        $preferredScope = 'user'
        if ([string]$entry.Scope -in @('user', 'machine')) {
            $preferredScope = ([string]$entry.Scope).ToLowerInvariant()
        }

        # Stale-content guard: a previous partial download must not leak files
        # into this round's rewrite.
        if (Test-Path -LiteralPath $pkgDir) {
            Remove-Item -Recurse -Force -LiteralPath $pkgDir
        }

        # INCREMENTAL (P1): a pinned entry whose previous published payload is
        # provably unchanged and whose first attempt used this round's preferred
        # scope is reused instead of re-downloaded. An unprovable candidate -
        # old report, no local report, shared-repo-only payload - conservatively
        # falls back to a real download; the new success generation restores reuse.
        $reuseProv = Get-OSyncWingetReuseProvenance -Report $prevReport -Id $entry.Id -PreferredScope $preferredScope
        $reuseOk = $false
        if ($null -ne $reuseProv) {
            try {
                $reuseOk = Copy-OSyncWingetReusedPackageLocalFirst -Entry $entry -PkgStagingDir $pkgDir -Config $Config
            }
            catch {
                Write-OSyncLog -Category 'winget' -Level 'Warning' `
                    -Message ("reuse check for {0} failed ({1}) - falling back to download" -f $entry.Id, $_.Exception.Message) `
                    -Data @{ Id = $entry.Id; Error = $_.Exception.Message } -Config $Config | Out-Null
                $reuseOk = $false
            }
        }
        else {
            Write-OSyncLog -Category 'winget' -Level 'Info' `
                -Message ("winget package {0}: no matching scope provenance in the local previous export report (preferred={1}) - re-downloading once instead of reusing" -f $entry.Id, $preferredScope) `
                -Data @{ Id = $entry.Id } -Config $Config | Out-Null
        }
        if ($reuseOk) {
            $okIds[$entry.Id.ToLowerInvariant()] = $entry
            $okScopes[$entry.Id.ToLowerInvariant()] = @{
                Scope         = $reuseProv.Scope
                ScopeAttempts = @($reuseProv.ScopeAttempts)
            }
            $reused += [pscustomobject]@{
                Id            = $entry.Id
                Version       = $entry.Version
                Scope         = $reuseProv.Scope
                ScopeAttempts = @($reuseProv.ScopeAttempts)
            }
            Write-OSyncLog -Category 'winget' -Level 'Info' `
                -Message ("winget package {0}@{1} unchanged - reused previous published payload, download skipped" -f $entry.Id, $entry.Version) `
                -Data @{ Id = $entry.Id; Version = $entry.Version } -Config $Config | Out-Null
            continue
        }

        # The reuse attempt may have left a partial copy behind.
        if (Test-Path -LiteralPath $pkgDir) {
            Remove-Item -Recurse -Force -LiteralPath $pkgDir
        }
        New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null

        # --download-directory is quoted and placed LAST (also the contract
        # for the fake winget used in unit tests). Prefer the A-side installed
        # scope; legacy entries without scope retain the user-first fallback.
        $scopeUsed = $preferredScope
        $scopeAttempts = @($scopeUsed)
        $downloadArgs = @('download', '--id', $entry.Id, '-e')
        if ($null -ne $entry.Version -and $entry.Version.Trim().Length -gt 0) {
            $downloadArgs += @('-v', $entry.Version)
        }
        $downloadArgs += @(
            '--scope', $scopeUsed,
            '--source', 'winget',
            '--architecture', $arch,
            '--accept-package-agreements',
            '--accept-source-agreements',
            '--disable-interactivity'
        )
        if (-not [string]::IsNullOrWhiteSpace($wingetProxy)) {
            $downloadArgs += @('--proxy', $wingetProxy)
        }
        $downloadArgs += @('--download-directory', ('"{0}"' -f $pkgDir))

        # Write-OSyncLog RETURNS the JSONL path - pipe to Out-Null so the
        # export report object is the ONLY thing this function emits.
        Write-OSyncLog -Category 'winget' -Level 'Info' `
            -Message ("Downloading winget package {0} ({1})" -f $entry.Id, $entry.Version) `
            -Data @{ Id = $entry.Id; Version = $entry.Version; Scope = $scopeUsed } -Config $Config | Out-Null

        $echoOn = ($null -ne $Config -and $Config.PSObject.Properties['consoleEcho'] -and [bool]$Config.consoleEcho)
        $result = Invoke-OSyncWingetDownloadWithRetry `
            -WingetExe $wingetExe -Arguments $downloadArgs -DownloadDir $pkgDir `
            -Id $entry.Id -Version ([string]$entry.Version) -Scope $scopeUsed `
            -Echo $echoOn -Config $Config
        $totalDownloadAttempts = [int]$result.Attempts
        $attemptOutputs = @($result.Output)
        $yamls = @(Get-ChildItem -LiteralPath $pkgDir -Recurse -Filter '*.yaml' -File -ErrorAction SilentlyContinue)

        # A user-scope attempt may retry once with machine scope only for "no
        # applicable installer" (on the package itself OR on a pinned
        # machine-only dependency such as VCRedist), and never when the
        # manifest forbids machine scope (explicit Scope: user, or MSIX/AppX).
        # A preferred machine attempt never falls back to user.
        if ($scopeUsed -eq 'user' -and
            ((Test-OSyncWingetNoApplicableInstaller -ExitCode $result.ExitCode -Output $result.Output) -or
             (Test-OSyncWingetDependencyInstallerMissing -ExitCode $result.ExitCode -Output $result.Output)) -and
            -not (Test-OSyncWingetNeedsUserScope -PackageDir $pkgDir)) {
            if (Test-Path -LiteralPath $pkgDir) {
                Remove-Item -Recurse -Force -LiteralPath $pkgDir
            }
            New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
            $scopeUsed = 'machine'
            $scopeAttempts += $scopeUsed
            Write-OSyncLog -Category 'winget' -Level 'Info' `
                -Message ("winget package {0} has no applicable installer at scope 'user'; retrying once with scope 'machine'" -f $entry.Id) `
                -Data @{ Id = $entry.Id; Version = $entry.Version; Scope = 'machine'; PreviousExitCode = $result.ExitCode } -Config $Config | Out-Null

            $downloadArgs = @('download', '--id', $entry.Id, '-e')
            if ($null -ne $entry.Version -and $entry.Version.Trim().Length -gt 0) {
                $downloadArgs += @('-v', $entry.Version)
            }
            $downloadArgs += @(
                '--scope', $scopeUsed,
                '--source', 'winget',
                '--architecture', $arch,
                '--accept-package-agreements',
                '--accept-source-agreements',
                '--disable-interactivity'
            )
            if (-not [string]::IsNullOrWhiteSpace($wingetProxy)) {
                $downloadArgs += @('--proxy', $wingetProxy)
            }
            $downloadArgs += @('--download-directory', ('"{0}"' -f $pkgDir))
            $result = Invoke-OSyncWingetDownloadWithRetry `
                -WingetExe $wingetExe -Arguments $downloadArgs -DownloadDir $pkgDir `
                -Id $entry.Id -Version ([string]$entry.Version) -Scope $scopeUsed `
                -Echo $echoOn -Config $Config
            $totalDownloadAttempts += [int]$result.Attempts
            $attemptOutputs += $result.Output
            $yamls = @(Get-ChildItem -LiteralPath $pkgDir -Recurse -Filter '*.yaml' -File -ErrorAction SilentlyContinue)
        }

        if ($result.TimedOut -or $result.ExitCode -ne 0 -or $yamls.Count -eq 0) {
            $tail = ''
            $combinedOutput = (($attemptOutputs | Where-Object {
                    -not [string]::IsNullOrWhiteSpace([string]$_)
                }) -join "`n")
            if (-not [string]::IsNullOrWhiteSpace($combinedOutput)) {
                $tailLines = @($combinedOutput -split "`n")
                $tail = (($tailLines | Select-Object -Last 15) -join "`n").Trim()
            }
            $reason = Get-OSyncWingetDownloadFailureReason `
                -ExitCode $result.ExitCode -TimedOut:$result.TimedOut -Output $combinedOutput
            if ($result.ExitCode -eq 0 -and -not $result.TimedOut) {
                $reason = 'no manifest downloaded'
            }
            $failure = [pscustomobject]@{
                Id            = $entry.Id
                Version       = $entry.Version
                ExitCode      = $result.ExitCode
                Reason        = $reason
                ScopeAttempts    = $scopeAttempts
                DownloadAttempts = $totalDownloadAttempts
                Output           = $tail
            }
            $failed += $failure
            Write-OSyncLog -Category 'winget' -Level 'Warning' `
                -Message ("winget download FAILED for {0} (exit {1}, {2}) - recorded in report, continuing" -f $entry.Id, $result.ExitCode, $reason) `
                -Data $failure -Config $Config | Out-Null
            continue
        }

        # Rewrite + leak assertion. A failure here is a tool bug (the layout
        # diverged from the observed facts or the rewrite is broken), so it is
        # FATAL - never a silent per-package skip.
        try {
            foreach ($yaml in $yamls) {
                $rewritten = ConvertTo-OSyncWingetYamlContent `
                    -YamlPath $yaml.FullName -IdDir $pkgDir -Id $entry.Id `
                    -HttpBind $httpBind -HttpPort $httpPort
                if (-not (Test-OSyncWingetYamlNoLeak -Text $rewritten)) {
                    throw ("leak assertion failed for manifest '{0}' - rewritten YAML still contains a non-localhost InstallerUrl." -f $yaml.FullName)
                }
            }
        }
        catch {
            throw ("Export-OSyncWinget: YAML rewrite / leak assertion failed for package '{0}': {1}" -f $entry.Id, $_.Exception.Message)
        }

        $okIds[$entry.Id.ToLowerInvariant()] = $entry
        $okScopes[$entry.Id.ToLowerInvariant()] = @{
            Scope         = $scopeUsed
            ScopeAttempts = @($scopeAttempts)
        }
        Write-OSyncLog -Category 'winget' -Level 'Info' `
            -Message ("winget package {0} exported ({1} manifest(s) rewritten, scope={2}, attempts={3})" -f $entry.Id, $yamls.Count, $scopeUsed, ($scopeAttempts -join '->')) `
            -Data @{ Id = $entry.Id; Version = $entry.Version; Scope = $scopeUsed; ScopeAttempts = @($scopeAttempts); DownloadAttempts = $totalDownloadAttempts; Manifests = $yamls.Count } -Config $Config | Out-Null
    }

    # packages.txt: ONLY the IDs that downloaded successfully this round.
    $packagesLines = @(Get-OSyncWingetPackagesTxtContent -ParsedList $entries -OkIds @($okIds.Keys) -OkScopes $okScopes)
    $packagesTxtPath = Join-Path $wingetDir 'packages.txt'
    $packagesContent = $packagesLines -join "`r`n"
    if ($packagesLines.Count -gt 0) {
        $packagesContent += "`r`n"
    }
    [System.IO.File]::WriteAllText($packagesTxtPath, $packagesContent, (New-Object System.Text.UTF8Encoding($true)))

    $okReport = @()
    foreach ($entry in $entries) {
        if ($okIds.ContainsKey($entry.Id.ToLowerInvariant())) {
            $prov = $okScopes[$entry.Id.ToLowerInvariant()]
            $okReport += [pscustomobject]@{
                Id            = $entry.Id
                Version       = $entry.Version
                Scope         = $prov.Scope
                ScopeAttempts = @($prov.ScopeAttempts)
            }
        }
    }

    $report = [pscustomobject]@{
        category        = 'winget'
        wingetExeVersion = $wingetVersion
        ok              = $okReport
        reused          = $reused
        failed          = $failed
        packagesTxt     = $packagesTxtPath
    }

    $reportJson = ConvertTo-OSyncJson -InputObject $report
    $reportsDir = Join-Path $StagingDir 'reports'
    New-Item -ItemType Directory -Path $reportsDir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $reportsDir 'winget-export-report.json'), $reportJson, (New-Object System.Text.UTF8Encoding($true)))

    Write-OSyncLog -Category 'winget' -Level 'Info' `
        -Message ("winget export round done: {0} ok ({1} reused, {2} downloaded), {3} failed" -f $okReport.Count, $reused.Count, ($okReport.Count - $reused.Count), $failed.Count) `
        -Data @{ ok = $okReport.Count; reused = $reused.Count; failed = $failed.Count } -Config $Config | Out-Null

    return $report
}
