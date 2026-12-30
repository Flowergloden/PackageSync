#Requires -Version 5.1
<#
.SYNOPSIS
    Pester 5 unit tests for src\lib\Bootstrap.ps1 (plan todo 12).

.DESCRIPTION
    Covers the step-decision logic (idempotent skips, per-piece version
    gates), the repository-integrity subset precondition, the work-copy
    re-verification, the VC_redist acceptable-exit-code policy, the
    LocalManifestFiles enable detection, the runtime-winget exit-code policy,
    the Verdaccio task registration, the stateDir ACL layout, the WhatIf
    zero-change guarantee, the apply.lock helpers and the "failure keeps
    state.bootstrapped=false" invariant. NO network, NO elevation, NO real
    winget/Add-AppxPackage and NO writes outside $TestDrive.

    Run:
      powershell -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester tests\Bootstrap.Tests.ps1 -PassThru"
      pwsh -NoProfile -Command "Invoke-Pester tests\Bootstrap.Tests.ps1 -PassThru"

.NOTES
    Pester 5 runs BeforeAll/It in their own script scopes, so helpers are
    defined INSIDE BeforeAll and data shared via $script: scope.
#>

Describe 'Bootstrap: repository-integrity subset precondition' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\RepoContract.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\DotfilesExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RuntimeExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Bootstrap.ps1')

        $script:NewConfig = {
            param([string]$StateDir, [hashtable]$Overrides = @{})
            $cfg = [pscustomobject]@{
                role       = 'B'
                stateDir   = $StateDir
                repoRoot   = 'C:\unused\repo'
                httpPort   = 8788
                verdaccioPort = 4873
                categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true }
                winget     = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' }
            }
            foreach ($k in $Overrides.Keys) { $cfg.$k = $Overrides[$k] }
            return $cfg
        }

        # Builds a real mini repository (files.json + index.json via the real
        # trust-root functions) under <Root>. -Categories selects which
        # category dirs are created.
        $script:NewRepo = {
            param([string]$Root, [string[]]$Categories = @('runtime', 'winget', 'npm'))
            New-Item -ItemType Directory -Path $Root -Force | Out-Null
            foreach ($cat in $Categories) {
                $catDir = Join-Path $Root $cat
                New-Item -ItemType Directory -Path $catDir -Force | Out-Null
                if ($cat -eq 'runtime') {
                    New-Item -ItemType Directory -Path (Join-Path $catDir 'appinstaller') -Force | Out-Null
                    [System.IO.File]::WriteAllText((Join-Path $catDir 'runtime-winget.txt'), "Python.Python.3.12@3.12.10`r`n", (New-Object System.Text.UTF8Encoding($true)))
                    [System.IO.File]::WriteAllBytes((Join-Path $catDir 'appinstaller\VC_redist.x64.exe'), [byte[]]@(1, 2, 3))
                }
                elseif ($cat -eq 'winget') {
                    New-Item -ItemType Directory -Path (Join-Path $catDir 'Python.Python.3.12') -Force | Out-Null
                    [System.IO.File]::WriteAllText((Join-Path $catDir 'packages.txt'), "7zip.7zip@26.02`r`n", (New-Object System.Text.UTF8Encoding($true)))
                    [System.IO.File]::WriteAllText((Join-Path $catDir 'Python.Python.3.12\p.yaml'), "PackageVersion: 3.12.10`r`n", (New-Object System.Text.UTF8Encoding($true)))
                }
                elseif ($cat -eq 'npm') {
                    [System.IO.File]::WriteAllText((Join-Path $catDir 'packages.txt'), "is-odd@3.0.1`r`n", (New-Object System.Text.UTF8Encoding($true)))
                    [System.IO.File]::WriteAllText((Join-Path $catDir 'verdaccio-b.yml'), "storage: ./storage`r`npackages:`r`n  '**':`r`n    access: `$all`r`n", (New-Object System.Text.UTF8Encoding($true)))
                }
                $null = New-OSyncFilesManifest -Dir $catDir
            }
            $null = Publish-OSyncIndex -StagingDir $Root
        }
    }

    It 'passes when every required category is OK and disables skip npm' -Tag Fast {
        $repo = Join-Path $TestDrive 'repo-ok'
        & $script:NewRepo $repo @('runtime', 'winget')      # no npm dir at all
        $cfg = & $script:NewConfig (Join-Path $TestDrive 's1') @{ categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $false; dotfiles = $true } }

        $result = Test-OSyncBootstrapRepoCategories -Config $cfg -RepoRoot $repo

        $result.Overall | Should -Be 'OK'
        $result.Categories['runtime'].Status | Should -Be 'OK'
        $result.Categories['winget'].Status | Should -Be 'OK'
    }

    It 'throws when a required category manifest is Missing' -Tag Fast {
        $repo = Join-Path $TestDrive 'repo-bad'
        & $script:NewRepo $repo @('runtime', 'winget')
        # Corrupt files.json AFTER publishing -> winget Missing.
        [System.IO.File]::WriteAllText((Join-Path $repo 'winget\files.json'), "tampered`r`n")
        $cfg = & $script:NewConfig (Join-Path $TestDrive 's2')

        $err = $null
        try { Test-OSyncBootstrapRepoCategories -Config $cfg -RepoRoot $repo } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*winget*'
    }

    It 'throws when the trust root is invalid' -Tag Fast {
        $repo = Join-Path $TestDrive 'repo-invalid'
        New-Item -ItemType Directory -Path $repo -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $repo 'index.json'), 'not json{')
        $cfg = & $script:NewConfig (Join-Path $TestDrive 's3')

        $err = $null
        try { Test-OSyncBootstrapRepoCategories -Config $cfg -RepoRoot $repo } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*INVALID*'
    }

    It 'work copy: copies only required categories and re-verifies hashes' -Tag Fast {
        $repo = Join-Path $TestDrive 'repo-wc'
        & $script:NewRepo $repo @('runtime', 'winget', 'npm')
        $cfg = & $script:NewConfig (Join-Path $TestDrive 's4') @{ categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $false; dotfiles = $true } }

        # In-process stand-in for robocopy so this unit test spawns no external process.
        Mock Invoke-OSyncRobocopy {
            param($Source, $Destination)
            New-Item -ItemType Directory -Path $Destination -Force | Out-Null
            Copy-Item -Path (Join-Path $Source '*') -Destination $Destination -Recurse -Force
            return 1
        }
        $bw = New-OSyncBootstrapWorkCopy -Config $cfg -RepoRoot $repo -ExportedAtUtc '20260907T000000Z'

        (Test-Path -LiteralPath (Join-Path $bw 'runtime') -PathType Container) | Should -Be $true
        (Test-Path -LiteralPath (Join-Path $bw 'winget') -PathType Container) | Should -Be $true
        (Test-Path -LiteralPath (Join-Path $bw 'npm') -PathType Container) | Should -Be $false
        Test-OSyncBootstrapWorkCopy -Bw $bw | Should -Be $true
    }

    It 'work copy re-verification fails after a file is tampered' -Tag Fast {
        $repo = Join-Path $TestDrive 'repo-wc2'
        & $script:NewRepo $repo @('runtime', 'winget')
        $cfg = & $script:NewConfig (Join-Path $TestDrive 's5')
        Mock Invoke-OSyncRobocopy {
            param($Source, $Destination)
            New-Item -ItemType Directory -Path $Destination -Force | Out-Null
            Copy-Item -Path (Join-Path $Source '*') -Destination $Destination -Recurse -Force
            return 1
        }
        $bw = New-OSyncBootstrapWorkCopy -Config $cfg -RepoRoot $repo -ExportedAtUtc '20260907T010000Z'

        [System.IO.File]::WriteAllBytes((Join-Path $bw 'runtime\appinstaller\VC_redist.x64.exe'), [byte[]]@(9, 9, 9))

        $err = $null
        try { Test-OSyncBootstrapWorkCopy -Bw $bw | Out-Null } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*sha256 mismatch*'
    }
}

Describe 'Bootstrap: step 0 - VC++ runtime detection and exit-code policy' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\RepoContract.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\DotfilesExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RuntimeExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Bootstrap.ps1')

        $script:NewConfig = {
            param([string]$StateDir)
            return [pscustomobject]@{ role = 'B'; stateDir = $StateDir; httpPort = 8788; verdaccioPort = 4873;
                categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true };
                winget = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' } }
        }
        # A fake VC_redist as a .cmd so & executes it and $LASTEXITCODE is set.
        $script:NewRedistCmd = {
            param([string]$Path, [int]$ExitCode)
            Set-Content -LiteralPath $Path -Value ("@echo off`r`nexit /b {0}" -f $ExitCode) -Encoding ASCII
        }
    }

    It 'skips when the VC runtime registry key is present' -Tag Fast {
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'v0')
        $s = Invoke-OSyncBootstrapStepVcRuntime -Config $cfg -Root $TestDrive -VcRuntimePresent $true
        $s.Status | Should -Be 'skipped'
    }

    It 'WhatIf reports the planned install and runs nothing' -Tag Fast {
        $root = Join-Path $TestDrive 'w-root'
        New-Item -ItemType Directory -Path (Join-Path $root 'runtime\appinstaller') -Force | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $root 'runtime\appinstaller\VC_redist.x64.exe'), [byte[]]@(1))
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'v1')
        $s = Invoke-OSyncBootstrapStepVcRuntime -Config $cfg -Root $root -VcRuntimePresent $false -WhatIf
        $s.Status | Should -Be 'done'
        $s.Message | Should -BeLike '*WhatIf*'
    }

    It 'accepts exit codes 0, 3010 and 1638 as success' -Tag Medium {
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'v2')
        foreach ($code in @(0, 3010, 1638)) {
            $fake = Join-Path $TestDrive ("redist-{0}.cmd" -f $code)
            & $script:NewRedistCmd $fake $code
            $s = Invoke-OSyncBootstrapStepVcRuntime -Config $cfg -Root $TestDrive -VcRuntimePresent $false -VcRedistExe $fake
            $s.Status | Should -Be 'done'
            $s.Message | Should -BeLike "*exit $code*"
        }
    }

    It 'fails (throws) on a non-acceptable exit code' -Tag Medium {
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'v3')
        $fake = Join-Path $TestDrive 'redist-bad.cmd'
        & $script:NewRedistCmd $fake 5
        $err = $null
        try { Invoke-OSyncBootstrapStepVcRuntime -Config $cfg -Root $TestDrive -VcRuntimePresent $false -VcRedistExe $fake | Out-Null } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*exit code 5*'
    }
}

Describe 'Bootstrap: step 1 - App Installer detect-only (winget.exe presence)' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\RepoContract.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\DotfilesExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RuntimeExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Bootstrap.ps1')

        $script:NewConfig = {
            param([string]$StateDir)
            return [pscustomobject]@{ role = 'B'; stateDir = $StateDir; httpPort = 8788; verdaccioPort = 4873;
                categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true };
                winget = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' } }
        }
    }

    It 'step 1 records winget.exe into state when resolvable (no pieces installed)' -Tag Fast {
        $stateDir = Join-Path $TestDrive 'p1'
        $cfg = & $script:NewConfig $stateDir
        Mock Resolve-OSyncWingetExePath { return 'C:\fake\winget.exe' }

        $s = Invoke-OSyncBootstrapStepAppInstaller -Config $cfg -Root $TestDrive

        $s.Step | Should -Be '1-appinstaller'
        $s.Status | Should -Be 'done'
        $s.Data.WingetExe | Should -Be 'C:\fake\winget.exe'
        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.wingetExePath | Should -Be 'C:\fake\winget.exe'
    }

    It 'step 1 WhatIf resolves nothing and records nothing' -Tag Fast {
        $stateDir = Join-Path $TestDrive 'p2'
        $cfg = & $script:NewConfig $stateDir
        $script:resolveCount = 0
        Mock Resolve-OSyncWingetExePath { $script:resolveCount++; return 'C:\fake\winget.exe' }

        $s = Invoke-OSyncBootstrapStepAppInstaller -Config $cfg -Root $TestDrive -WhatIf
        $s.Status | Should -Be 'done'
        $s.Message | Should -BeLike '*WhatIf*'
        $script:resolveCount | Should -Be 0
        (Test-Path -LiteralPath (Join-Path $stateDir 'state\system-state.json')) | Should -Be $false
    }

    It 'step 1 throws explicitly when winget.exe cannot be resolved' -Tag Fast {
        $stateDir = Join-Path $TestDrive 'p3'
        $cfg = & $script:NewConfig $stateDir
        Mock Resolve-OSyncWingetExePath { return $null }

        $err = $null
        try { Invoke-OSyncBootstrapStepAppInstaller -Config $cfg -Root $TestDrive | Out-Null } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*winget.exe not found*'
        $err | Should -BeLike '*no longer installs*'
    }
}

Describe 'Bootstrap: step 2 - LocalManifestFiles enable detection' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\RepoContract.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\DotfilesExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RuntimeExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Bootstrap.ps1')

        $script:NewConfig = {
            param([string]$StateDir)
            return [pscustomobject]@{ role = 'B'; stateDir = $StateDir; httpPort = 8788; verdaccioPort = 4873;
                categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true };
                winget = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' } }
        }
        # Fake winget .cmd that ALWAYS echoes the settings export body (the
        # detection tests only exercise `settings export`; the exit code is
        # controlled per call). Args are ignored.
        $script:NewFakeWinget = {
            param([string]$Path, [string]$ExportBody, [int]$ExportCode = 0)
            $text = "@echo off`r`n" +
                    "echo $ExportBody`r`n" +
                    "exit /b $ExportCode`r`n"
            [System.IO.File]::WriteAllText($Path, $text, (New-Object System.Text.UTF8Encoding($false)))
        }
    }

It 'detects enabled via adminSettings.LocalManifestFiles (real export casing)' -Tag Medium {
        $fake = Join-Path $TestDrive 'wg1.cmd'
        & $script:NewFakeWinget $fake '{"adminSettings":{"LocalManifestFiles":true}}'
        Test-OSyncWingetLocalManifestEnabled -WingetExe $fake | Should -Be $true
    }

    It 'detects enabled case-insensitively (lowercase key also works)' -Tag Medium {
        $fake = Join-Path $TestDrive 'wg1b.cmd'
        & $script:NewFakeWinget $fake '{"adminSettings":{"localManifestFiles":true}}'
        Test-OSyncWingetLocalManifestEnabled -WingetExe $fake | Should -Be $true
    }

    It 'returns false when the setting is disabled or absent' -Tag Medium {
        $fake = Join-Path $TestDrive 'wg2.cmd'
        & $script:NewFakeWinget $fake '{"adminSettings":{"LocalManifestFiles":false}}'
        Test-OSyncWingetLocalManifestEnabled -WingetExe $fake | Should -Be $false
        $fake2 = Join-Path $TestDrive 'wg2b.cmd'
        & $script:NewFakeWinget $fake2 '{"userSettings":{}}'
        Test-OSyncWingetLocalManifestEnabled -WingetExe $fake2 | Should -Be $false
    }

    It 'enable verifies via export and aborts when ineffective' -Tag Medium {
        # The enable native call needs a runnable fake; the verify step is
        # mocked to simulate the export outcome.
        $fake = Join-Path $TestDrive 'wg-enable.cmd'
        [System.IO.File]::WriteAllText($fake, "@echo off`r`nexit /b 0`r`n", (New-Object System.Text.UTF8Encoding($false)))

        Mock Test-OSyncWingetLocalManifestEnabled { return $true }
        { Enable-OSyncWingetLocalManifest -WingetExe $fake } | Should -Not -Throw

        Mock Test-OSyncWingetLocalManifestEnabled { return $false }
        $err = $null
        try { Enable-OSyncWingetLocalManifest -WingetExe $fake } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*admin_settings*'
    }

    It 'step 2 skips the admin enable when already enabled (QA exemption) and skips the SYSTEM one-shot when its marker exists' -Tag Fast {
        $stateDir = Join-Path $TestDrive 'lm2'
        $cfg = & $script:NewConfig $stateDir
        Mock Test-OSyncWingetLocalManifestEnabled { return $true }
        # Pre-create the SYSTEM marker -> one-shot skipped.
        New-Item -ItemType Directory -Path (Join-Path $stateDir 'run') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $stateDir 'run\winget-localmanifest-system.ok') -Value 'x' -Encoding UTF8

        $s = Invoke-OSyncBootstrapStepLocalManifest -Config $cfg -WingetExe 'C:\fake\winget.exe' -WingetSettingsTaskName 'PakageSync-WingetSettings-QA'
        $s.Status | Should -Be 'skipped'
        $s.Message | Should -BeLike '*already enabled*'
    }

    It 'SYSTEM one-shot: WhatIf registers nothing' -Tag Fast {
        $stateDir = Join-Path $TestDrive 'lm3'
        $cfg = & $script:NewConfig $stateDir
        Mock Register-ScheduledTask { throw 'must not register in WhatIf' }
        Mock Start-ScheduledTask { throw 'must not start in WhatIf' }
        Mock Get-ScheduledTask { throw 'must not query tasks in WhatIf' }

        $s = Register-OSyncWingetSettingsSystemOneShot -Config $cfg -WingetExe 'C:\fake\winget.exe' -TaskName 'PakageSync-WingetSettings-QA' -WhatIf
        $s.Status | Should -Be 'done'
        $s.Message | Should -BeLike '*WhatIf*'
        Should -Invoke Register-ScheduledTask -Times 0 -Scope It
        Should -Invoke Start-ScheduledTask -Times 0 -Scope It
        Should -Invoke Get-ScheduledTask -Times 0 -Scope It
        (Test-Path -LiteralPath (Join-Path $stateDir 'bin\enable-winget-localmanifest.ps1')) | Should -Be $false
    }

    It 'SYSTEM one-shot registers, runs and reports a missing marker as a warning' -Tag Fast {
        $stateDir = Join-Path $TestDrive 'lm4'
        $cfg = & $script:NewConfig $stateDir
        # Register/Start/Get are mocked (no task-service writes); New-ScheduledTask*
        # only build in-process CIM objects and are safe to run unmocked.
        Mock Register-ScheduledTask { }
        Mock Start-ScheduledTask { }
        # Task self-deletes immediately: Get-ScheduledTask always returns $null.
        Mock Get-ScheduledTask { return $null }

        $warning = $null
        $s = Register-OSyncWingetSettingsSystemOneShot -Config $cfg -WingetExe 'C:\fake\winget.exe' -TaskName 'PakageSync-WingetSettings-QA' -WarningVariable warning

        Should -Invoke Register-ScheduledTask -Times 1 -Exactly -Scope It
        Should -Invoke Start-ScheduledTask -Times 1 -Exactly -Scope It
        $s.Status | Should -Be 'done'
        $s.Data.Leftover | Should -Be $false
        $s.Data.MarkerOk | Should -Be $false
        ($warning | Out-String) | Should -BeLike '*marker*'
        ($warning | Out-String) | Should -BeLike '*not created*'
        (Test-Path -LiteralPath (Join-Path $stateDir 'bin\enable-winget-localmanifest.ps1')) | Should -Be $true
    }
}

Describe 'Bootstrap: step 3 - runtime winget exit-code policy and PATH recording' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\RepoContract.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\DotfilesExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RuntimeExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Bootstrap.ps1')

        $script:NewConfig = {
            param([string]$StateDir)
            # Mirrors the shipped config: winget.scope no longer exists. The
            # runtime install must be machine REGARDLESS of any legacy key.
            return [pscustomobject]@{ role = 'B'; stateDir = $StateDir; httpPort = 8788; verdaccioPort = 4873;
                categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true };
                winget = [pscustomobject]@{ architecture = 'x64' } }
        }
        $script:NewWork = {
            param([string]$Root, [string[]]$Ids = @('Python.Python.3.12'))
            New-Item -ItemType Directory -Path (Join-Path $Root 'runtime') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $Root 'winget') -Force | Out-Null
            $lines = @()
            foreach ($id in $Ids) { $lines += "$id@1.0.0" }
            [System.IO.File]::WriteAllText((Join-Path $Root 'runtime\runtime-winget.txt'), ($lines -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($true)))
            foreach ($id in $Ids) {
                $pkg = Join-Path $Root ('winget\{0}' -f $id)
                New-Item -ItemType Directory -Path $pkg -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $pkg 'manifest.yaml'), "PackageVersion: 1.0.0`r`nInstallerSha256: 1111111111111111111111111111111111111111111111111111111111111111`r`n", (New-Object System.Text.UTF8Encoding($true)))
            }
        }
    }

    It 'installs each runtime entry with --scope machine on the first (and only) call; exit 0 = ok and python/node paths are recorded' -Tag Fast {
        $root = Join-Path $TestDrive 'r1'
        & $script:NewWork $root
        $stateDir = Join-Path $TestDrive 'r1state'
        $cfg = & $script:NewConfig $stateDir
        $script:mockExit = 0
        $script:capturedArgs = $null
        $script:installCalls = 0
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }
        Mock Stop-OSyncHttpServer { }
        Mock Invoke-OSyncWingetInstall { param($WingetExe, $Arguments, $TimeoutMs) $script:capturedArgs = @($Arguments); $script:installCalls++; return [pscustomobject]@{ ExitCode = $script:mockExit; TimedOut = $false; Output = 'mocked' } }
        Mock Resolve-OSyncApplyPython { return 'C:\Python312\python.exe' }
        Mock Resolve-OSyncNodeInstallDir { return 'C:\Program Files\nodejs' }

        $s = Invoke-OSyncBootstrapStepRuntimeWinget -Config $cfg -Root $root -WingetExe 'C:\fake\winget.exe'

        $s.Status | Should -Be 'done'
        $s.Data.Installed.Count | Should -Be 1
        # The runtime bootstrap is FIXED to machine scope: the very first
        # invocation must already carry --scope machine (no user-first attempt).
        $script:installCalls | Should -Be 1
        ($script:capturedArgs -join ' ') | Should -BeLike '*--scope machine*'
        # Machine PATH / interpreter resolution contract unchanged.
        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.pythonExePath | Should -Be 'C:\Python312\python.exe'
        $state.nodeExePath | Should -Be 'C:\Program Files\nodejs\node.exe'
    }

    It 'keeps --scope machine even when a legacy config still carries winget.scope=user' -Tag Fast {
        $root = Join-Path $TestDrive 'r1b'
        & $script:NewWork $root
        $stateDir = Join-Path $TestDrive 'r1bstate'
        $cfg = & $script:NewConfig $stateDir
        # Old B configs may still hold the removed key; it must be ignored.
        $cfg.winget | Add-Member -NotePropertyName scope -NotePropertyValue 'user' -Force
        $script:mockExit = 0
        $script:capturedArgs = $null
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }
        Mock Stop-OSyncHttpServer { }
        Mock Invoke-OSyncWingetInstall { param($WingetExe, $Arguments, $TimeoutMs) $script:capturedArgs = @($Arguments); return [pscustomobject]@{ ExitCode = $script:mockExit; TimedOut = $false; Output = 'mocked' } }
        Mock Resolve-OSyncApplyPython { return 'C:\Python312\python.exe' }
        Mock Resolve-OSyncNodeInstallDir { return 'C:\Program Files\nodejs' }

        $s = Invoke-OSyncBootstrapStepRuntimeWinget -Config $cfg -Root $root -WingetExe 'C:\fake\winget.exe'

        $s.Status | Should -Be 'done'
        ($script:capturedArgs -join ' ') | Should -BeLike '*--scope machine*'
        ($script:capturedArgs -join ' ') | Should -Not -BeLike '*--scope user*'
    }

    It 'default WingetSatisfiedExitCodes treats exit 0 as satisfied and other non-zero codes as failed' -Tag Fast {
        # Winget.Common.ps1 contract: $script:WingetSatisfiedExitCodes = @(0).
        # Test the real constant contract without mutating production state.
        @($script:WingetSatisfiedExitCodes).Count | Should -Be 1
        $script:WingetSatisfiedExitCodes[0] | Should -Be 0
        $script:WingetSuccessfulInstallExitCodes | Should -Contain 0

        $root = Join-Path $TestDrive 'r2'
        & $script:NewWork $root
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'r2state')
        $script:mockExit = 0
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }
        Mock Stop-OSyncHttpServer { }
        Mock Invoke-OSyncWingetInstall { return [pscustomobject]@{ ExitCode = $script:mockExit; TimedOut = $false; Output = 'mocked' } }
        Mock Resolve-OSyncApplyPython { return 'C:\Python312\python.exe' }
        Mock Resolve-OSyncNodeInstallDir { return 'C:\Program Files\nodejs' }

        $s = Invoke-OSyncBootstrapStepRuntimeWinget -Config $cfg -Root $root -WingetExe 'C:\fake\winget.exe'
        $s.Status | Should -Be 'done'

        # -1978273215 (0x8A150011) is NOT in the default constants -> must fail.
        $script:mockExit = -1978273215
        $err = $null
        try { Invoke-OSyncBootstrapStepRuntimeWinget -Config $cfg -Root $root -WingetExe 'C:\fake\winget.exe' | Out-Null } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*FAILED*'
    }

    It 'any other non-zero exit code fails the step (throws)' -Tag Fast {
        $root = Join-Path $TestDrive 'r3'
        & $script:NewWork $root
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'r3state')
        $script:mockExit = 1
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }
        Mock Stop-OSyncHttpServer { }
        Mock Invoke-OSyncWingetInstall { return [pscustomobject]@{ ExitCode = $script:mockExit; TimedOut = $false; Output = 'boom' } }

        $err = $null
        try { Invoke-OSyncBootstrapStepRuntimeWinget -Config $cfg -Root $root -WingetExe 'C:\fake\winget.exe' | Out-Null } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*FAILED*'
    }

    It 'fails fast on a port-coupling mismatch before the server starts' -Tag Fast {
        $root = Join-Path $TestDrive 'r4'
        & $script:NewWork $root
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'r4state')
        Mock Get-OSyncWingetPortMismatch { return 'http://127.0.0.1:9999/x.msi' }
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }

        $err = $null
        try { Invoke-OSyncBootstrapStepRuntimeWinget -Config $cfg -Root $root -WingetExe 'C:\fake\winget.exe' | Out-Null } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*port-coupling*'
        Should -Invoke Start-OSyncHttpServer -Times 0 -Scope It
    }

    It 'skips when runtime-winget.txt is empty' -Tag Fast {
        $root = Join-Path $TestDrive 'r5'
        & $script:NewWork $root @()
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'r5state')
        $s = Invoke-OSyncBootstrapStepRuntimeWinget -Config $cfg -Root $root -WingetExe 'C:\fake\winget.exe'
        $s.Status | Should -Be 'skipped'
    }

    It 'throws when a tool that was supposed to be installed does not resolve' -Tag Fast {
        $root = Join-Path $TestDrive 'r6'
        & $script:NewWork $root
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'r6state')
        $script:mockExit = 0
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }
        Mock Stop-OSyncHttpServer { }
        Mock Invoke-OSyncWingetInstall { return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = 'ok' } }
        Mock Resolve-OSyncApplyPython { throw 'no python' }
        Mock Resolve-OSyncNodeInstallDir { return 'C:\Program Files\nodejs' }

        $err = $null
        try { Invoke-OSyncBootstrapStepRuntimeWinget -Config $cfg -Root $root -WingetExe 'C:\fake\winget.exe' | Out-Null } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*python.exe*'
    }

    It 'WhatIf starts no server and records nothing' -Tag Fast {
        $root = Join-Path $TestDrive 'r7'
        & $script:NewWork $root
        $stateDir = Join-Path $TestDrive 'r7state'
        $cfg = & $script:NewConfig $stateDir
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }

        $s = Invoke-OSyncBootstrapStepRuntimeWinget -Config $cfg -Root $root -WingetExe 'C:\fake\winget.exe' -WhatIf
        $s.Status | Should -Be 'done'
        Should -Invoke Start-OSyncHttpServer -Times 0 -Scope It
        (Test-Path -LiteralPath (Join-Path $stateDir 'state\system-state.json')) | Should -Be $false
    }
}

Describe 'Bootstrap: step 4 - Verdaccio task registration and port wait' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\RepoContract.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\DotfilesExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RuntimeExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Bootstrap.ps1')

        $script:NewConfig = {
            param([string]$StateDir, [int]$VerdaccioPort = 4873)
            return [pscustomobject]@{ role = 'B'; stateDir = $StateDir; httpPort = 8788; verdaccioPort = $VerdaccioPort;
                categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true };
                winget = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' } }
        }
        $script:NewNpmWork = {
            param([string]$Root)
            $npmDir = Join-Path $Root 'npm'
            New-Item -ItemType Directory -Path $npmDir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $npmDir 'verdaccio-b.yml'), "storage: ./storage`r`npackages:`r`n  '**':`r`n    access: `$all`r`n", (New-Object System.Text.UTF8Encoding($true)))
            New-Item -ItemType Directory -Path (Join-Path $Root 'runtime') -Force | Out-Null
        }
        $script:DesiredAction = [pscustomobject]@{
            Execute        = 'C:\node\node.exe'
            Arguments      = '"C:\v-bin\node_modules\verdaccio\bin\verdaccio" --config "C:\v\verdaccio-b.yml"'
            WorkingDirectory = 'C:\work'
            NodeExe        = 'C:\node\node.exe'
        }
        # The robocopy mock must ALSO produce the expected local-copy file
        # (the real step checks <stateDir>\verdaccio\verdaccio-b.yml after the
        # copy) - the /MIR destination gets a dummy verdaccio-b.yml.
        $script:SeedRobocopyMock = {
            Mock Invoke-OSyncRobocopy {
                param($Source, $Destination)
                New-Item -ItemType Directory -Path $Destination -Force | Out-Null
                if ($Source -match '\\npm$') {
                    [System.IO.File]::WriteAllText((Join-Path $Destination 'verdaccio-b.yml'), "storage: ./storage`r`n", (New-Object System.Text.UTF8Encoding($false)))
                }
                return 1
            }
        }
    }

    It 'pure rule: Test-OSyncScheduledTaskActionMatch decides skip vs re-register without mocks' -Tag Fast {
        $desired = $script:DesiredAction
        $identical = [pscustomobject]@{ Actions = @([pscustomobject]@{ Execute = 'c:\NODE\node.exe'; Arguments = $desired.Arguments }) }
        $diffExe = [pscustomobject]@{ Actions = @([pscustomobject]@{ Execute = 'C:\stale\node.exe'; Arguments = $desired.Arguments }) }
        $diffArgs = [pscustomobject]@{ Actions = @([pscustomobject]@{ Execute = $desired.Execute; Arguments = '--stale' }) }
        $noActions = [pscustomobject]@{ Actions = @() }

        Test-OSyncScheduledTaskActionMatch -ExistingTask $identical -DesiredAction $desired | Should -Be $true
        Test-OSyncScheduledTaskActionMatch -ExistingTask $diffExe -DesiredAction $desired | Should -Be $false
        Test-OSyncScheduledTaskActionMatch -ExistingTask $diffArgs -DesiredAction $desired | Should -Be $false
        Test-OSyncScheduledTaskActionMatch -ExistingTask $noActions -DesiredAction $desired | Should -Be $false
        Test-OSyncScheduledTaskActionMatch -ExistingTask $null -DesiredAction $desired | Should -Be $false
    }

    It 'seeds local copies, registers the task, starts it and waits for the port' -Tag Fast {
        $root = Join-Path $TestDrive 'n1'
        & $script:NewNpmWork $root
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'n1state') 4876
        $script:robocopyCalls = @()
        Mock Invoke-OSyncRobocopy {
            param($Source, $Destination)
            $script:robocopyCalls += "$Source -> $Destination"
            New-Item -ItemType Directory -Path $Destination -Force | Out-Null
            if ($Source -match '\\npm$') {
                [System.IO.File]::WriteAllText((Join-Path $Destination 'verdaccio-b.yml'), "storage: ./storage`r`n", (New-Object System.Text.UTF8Encoding($false)))
            }
            return 1
        }
        Mock Get-OSyncVerdaccioTaskAction { return $script:DesiredAction }
        Mock Get-ScheduledTask { return $null }                    # not registered yet
        Mock Register-ScheduledTask { }
        Mock Start-ScheduledTask { }
        Mock Test-OSyncPortListening { return $false }
        Mock Wait-OSyncPortListening { param($Port) return $true }

        $s = Invoke-OSyncBootstrapStepNpm -Config $cfg -Root $root -VerdaccioTaskName 'PakageSync-Verdaccio-QA'

        $s.Status | Should -Be 'done'
        Should -Invoke Register-ScheduledTask -Times 1 -Exactly -Scope It -ParameterFilter { $TaskName -eq 'PakageSync-Verdaccio-QA' }
        Should -Invoke Start-ScheduledTask -Times 1 -Exactly -Scope It
        Should -Invoke Wait-OSyncPortListening -Times 1 -Exactly -Scope It -ParameterFilter { $Port -eq 4876 }
        $script:robocopyCalls.Count | Should -Be 2
        $script:robocopyCalls[0] | Should -BeLike '*verdaccio-bin'
        $script:robocopyCalls[1] | Should -BeLike '*verdaccio'
    }

    It 'skips registration when an existing task matches the desired action' -Tag Fast {
        $root = Join-Path $TestDrive 'n2'
        & $script:NewNpmWork $root
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'n2state') 4873
        & $script:SeedRobocopyMock
        Mock Get-OSyncVerdaccioTaskAction { return $script:DesiredAction }
        Mock Get-ScheduledTask {
            return [pscustomobject]@{ Actions = @([pscustomobject]@{ Execute = $script:DesiredAction.Execute; Arguments = $script:DesiredAction.Arguments }) }
        }
        Mock Register-ScheduledTask { }
        Mock Start-ScheduledTask { }
        Mock Test-OSyncPortListening { return $false }
        Mock Wait-OSyncPortListening { return $true }

        $s = Invoke-OSyncBootstrapStepNpm -Config $cfg -Root $root -VerdaccioTaskName 'PakageSync-Verdaccio-QA'
        $s.Status | Should -Be 'done'
        Should -Invoke Register-ScheduledTask -Times 0 -Scope It
        Should -Invoke Start-ScheduledTask -Times 1 -Exactly -Scope It
    }

    It 'throws when the port is already occupied and never starts the task' -Tag Fast {
        $root = Join-Path $TestDrive 'n4'
        & $script:NewNpmWork $root
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'n4state') 4873
        & $script:SeedRobocopyMock
        Mock Get-OSyncVerdaccioTaskAction { return $script:DesiredAction }
        Mock Get-ScheduledTask { return $null }
        Mock Register-ScheduledTask { }
        Mock Start-ScheduledTask { }
        Mock Test-OSyncPortListening { return $true }
        Mock Wait-OSyncPortListening { return $true }

        $err = $null
        try { Invoke-OSyncBootstrapStepNpm -Config $cfg -Root $root -VerdaccioTaskName 'PakageSync-Verdaccio-QA' | Out-Null } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*already in use*'
        Should -Invoke Start-ScheduledTask -Times 0 -Scope It
        Should -Invoke Wait-OSyncPortListening -Times 0 -Scope It
    }

    It 'throws when verdaccio-b.yml fails the offline assertion' -Tag Fast {
        $root = Join-Path $TestDrive 'n5'
        $npmDir = Join-Path $root 'npm'
        New-Item -ItemType Directory -Path $npmDir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $npmDir 'verdaccio-b.yml'), "storage: ./storage`r`nuplinks:`r`n  npmjs:`r`n    url: https://registry.npmjs.org/`r`n")
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'n5state') 4873

        $err = $null
        try { Invoke-OSyncBootstrapStepNpm -Config $cfg -Root $root -VerdaccioTaskName 'PakageSync-Verdaccio-QA' | Out-Null } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*uplinks*'
    }
}

Describe 'Bootstrap: step 4.5 - bun runtime landing' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\RepoContract.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\DotfilesExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RuntimeExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Bootstrap.ps1')

        $script:NewConfig = {
            param([string]$StateDir, [hashtable]$Overrides = @{}, [int]$VerdaccioPort = 4873)
            $cfg = [pscustomobject]@{
                role       = 'B'
                stateDir   = $StateDir
                repoRoot   = 'C:\unused\repo'
                httpPort   = 8788
                verdaccioPort = $VerdaccioPort
                categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true }
                winget     = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' }
            }
            foreach ($k in $Overrides.Keys) { $cfg.$k = $Overrides[$k] }
            return $cfg
        }
        # Builds a work-copy-style root with the runtime\bun payload
        # (bun.exe + version.txt, plus a bun.zip that must NEVER be copied).
        # -WithPayload $false leaves the payload out entirely (gate test).
        $script:NewBunRoot = {
            param([string]$Root, [string]$Version = '1.4.2', [bool]$WithPayload = $true)
            $bunDir = Join-Path (Join-Path $Root 'runtime') 'bun'
            if ($WithPayload) {
                New-Item -ItemType Directory -Path $bunDir -Force | Out-Null
                [System.IO.File]::WriteAllBytes((Join-Path $bunDir 'bun.exe'), [byte[]]@(1, 2, 3))
                [System.IO.File]::WriteAllBytes((Join-Path $bunDir 'bun.zip'), [byte[]]@(9, 9, 9))
                [System.IO.File]::WriteAllText((Join-Path $bunDir 'version.txt'), $Version + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
            }
        }
    }

    It 'gate: skips (never fails) when the bun payload is absent from the work copy' -Tag Fast {
        $root = Join-Path $TestDrive 'bun-root-absent'
        & $script:NewBunRoot $root -WithPayload $false
        $stateDir = Join-Path $TestDrive 'bun-state-absent'
        $cfg = & $script:NewConfig $stateDir

        $s = Invoke-OSyncBootstrapStepBun -Config $cfg -Root $root

        $s.Step | Should -Be '4.5-bun'
        $s.Status | Should -Be 'skipped'
        $s.Message | Should -BeLike '*payload absent*'
    }

    It 'gate: skips when the npm category is disabled even with the payload present' -Tag Fast {
        $root = Join-Path $TestDrive 'bun-root-npmoff'
        & $script:NewBunRoot $root
        $stateDir = Join-Path $TestDrive 'bun-state-npmoff'
        $cfg = & $script:NewConfig $stateDir @{ categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $false; dotfiles = $true } }

        $s = Invoke-OSyncBootstrapStepBun -Config $cfg -Root $root

        $s.Status | Should -Be 'skipped'
        $s.Message | Should -BeLike '*npm category disabled*'
    }

    It 'happy path: lands bun.exe (never bun.zip), appends the PATH entry, sets BUN_CONFIG_REGISTRY and verifies the version' -Tag Fast {
        $root = Join-Path $TestDrive 'bun-root-ok'
        & $script:NewBunRoot $root -Version '1.4.2'
        $stateDir = Join-Path $TestDrive 'bun-state-ok'
        $cfg = & $script:NewConfig $stateDir @{} 4999
        Mock Set-OSyncMachinePathEntry { return $true }
        Mock Set-OSyncMachineEnvVar { }

        $s = Invoke-OSyncBootstrapStepBun -Config $cfg -Root $root -VersionQuerier { param($Exe) '1.4.2' }

        $s.Step | Should -Be '4.5-bun'
        $s.Status | Should -Be 'done'
        (Test-Path -LiteralPath (Join-Path $stateDir 'bun\bun.exe') -PathType Leaf) | Should -Be $true
        (Test-Path -LiteralPath (Join-Path $stateDir 'bun\bun.zip')) | Should -Be $false
        Should -Invoke Set-OSyncMachinePathEntry -Times 1 -Exactly -ParameterFilter { $PathEntry -eq (Join-Path $stateDir 'bun') }
        Should -Invoke Set-OSyncMachineEnvVar -Times 1 -Exactly -ParameterFilter { $Name -eq 'BUN_CONFIG_REGISTRY' -and $Value -eq 'http://127.0.0.1:4999/' }
        $s.Data.BunExe | Should -Be (Join-Path $stateDir 'bun\bun.exe')
        $s.Data.PathChanged | Should -Be $true
        $s.Data.Registry | Should -Be 'http://127.0.0.1:4999/'
        $s.Data.Version | Should -Be '1.4.2'
    }

    It 'PATH idempotency: an already-present entry returns $false and writes nothing (case-insensitive, trimmed)' -Tag Fast {
        $script:envWrites = @()
        Mock Set-OSyncMachineEnvVar { param($Name, $Value) $script:envWrites += "$Name=$Value" }

        $changed = Set-OSyncMachinePathEntry -PathEntry 'c:\windows' -MachinePath 'C:\Windows;C:\Tools; '

        $changed | Should -Be $false
        $script:envWrites.Count | Should -Be 0
    }

    It 'PATH idempotency: an absent entry returns $true and appends without trailing/leading artifacts' -Tag Fast {
        $script:envWrites = @()
        Mock Set-OSyncMachineEnvVar { param($Name, $Value) $script:envWrites += "$Name=$Value" }

        $changed = Set-OSyncMachinePathEntry -PathEntry 'C:\bun' -MachinePath 'C:\Windows;'

        $changed | Should -Be $true
        $script:envWrites.Count | Should -Be 1
        $script:envWrites[0] | Should -Be 'Path=C:\Windows;C:\bun'
    }

    It "PATH idempotency: an empty machine PATH appends the bare entry (no leading ';')" -Tag Fast {
        $script:envWrites = @()
        Mock Set-OSyncMachineEnvVar { param($Name, $Value) $script:envWrites += "$Name=$Value" }

        $changed = Set-OSyncMachinePathEntry -PathEntry 'C:\bun' -MachinePath '   '

        $changed | Should -Be $true
        $script:envWrites.Count | Should -Be 1
        $script:envWrites[0] | Should -Be 'Path=C:\bun'
    }

    It 'version mismatch between bun --version and version.txt throws naming step 4.5-bun' -Tag Fast {
        $root = Join-Path $TestDrive 'bun-root-mismatch'
        & $script:NewBunRoot $root -Version '1.4.2'
        $stateDir = Join-Path $TestDrive 'bun-state-mismatch'
        $cfg = & $script:NewConfig $stateDir
        Mock Set-OSyncMachinePathEntry { return $true }
        Mock Set-OSyncMachineEnvVar { }

        $err = $null
        try { Invoke-OSyncBootstrapStepBun -Config $cfg -Root $root -VersionQuerier { param($Exe) '9.9.9' } | Out-Null } catch { $err = $_.Exception.Message }

        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*4.5-bun*'
        $err | Should -BeLike "*'9.9.9'*"
        $err | Should -BeLike "*'1.4.2'*"
    }

    It 'WhatIf reports the planned actions with zero changes (no copy, no PATH/env writes)' -Tag Fast {
        $root = Join-Path $TestDrive 'bun-root-wi'
        & $script:NewBunRoot $root
        $stateDir = Join-Path $TestDrive 'bun-state-wi'
        $cfg = & $script:NewConfig $stateDir
        $script:pathCalls = 0
        $script:envCalls = 0
        Mock Set-OSyncMachinePathEntry { $script:pathCalls++; return $true }
        Mock Set-OSyncMachineEnvVar { $script:envCalls++ }

        $s = Invoke-OSyncBootstrapStepBun -Config $cfg -Root $root -WhatIf

        $s.Status | Should -Be 'done'
        $s.Message | Should -BeLike '*WhatIf*'
        $s.Message | Should -BeLike '*BUN_CONFIG_REGISTRY*'
        $script:pathCalls | Should -Be 0
        $script:envCalls | Should -Be 0
        (Test-Path -LiteralPath (Join-Path $stateDir 'bun')) | Should -Be $false
    }

    It 'step 5 layout WhatIf and the stateDir skeleton both include the bun dir (SystemAdminsRead)' -Tag Fast {
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'bun-layout-wi')
        $s = Invoke-OSyncBootstrapStepStateDirLayout -Config $cfg -WhatIf
        $s.Status | Should -Be 'done'
        $s.Message | Should -BeLike '*bun=SystemAdminsRead*'

        $stateDir = Join-Path $TestDrive 'bun-skeleton'
        $cfg2 = & $script:NewConfig $stateDir
        New-OSyncStateDirSkeleton -Config $cfg2
        (Test-Path -LiteralPath (Join-Path $stateDir 'bun') -PathType Container) | Should -Be $true
    }
}

Describe 'Bootstrap: step 5 - stateDir layout and ACLs' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\RepoContract.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\DotfilesExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RuntimeExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Bootstrap.ps1')

        $script:NewConfig = {
            param([string]$StateDir, [string]$RepoRoot = 'C:\unused\repo')
            return [pscustomobject]@{ role = 'B'; stateDir = $StateDir; repoRoot = $RepoRoot; httpPort = 8788; verdaccioPort = 4873;
                categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true };
                winget = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' } }
        }
    }

    It 'creates the full subdir layout with owner checks passing and per-dir ACL policies' -Tag Fast {
        $stateDir = Join-Path $TestDrive 'l1'
        # Non-existent repoRoot skips the read-only icacls repoRoot check too.
        $cfg = & $script:NewConfig $stateDir (Join-Path $TestDrive 'l1-no-such-repo')
        Mock Test-OSyncTrustedDirOwner { return $true }
        Mock Invoke-OSyncBootstrapGrantAcl { }

        $s = Invoke-OSyncBootstrapStepStateDirLayout -Config $cfg

        $s.Status | Should -Be 'done'
        foreach ($sub in @('state', 'run', 'bin', 'work', 'verdaccio', 'verdaccio-bin', 'bun')) {
            (Test-Path -LiteralPath (Join-Path $stateDir $sub) -PathType Container) | Should -Be $true
        }
        (Test-Path -LiteralPath (Join-Path $stateDir 'run\logs') -PathType Container) | Should -Be $true

        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 8 -Exactly -Scope It
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 1 -Exactly -Scope It -ParameterFilter { $Dir -eq (Join-Path $stateDir 'state') -and $Policy -eq 'SystemAdminsRead' }
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 1 -Exactly -Scope It -ParameterFilter { $Dir -eq (Join-Path $stateDir 'run') -and $Policy -eq 'UsersModify' }
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 1 -Exactly -Scope It -ParameterFilter { $Dir -eq (Join-Path $stateDir 'run\logs') -and $Policy -eq 'UsersModify' }
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 1 -Exactly -Scope It -ParameterFilter { $Dir -eq (Join-Path $stateDir 'bin') -and $Policy -eq 'SystemAdminsRWUsersRX' }
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 1 -Exactly -Scope It -ParameterFilter { $Dir -eq (Join-Path $stateDir 'work') -and $Policy -eq 'SystemAdminsRead' }
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 1 -Exactly -Scope It -ParameterFilter { $Dir -eq (Join-Path $stateDir 'verdaccio') -and $Policy -eq 'SystemAdminsRead' }
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 1 -Exactly -Scope It -ParameterFilter { $Dir -eq (Join-Path $stateDir 'verdaccio-bin') -and $Policy -eq 'SystemAdminsRead' }
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 1 -Exactly -Scope It -ParameterFilter { $Dir -eq (Join-Path $stateDir 'bun') -and $Policy -eq 'SystemAdminsRead' }
    }

    It 'WhatIf creates nothing' -Tag Fast {
        $stateDir = Join-Path $TestDrive 'l2'
        $cfg = & $script:NewConfig $stateDir
        Mock Invoke-OSyncBootstrapGrantAcl { throw 'must not harden ACLs in WhatIf' }
        $s = Invoke-OSyncBootstrapStepStateDirLayout -Config $cfg -WhatIf
        $s.Status | Should -Be 'done'
        (Test-Path -LiteralPath $stateDir -PathType Container) | Should -Be $false
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 0 -Scope It
    }

    It 'trusted owner gate accepts SYSTEM / Administrators / admin-group SIDs and rejects other owners' -Tag Fast {
        $dir = Join-Path $TestDrive 'owner-ok'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        # Direct SID seam: independent of which account runs the test host.
        Test-OSyncTrustedDirOwner -Dir $dir -OwnerSid 'S-1-5-18' | Should -Be $true
        Test-OSyncTrustedDirOwner -Dir $dir -OwnerSid 'S-1-5-32-544' | Should -Be $true

        Mock Get-LocalGroupMember { return @([pscustomobject]@{ SID = 'S-1-5-21-100200300-1001' }) }
        Test-OSyncTrustedDirOwner -Dir $dir -OwnerSid 'S-1-5-21-100200300-1001' | Should -Be $true
        Test-OSyncTrustedDirOwner -Dir $dir -OwnerSid 'S-1-5-21-100200300-9999' | Should -Be $false

        # Default Get-Acl path (BUILTIN\Administrators resolves locally to S-1-5-32-544).
        Mock Get-Acl { return [pscustomobject]@{ Owner = 'BUILTIN\Administrators' } }
        Test-OSyncTrustedDirOwner -Dir $dir | Should -Be $true
        Should -Invoke Get-Acl -Times 1 -Exactly -Scope It
    }
}

Describe 'Bootstrap: GrantAcl hardening verification (B-side incident 2026-09)' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Bootstrap.ps1')

        # Read-back seam that passes: the real read-back needs a real hardened
        # ACL, which unit tests cannot rely on under $TestDrive, so the pure
        # icacls tests stub it (production default = real Get-Acl).
        $script:PassAcl = { param($Dir, $Policy) }
    }

    It 'throws when icacls exits non-zero' -Tag Fast {
        $dir = Join-Path $TestDrive 'ga1'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        # Pure in-process invoker seam: $global:LASTEXITCODE is what production
        # reads after `& $IcaclsInvoker` (no cmd.exe / subprocess needed).
        $invoker = { param($Dir, $Policy) $global:LASTEXITCODE = 5; 'A real failure happened.' }

        $err = $null
        try {
            try { Invoke-OSyncBootstrapGrantAcl -Dir $dir -Policy 'SystemAdminsRead' -IcaclsInvoker $invoker | Out-Null } catch { $err = $_.Exception.Message }
        }
        finally { $global:LASTEXITCODE = 0 }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike "*$dir*"
        $err | Should -BeLike '*not elevated*'
    }

    It 'throws when icacls returns 0 but the output contains "Access is denied" (B-side incident)' -Tag Fast {
        $dir = Join-Path $TestDrive 'ga2'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $invoker = { param($Dir, $Policy) $global:LASTEXITCODE = 0; 'Access is denied.' }

        $err = $null
        try {
            try { Invoke-OSyncBootstrapGrantAcl -Dir $dir -Policy 'SystemAdminsRead' -IcaclsInvoker $invoker | Out-Null } catch { $err = $_.Exception.Message }
        }
        finally { $global:LASTEXITCODE = 0 }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*denied*'
        $err | Should -BeLike '*not elevated*'
    }

    It 'throws when icacls output contains the localized Chinese denial text' -Tag Fast {
        $dir = Join-Path $TestDrive 'ga3'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $invoker = { param($Dir, $Policy) $global:LASTEXITCODE = 0; '拒绝访问。' }

        $err = $null
        try {
            try { Invoke-OSyncBootstrapGrantAcl -Dir $dir -Policy 'UsersModify' -IcaclsInvoker $invoker | Out-Null } catch { $err = $_.Exception.Message }
        }
        finally { $global:LASTEXITCODE = 0 }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*not elevated*'
    }

    It 'passes when icacls is clean and the read-back seam passes' -Tag Fast {
        $dir = Join-Path $TestDrive 'ga4'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $invoker = { param($Dir, $Policy) $global:LASTEXITCODE = 0; 'Successfully processed 1 files.' }

        try {
            { Invoke-OSyncBootstrapGrantAcl -Dir $dir -Policy 'SystemAdminsRWUsersRX' -IcaclsInvoker $invoker -AclVerifier $script:PassAcl } | Should -Not -Throw
        }
        finally { $global:LASTEXITCODE = 0 }
    }

    It 'real read-back passes when the directory actually holds the expected grants' -Tag Medium {
        $dir = Join-Path $TestDrive 'rb-ok'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        # ACL integration isolated to this TestDrive subdir; ACL is restored in
        # finally and icacls prep exit code is strictly asserted. Non-elevated
        # works because the test process owns the dir (WRITE_DAC).
        $old = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $aclOut = @(& icacls.exe $dir /inheritance:r "/grant:r" "*S-1-5-18:(OI)(CI)F" "/grant:r" "*S-1-5-32-544:(OI)(CI)F" "/grant:r" "*S-1-5-32-545:(OI)(CI)RX" 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because "icacls prep must succeed (output: $($aclOut -join ' '))"
            $invoker = { param($Dir, $Policy) $global:LASTEXITCODE = 0; 'Successfully processed 1 files.' }

            { Invoke-OSyncBootstrapGrantAcl -Dir $dir -Policy 'SystemAdminsRead' -IcaclsInvoker $invoker } | Should -Not -Throw
        }
        finally {
            $ErrorActionPreference = 'Continue'
            $null = @(& icacls.exe $dir /reset 2>&1)
            $global:LASTEXITCODE = 0
            $ErrorActionPreference = $old
        }
    }

    It 'real read-back throws when the directory does NOT hold the expected grants' -Tag Medium {
        $dir = Join-Path $TestDrive 'rb-bad'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        # Users get R (read) but NOT RX: SystemAdminsRead requires ReadAndExecute,
        # so the real Get-Acl read-back must reject it. ACL restored in finally.
        $old = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $aclOut = @(& icacls.exe $dir /inheritance:r "/grant:r" "*S-1-5-18:(OI)(CI)F" "/grant:r" "*S-1-5-32-544:(OI)(CI)F" "/grant:r" "*S-1-5-32-545:(OI)(CI)R" 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because "icacls prep must succeed (output: $($aclOut -join ' '))"
            $invoker = { param($Dir, $Policy) $global:LASTEXITCODE = 0; 'Successfully processed 1 files.' }

            $err = $null
            try { Invoke-OSyncBootstrapGrantAcl -Dir $dir -Policy 'SystemAdminsRead' -IcaclsInvoker $invoker | Out-Null } catch { $err = $_.Exception.Message }
            $err | Should -Not -BeNullOrEmpty
            $err | Should -BeLike "*$dir*"
            $err | Should -BeLike '*probably not elevated*'
        }
        finally {
            $ErrorActionPreference = 'Continue'
            $null = @(& icacls.exe $dir /reset 2>&1)
            $global:LASTEXITCODE = 0
            $ErrorActionPreference = $old
        }
    }
}

Describe 'Bootstrap: step 6 - tool landing (hermetic mocks, never touches C:\PakageSync)' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\RepoContract.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\DotfilesExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RuntimeExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Bootstrap.ps1')

        $script:NewConfig = {
            param([string]$StateDir)
            return [pscustomobject]@{ role = 'B'; stateDir = $StateDir; httpPort = 8788; verdaccioPort = 4873;
                categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true };
                winget = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' } }
        }
        $script:NewTool = {
            param([string]$Root)
            $tool = Join-Path $Root 'runtime\tool'
            New-Item -ItemType Directory -Path (Join-Path $tool 'src') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $tool 'src\Install-OfflineBootstrap.ps1'), '# dummy', (New-Object System.Text.UTF8Encoding($true)))
            [System.IO.File]::WriteAllText((Join-Path $tool 'packagesync.b.json'), '{ "role": "B" }', (New-Object System.Text.UTF8Encoding($true)))
        }
    }

    It 'robocopies the tool, skips config overwrite and places the launcher' -Tag Fast {
        $root = Join-Path $TestDrive 't1'
        & $script:NewTool $root
        $stateDir = Join-Path $TestDrive 't1state'
        $cfg = & $script:NewConfig $stateDir
        $landing = Join-Path $TestDrive 't1-landing'
        # Pre-create the landing config -> the first-copy branch must be skipped.
        New-Item -ItemType Directory -Path (Join-Path $landing 'config') -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $landing 'config\packagesync.json'), '{}', (New-Object System.Text.UTF8Encoding($false)))

        $script:robocopyArgs = $null
        Mock Invoke-OSyncRobocopy { param($Source, $Destination, $ExtraArgs) $script:robocopyArgs = $ExtraArgs; return 1 }
        Mock Test-OSyncTrustedDirOwner { return $true }
        Mock Invoke-OSyncBootstrapGrantAcl { }

        $s = Invoke-OSyncBootstrapStepToolLanding -Config $cfg -Root $root -LandingRoot $landing

        $s.Status | Should -Be 'done'
        $script:robocopyArgs | Should -Contain '/MIR'
        $script:robocopyArgs | Should -Contain '/XD'
        $script:robocopyArgs | Should -Contain 'config'
        Should -Invoke Invoke-OSyncRobocopy -Times 1 -Exactly -Scope It -ParameterFilter { $Destination -eq $landing }
        # Real Copy-Item: pre-existing config must remain byte-for-byte untouched.
        ([System.IO.File]::ReadAllText((Join-Path $landing 'config\packagesync.json'))) | Should -Be '{}'
        (Test-Path -LiteralPath (Join-Path $stateDir 'bin\launch-apply.ps1') -PathType Leaf) | Should -Be $true
        # Landing family hardening created .new/.old siblings and granted each policy.
        (Test-Path -LiteralPath ($landing + '.new') -PathType Container) | Should -Be $true
        (Test-Path -LiteralPath ($landing + '.old') -PathType Container) | Should -Be $true
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 3 -Exactly -Scope It
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 1 -Exactly -Scope It -ParameterFilter { $Dir -eq $landing -and $Policy -eq 'SystemAdminsRWUsersRX' }
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 1 -Exactly -Scope It -ParameterFilter { $Dir -eq ($landing + '.new') -and $Policy -eq 'SystemAdminsRWUsersRX' }
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 1 -Exactly -Scope It -ParameterFilter { $Dir -eq ($landing + '.old') -and $Policy -eq 'SystemAdminsRWUsersRX' }
    }

    It 'first-run seeds the landing config from the tool payload' -Tag Fast {
        $root = Join-Path $TestDrive 't2'
        & $script:NewTool $root
        $stateDir = Join-Path $TestDrive 't2state'
        $cfg = & $script:NewConfig $stateDir
        $landing = Join-Path $TestDrive 't2-landing'

        Mock Invoke-OSyncRobocopy { return 1 }
        Mock Test-OSyncTrustedDirOwner { return $true }
        Mock Invoke-OSyncBootstrapGrantAcl { }

        $s = Invoke-OSyncBootstrapStepToolLanding -Config $cfg -Root $root -LandingRoot $landing

        $s.Status | Should -Be 'done'
        $seeded = Join-Path $landing 'config\packagesync.json'
        (Test-Path -LiteralPath $seeded -PathType Leaf) | Should -Be $true
        ([System.IO.File]::ReadAllText($seeded)) | Should -Be '{ "role": "B" }'
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 3 -Exactly -Scope It
    }

    It 'WhatIf makes no writes (no robocopy, no ACL hardening, no launcher)' -Tag Fast {
        $root = Join-Path $TestDrive 't3'
        & $script:NewTool $root
        $stateDir = Join-Path $TestDrive 't3state'
        $cfg = & $script:NewConfig $stateDir
        $landing = Join-Path $TestDrive 't3-landing'
        Mock Invoke-OSyncRobocopy { }
        Mock Invoke-OSyncBootstrapGrantAcl { }

        $s = Invoke-OSyncBootstrapStepToolLanding -Config $cfg -Root $root -LandingRoot $landing -WhatIf
        $s.Status | Should -Be 'done'
        $s.Data.LandingRoot | Should -Be $landing
        Should -Invoke Invoke-OSyncRobocopy -Times 0 -Scope It
        Should -Invoke Invoke-OSyncBootstrapGrantAcl -Times 0 -Scope It
        (Test-Path -LiteralPath (Join-Path $stateDir 'bin\launch-apply.ps1')) | Should -Be $false
        (Test-Path -LiteralPath $landing) | Should -Be $false
    }

    It 'launcher content contract: pinned param forwarding, root paths and ordered self-heal before execution' -Tag Fast {
        $content = Get-OSyncLaunchApplyScriptContent

        # Must parse cleanly as PowerShell with zero syntax errors.
        $parseErrors = $null
        $tokens = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($content, [ref]$tokens, [ref]$parseErrors)
        $parseErrors.Count | Should -Be 0
        $ast | Should -Not -BeNullOrEmpty

        # Exact trimmed lines: param block contract + pinned root family paths.
        $lines = @($content -split "\r?\n" | ForEach-Object { $_.Trim() })
        $lines | Should -Contain '[Parameter(Mandatory = $true)][string]$ScriptRel,'
        $lines | Should -Contain '[Parameter(ValueFromRemainingArguments = $true)][string[]]$ScriptArgs = @()'
        $lines | Should -Contain "`$root = 'C:\PakageSync'"
        $lines | Should -Contain "`$newDir = 'C:\PakageSync.new'"
        $lines | Should -Contain "`$oldDir = 'C:\PakageSync.old'"
        $lines | Should -Contain 'exit $LASTEXITCODE'

        # Ordered self-heal: recover .new then .old into $root, clean remnants,
        # then resolve <root>\src\<ScriptRel> and forward @ScriptArgs to powershell.exe.
        $idxNew = $content.IndexOf("Rename-Item -LiteralPath `$newDir -NewName 'PakageSync' -Force")
        $idxOld = $content.IndexOf("Rename-Item -LiteralPath `$oldDir -NewName 'PakageSync' -Force")
        $idxClean = $content.IndexOf('Remove-Item -LiteralPath $r -Recurse -Force')
        $idxResolve = $content.IndexOf('$script = Join-Path (Join-Path $root ''src'') $ScriptRel')
        $idxExec = $content.IndexOf('& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script @ScriptArgs')
        $idxNew | Should -BeGreaterThan 0
        $idxOld | Should -BeGreaterThan $idxNew
        $idxClean | Should -BeGreaterThan $idxOld
        $idxResolve | Should -BeGreaterThan $idxClean
        $idxExec | Should -BeGreaterThan $idxResolve
    }
}

Describe 'Bootstrap: step 7 + orchestration invariants' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\RepoContract.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\DotfilesExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RuntimeExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Bootstrap.ps1')

        $script:NewConfig = {
            param([string]$StateDir)
            return [pscustomobject]@{ role = 'B'; stateDir = $StateDir; repoRoot = 'C:\unused\repo'; httpPort = 8788; verdaccioPort = 4873;
                categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true };
                winget = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' } }
        }
        $script:NewRepo = {
            param([string]$Root)
            New-Item -ItemType Directory -Path $Root -Force | Out-Null
            $rt = Join-Path $Root 'runtime'
            New-Item -ItemType Directory -Path $rt -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $rt 'runtime-winget.txt'), "Python.Python.3.12@3.12.10`r`n", (New-Object System.Text.UTF8Encoding($true)))
            $null = New-OSyncFilesManifest -Dir $rt
            $wg = Join-Path $Root 'winget'
            New-Item -ItemType Directory -Path $wg -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $wg 'packages.txt'), "7zip.7zip@26.02`r`n", (New-Object System.Text.UTF8Encoding($true)))
            $null = New-OSyncFilesManifest -Dir $wg
            $null = Publish-OSyncIndex -StagingDir $Root
        }

        # Mocks shared by the orchestration tests: step functions except 5/6/7.
        $script:MockAllSteps = {
            Mock Invoke-OSyncBootstrapStepVcRuntime { New-OSyncBootstrapStepResult -Step '0-vcruntime' -Status 'skipped' -Message 'mocked' }
            Mock Invoke-OSyncBootstrapStepAppInstaller { New-OSyncBootstrapStepResult -Step '1-appinstaller' -Status 'done' -Message 'mocked' -Data @{ WingetExe = 'C:\fake\winget.exe' } }
            Mock Invoke-OSyncBootstrapStepLocalManifest { New-OSyncBootstrapStepResult -Step '2-localmanifest' -Status 'skipped' -Message 'mocked' }
            Mock Invoke-OSyncBootstrapStepRuntimeWinget { New-OSyncBootstrapStepResult -Step '3-runtime-winget' -Status 'done' -Message 'mocked' -Data @{ PythonExe = 'C:\Python312\python.exe'; NodeExe = 'C:\node\node.exe' } }
            Mock Invoke-OSyncBootstrapStepNpm { New-OSyncBootstrapStepResult -Step '4-verdaccio' -Status 'done' -Message 'mocked' }
            Mock Invoke-OSyncBootstrapStepBun { New-OSyncBootstrapStepResult -Step '4.5-bun' -Status 'skipped' -Message 'mocked' }
            # Step 5 is REAL in the dedicated 'stateDir layout' describe; here it
            # is mocked because the real icacls hardening makes state\ Users-RX -
            # the TEST process (a non-elevated/filtered token) could then no
            # longer write the system store in step 7 nor clean TestDrive.
            # Production runs elevated, so the real hardening + step 7 coexist.
            Mock Invoke-OSyncBootstrapStepStateDirLayout { New-OSyncBootstrapStepResult -Step '5-statedir-acl' -Status 'done' -Message 'mocked' }
            Mock Invoke-OSyncBootstrapStepToolLanding { New-OSyncBootstrapStepResult -Step '6-tool-landing' -Status 'done' -Message 'mocked' }
        }

        # In-process stand-in for robocopy so New-OSyncBootstrapWorkCopy stays
        # unit-test isolated (no external robocopy.exe child process).
        $script:MockWorkCopyCopy = {
            Mock Invoke-OSyncRobocopy {
                param($Source, $Destination)
                New-Item -ItemType Directory -Path $Destination -Force | Out-Null
                Copy-Item -Path (Join-Path $Source '*') -Destination $Destination -Recurse -Force
                return 1
            }
        }
    }

    It 'step 7 sets bootstrapped=true and records the runtime hashes' -Tag Fast {
        $bw = Join-Path $TestDrive 'bw7'
        New-Item -ItemType Directory -Path (Join-Path $bw 'runtime') -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $bw 'runtime\runtime-winget.txt'), "Python.Python.3.12@3.12.10`r`n", (New-Object System.Text.UTF8Encoding($true)))
        $null = New-OSyncFilesManifest -Dir (Join-Path $bw 'runtime')
        $stateDir = Join-Path $TestDrive 's7state'
        $cfg = & $script:NewConfig $stateDir

        $s = Set-OSyncBootstrapComplete -Config $cfg -Bw $bw -WingetExe 'C:\fake\winget.exe' -PythonExe 'C:\py\python.exe' -NodeExe 'C:\node\node.exe'

        $s.Status | Should -Be 'done'
        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.bootstrapped | Should -Be $true
        $state.wingetExePath | Should -Be 'C:\fake\winget.exe'
        $state.pythonExePath | Should -Be 'C:\py\python.exe'
        $state.nodeExePath | Should -Be 'C:\node\node.exe'
        $state.runtimeWingetHash | Should -Not -BeNullOrEmpty
        $state.runtimeFilesHash | Should -Not -BeNullOrEmpty
    }

    It 'step 7 WhatIf sets nothing' -Tag Fast {
        $bw = Join-Path $TestDrive 'bw7w'
        New-Item -ItemType Directory -Path (Join-Path $bw 'runtime') -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $bw 'runtime\runtime-winget.txt'), "x`r`n")
        $stateDir = Join-Path $TestDrive 's7w'
        $cfg = & $script:NewConfig $stateDir
        $s = Set-OSyncBootstrapComplete -Config $cfg -Bw $bw -WhatIf
        $s.Status | Should -Be 'done'
        (Test-Path -LiteralPath (Join-Path $stateDir 'state\system-state.json')) | Should -Be $false
    }

    It 'orchestration: happy path reaches bootstrapped=true' -Tag Fast {
        $repo = Join-Path $TestDrive 'repo-happy'
        & $script:NewRepo $repo
        $stateDir = Join-Path $TestDrive 'oh-state'
        $cfg = & $script:NewConfig $stateDir
        $cfg.repoRoot = $repo
        $cfg.categories.npm = $false          # the fixture repo has no npm category
        & $script:MockAllSteps
        & $script:MockWorkCopyCopy

        $result = Invoke-OSyncBootstrap -Config $cfg -VerdaccioTaskName 'PakageSync-Verdaccio-QA'

        $result.Success | Should -Be $true
        $result.Bootstrapped | Should -Be $true
        $result.WingetExe | Should -Be 'C:\fake\winget.exe'
        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.bootstrapped | Should -Be $true
        $result.Steps.Count | Should -Be 8     # 0,1,2,3 (winget) + 4.5-bun (unconditional, gate->skipped) + 5,6,7
    }

    It 'orchestration: WhatIf makes no state writes' -Tag Fast {
        $repo = Join-Path $TestDrive 'repo-wi'
        & $script:NewRepo $repo
        $stateDir = Join-Path $TestDrive 'oiw-state'
        $cfg = & $script:NewConfig $stateDir
        $cfg.repoRoot = $repo
        $cfg.categories.npm = $false
        & $script:MockAllSteps

        $result = Invoke-OSyncBootstrap -Config $cfg -WhatIf -VerdaccioTaskName 'PakageSync-Verdaccio-QA'

        $result.Success | Should -Be $true
        (Test-Path -LiteralPath (Join-Path $stateDir 'state\system-state.json')) | Should -Be $false
    }

    It 'orchestration: a failing step keeps bootstrapped=false' -Tag Fast {
        $repo = Join-Path $TestDrive 'repo-fail'
        & $script:NewRepo $repo
        $stateDir = Join-Path $TestDrive 'of-state'
        $cfg = & $script:NewConfig $stateDir
        $cfg.repoRoot = $repo
        $cfg.categories.npm = $false
        & $script:MockAllSteps
        & $script:MockWorkCopyCopy
        Mock Invoke-OSyncBootstrapStepRuntimeWinget { throw 'winget install FAILED (mocked)' }

        $result = Invoke-OSyncBootstrap -Config $cfg -VerdaccioTaskName 'PakageSync-Verdaccio-QA'

        $result.Success | Should -Be $false
        $result.Bootstrapped | Should -Be $false
        $result.Error | Should -BeLike '*FAILED*'
        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.bootstrapped | Should -Be $false
    }

    It 'orchestration: a forced failure after step 5 still leaves Steps populated (real last step reported)' -Tag Fast {
        # B-side incident 2026-09: the entry script's 'FAILED (step ...)'
        # printed '' because $result.Steps was only assigned on the success
        # path. After a failure the catch must expose the steps that already
        # completed so the last step name is the REAL one.
        $repo = Join-Path $TestDrive 'repo-steps'
        & $script:NewRepo $repo
        $stateDir = Join-Path $TestDrive 'os-steps'
        $cfg = & $script:NewConfig $stateDir
        $cfg.repoRoot = $repo
        $cfg.categories.npm = $false
        & $script:MockAllSteps
        & $script:MockWorkCopyCopy
        Mock Invoke-OSyncBootstrapStepRuntimeWinget { throw 'runtime winget FAILED (mocked)' }

        $result = Invoke-OSyncBootstrap -Config $cfg -VerdaccioTaskName 'PakageSync-Verdaccio-QA'

        $result.Success | Should -Be $false
        $result.Steps.Count | Should -BeGreaterThan 0
        $result.Steps[-1].Step | Should -Not -BeNullOrEmpty
        $result.Steps[-1].Step | Should -Be '2-localmanifest'
    }

    It 'orchestration: corrupt repository runs only early stateDir layout then aborts before install steps' -Tag Fast {
        $repo = Join-Path $TestDrive 'repo-corrupt'
        & $script:NewRepo $repo
        # Tamper the signed-by-index manifest -> winget category Missing.
        [System.IO.File]::WriteAllText((Join-Path $repo 'winget\files.json'), "tampered`r`n")
        $stateDir = Join-Path $TestDrive 'oc-state'
        $cfg = & $script:NewConfig $stateDir
        $cfg.repoRoot = $repo
        $cfg.categories.npm = $false

        # By design step 5 layout runs FIRST (before the integrity gate) so the
        # work copy under <stateDir>\work is ACL-hardened. Mock it for isolation.
        Mock Invoke-OSyncBootstrapStepStateDirLayout { New-OSyncBootstrapStepResult -Step '5-statedir-acl' -Status 'done' -Message 'mocked' }
        Mock Invoke-OSyncBootstrapStepVcRuntime { throw 'install steps must not run on corrupt repo' }
        Mock Invoke-OSyncBootstrapStepAppInstaller { throw 'install steps must not run on corrupt repo' }
        Mock Invoke-OSyncBootstrapStepToolLanding { throw 'install steps must not run on corrupt repo' }
        Mock Set-OSyncBootstrapComplete { throw 'must not set bootstrapped on corrupt repo' }

        $result = Invoke-OSyncBootstrap -Config $cfg -VerdaccioTaskName 'PakageSync-Verdaccio-QA'

        $result.Success | Should -Be $false
        $result.Bootstrapped | Should -Be $false
        $result.Error | Should -BeLike '*winget*'
        $result.Steps.Count | Should -Be 1
        $result.Steps[0].Step | Should -Be '5-statedir-acl'
        Should -Invoke Invoke-OSyncBootstrapStepVcRuntime -Times 0 -Scope It
        Should -Invoke Invoke-OSyncBootstrapStepAppInstaller -Times 0 -Scope It
        Should -Invoke Invoke-OSyncBootstrapStepToolLanding -Times 0 -Scope It
        Should -Invoke Set-OSyncBootstrapComplete -Times 0 -Scope It
        (Test-Path -LiteralPath (Join-Path $stateDir 'state\system-state.json')) | Should -Be $false
    }

    It 'orchestration: payload corruption fails local work-copy verification before any install step' -Tag Fast {
        $repo = Join-Path $TestDrive 'repo-payload-corrupt'
        & $script:NewRepo $repo
        [System.IO.File]::WriteAllText((Join-Path $repo 'winget\packages.txt'), "tampered`r`n")
        $stateDir = Join-Path $TestDrive 'oc-payload-state'
        $cfg = & $script:NewConfig $stateDir
        $cfg.repoRoot = $repo
        $cfg.categories.npm = $false

        # Only step 5 runs before integrity + work-copy verification; install
        # steps are deliberately NOT given MockAllSteps mocks they never reach.
        Mock Invoke-OSyncBootstrapStepStateDirLayout { New-OSyncBootstrapStepResult -Step '5-statedir-acl' -Status 'done' -Message 'mocked' }
        & $script:MockWorkCopyCopy
        Mock Invoke-OSyncBootstrapStepVcRuntime { throw 'install steps must not run on bad work copy' }
        Mock Invoke-OSyncBootstrapStepAppInstaller { throw 'install steps must not run on bad work copy' }
        Mock Invoke-OSyncBootstrapStepToolLanding { throw 'install steps must not run on bad work copy' }
        Mock Set-OSyncBootstrapComplete { throw 'must not set bootstrapped on bad work copy' }

        $result = Invoke-OSyncBootstrap -Config $cfg -VerdaccioTaskName 'PakageSync-Verdaccio-QA'

        $result.Success | Should -Be $false
        $result.Bootstrapped | Should -Be $false
        $result.Error | Should -BeLike '*work copy re-verification FAILED*'
        $result.Steps.Count | Should -Be 1
        $result.Steps[0].Step | Should -Be '5-statedir-acl'
        Should -Invoke Invoke-OSyncBootstrapStepVcRuntime -Times 0 -Scope It
        Should -Invoke Invoke-OSyncBootstrapStepAppInstaller -Times 0 -Scope It
        Should -Invoke Invoke-OSyncBootstrapStepToolLanding -Times 0 -Scope It
        Should -Invoke Set-OSyncBootstrapComplete -Times 0 -Scope It
    }

    It 'orchestration: -ToolLandingRoot is forwarded to Step 6 -LandingRoot while omitted keeps C:\PakageSync' -Tag Fast {
        $repo = Join-Path $TestDrive 'repo-toolroot'
        & $script:NewRepo $repo
        $stateDir = Join-Path $TestDrive 'otool-state'
        $cfg = & $script:NewConfig $stateDir
        $cfg.repoRoot = $repo
        $cfg.categories.npm = $false
        & $script:MockAllSteps
        & $script:MockWorkCopyCopy

        $customLanding = Join-Path $TestDrive 'custom-tool-landing'
        $script:landingArgs = @()
        Mock Invoke-OSyncBootstrapStepToolLanding {
            param($Config, $Root, [string]$LandingRoot = 'C:\PakageSync', $WhatIf)
            $script:landingArgs += $LandingRoot
            return (New-OSyncBootstrapStepResult -Step '6-tool-landing' -Status 'done' -Message 'mocked' -Data @{ Landing = $LandingRoot })
        }

        $r1 = Invoke-OSyncBootstrap -Config $cfg -ToolLandingRoot $customLanding -VerdaccioTaskName 'PakageSync-Verdaccio-QA'
        $r1.Success | Should -Be $true -Because $r1.Error
        Should -Invoke Invoke-OSyncBootstrapStepToolLanding -Times 1 -Exactly -Scope It -ParameterFilter { $LandingRoot -eq $customLanding }

        # Omitted / blank keeps the default landing root untouched.
        $r2 = Invoke-OSyncBootstrap -Config $cfg -VerdaccioTaskName 'PakageSync-Verdaccio-QA'
        $r2.Success | Should -Be $true -Because $r2.Error
        $r3 = Invoke-OSyncBootstrap -Config $cfg -ToolLandingRoot '' -VerdaccioTaskName 'PakageSync-Verdaccio-QA'
        $r3.Success | Should -Be $true -Because $r3.Error
        $script:landingArgs.Count | Should -Be 3
        $script:landingArgs[0] | Should -Be $customLanding
        $script:landingArgs[1] | Should -Be 'C:\PakageSync'
        $script:landingArgs[2] | Should -Be 'C:\PakageSync'
    }

    It 'orchestration: role must be B' -Tag Fast {
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'role-state')
        $cfg.role = 'A'
        $result = Invoke-OSyncBootstrap -Config $cfg
        $result.Success | Should -Be $false
        $result.Error | Should -BeLike "*role must be 'B'*"
    }
}

Describe 'Bootstrap: apply.lock helpers' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Bootstrap.ps1')
    }

    It 'acquires a fresh lock and releases it only when owned' -Tag Fast {
        $stateDir = Join-Path $TestDrive 'lock1'
        Test-OSyncAcquireBootstrapLock -StateDir $stateDir -TimeoutSeconds 5 | Should -Be $true
        (Test-Path -LiteralPath (Join-Path $stateDir 'run\apply.lock') -PathType Leaf) | Should -Be $true
        Remove-OSyncBootstrapLock -StateDir $stateDir
        (Test-Path -LiteralPath (Join-Path $stateDir 'run\apply.lock')) | Should -Be $false
    }

    It 'does not release a lock it does not own' -Tag Fast {
        $stateDir = Join-Path $TestDrive 'lock2'
        New-Item -ItemType Directory -Path (Join-Path $stateDir 'run') -Force | Out-Null
        $other = 'PID=999999 TIMESTAMP=' + [DateTime]::UtcNow.ToString('o')
        [System.IO.File]::WriteAllText((Join-Path $stateDir 'run\apply.lock'), $other)
        Remove-OSyncBootstrapLock -StateDir $stateDir
        (Test-Path -LiteralPath (Join-Path $stateDir 'run\apply.lock') -PathType Leaf) | Should -Be $true
    }

    It 'breaks a stale (>2h) lock and acquires' -Tag Fast {
        $stateDir = Join-Path $TestDrive 'lock3'
        New-Item -ItemType Directory -Path (Join-Path $stateDir 'run') -Force | Out-Null
        $old = 'PID=999999 TIMESTAMP=' + [DateTime]::UtcNow.AddHours(-3).ToString('o')
        [System.IO.File]::WriteAllText((Join-Path $stateDir 'run\apply.lock'), $old)
        Test-OSyncAcquireBootstrapLock -StateDir $stateDir -TimeoutSeconds 5 | Should -Be $true
    }

    It 'breaks a future-timestamp (>5min ahead) lock and acquires' -Tag Fast {
        $stateDir = Join-Path $TestDrive 'lock4'
        New-Item -ItemType Directory -Path (Join-Path $stateDir 'run') -Force | Out-Null
        $future = 'PID=999999 TIMESTAMP=' + [DateTime]::UtcNow.AddMinutes(10).ToString('o')
        [System.IO.File]::WriteAllText((Join-Path $stateDir 'run\apply.lock'), $future)
        Test-OSyncAcquireBootstrapLock -StateDir $stateDir -TimeoutSeconds 5 | Should -Be $true
    }

    It 'waits and gives up while a fresh lock is held' -Tag Slow {
        $stateDir = Join-Path $TestDrive 'lock5'
        New-Item -ItemType Directory -Path (Join-Path $stateDir 'run') -Force | Out-Null
        $fresh = 'PID=999999 TIMESTAMP=' + [DateTime]::UtcNow.ToString('o')
        [System.IO.File]::WriteAllText((Join-Path $stateDir 'run\apply.lock'), $fresh)
        Test-OSyncAcquireBootstrapLock -StateDir $stateDir -TimeoutSeconds 1 | Should -Be $false
    }
}

# NOTE - elevation-gate test exclusion (B-side incident 2026-09): the
# elevation gate lives in the THIN entry script src\Install-OfflineBootstrap
# .ps1, NOT in the lib orchestrator this suite tests (it is a 5-line
# WindowsPrincipal check that exits 1 BEFORE any directory creation, lock
# acquisition or Invoke-OSyncBootstrap call). Entry scripts are deliberately
# not unit-tested here - invoking one would import the module, resolve a real
# config path and take the real apply.lock, none of which is hermetic. That
# matches the existing precedent: tests\ApplyOrchestrator.Tests.ps1 tests the
# lib-level orchestrator (Invoke-OSyncApply) and never invokes its entry
# script either. The lib layer the gate protects (steps, ACL hardening,
# failure reporting) is fully covered above.
# Unit tests mock ACL hardening (except the two Medium read-back tests which
# restore each TestDrive subdir ACL in finally), so no TestDrive-wide icacls
# cleanup is needed here.

