#Requires -Version 5.1
<#
  Invoke-OSyncTests.ps1 - tier-aware Pester runner and speed-tag auditor for PakageSync.

  Speed tags (Fast / Medium / Slow) live only on It -Tag parameters. E2E scripts under
  tests\e2e are Slow-layer scenarios and run only when explicitly selected via -E2E.

  Examples:
    # Default: run only Fast tests (works on Windows PowerShell 5.1 and PowerShell 7)
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Invoke-OSyncTests.ps1
    pwsh -NoProfile -ExecutionPolicy Bypass -File tests\Invoke-OSyncTests.ps1

    # Run multiple tiers (use -Command with & so [string[]] binds all array elements)
    powershell -NoProfile -ExecutionPolicy Bypass -Command "& tests\Invoke-OSyncTests.ps1 -Tier Fast,Medium"
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Invoke-OSyncTests.ps1 -Tier Slow

    # Run only specific test files (bare file name, relative path, or absolute path)
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Invoke-OSyncTests.ps1 -Path tests\Logging.Tests.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -Command "& tests\Invoke-OSyncTests.ps1 -Path Logging.Tests.ps1,tests\Readme.Tests.ps1"

    # Static speed-tag audit only (never executes tests)
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Invoke-OSyncTests.ps1 -VerifyTags
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Invoke-OSyncTests.ps1 -VerifyTags -Path tests\Logging.Tests.ps1

    # Explicitly run E2E scenarios (short names, Invoke-E2E*.ps1 file names, or All)
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Invoke-OSyncTests.ps1 -E2E Winget
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Invoke-OSyncTests.ps1 -E2E All
#>

param(
    [ValidateSet('Fast', 'Medium', 'Slow')][string[]]$Tier = @('Fast'),
    [string[]]$Path,
    [string[]]$E2E = @(),
    [switch]$VerifyTags,
    [switch]$PassThru,
    [int]$E2ETimeoutSeconds = 1800
)

$ErrorActionPreference = 'Stop'

function Split-MultiValue {
    param([string[]]$Values)
    $result = New-Object System.Collections.Generic.List[string]
    foreach ($v in $Values) {
        if ($null -eq $v) { continue }
        foreach ($part in $v.Split([char]',', [System.StringSplitOptions]::RemoveEmptyEntries)) {
            $trimmed = $part.Trim()
            if ($trimmed.Length -gt 0) { $result.Add($trimmed) }
        }
    }
    return @($result.ToArray())
}

function Get-TagStringValues {
    param($Node)
    if ($null -eq $Node) { return @() }
    if ($Node -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
        return @([string]$Node.Value)
    }
    if ($Node -is [System.Management.Automation.Language.ArrayLiteralAst]) {
        $out = @()
        foreach ($el in $Node.Elements) { $out += @(Get-TagStringValues -Node $el) }
        return $out
    }
    if ($Node -is [System.Management.Automation.Language.ArrayExpressionAst]) {
        return @(Get-TagStringValues -Node $Node.SubExpression)
    }
    if ($Node -is [System.Management.Automation.Language.StatementBlockAst]) {
        $out = @()
        foreach ($st in $Node.Statements) { $out += @(Get-TagStringValues -Node $st) }
        return $out
    }
    if ($Node -is [System.Management.Automation.Language.PipelineAst]) {
        $out = @()
        foreach ($pe in $Node.PipelineElements) { $out += @(Get-TagStringValues -Node $pe) }
        return $out
    }
    if ($Node -is [System.Management.Automation.Language.CommandExpressionAst]) {
        return @(Get-TagStringValues -Node $Node.Expression)
    }
    if ($Node -is [System.Management.Automation.Language.ParenExpressionAst]) {
        return @(Get-TagStringValues -Node $Node.Expression)
    }
    return @()
}

function Get-CommandTagValues {
    param([System.Management.Automation.Language.CommandAst]$CommandAst)
    $values = New-Object System.Collections.Generic.List[string]
    $els = $CommandAst.CommandElements
    for ($i = 0; $i -lt $els.Count; $i++) {
        if ($els[$i] -is [System.Management.Automation.Language.CommandParameterAst]) {
            $param = [System.Management.Automation.Language.CommandParameterAst]$els[$i]
            if ($param.ParameterName -ieq 'Tag') {
                if ($null -ne $param.Argument) {
                    foreach ($v in @(Get-TagStringValues -Node $param.Argument)) { $values.Add($v) }
                }
                elseif (($i + 1) -lt $els.Count -and -not ($els[$i + 1] -is [System.Management.Automation.Language.CommandParameterAst])) {
                    foreach ($v in @(Get-TagStringValues -Node $els[$i + 1])) { $values.Add($v) }
                }
            }
        }
    }
    return @($values.ToArray())
}

function Get-CommandDisplayName {
    param([System.Management.Automation.Language.CommandAst]$CommandAst)
    $els = $CommandAst.CommandElements
    for ($i = 1; $i -lt $els.Count; $i++) {
        if ($els[$i] -is [System.Management.Automation.Language.CommandParameterAst]) {
            $param = [System.Management.Automation.Language.CommandParameterAst]$els[$i]
            if ($null -eq $param.Argument -and ($i + 1) -lt $els.Count -and -not ($els[$i + 1] -is [System.Management.Automation.Language.CommandParameterAst]) -and -not ($els[$i + 1] -is [System.Management.Automation.Language.ScriptBlockExpressionAst])) {
                $i++
            }
            continue
        }
        if ($els[$i] -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
            return [string]$els[$i].Value
        }
        if ($els[$i] -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) {
            break
        }
    }
    $text = $CommandAst.Extent.Text
    if ($text.Length -gt 100) { $text = $text.Substring(0, 100) + '...' }
    return $text
}

function Resolve-TargetTestFiles {
    param([string[]]$InputPaths, [string]$TestsDir, [string]$RepoRoot)
    if ($null -eq $InputPaths -or $InputPaths.Count -eq 0) {
        $defaults = @(Get-ChildItem -LiteralPath $TestsDir -Filter '*.Tests.ps1' -File |
            Where-Object { $_.FullName -notmatch '\\e2e\\' } |
            Sort-Object FullName | ForEach-Object { $_.FullName })
        return $defaults
    }

    $resolved = New-Object System.Collections.Generic.List[string]
    foreach ($raw in (Split-MultiValue -Values $InputPaths)) {
        $candidates = New-Object System.Collections.Generic.List[string]
        if ([System.IO.Path]::IsPathRooted($raw)) {
            $candidates.Add($raw)
        }
        else {
            $cwd = (Get-Location).ProviderPath
            $candidates.Add((Join-Path $cwd $raw))
            $candidates.Add((Join-Path $RepoRoot $raw))
            $candidates.Add((Join-Path $TestsDir $raw))
        }
        $found = $null
        foreach ($c in $candidates) {
            if (Test-Path -LiteralPath $c -PathType Leaf) {
                $found = (Get-Item -LiteralPath $c -Force).FullName
                break
            }
        }
        if ($null -eq $found) {
            throw "Test file path '$raw' does not exist (checked current directory, '$RepoRoot', and '$TestsDir')."
        }
        if (-not $resolved.Contains($found)) { $resolved.Add($found) }
    }
    return @($resolved.ToArray())
}

function Invoke-TagVerification {
    param([string[]]$Files)

    $speedNames = @('Fast', 'Medium', 'Slow')
    $tierCounts = @{ Fast = 0; Medium = 0; Slow = 0 }
    $totalIt = 0
    $violations = 0

    foreach ($file in $Files) {
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$parseErrors)
        if ($null -eq $ast) {
            Write-Host ("[VerifyTags] VIOLATION {0}: AST parse returned null" -f $file) -ForegroundColor Red
            $violations++
            continue
        }

        $allCommands = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst]
        }, $true))

        $itCommands = @($allCommands | Where-Object { $_.GetCommandName() -and ($_.GetCommandName() -ieq 'It') })
        $blockCommands = @($allCommands | Where-Object { $_.GetCommandName() -and (($_.GetCommandName() -ieq 'Describe') -or ($_.GetCommandName() -ieq 'Context')) })

        if ($itCommands.Count -eq 0) {
            Write-Warning "VerifyTags: $file 中未找到字面量 It 命令（若测试通过变量动态调用 It，请人工确认速度标签）。"
        }

        foreach ($cmd in $itCommands) {
            $totalIt++
            $line = $cmd.Extent.StartLineNumber
            $name = Get-CommandDisplayName -CommandAst $cmd
            $tags = @(Get-CommandTagValues -CommandAst $cmd)
            $speedTags = @($tags | Where-Object { $speedNames -contains $_ })
            if ($speedTags.Count -ne 1) {
                $reason = "-Tag must contain exactly 1 speed tag (Fast/Medium/Slow), found $($speedTags.Count) [tags: $($tags -join ', ')]"
                Write-Host ("[VerifyTags] VIOLATION {0}:{1} It '{2}': {3}" -f $file, $line, $name, $reason) -ForegroundColor Red
                $violations++
            }
            else {
                $canonical = switch -Regex ($speedTags[0]) {
                    '^Fast$'   { 'Fast'; break }
                    '^Medium$' { 'Medium'; break }
                    default    { 'Slow' }
                }
                $tierCounts[$canonical] = [int]$tierCounts[$canonical] + 1
            }
        }

        foreach ($cmd in $blockCommands) {
            $line = $cmd.Extent.StartLineNumber
            $name = Get-CommandDisplayName -CommandAst $cmd
            $tags = @(Get-CommandTagValues -CommandAst $cmd)
            $speedTags = @($tags | Where-Object { $speedNames -contains $_ })
            if ($speedTags.Count -gt 0) {
                $kind = $cmd.GetCommandName()
                Write-Host ("[VerifyTags] VIOLATION {0}:{1} {2} '{3}': container must not carry speed tag(s) [{4}]" -f $file, $line, $kind, $name, ($speedTags -join ', ')) -ForegroundColor Red
                $violations++
            }
        }
    }

    Write-Host ("[VerifyTags] Files={0} TotalIt={1} Fast={2} Medium={3} Slow={4} Violations={5}" -f `
        $Files.Count, $totalIt, $tierCounts['Fast'], $tierCounts['Medium'], $tierCounts['Slow'], $violations)

    if ($violations -gt 0) { return 1 }
    return 0
}

function Resolve-E2EScripts {
    param([string[]]$Requested, [string]$E2EDir)
    $canonical = @('Winget', 'Publish', 'PipNpm', 'Dotfiles', 'FailureMatrix')
    $lookup = @{}
    foreach ($name in $canonical) { $lookup[$name.ToLowerInvariant()] = $name }

    $selected = New-Object System.Collections.Generic.List[string]
    foreach ($item in (Split-MultiValue -Values $Requested)) {
        $names = New-Object System.Collections.Generic.List[string]
        if ($item -ieq 'All') {
            foreach ($n in $canonical) { $names.Add($n) }
        }
        elseif ($lookup.ContainsKey($item.ToLowerInvariant())) {
            $names.Add($lookup[$item.ToLowerInvariant()])
        }
        else {
            $leaf = Split-Path -Leaf $item
            if ($leaf -match '(?i)^Invoke-E2E(.+?)(\.ps1)?$') {
                $key = $Matches[1].ToLowerInvariant()
                if ($lookup.ContainsKey($key)) { $names.Add($lookup[$key]) }
            }
        }

        if ($names.Count -eq 0) {
            throw "Unknown E2E scenario '$item'. Valid values: $($canonical -join ', '), All, or script file name such as Invoke-E2EWinget.ps1."
        }
        foreach ($n in $names) {
            if (-not $selected.Contains($n)) { $selected.Add($n) }
        }
    }

    $scripts = New-Object System.Collections.Generic.List[string]
    foreach ($n in $selected) {
        $full = Join-Path $E2EDir ("Invoke-E2E{0}.ps1" -f $n)
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            throw "E2E script not found: $full"
        }
        $scripts.Add((Get-Item -LiteralPath $full -Force).FullName)
    }
    return @($scripts.ToArray())
}

function Invoke-E2EChildProcess {
    param([string]$ScriptPath, [int]$TimeoutSeconds)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $ScriptPath
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $finished = $proc.WaitForExit($TimeoutSeconds * 1000)
        if (-not $finished) {
            Write-Host ("[OSyncTests] E2E TIMEOUT after {0}s: {1}" -f $TimeoutSeconds, $ScriptPath) -ForegroundColor Red
            try {
                $kill = New-Object System.Diagnostics.ProcessStartInfo
                $kill.FileName = 'taskkill.exe'
                $kill.Arguments = '/PID {0} /T /F' -f $proc.Id
                $kill.UseShellExecute = $false
                $kill.CreateNoWindow = $true
                $kp = [System.Diagnostics.Process]::Start($kill)
                [void]$kp.WaitForExit(10000)
                $kp.Dispose()
            }
            catch {}
            try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
            [void]$proc.WaitForExit(10000)
            return [pscustomobject]@{ ExitCode = 124; TimedOut = $true }
        }
        $proc.WaitForExit()
        return [pscustomobject]@{ ExitCode = $proc.ExitCode; TimedOut = $false }
    }
    finally {
        try {
            if (-not $proc.HasExited) {
                $proc.Kill()
                [void]$proc.WaitForExit(10000)
            }
        }
        catch {}
        $proc.Dispose()
    }
}

function Import-OSyncPester5 {
    $candidateBases = New-Object System.Collections.Generic.List[string]
    foreach ($m in @(Get-Module -Name Pester | Where-Object { $_.Version -ge [version]'5.0.0' } | Sort-Object Version -Descending)) {
        $candidateBases.Add($m.ModuleBase)
    }
    foreach ($m in @(Get-Module -Name Pester -ListAvailable | Where-Object { $_.Version -ge [version]'5.0.0' } | Sort-Object Version -Descending)) {
        $candidateBases.Add($m.ModuleBase)
    }
    # Also probe the PowerShell 7 per-user module root for a complete Pester 5 payload.
    $ps7PesterRoot = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell\Modules\Pester'
    if (Test-Path -LiteralPath $ps7PesterRoot -PathType Container) {
        foreach ($d in @(Get-ChildItem -LiteralPath $ps7PesterRoot -Directory | Sort-Object Name -Descending)) {
            $candidateBases.Add($d.FullName)
        }
    }

    foreach ($base in $candidateBases) {
        if ([string]::IsNullOrWhiteSpace($base)) { continue }
        $psd1 = Join-Path $base 'Pester.psd1'
        if ((Test-Path -LiteralPath $psd1 -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $base 'Pester.ps1') -PathType Leaf)) {
            $cur = Get-Module -Name Pester
            if ($null -eq $cur -or $cur.ModuleBase -ne $base -or $cur.Version -lt [version]'5.0.0') {
                Import-Module $psd1 -Force
            }
            return
        }
    }
    throw 'Pester >= 5.0 installation with a complete Pester.ps1 payload was not found.'
}

$testsDir = $PSScriptRoot
$repoRoot = Split-Path -Parent $testsDir
$exitCode = 0

try {
    if ($VerifyTags) {
        $files = @(Resolve-TargetTestFiles -InputPaths $Path -TestsDir $testsDir -RepoRoot $repoRoot)
        $exitCode = Invoke-TagVerification -Files $files
        exit $exitCode
    }

    $resolvedPaths = @(Resolve-TargetTestFiles -InputPaths $Path -TestsDir $testsDir -RepoRoot $repoRoot)
    $e2eScripts = @(Resolve-E2EScripts -Requested $E2E -E2EDir (Join-Path $testsDir 'e2e'))

    Import-OSyncPester5

    $tierMap = @{ fast = 'Fast'; medium = 'Medium'; slow = 'Slow' }
    $selectedTiers = @($Tier | ForEach-Object { $tierMap[$_.ToLowerInvariant()] } | Select-Object -Unique)

    $pesterResult = $null
    $pesterFailed = $false
    $selectedCount = 0
    $passed = 0
    $failedCount = 0
    $skippedCount = 0
    $notRunCount = 0
    $totalCount = 0

    $config = New-PesterConfiguration
    $config.Run.Path = $resolvedPaths
    $config.Filter.Tag = $selectedTiers
    $config.Run.PassThru = $true
    $config.Output.Verbosity = 'Normal'

    try {
        $pesterResult = Invoke-Pester -Configuration $config
    }
    catch {
        $pesterFailed = $true
        Write-Host ("[OSyncTests] Pester threw an exception: {0}" -f $_.Exception.Message) -ForegroundColor Red
    }

    if ($null -ne $pesterResult) {
        $totalCount = [int]$pesterResult.TotalCount
        $notRunCount = [int]$pesterResult.NotRunCount
        $selectedCount = $totalCount - $notRunCount
        $passed = [int]$pesterResult.PassedCount
        $failedCount = [int]$pesterResult.FailedCount
        $skippedCount = [int]$pesterResult.SkippedCount

        if ($failedCount -gt 0) { $pesterFailed = $true }
        if ($selectedCount -eq 0) {
            $pesterFailed = $true
            Write-Host ("[OSyncTests] FAILURE: selected Tier ({0}) matched 0 tests in the resolved Path scope; refusing an empty (possibly mistagged) run." -f ($selectedTiers -join ',')) -ForegroundColor Red
        }
    }

    $e2eRunCount = 0
    $e2eFailedCount = 0
    foreach ($e2eScript in $e2eScripts) {
        $e2eRunCount++
        Write-Host ("[OSyncTests] Starting E2E script (timeout {0}s): {1}" -f $E2ETimeoutSeconds, $e2eScript) -ForegroundColor Cyan
        $res = Invoke-E2EChildProcess -ScriptPath $e2eScript -TimeoutSeconds $E2ETimeoutSeconds
        if ($res.TimedOut -or $res.ExitCode -ne 0) {
            $e2eFailedCount++
            Write-Host ("[OSyncTests] E2E FAILED (exit={0}, timedOut={1}): {2}" -f $res.ExitCode, $res.TimedOut, $e2eScript) -ForegroundColor Red
        }
        else {
            Write-Host ("[OSyncTests] E2E PASSED: {0}" -f $e2eScript) -ForegroundColor Green
        }
    }

    if ($PassThru -and $null -ne $pesterResult) {
        Write-Output $pesterResult
    }

    Write-Host ("[OSyncTests] Summary Tiers={0} Selected={1} Passed={2} Failed={3} Skipped={4} NotRun={5} E2ERun={6} E2EFailed={7}" -f `
        ($selectedTiers -join '+'), $selectedCount, $passed, $failedCount, $skippedCount, $notRunCount, $e2eRunCount, $e2eFailedCount)

    if ($pesterFailed -or $e2eFailedCount -gt 0) { $exitCode = 1 }
}
catch {
    Write-Host ("[OSyncTests] ERROR: {0}" -f $_.Exception.Message) -ForegroundColor Red
    $exitCode = 1
}

exit $exitCode
