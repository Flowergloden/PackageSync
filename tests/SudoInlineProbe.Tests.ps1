#Requires -Version 5.1
# SudoInlineProbe.Tests.ps1 - INTEGRATION PROBE (winget-user-first-scope-migration
# task 7.2): drives a FAKE winget through the REAL Windows `sudo --inline`
# via Invoke-OSyncWingetElevated.
#
#   - ONLY synthetic commands run (the fake winget prints its working
#     directory + arguments and exits with a chosen code). No real package
#     is installed or uninstalled.
#   - Verifies: inline output capture, working-directory preservation and
#     non-zero exit-code propagation.
#   - The probe evidence (sudo version, captured output, exit code) is
#     written into the test output via Write-Host.
#
# Skipped automatically when Windows sudo is unavailable (missing or
# `sudo --version` fails) or when the test process is NOT elevated. The
# executor's elevation check is mocked to $false so it takes the sudo
# --inline path, while the probe process itself holds an admin token so
# sudo runs the child elevated WITHOUT an interactive UAC prompt.

Describe 'Integration probe: fake winget through real sudo --inline' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')

        $bootstrapPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        $script:isElevated = $bootstrapPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

        $script:sudoAvailable = $false
        $v = ''
        if ($null -ne (Get-Command sudo -CommandType Application -ErrorAction SilentlyContinue)) {
            $oldEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                $v = (& sudo.exe --version 2>&1 | Out-String).Trim()
                $script:sudoAvailable = ($LASTEXITCODE -eq 0)
            }
            catch { $v = '(version query failed)' }
            finally { $ErrorActionPreference = $oldEap; $global:LASTEXITCODE = 0 }
        }
        if ($script:sudoAvailable) {
            Write-Host "PROBE sudo available (exit 0): $v (process elevated=$script:isElevated)"
        }
        else {
            Write-Host "PROBE sudo NOT usable on PATH (version output: $v) - sudo --inline probe will be skipped."
        }

        # Fake winget under a SPACED directory name to prove path quoting
        # through sudo --inline. It prints its CWD + full arg line and exits
        # with a synthetic code - everything read back by the test.
        $script:fakeDir = Join-Path $TestDrive 'winget fake'
        New-Item -ItemType Directory -Path $script:fakeDir -Force | Out-Null
        $script:fakeWinget = Join-Path $script:fakeDir 'winget.cmd'
        $fakeBody = @'
@echo off
echo FAKE-WINGET-CWD=%CD%
echo FAKE-WINGET-ARGS=%*
exit /b 42
'@
        [System.IO.File]::WriteAllText($script:fakeWinget, $fakeBody, [System.Text.Encoding]::ASCII)
    }

    It 'sudo --inline runs the fake winget: inline output, preserved working directory, exit code 42 propagated' -Tag Slow {
        if (-not $script:sudoAvailable) {
            Set-ItResult -Skipped -Because 'Windows sudo is not usable on this machine (missing from PATH or `sudo --version` returned non-zero)'
            return
        }
        if (-not $script:isElevated) {
            Set-ItResult -Skipped -Because 'probe requires an elevated (Administrator) process so sudo --inline runs without an interactive UAC prompt'
            return
        }

        # Force the executor onto the interactive-not-elevated sudo path.
        Mock Test-OSyncProcessElevated { return $false }
        $expectedCwd = (Get-Location).Path

        $result = Invoke-OSyncWingetElevated -WingetExe $script:fakeWinget `
            -Arguments @('list', '--id', 'synthetic.probe', '--exact') -SudoExe 'sudo'

        Write-Host "PROBE executor result: ExitCode=$($result.ExitCode) TimedOut=$($result.TimedOut)"
        Write-Host "PROBE captured output: $($result.Output.Trim())"

        $result.TimedOut | Should -Be $false
        # Non-zero child exit code propagates untouched through sudo --inline.
        $result.ExitCode | Should -Be 42
        # Inline stdout/stderr capture carries the fake winget output.
        $result.Output | Should -BeLike '*FAKE-WINGET-ARGS=*synthetic.probe*'
        # The working directory is preserved across the elevation boundary.
        $result.Output | Should -BeLike "*FAKE-WINGET-CWD=$expectedCwd*"
    }
}
