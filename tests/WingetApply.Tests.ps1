#Requires -Version 5.1
<#
.SYNOPSIS
    Pester 5 unit tests for src\lib\WingetApply.ps1.

.DESCRIPTION
    Exit-code mapping table (mocked winget invocation), packages.txt /
    runtime-winget.txt exclusion logic, the port-coupling guard, and the
    exact winget command line (fake winget .cmd). NO network is touched and
    no real winget install is performed by any test.

    Run:
      powershell -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester tests\WingetApply.Tests.ps1 -PassThru"

.NOTES
    Pester 5 runs BeforeAll/It in their own script scopes, so helper
    functions/scriptblocks are defined INSIDE BeforeAll and data is shared
    via $script: scope. Mock scriptblocks read $script:mockExitCode to
    control the simulated winget exit code per test.
#>

Describe 'WingetApply: exit-code mapping table (mocked winget invocation)' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')

        $script:fixtureDir = Join-Path $PSScriptRoot 'fixtures\winget\7zip.7zip'

        # Builds a work copy whose 7zip manifest is REWRITTEN to
        # http://127.0.0.1:8788/... (the realistic post-export state).
        $script:NewWorkCopy = {
            param([string]$Root)
            $pkgDir = Join-Path $Root 'winget\7zip.7zip'
            New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:fixtureDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') -Destination $pkgDir
            [System.IO.File]::WriteAllBytes((Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.msi'), [byte[]]@(1, 2, 3))
            ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') `
                -IdDir $pkgDir -Id '7zip.7zip' -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $Root 'winget\packages.txt'), "7zip.7zip@26.02`r`n", (New-Object System.Text.UTF8Encoding($true)))
        }

        $script:NewConfig = {
            param([string]$StateDir)
            return [pscustomobject]@{
                role     = 'B'
                stateDir = $StateDir
                httpPort = 8788
                winget   = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' }
            }
        }

        $script:work = Join-Path $TestDrive 'work'
        & $script:NewWorkCopy $script:work

        # Simulated winget exit code, controlled per test.
        $script:mockExitCode = 0

        Mock Resolve-OSyncWingetExePath { return 'C:\fake\winget.exe' }
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }
        Mock Stop-OSyncHttpServer { }
        Mock Invoke-OSyncWingetInstall {
            if ($Arguments[0] -eq 'list') {
                # Live scope probes read 'absent' (empty exit-0 output).
                return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = '' }
            }
            if ($Arguments -match 'second\.Pkg') {
                return [pscustomobject]@{ ExitCode = 1; TimedOut = $false; Output = 'boom' }
            }
            return [pscustomobject]@{ ExitCode = $script:mockExitCode; TimedOut = $false; Output = 'mocked install output' }
        }
    }

    It 'exit 0 -> ok, state record written with version and sha256' {
        $stateDir = Join-Path $TestDrive 'state-ok'
        $cfg = & $script:NewConfig $stateDir
        $script:mockExitCode = 0

        $report = Invoke-OSyncWingetApply -WorkDir $script:work -Config $cfg

        $report.ok.Count | Should -Be 1
        $report.ok[0].Id | Should -Be '7zip.7zip'
        $report.ok[0].Version | Should -Be '26.02'
        $report.ok[0].Sha256 | Should -Be 'db407a4f6d4999e5c7bc00ce8a882be94717b56e7fa68140fe3f12605d91643e'
        $report.satisfied.Count | Should -Be 0
        $report.failed.Count | Should -Be 0

        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.winget['7zip.7zip'].version | Should -Be '26.02'
        $state.winget['7zip.7zip'].sha256 | Should -Be 'db407a4f6d4999e5c7bc00ce8a882be94717b56e7fa68140fe3f12605d91643e'
    }

    It 'treats winget 0x8A150109 (installer exit 3010) as success requiring reboot' {
        $stateDir = Join-Path $TestDrive 'state-reboot-required'
        $cfg = & $script:NewConfig $stateDir
        $script:mockExitCode = -1978334967

        $report = Invoke-OSyncWingetApply -WorkDir $script:work -Config $cfg

        $report.ok.Count | Should -Be 1
        $report.ok[0].Id | Should -Be '7zip.7zip'
        $report.ok[0].ExitCode | Should -Be -1978334967
        $report.failed.Count | Should -Be 0
        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.winget['7zip.7zip'].version | Should -Be '26.02'
    }
    It 'each satisfied exit code maps to satisfied and writes the state record' {
        # The constant currently holds @(0); 0 is handled by the ok branch, so
        # extend it with a representative NON-ZERO satisfied code to exercise
        # the satisfied branch (the real observed codes are pinned after QA).
        # -1978273215 == 0x8A150011, winget's "already installed" code.
        $script:WingetSatisfiedExitCodes = @(0, -1978273215)

        foreach ($code in $script:WingetSatisfiedExitCodes) {
            $stateDir = Join-Path $TestDrive ('state-sat-{0}' -f $code)
            $cfg = & $script:NewConfig $stateDir
            $script:mockExitCode = $code

            $report = Invoke-OSyncWingetApply -WorkDir $script:work -Config $cfg

            if ($code -eq 0) {
                $report.ok.Count | Should -Be 1
                $report.satisfied.Count | Should -Be 0
            }
            else {
                $report.satisfied.Count | Should -Be 1
                $report.satisfied[0].Id | Should -Be '7zip.7zip'
                $report.satisfied[0].ExitCode | Should -Be $code
                $report.ok.Count | Should -Be 0
            }
            $report.failed.Count | Should -Be 0

            $state = Get-OSyncState -Category winget -StateDir $stateDir
            $state.winget['7zip.7zip'].version | Should -Be '26.02'
        }
    }

    It 'non-zero non-satisfied exit -> failed, no state record, aggregate throws' {
        $stateDir = Join-Path $TestDrive 'state-fail'
        $cfg = & $script:NewConfig $stateDir
        $script:mockExitCode = 1

        { Invoke-OSyncWingetApply -WorkDir $script:work -Config $cfg } |
            Should -Throw -ExpectedMessage '*failed to install*7zip.7zip*'

        # No state record for a failed package.
        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.winget.Keys | Should -Not -Contain '7zip.7zip'
    }

    It 'a failed package does not stop later packages (aggregate still throws)' {
        $work = Join-Path $TestDrive 'work-continue'
        & $script:NewWorkCopy $work
        $pkgDir2 = Join-Path $work 'winget\second.Pkg'
        New-Item -ItemType Directory -Path $pkgDir2 -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:fixtureDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') `
            -Destination (Join-Path $pkgDir2 'Second_1.0.0_Machine_X64_wix_zh-CN.yaml')
        [System.IO.File]::WriteAllBytes((Join-Path $pkgDir2 'Second_1.0.0_Machine_X64_wix_zh-CN.msi'), [byte[]]@(9))
        ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $pkgDir2 'Second_1.0.0_Machine_X64_wix_zh-CN.yaml') `
            -IdDir $pkgDir2 -Id 'second.Pkg' -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
        Add-Content -LiteralPath (Join-Path $work 'winget\packages.txt') -Value 'second.Pkg@1.0.0'

        $stateDir = Join-Path $TestDrive 'state-continue'
        $cfg = & $script:NewConfig $stateDir
        $script:mockExitCode = 0

        { Invoke-OSyncWingetApply -WorkDir $work -Config $cfg } |
            Should -Throw -ExpectedMessage '*second.Pkg*'

        # 7zip was still processed AFTER the failure (state record written).
        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.winget['7zip.7zip'].version | Should -Be '26.02'
    }

    It 'a package directory without any YAML is recorded as failed (exit -1)' {
        $work = Join-Path $TestDrive 'work-nomanifest'
        & $script:NewWorkCopy $work
        New-Item -ItemType Directory -Path (Join-Path $work 'winget\empty.Pkg') -Force | Out-Null
        Add-Content -LiteralPath (Join-Path $work 'winget\packages.txt') -Value 'empty.Pkg'

        $stateDir = Join-Path $TestDrive 'state-nomanifest'
        $cfg = & $script:NewConfig $stateDir
        $script:mockExitCode = 0

        { Invoke-OSyncWingetApply -WorkDir $work -Config $cfg } |
            Should -Throw -ExpectedMessage '*empty.Pkg*'

        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.winget['7zip.7zip'].version | Should -Be '26.02'
    }

    It 'returns a SINGLE report object - no leaked log paths in the pipeline' {
        $stateDir = Join-Path $TestDrive 'state-shape'
        $cfg = & $script:NewConfig $stateDir
        $script:mockExitCode = 0

        $report = Invoke-OSyncWingetApply -WorkDir $script:work -Config $cfg

        $report -is [System.Array] | Should -BeFalse
        $report.GetType().Name | Should -Be 'PSCustomObject'
        @($report).Count | Should -Be 1
        $report.category | Should -Be 'winget'
        $report.wingetExe | Should -Be 'C:\fake\winget.exe'
    }
}

Describe 'WingetApply: packages.txt / runtime exclusion (work copy runtime-winget.txt)' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')

        $script:fixtureDir = Join-Path $PSScriptRoot 'fixtures\winget\7zip.7zip'
        $script:NewWorkCopy = {
            param([string]$Root)
            $pkgDir = Join-Path $Root 'winget\7zip.7zip'
            New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:fixtureDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') -Destination $pkgDir
            [System.IO.File]::WriteAllBytes((Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.msi'), [byte[]]@(1, 2, 3))
            ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') `
                -IdDir $pkgDir -Id '7zip.7zip' -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $Root 'winget\packages.txt'), "7zip.7zip@26.02`r`n", (New-Object System.Text.UTF8Encoding($true)))
        }
        $script:NewConfig = {
            param([string]$StateDir)
            return [pscustomobject]@{
                role     = 'B'
                stateDir = $StateDir
                httpPort = 8788
                winget   = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' }
            }
        }

        $script:mockExitCode = 0
        Mock Resolve-OSyncWingetExePath { return 'C:\fake\winget.exe' }
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }
        Mock Stop-OSyncHttpServer { }
        Mock Invoke-OSyncWingetInstall {
            if ($Arguments[0] -eq 'list') {
                # Live scope probes read 'absent' (empty exit-0 output).
                return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = '' }
            }
            return [pscustomobject]@{ ExitCode = $script:mockExitCode; TimedOut = $false; Output = 'mocked' }
        }
    }

    It 'excludes runtime IDs read from the WORK COPY runtime-winget.txt' {
        $work = Join-Path $TestDrive 'work-excl'
        & $script:NewWorkCopy $work
        Add-Content -LiteralPath (Join-Path $work 'winget\packages.txt') -Value "Python.Python.3.12@3.12.10`nOpenJS.NodeJS.LTS@24.19.0"
        $runtimeDir = Join-Path $work 'runtime'
        New-Item -ItemType Directory -Path $runtimeDir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $runtimeDir 'runtime-winget.txt'),
            "Python.Python.3.12@3.12.10`nOpenJS.NodeJS.LTS@24.19.0",
            (New-Object System.Text.UTF8Encoding($true)))

        $stateDir = Join-Path $TestDrive 'state-excl'
        $cfg = & $script:NewConfig $stateDir
        $script:mockExitCode = 0

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config $cfg

        $report.ok.Count | Should -Be 1
        $report.ok[0].Id | Should -Be '7zip.7zip'
        $report.failed.Count | Should -Be 0

        # Runtime entries were never installed (no state records).
        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.winget.Keys | Should -Not -Contain 'Python.Python.3.12'
        $state.winget.Keys | Should -Not -Contain 'OpenJS.NodeJS.LTS'
    }

    It 'treats a missing runtime-winget.txt as no exclusions' {
        $work = Join-Path $TestDrive 'work-noexcl'
        & $script:NewWorkCopy $work
        Add-Content -LiteralPath (Join-Path $work 'winget\packages.txt') -Value 'Python.Python.3.12@3.12.10'
        # No runtime directory at all in this work copy.

        $stateDir = Join-Path $TestDrive 'state-noexcl'
        $cfg = & $script:NewConfig $stateDir
        $script:mockExitCode = 0

        # Python is NOT excluded -> attempted -> no manifest dir -> failed.
        { Invoke-OSyncWingetApply -WorkDir $work -Config $cfg } |
            Should -Throw -ExpectedMessage '*Python.Python.3.12*'
    }

    It 'empty packages.txt -> empty report, no install attempted, no server start' {
        $work = Join-Path $TestDrive 'work-empty'
        New-Item -ItemType Directory -Path (Join-Path $work 'winget') -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $work 'winget\packages.txt'), '', (New-Object System.Text.UTF8Encoding($true)))

        $stateDir = Join-Path $TestDrive 'state-empty'
        $cfg = & $script:NewConfig $stateDir
        $script:mockExitCode = 0

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config $cfg

        $report.ok.Count | Should -Be 0
        $report.satisfied.Count | Should -Be 0
        $report.failed.Count | Should -Be 0
        Should -Invoke Start-OSyncHttpServer -Times 0 -Scope It
    }
}

Describe 'WingetApply: port-coupling guard (Oracle r7-4)' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')

        $script:fixtureDir = Join-Path $PSScriptRoot 'fixtures\winget\7zip.7zip'
        $script:NewWorkCopy = {
            param([string]$Root)
            $pkgDir = Join-Path $Root 'winget\7zip.7zip'
            New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:fixtureDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') -Destination $pkgDir
            [System.IO.File]::WriteAllBytes((Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.msi'), [byte[]]@(1, 2, 3))
            ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') `
                -IdDir $pkgDir -Id '7zip.7zip' -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $Root 'winget\packages.txt'), "7zip.7zip@26.02`r`n", (New-Object System.Text.UTF8Encoding($true)))
        }
        $script:NewConfig = {
            param([string]$StateDir)
            return [pscustomobject]@{
                role     = 'B'
                stateDir = $StateDir
                httpPort = 8788
                winget   = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' }
            }
        }

        $script:mockExitCode = 0
        Mock Resolve-OSyncWingetExePath { return 'C:\fake\winget.exe' }
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }
        Mock Stop-OSyncHttpServer { }
        Mock Invoke-OSyncWingetInstall {
            if ($Arguments[0] -eq 'list') {
                # Live scope probes read 'absent' (empty exit-0 output).
                return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = '' }
            }
            return [pscustomobject]@{ ExitCode = $script:mockExitCode; TimedOut = $false; Output = 'mocked' }
        }
    }

    It 'fails fast when a rewritten YAML port differs from config.httpPort' {
        $work = Join-Path $TestDrive 'work-portbad'
        & $script:NewWorkCopy $work
        $yaml = Join-Path $work 'winget\7zip.7zip\7-Zip_26.02_Machine_X64_wix_zh-CN.yaml'
        ConvertTo-OSyncWingetYamlContent -YamlPath $yaml -IdDir (Split-Path -Parent $yaml) `
            -Id '7zip.7zip' -HttpBind '127.0.0.1' -HttpPort 9999 | Out-Null

        $stateDir = Join-Path $TestDrive 'state-portbad'
        $cfg = & $script:NewConfig $stateDir

        { Invoke-OSyncWingetApply -WorkDir $work -Config $cfg } |
            Should -Throw -ExpectedMessage '*port-coupling*'

        # Fail-fast: the HTTP server must never have been started.
        Should -Invoke Start-OSyncHttpServer -Times 0 -Scope It
    }

    It 'fails fast on an unparseable InstallerUrl (cannot prove coupling)' {
        $work = Join-Path $TestDrive 'work-portbad2'
        & $script:NewWorkCopy $work
        $yaml = Join-Path $work 'winget\7zip.7zip\7-Zip_26.02_Machine_X64_wix_zh-CN.yaml'
        $text = [System.IO.File]::ReadAllText($yaml, [System.Text.Encoding]::UTF8)
        $text = $text -replace 'http://127\.0\.0\.1:8788/[^\r\n]+', 'not a url at all'
        [System.IO.File]::WriteAllText($yaml, $text, (New-Object System.Text.UTF8Encoding($true)))

        $stateDir = Join-Path $TestDrive 'state-portbad2'
        $cfg = & $script:NewConfig $stateDir

        { Invoke-OSyncWingetApply -WorkDir $work -Config $cfg } |
            Should -Throw -ExpectedMessage '*port-coupling*'
    }

    It 'passes when all YAML ports match config.httpPort' {
        $work = Join-Path $TestDrive 'work-portok'
        & $script:NewWorkCopy $work

        $stateDir = Join-Path $TestDrive 'state-portok'
        $cfg = & $script:NewConfig $stateDir
        $script:mockExitCode = 0

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config $cfg
        $report.ok.Count | Should -Be 1
    }
}

Describe 'WingetApply: winget command line (fake winget .cmd)' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')

        $script:fixtureDir = Join-Path $PSScriptRoot 'fixtures\winget\7zip.7zip'

        # Fake winget: a .cmd stub that records every command line and exits 0.
        $script:recordFile = Join-Path $TestDrive 'winget-args.txt'
        $script:fakeWinget = Join-Path $TestDrive 'fakewinget.cmd'
        $fakeContent = "@echo off`r`necho %* >> `"$($script:recordFile)`"`r`nexit /b 0"
        [System.IO.File]::WriteAllText($script:fakeWinget, $fakeContent, [System.Text.Encoding]::ASCII)

        $script:work = Join-Path $TestDrive 'work-cmd'
        $pkgDir = Join-Path $script:work 'winget\7zip.7zip'
        New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:fixtureDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') -Destination $pkgDir
        [System.IO.File]::WriteAllBytes((Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.msi'), [byte[]]@(1, 2, 3))
        ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') `
            -IdDir $pkgDir -Id '7zip.7zip' -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $script:work 'winget\packages.txt'), "7zip.7zip@26.02`r`n", (New-Object System.Text.UTF8Encoding($true)))

        $script:cfg = [pscustomobject]@{
            role     = 'B'
            stateDir = (Join-Path $TestDrive 'state-cmd')
            httpPort = 8788
            winget   = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' }
        }

        # P2 state-match skip makes a SHARED stateDir leaky across tests (a
        # successful install in one test records winget/7zip.7zip, and later
        # tests would then skip the winget call they exist to observe). Each
        # command-line test below therefore gets its OWN fresh stateDir.
        $script:NewCmdConfig = {
            param([string]$StateDir)
            return [pscustomobject]@{
                role     = 'B'
                stateDir = $StateDir
                httpPort = 8788
                winget   = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' }
            }
        }

        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }
        Mock Stop-OSyncHttpServer { }
    }

    It 'passes install --manifest (manifest-only staging dir) --scope user --architecture x64 --accept-package-agreements --accept-source-agreements --disable-interactivity (user-first)' {
        $report = Invoke-OSyncWingetApply -WorkDir $script:work -Config $script:cfg -WingetExePath $script:fakeWinget

        $report.ok.Count | Should -Be 1
        $report.ok[0].Id | Should -Be '7zip.7zip'

        $recorded = Get-Content -LiteralPath $script:recordFile -Raw
        $recorded -match 'install --manifest ".*winget-manifests\\7zip\.7zip" --scope user --architecture x64 --accept-package-agreements --accept-source-agreements --disable-interactivity' |
            Should -BeTrue
    }

    It 'stages a manifest-ONLY flat directory (no installers, no subdirectories) for the --manifest argument' {
        $cfg = & $script:NewCmdConfig (Join-Path $TestDrive 'state-cmd-flat')
        $report = Invoke-OSyncWingetApply -WorkDir $script:work -Config $cfg -WingetExePath $script:fakeWinget

        $staging = Join-Path (Join-Path $cfg.stateDir 'run') 'winget-manifests\7zip.7zip'
        Test-Path -LiteralPath $staging -PathType Container | Should -BeTrue

        $files = @(Get-ChildItem -LiteralPath $staging -Recurse -File)
        $files.Count | Should -Be 1
        $files[0].Extension | Should -Be '.yaml'
        $files[0].Name | Should -Be '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml'
    }

    It 'excludes Dependencies\ subdirectory YAMLs from staging (different PackageIdentifier would confuse winget)' {
        $depDir = Join-Path $script:work 'winget\7zip.7zip\Dependencies'
        New-Item -ItemType Directory -Path $depDir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $depDir 'Dep_1.0.0_Machine_X64_msi_en-US.yaml'),
            "PackageIdentifier: dep.Test`nPackageVersion: 1.0.0`nInstallers:`n- Architecture: x64`n  InstallerType: msi`n  InstallerUrl: http://127.0.0.1:8788/winget/7zip.7zip/Dependencies/Dep_1.0.0_Machine_X64_msi_en-US.msi`n  InstallerSha256: 1111111111111111111111111111111111111111111111111111111111111111`n  Scope: machine`nManifestType: merged`nManifestVersion: 1.12.0",
            (New-Object System.Text.UTF8Encoding($true)))

        $cfg = & $script:NewCmdConfig (Join-Path $TestDrive 'state-cmd-deps')
        $report = Invoke-OSyncWingetApply -WorkDir $script:work -Config $cfg -WingetExePath $script:fakeWinget
        $report.ok.Count | Should -Be 1

        $staging = Join-Path (Join-Path $cfg.stateDir 'run') 'winget-manifests\7zip.7zip'
        # Only the main YAML, NOT the Dependencies\ YAML (different PackageIdentifier).
        $files = @(Get-ChildItem -LiteralPath $staging -Recurse -File)
        $files.Count | Should -Be 1
        $files[0].Extension | Should -Be '.yaml'
        $files[0].Name | Should -Be '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml'
    }

    It 'detects msix/appx InstallerType and overrides scope to user' {
        # Clear the accumulated record from earlier tests (the fake winget
        # .cmd appends with >>).
        Clear-Content -LiteralPath $script:recordFile -Force -ErrorAction SilentlyContinue

        # Build a work copy with a MSIX manifest.
        $work = Join-Path $TestDrive 'work-msix'
        $pkgDir = Join-Path $work 'winget\Microsoft.PowerToys'
        New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $pkgDir 'PowerToys_1.0.0_Machine_X64_msix_en-US.yaml'),
            "PackageIdentifier: Microsoft.PowerToys`nPackageVersion: 1.0.0`nInstallers:`n- Architecture: x64`n  InstallerType: msix`n  InstallerUrl: http://127.0.0.1:8788/winget/Microsoft.PowerToys/installer.msix`n  InstallerSha256: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa`nScope: user`nManifestType: merged`nManifestVersion: 1.12.0",
            (New-Object System.Text.UTF8Encoding($true)))
        [System.IO.File]::WriteAllBytes((Join-Path $pkgDir 'installer.msix'), [byte[]]@(1, 2, 3))
        [System.IO.File]::WriteAllText((Join-Path $work 'winget\packages.txt'), "Microsoft.PowerToys@1.0.0`r`n", (New-Object System.Text.UTF8Encoding($true)))

        # Config scope = 'machine', but MSIX should override to 'user'.
        $cfg = [pscustomobject]@{
            role     = 'B'
            stateDir = (Join-Path $TestDrive 'state-msix')
            httpPort = 8788
            winget   = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' }
        }

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config $cfg -WingetExePath $script:fakeWinget

        # Verify the fake winget .cmd recorded --scope user instead of machine.
        $recorded = Get-Content -LiteralPath $script:recordFile -Raw
        $recorded -match 'install .*--scope user' | Should -BeTrue
        $recorded -notmatch 'install .*--scope machine' | Should -BeTrue
        $report.ok.Count | Should -Be 1
    }

    It 'installs non-MSIX packages user-first (single user attempt, no machine retry on success)' {
        Clear-Content -LiteralPath $script:recordFile -Force -ErrorAction SilentlyContinue

        $cfg = & $script:NewCmdConfig (Join-Path $TestDrive 'state-cmd-nomsix')
        $report = Invoke-OSyncWingetApply -WorkDir $script:work -Config $cfg -WingetExePath $script:fakeWinget

        $recorded = Get-Content -LiteralPath $script:recordFile -Raw
        $recorded -match 'install .*--scope user' | Should -BeTrue
        $recorded -notmatch 'install .*--scope machine' | Should -BeTrue
        $report.ok.Count | Should -Be 1
    }

    It 'overrides scope for an explicitly user-scoped non-MSIX installer' {
        Clear-Content -LiteralPath $script:recordFile -Force -ErrorAction SilentlyContinue

        $work = Join-Path $TestDrive 'work-user-scope'
        $pkgDir = Join-Path $work 'winget\synthetic.UserScope'
        New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $pkgDir 'User Scope_1.0.0_User_X64_nsis_en-US.yaml'),
            "PackageIdentifier: synthetic.UserScope`nPackageVersion: 1.0.0`nInstallers:`n- Architecture: x64`n  InstallerType: nsis`n  InstallerUrl: http://127.0.0.1:8788/winget/synthetic.UserScope/User%20Scope_1.0.0_User_X64_nsis_en-US.exe`n  InstallerSha256: bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb`n  Scope: user`nManifestType: merged`nManifestVersion: 1.12.0",
            (New-Object System.Text.UTF8Encoding($true)))
        [System.IO.File]::WriteAllBytes((Join-Path $pkgDir 'User Scope_1.0.0_User_X64_nsis_en-US.exe'), [byte[]]@(1, 2, 3))
        [System.IO.File]::WriteAllText((Join-Path $work 'winget\packages.txt'), "synthetic.UserScope@1.0.0`r`n", (New-Object System.Text.UTF8Encoding($true)))

        $cfg = & $script:NewCmdConfig (Join-Path $TestDrive 'state-cmd-user-scope')
        $report = Invoke-OSyncWingetApply -WorkDir $work -Config $cfg -WingetExePath $script:fakeWinget

        $recorded = Get-Content -LiteralPath $script:recordFile -Raw
        $recorded -match 'install .*--scope user' | Should -BeTrue
        $recorded -notmatch 'install .*--scope machine' | Should -BeTrue
        $report.ok.Count | Should -Be 1
    }
    It 're-derives winget.exe via Resolve-OSyncWingetExePath when no -WingetExePath is given' {
        Mock Resolve-OSyncWingetExePath { return $script:fakeWinget }

        $cfg = & $script:NewCmdConfig (Join-Path $TestDrive 'state-cmd-rederive')
        $report = Invoke-OSyncWingetApply -WorkDir $script:work -Config $cfg

        $report.wingetExe | Should -Be $script:fakeWinget
        $report.ok.Count | Should -Be 1
    }
}

Describe 'WingetApply: state-match skip (P2 incremental)' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.LocalCatalog.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')

        $script:fixtureDir = Join-Path $PSScriptRoot 'fixtures\winget\7zip.7zip'
        $script:goldenSha = 'db407a4f6d4999e5c7bc00ce8a882be94717b56e7fa68140fe3f12605d91643e'

        $script:NewWorkCopy = {
            param([string]$Root)
            $pkgDir = Join-Path $Root 'winget\7zip.7zip'
            New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:fixtureDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') -Destination $pkgDir
            [System.IO.File]::WriteAllBytes((Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.msi'), [byte[]]@(1, 2, 3))
            ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') `
                -IdDir $pkgDir -Id '7zip.7zip' -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $Root 'winget\packages.txt'), "7zip.7zip@26.02`r`n", (New-Object System.Text.UTF8Encoding($true)))
        }
        $script:NewConfig = {
            param([string]$StateDir)
            return [pscustomobject]@{
                role     = 'B'
                stateDir = $StateDir
                httpPort = 8788
                winget   = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' }
            }
        }

        Mock Resolve-OSyncWingetExePath { return 'C:\fake\winget.exe' }
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }
        Mock Stop-OSyncHttpServer { }
        Mock Invoke-OSyncWingetInstall {
            if ($Arguments[0] -eq 'list') {
                # User view shows the package; machine view is empty.
                $probeScope = $Arguments[$Arguments.IndexOf('--scope') + 1]
                if ($probeScope -eq 'user') {
                    return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = '7-Zip 26.02 (x64) 7zip.7zip 26.02' }
                }
                return [pscustomobject]@{ ExitCode = $script:WingetListNoPackagesFoundExitCode; TimedOut = $false; Output = 'No installed package found matching input criteria.' }
            }
            return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = 'mocked' }
        }
    }

    It 'skips install when the state record matches and winget still reports the package installed' {
        $work = Join-Path $TestDrive 'work-skip'
        & $script:NewWorkCopy $work
        $stateDir = Join-Path $TestDrive 'state-skip'
        Add-OSyncStateRecord -Category winget -Name '7zip.7zip' -Version '26.02' -Sha256 $script:goldenSha -StateDir $stateDir | Out-Null

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig $stateDir)

        $report.skipped.Count | Should -Be 1
        $report.skipped[0].Id | Should -Be '7zip.7zip'
        $report.skipped[0].Version | Should -Be '26.02'
        $report.skipped[0].Reason | Should -Be 'state-match'
        $report.ok.Count | Should -Be 0
        $report.satisfied.Count | Should -Be 0
        $report.failed.Count | Should -Be 0
        Should -Invoke Invoke-OSyncWingetInstall -Times 0 -Scope It -ParameterFilter { $Arguments[0] -eq 'install' }
        Should -Invoke Invoke-OSyncWingetInstall -Times 2 -Scope It -ParameterFilter { $Arguments[0] -eq 'list' }
        Should -Invoke Start-OSyncHttpServer -Times 0 -Scope It
    }

    It 'skips reinstall through the offline local catalog when the ARP entry has no winget ID' {
        $work = Join-Path $TestDrive 'work-offline-skip'
        & $script:NewWorkCopy $work
        $stateDir = Join-Path $TestDrive 'state-offline-skip'
        Add-OSyncStateRecord -Category winget -Name '7zip.7zip' -Version '26.02' -Sha256 $script:goldenSha -StateDir $stateDir | Out-Null
        Mock Invoke-OSyncWingetInstall {
            if ($Arguments[0] -eq 'list') {
                return [pscustomobject]@{ ExitCode = -1978335157; TimedOut = $false; Output = 'Failed when opening source(s)' }
            }
            return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = 'unexpected reinstall' }
        }
        Mock Get-OSyncWingetLocalCatalogScopes {
            return [pscustomobject]@{ Reliable = $true; UserCount = 1; MachineCount = 0; Error = $null }
        }

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig $stateDir) -NonInteractive

        $report.status | Should -Be 'ok'
        $report.skipped.Count | Should -Be 1
        $report.ok.Count | Should -Be 0
        Should -Invoke Get-OSyncWingetLocalCatalogScopes -Times 1 -Scope It
        Should -Invoke Invoke-OSyncWingetInstall -Times 0 -Scope It -ParameterFilter { $Arguments[0] -eq 'install' }
        Should -Invoke Start-OSyncHttpServer -Times 0 -Scope It
    }

    It 'defers instead of reinstalling when neither winget nor the local catalog can identify the package' {
        $work = Join-Path $TestDrive 'work-offline-unknown'
        & $script:NewWorkCopy $work
        $stateDir = Join-Path $TestDrive 'state-offline-unknown'
        Add-OSyncStateRecord -Category winget -Name '7zip.7zip' -Version '26.02' -Sha256 $script:goldenSha -StateDir $stateDir | Out-Null
        Mock Invoke-OSyncWingetInstall {
            if ($Arguments[0] -eq 'list') {
                return [pscustomobject]@{ ExitCode = -1978335157; TimedOut = $false; Output = 'Failed when opening source(s)' }
            }
            return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = 'unexpected reinstall' }
        }
        Mock Get-OSyncWingetLocalCatalogScopes {
            return [pscustomobject]@{ Reliable = $false; UserCount = 0; MachineCount = 0; Error = 'no exact ARP identity' }
        }

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig $stateDir) -NonInteractive

        $report.status | Should -Be 'deferred'
        $report.skipped.Count | Should -Be 0
        $report.migrations.Count | Should -Be 1
        $report.migrations[0].InstalledScope | Should -Be 'unknown'
        Should -Invoke Invoke-OSyncWingetInstall -Times 0 -Scope It -ParameterFilter { $Arguments[0] -eq 'install' }
        Should -Invoke Start-OSyncHttpServer -Times 0 -Scope It
    }

    It 'reinstalls when the state record matches but winget reports the package uninstalled' {
        $work = Join-Path $TestDrive 'work-uninstalled'
        & $script:NewWorkCopy $work
        $stateDir = Join-Path $TestDrive 'state-uninstalled'
        Add-OSyncStateRecord -Category winget -Name '7zip.7zip' -Version '26.02' -Sha256 $script:goldenSha -StateDir $stateDir | Out-Null
        Mock Invoke-OSyncWingetInstall {
            if ($Arguments[0] -eq 'list') {
                return [pscustomobject]@{ ExitCode = $script:WingetListNoPackagesFoundExitCode; TimedOut = $false; Output = 'No installed package found matching input criteria.' }
            }
            return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = 'reinstalled' }
        }

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig $stateDir)

        $report.skipped.Count | Should -Be 0
        $report.ok.Count | Should -Be 1
        $report.ok[0].Id | Should -Be '7zip.7zip'
        Should -Invoke Invoke-OSyncWingetInstall -Times 2 -Scope It -ParameterFilter { $Arguments[0] -eq 'list' }
        Should -Invoke Invoke-OSyncWingetInstall -Times 1 -Scope It -ParameterFilter { $Arguments[0] -eq 'install' }
        Should -Invoke Start-OSyncHttpServer -Times 1 -Scope It
    }

    It 'installs normally when the recorded sha256 differs' {
        $work = Join-Path $TestDrive 'work-shadiff'
        & $script:NewWorkCopy $work
        $stateDir = Join-Path $TestDrive 'state-shadiff'
        Add-OSyncStateRecord -Category winget -Name '7zip.7zip' -Version '26.02' `
            -Sha256 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' -StateDir $stateDir | Out-Null

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig $stateDir)

        $report.skipped.Count | Should -Be 0
        $report.ok.Count | Should -Be 1
        Should -Invoke Invoke-OSyncWingetInstall -Times 1 -Scope It
    }

    It 'installs normally when the recorded version differs' {
        $work = Join-Path $TestDrive 'work-verdiff'
        & $script:NewWorkCopy $work
        $stateDir = Join-Path $TestDrive 'state-verdiff'
        Add-OSyncStateRecord -Category winget -Name '7zip.7zip' -Version '25.0' -Sha256 $script:goldenSha -StateDir $stateDir | Out-Null

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig $stateDir)

        $report.skipped.Count | Should -Be 0
        $report.ok.Count | Should -Be 1
        Should -Invoke Invoke-OSyncWingetInstall -Times 1 -Scope It
    }

    It 'installs normally when no state record exists' {
        $work = Join-Path $TestDrive 'work-norec'
        & $script:NewWorkCopy $work
        $stateDir = Join-Path $TestDrive 'state-norec'

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig $stateDir)

        $report.skipped.Count | Should -Be 0
        $report.ok.Count | Should -Be 1
        Should -Invoke Invoke-OSyncWingetInstall -Times 1 -Scope It
    }

    It 'skips only the matched package in a mixed set' {
        $work = Join-Path $TestDrive 'work-mixed'
        & $script:NewWorkCopy $work
        $pkgDir2 = Join-Path $work 'winget\second.Pkg'
        New-Item -ItemType Directory -Path $pkgDir2 -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:fixtureDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') `
            -Destination (Join-Path $pkgDir2 'Second_1.0.0_Machine_X64_wix_zh-CN.yaml')
        [System.IO.File]::WriteAllBytes((Join-Path $pkgDir2 'Second_1.0.0_Machine_X64_wix_zh-CN.msi'), [byte[]]@(9))
        ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $pkgDir2 'Second_1.0.0_Machine_X64_wix_zh-CN.yaml') `
            -IdDir $pkgDir2 -Id 'second.Pkg' -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
        Add-Content -LiteralPath (Join-Path $work 'winget\packages.txt') -Value 'second.Pkg@1.0.0'

        $stateDir = Join-Path $TestDrive 'state-mixed'
        Add-OSyncStateRecord -Category winget -Name '7zip.7zip' -Version '26.02' -Sha256 $script:goldenSha -StateDir $stateDir | Out-Null

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig $stateDir)

        $report.skipped.Count | Should -Be 1
        $report.skipped[0].Id | Should -Be '7zip.7zip'
        $report.ok.Count | Should -Be 1
        $report.ok[0].Id | Should -Be 'second.Pkg'
        $report.failed.Count | Should -Be 0
        Should -Invoke Invoke-OSyncWingetInstall -Times 1 -Scope It
    }
}

Describe 'WingetApply: inline Dependencies stripping' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')
    }

    It 'Remove-OSyncWingetDependencies extracts deps and strips the block (indented Dependencies)' {
        $yaml = @'
PackageIdentifier: RequiresDep
PackageVersion: 1.0.0
Installers:
  - Architecture: x64
    InstallerType: wix
    InstallerUrl: http://127.0.0.1:8788/installer.msi
    InstallerSha256: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    Dependencies:
      PackageDependencies:
        - PackageIdentifier: Microsoft.DotNet.Runtime.8
          MinimumVersion: 8.0.0
        - PackageIdentifier: Microsoft.VCRedist.2015+
ManifestType: merged
ManifestVersion: 1.12.0
'@
        $result = Remove-OSyncWingetDependencies -YamlText $yaml
        $result.Dependencies.Count | Should -Be 2
        $result.Dependencies[0] | Should -Be 'Microsoft.DotNet.Runtime.8'
        $result.Dependencies[1] | Should -Be 'Microsoft.VCRedist.2015+'
        # The Dependencies block must be gone at ANY indentation level.
        $result.CleanYaml -notmatch '(?m)^\s*Dependencies:' | Should -BeTrue
        $result.CleanYaml -match '(?m)^PackageIdentifier: RequiresDep' | Should -BeTrue
        $result.CleanYaml -match '(?m)^ManifestType: merged' | Should -BeTrue
    }

    It 'returns unchanged YAML when there is no Dependencies section' {
        $yaml = @'
PackageIdentifier: NoDeps
PackageVersion: 1.0.0
Installers:
  - Architecture: x64
    InstallerType: wix
    InstallerUrl: http://127.0.0.1:8788/installer.msi
    InstallerSha256: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
ManifestType: merged
ManifestVersion: 1.12.0
'@
        $result = Remove-OSyncWingetDependencies -YamlText $yaml
        $result.Dependencies.Count | Should -Be 0
        $result.CleanYaml | Should -Be $yaml
    }

    It 'stages a YAML that had Dependencies stripped from it (staging integration)' {
        $work = Join-Path $TestDrive 'work-dep-strip'
        $pkgDir = Join-Path $work 'winget\RequiresDep.Demo'
        New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
        # Dependencies is indented at 4 spaces, as it appears under an Installers list item.
        [System.IO.File]::WriteAllText((Join-Path $pkgDir 'RequiresDep_1.0.0.yaml'),
            "PackageIdentifier: RequiresDep.Demo`nPackageVersion: 1.0.0`nInstallers:`n  - Architecture: x64`n    InstallerType: wix`n    InstallerUrl: http://127.0.0.1:8788/installer.msi`n    InstallerSha256: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa`n    Dependencies:`n      PackageDependencies:`n        - PackageIdentifier: Some.Dep`nManifestType: merged`nManifestVersion: 1.12.0",
            (New-Object System.Text.UTF8Encoding($true)))

        $stagingRoot = Join-Path $TestDrive 'staging-dep'
        $dir = New-OSyncWingetManifestStaging -PackageDir $pkgDir -StagingRoot $stagingRoot

        $staged = Get-ChildItem -LiteralPath $dir -Filter '*.yaml' -File
        $staged.Count | Should -Be 1
        $text = [System.IO.File]::ReadAllText($staged[0].FullName, [System.Text.Encoding]::UTF8)
        # Dependencies: must be gone at any indentation level.
        $text -notmatch '(?m)^\s*Dependencies:' | Should -BeTrue
        $text -match '(?m)^PackageIdentifier: RequiresDep.Demo' | Should -BeTrue
        # Also verify the clean YAML is still valid (ManifestType: merged at EoF).
        $text -match '(?m)^ManifestType: merged' | Should -BeTrue
        # Verify no stray "Dependencies:" key survives anywhere in the output.
        $text -match '(?m)^\s*Dependencies:' | Should -BeExactly $false
    }
}
Describe 'Winget.Common: portable type and scope-retry detection (pure functions)' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
    }

    Context 'Test-OSyncWingetIsPortable' {
        It 'returns $true for a zip installer with NestedInstallerType: portable' {
            $dir = Join-Path $TestDrive 'portable-zip'
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $dir 'p.yaml'),
                "PackageIdentifier: openai.codex`nInstallers:`n- Architecture: x64`n  InstallerType: zip`n  NestedInstallerType: portable",
                (New-Object System.Text.UTF8Encoding($true)))
            Test-OSyncWingetIsPortable -PackageDir $dir | Should -BeTrue
        }

        It 'returns $true for a bare InstallerType: portable' {
            $dir = Join-Path $TestDrive 'portable-bare'
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $dir 'p.yaml'), 'InstallerType: portable',
                (New-Object System.Text.UTF8Encoding($true)))
            Test-OSyncWingetIsPortable -PackageDir $dir | Should -BeTrue
        }

        It 'returns $false for wix / inno / msix / exe manifests' {
            foreach ($type in @('wix', 'inno', 'msix', 'exe', 'burn', 'nullsoft')) {
                $dir = Join-Path $TestDrive ('np-' + $type)
                New-Item -ItemType Directory -Path $dir -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $dir 'p.yaml'), "InstallerType: $type",
                    (New-Object System.Text.UTF8Encoding($true)))
                Test-OSyncWingetIsPortable -PackageDir $dir | Should -BeFalse
            }
        }

        It 'returns $false for a missing directory' {
            Test-OSyncWingetIsPortable -PackageDir (Join-Path $TestDrive 'does-not-exist') | Should -BeFalse
        }
    }

    Context 'Test-OSyncWingetNeedsMachineScopeRetry (user-first escalation whitelist)' {
        It 'returns $true for no-applicable-installer and access-denied on ALL packages' {
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode -1978335216 | Should -BeTrue   # 0x8A150010 no applicable installer
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode -2147024891 | Should -BeTrue   # 0x80070005 E_ACCESSDENIED
        }

        It 'returns $true for portable-class exit codes ONLY with -IsPortable' {
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode -1978335150 -IsPortable | Should -BeTrue   # 0x8A150052
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode -1978335148 -IsPortable | Should -BeTrue   # 0x8A150054
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode -1978335145 -IsPortable | Should -BeTrue   # 0x8A150057
            # The same portable-class codes MUST NOT escalate a non-portable package.
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode -1978335150 | Should -BeFalse
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode -1978335148 | Should -BeFalse
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode -1978335145 | Should -BeFalse
        }

        It 'returns $false for exit 0, deterministic and generic failures' {
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode 0 | Should -BeFalse
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode -1978335209 | Should -BeFalse  # version not found
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode -1978335224 | Should -BeFalse  # download failed
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode 1 | Should -BeFalse            # generic installer failure (e.g. 1603)
        }

        It 'falls back to locale-tolerant no-applicable-installer / access-denied text' {
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode 1 -Output 'No applicable installer found' | Should -BeTrue
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode 1 -Output '找不到适用的安装程序' | Should -BeTrue
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode 1 -Output 'Access is denied.' | Should -BeTrue
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode 1 -Output '拒绝访问。' | Should -BeTrue
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode 1 -Output 'error 0x80070005' | Should -BeTrue
        }

        It 'matches portable hex/text only with -IsPortable and rejects unrelated output' {
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode 1 -Output 'error 0x8A150052' -IsPortable | Should -BeTrue
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode 1 -Output 'error 0x8A150052' | Should -BeFalse
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode 1 -Output 'installer returned 1603' -IsPortable | Should -BeFalse
            Test-OSyncWingetNeedsMachineScopeRetry -ExitCode 1 -Output '' | Should -BeFalse
        }
    }
}

Describe 'Winget.Common: installed-scope classifier (two exact list probes)' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.LocalCatalog.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')

        # Synthetic probe results (the classifier's test seams).
        $script:Probe = {
            param([int]$ExitCode = 0, [bool]$TimedOut = $false, [string]$Output = '')
            return [pscustomobject]@{ ExitCode = $ExitCode; TimedOut = $TimedOut; Output = $Output }
        }
        $script:Row = { param([string]$Id) return ($Id + ' 1.0.0') }
    }

    It 'classifies user-only / machine-only / both / not-installed from merged probes' {
        $r = Get-OSyncWingetInstalledScope -WingetExe 'fake' -PackageId 'pkg.a' `
            -UserQueryResult (& $script:Probe -Output (& $script:Row 'pkg.a')) `
            -MachineQueryResult (& $script:Probe -ExitCode $script:WingetListNoPackagesFoundExitCode)
        $r.Status | Should -Be 'user'

        $r = Get-OSyncWingetInstalledScope -WingetExe 'fake' -PackageId 'pkg.a' `
            -UserQueryResult (& $script:Probe -ExitCode $script:WingetListNoPackagesFoundExitCode) `
            -MachineQueryResult (& $script:Probe -Output (& $script:Row 'pkg.a'))
        $r.Status | Should -Be 'machine'

        $r = Get-OSyncWingetInstalledScope -WingetExe 'fake' -PackageId 'pkg.a' `
            -UserQueryResult (& $script:Probe -Output (& $script:Row 'pkg.a')) `
            -MachineQueryResult (& $script:Probe -Output (& $script:Row 'pkg.a'))
        $r.Status | Should -Be 'both'

        $r = Get-OSyncWingetInstalledScope -WingetExe 'fake' -PackageId 'pkg.a' `
            -UserQueryResult (& $script:Probe -ExitCode $script:WingetListNoPackagesFoundExitCode) `
            -MachineQueryResult (& $script:Probe -ExitCode $script:WingetListNoPackagesFoundExitCode)
        $r.Status | Should -Be 'not-installed'
    }

    It 'classifies multiple when one scope lists the same exact ID on >1 row' {
        $twoRows = "pkg.a 1.0.0`npkg.a 1.0.1"
        $r = Get-OSyncWingetInstalledScope -WingetExe 'fake' -PackageId 'pkg.a' `
            -UserQueryResult (& $script:Probe -Output $twoRows) `
            -MachineQueryResult (& $script:Probe -ExitCode $script:WingetListNoPackagesFoundExitCode)
        $r.Status | Should -Be 'multiple'

        $r = Get-OSyncWingetInstalledScope -WingetExe 'fake' -PackageId 'pkg.a' `
            -UserQueryResult (& $script:Probe -ExitCode $script:WingetListNoPackagesFoundExitCode) `
            -MachineQueryResult (& $script:Probe -Output $twoRows)
        $r.Status | Should -Be 'multiple'
    }

    It 'classifies unknown on timeout or unexpected non-zero exit in EITHER scope' {
        $r = Get-OSyncWingetInstalledScope -WingetExe 'fake' -PackageId 'pkg.a' `
            -UserQueryResult (& $script:Probe -TimedOut $true) `
            -MachineQueryResult (& $script:Probe -Output (& $script:Row 'pkg.a'))
        $r.Status | Should -Be 'unknown'

        $r = Get-OSyncWingetInstalledScope -WingetExe 'fake' -PackageId 'pkg.a' `
            -UserQueryResult (& $script:Probe -Output (& $script:Row 'pkg.a')) `
            -MachineQueryResult (& $script:Probe -ExitCode -1)
        $r.Status | Should -Be 'unknown'
    }

    It 'does NOT rely on the localized not-found text: exit 0 with no ID row is absent' {
        # OBSERVED v1.29.380 Chinese output, but a zero row-count is what
        # decides - locale text alone must never drive the classification.
        $r = Get-OSyncWingetInstalledScope -WingetExe 'fake' -PackageId 'pkg.a' `
            -UserQueryResult (& $script:Probe -Output '找不到与输入条件匹配的已安装程序包。') `
            -MachineQueryResult (& $script:Probe -Output 'No installed package found matching input criteria.')
        $r.Status | Should -Be 'not-installed'
    }

    It 'invokes two exact --scope probes against the real runner when no seam is given' {
        $script:probes = @()
        Mock Invoke-OSyncWingetInstall {
            param($WingetExe, $Arguments, $TimeoutMs)
            $script:probes += , @($Arguments)
            $scope = $Arguments[$Arguments.IndexOf('--scope') + 1]
            if ($scope -eq 'user') { return (& $script:Probe -Output (& $script:Row 'pkg.a')) }
            return (& $script:Probe -ExitCode $script:WingetListNoPackagesFoundExitCode)
        }

        $r = Get-OSyncWingetInstalledScope -WingetExe 'C:\fake\winget.exe' -PackageId 'pkg.a'

        $r.Status | Should -Be 'user'
        $script:probes.Count | Should -Be 2
        foreach ($p in $script:probes) {
            ($p -join ' ') | Should -BeLike '*list --id pkg.a --exact --scope *'
            ($p -join ' ') | Should -BeLike '*--disable-interactivity*'
            # No --source pinning: installed listing is local ARP data, and a
            # source pin drags source resolution into the query (breaks the
            # whole detection offline on B).
            ($p -join ' ') | Should -Not -BeLike '*--source*'
        }
        (($script:probes[0] -join ' ') | Should -BeLike '*--scope user*')
        (($script:probes[1] -join ' ') | Should -BeLike '*--scope machine*')
    }

    It 'uses local installation records when list exits while opening sources offline' {
        $script:probes = @()
        Mock Invoke-OSyncWingetInstall {
            param($WingetExe, $Arguments, $TimeoutMs)
            $script:probes += , @($Arguments)
            return (& $script:Probe -ExitCode -1978335157 -Output 'Failed when opening source(s)')
        }
        Mock Get-OSyncWingetLocalCatalogScopes {
            return [pscustomobject]@{ Reliable = $true; UserCount = 1; MachineCount = 0; Error = $null }
        }

        $r = Get-OSyncWingetInstalledScope -WingetExe 'C:\fake\winget.exe' -PackageId 'pkg.a'

        $r.Status | Should -Be 'user'
        $r.User | Should -Be 'present'
        $r.Machine | Should -Be 'absent'
        $r.LocalCatalogFallback | Should -BeTrue
        $r.UserExitCode | Should -Be -1978335157
        $r.MachineExitCode | Should -Be -1978335157
        $script:probes.Count | Should -Be 2
        Should -Invoke Get-OSyncWingetLocalCatalogScopes -Times 1 -Scope It
    }

    It 'preserves multiple and both classifications from the local catalog fallback' {
        Mock Invoke-OSyncWingetInstall {
            return (& $script:Probe -ExitCode -1978335157 -Output 'Failed when opening source(s)')
        }
        Mock Get-OSyncWingetLocalCatalogScopes {
            return [pscustomobject]@{ Reliable = $true; UserCount = 2; MachineCount = 1; Error = $null }
        }

        $r = Get-OSyncWingetInstalledScope -WingetExe 'C:\fake\winget.exe' -PackageId 'pkg.a'

        $r.Status | Should -Be 'multiple'
        $r.User | Should -Be 'multiple'
        $r.Machine | Should -Be 'present'
        $r.LocalCatalogFallback | Should -BeTrue
    }

    It 'fails closed when both source-dependent list and the local catalog are unreliable' {
        Mock Invoke-OSyncWingetInstall {
            return (& $script:Probe -ExitCode -1978335157 -Output 'Failed when opening source(s)')
        }
        Mock Get-OSyncWingetLocalCatalogScopes {
            return [pscustomobject]@{ Reliable = $false; UserCount = 0; MachineCount = 0; Error = 'local catalog unavailable' }
        }

        $r = Get-OSyncWingetInstalledScope -WingetExe 'C:\fake\winget.exe' -PackageId 'pkg.a'

        $r.Status | Should -Be 'unknown'
        $r.User | Should -Be 'unknown'
        $r.Machine | Should -Be 'unknown'
        $r.LocalCatalogFallback | Should -BeFalse
        $r.LocalCatalogError | Should -Be 'local catalog unavailable'
    }

    It 'counts only exact winget ARP identities and their recorded scopes in the local fallback' {
        $entries = @(
            [pscustomobject]@{ WinGetPackageIdentifier = 'pkg.a'; Scope = 'user' },
            [pscustomobject]@{ WinGetPackageIdentifier = 'pkg.a'; Scope = 'machine' },
            [pscustomobject]@{ WinGetPackageIdentifier = 'pkg.a.extra'; Scope = 'user' },
            [pscustomobject]@{ WinGetPackageIdentifier = 'other.pkg'; Scope = 'machine' }
        )

        $r = Get-OSyncWingetLocalCatalogScopes -WingetExe 'C:\fake\winget.exe' -PackageId 'pkg.a' -InstalledEntries $entries

        $r.Reliable | Should -BeTrue
        $r.UserCount | Should -Be 1
        $r.MachineCount | Should -Be 1
    }

    It 'matches a traditional ARP entry by manifest ProductCode without WinGetPackageIdentifier' {
        $pkgDir = Join-Path $TestDrive 'local-product-code'
        New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures\winget\7zip.7zip\7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') -Destination $pkgDir
        $entries = @(
            [pscustomobject]@{
                Key = '{23170F69-40C1-2702-2602-000001000000}'
                DisplayName = '7-Zip 26.02 (x64 edition)'
                DisplayVersion = '26.02'
                Publisher = 'Igor Pavlov'
                Scope = 'user'
            },
            [pscustomobject]@{ Key = '{OTHER-PRODUCT}'; Scope = 'machine' }
        )

        $r = Get-OSyncWingetLocalCatalogScopes -WingetExe 'C:\fake\winget.exe' -PackageId '7zip.7zip' `
            -PackageDir $pkgDir -InstalledEntries $entries

        $r.Reliable | Should -BeTrue
        $r.UserCount | Should -Be 1
        $r.MachineCount | Should -Be 0
    }

    It 'matches AppsAndFeaturesEntries by exact display identity and rejects lookalikes' {
        $pkgDir = Join-Path $TestDrive 'local-display-identity'
        New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
        $yaml = Join-Path $pkgDir 'contoso.yaml'
        [System.IO.File]::WriteAllText($yaml, @'
PackageIdentifier: Contoso.App
PackageVersion: 1.2.3
Publisher: Contoso Ltd
Installers:
- InstallerType: exe
  AppsAndFeaturesEntries:
  - DisplayName: Contoso App
    DisplayVersion: 1.2.3
'@)
        $entries = @(
            [pscustomobject]@{ Key = 'contoso'; DisplayName = 'Contoso App'; Publisher = 'Contoso Ltd'; DisplayVersion = '1.2.3'; Scope = 'user' },
            [pscustomobject]@{ Key = 'lookalike-name'; DisplayName = 'Contoso App'; Publisher = 'Other Ltd'; DisplayVersion = '9.9.9'; Scope = 'machine' },
            [pscustomobject]@{ Key = 'lookalike-publisher'; DisplayName = 'Contoso App Extra'; Publisher = 'Contoso Ltd'; DisplayVersion = '1.2.3'; Scope = 'machine' }
        )

        $r = Get-OSyncWingetLocalCatalogScopes -WingetExe 'C:\fake\winget.exe' -PackageId 'Contoso.App' `
            -PackageDir $pkgDir -InstalledEntries $entries

        $r.Reliable | Should -BeTrue
        $r.UserCount | Should -Be 1
        $r.MachineCount | Should -Be 0
    }

    It 'fails closed instead of reporting absence when no exact local identity is available' {
        $pkgDir = Join-Path $TestDrive 'local-no-identity'
        New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $pkgDir 'plain.yaml'), @'
PackageIdentifier: Contoso.Plain
PackageVersion: 1.0.0
Installers:
- InstallerType: exe
'@)

        $r = Get-OSyncWingetLocalCatalogScopes -WingetExe 'C:\fake\winget.exe' -PackageId 'Contoso.Plain' `
            -PackageDir $pkgDir -InstalledEntries @([pscustomobject]@{ Key = 'other'; DisplayName = 'Other App'; Scope = 'user' })

        $r.Reliable | Should -BeFalse
        $r.UserCount | Should -Be 0
        $r.MachineCount | Should -Be 0
        $r.Error | Should -BeLike '*absence cannot be inferred*'
    }

    It 'uses PackageFamilyName for MSIX and fails closed when that identity is missing' {
        $pkgDir = Join-Path $TestDrive 'local-msix'
        New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
        $yaml = Join-Path $pkgDir 'msix.yaml'
        [System.IO.File]::WriteAllText($yaml, "PackageIdentifier: pkg.a`nInstallers:`n  - InstallerType: msix`n    PackageFamilyName: Contoso.Pkg_abc123")

        $r = Get-OSyncWingetLocalCatalogScopes -WingetExe 'C:\fake\winget.exe' -PackageId 'pkg.a' -PackageDir $pkgDir `
            -AppxPackages @([pscustomobject]@{ PackageFamilyName = 'Contoso.Pkg_abc123' })
        $r.Reliable | Should -BeTrue
        $r.UserCount | Should -Be 1
        $r.MachineCount | Should -Be 0

        [System.IO.File]::WriteAllText($yaml, "PackageIdentifier: pkg.a`nInstallers:`n  - InstallerType: msix")
        $r = Get-OSyncWingetLocalCatalogScopes -WingetExe 'C:\fake\winget.exe' -PackageId 'pkg.a' -PackageDir $pkgDir -AppxPackages @()
        $r.Reliable | Should -BeFalse
        $r.Error | Should -BeLike '*PackageFamilyName*'
    }

    It 'classifies CRLF-terminated winget list output correctly (row counting is line-based)' {
        # Regression: a (?m)$-anchored regex can never match a CRLF-terminated
        # row, so every installed package used to read as 'absent'.
        $crlfTable = "Name    ID              Version`r`n------------------------------`r`npkg.a 1.0.0`r`n"
        $r = Get-OSyncWingetInstalledScope -WingetExe 'fake' -PackageId 'pkg.a' `
            -UserQueryResult ([pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = $crlfTable }) `
            -MachineQueryResult ([pscustomobject]@{ ExitCode = $script:WingetListNoPackagesFoundExitCode; TimedOut = $false; Output = '' })
        $r.Status | Should -Be 'user'
        $r.User | Should -Be 'present'
    }

    It 'carries per-probe exit codes and timeout flags for actionable unknown diagnostics' {
        $r = Get-OSyncWingetInstalledScope -WingetExe 'fake' -PackageId 'pkg.a' `
            -UserQueryResult ([pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = '' }) `
            -MachineQueryResult ([pscustomobject]@{ ExitCode = -1; TimedOut = $true; Output = '' })
        $r.Status | Should -Be 'unknown'
        $r.MachineTimedOut | Should -Be $true
        $r.MachineExitCode | Should -Be -1
        $r.UserExitCode | Should -Be 0
    }
}

Describe 'WingetApply: unified elevation executor (sudo --inline boundary)' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')

        $script:capturedWingetExe = $null
        $script:capturedArgs = $null
        $script:runnerCalls = 0
        $script:CaptureRunner = {
            $script:capturedWingetExe = $null
            $script:capturedArgs = $null
            $script:runnerCalls = 0
            Mock Invoke-OSyncWingetInstall {
                param($WingetExe, $Arguments, $TimeoutMs)
                $script:capturedWingetExe = $WingetExe
                $script:capturedArgs = @($Arguments)
                $script:runnerCalls++
                return [pscustomobject]@{ ExitCode = $script:fakeRunnerExit; TimedOut = $false; Output = 'runner-output' }
            }
        }
    }

    It 'runs winget DIRECTLY (no sudo) when the process already holds an admin token' {
        & $script:CaptureRunner
        Mock Test-OSyncProcessElevated { return $true }
        $script:fakeRunnerExit = 0

        $r = Invoke-OSyncWingetElevated -WingetExe 'C:\Program Files\winget\winget.exe' `
            -Arguments @('install', '--manifest', '"M dir"') -SudoExe 'C:\fake\sudo.exe'

        $script:runnerCalls | Should -Be 1
        $script:capturedWingetExe | Should -Be 'C:\Program Files\winget\winget.exe'
        ($script:capturedArgs -join ' ') | Should -BeLike '*install*'
        # sudo must not appear anywhere in the direct path.
        ($script:capturedArgs -join ' ') | Should -Not -BeLike '*--inline*'
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Be 'runner-output'
    }

    It 'bypasses elevation entirely with -NoElevationRequired even when not elevated' {
        & $script:CaptureRunner
        Mock Test-OSyncProcessElevated { return $false }
        $script:fakeRunnerExit = 0

        Invoke-OSyncWingetElevated -WingetExe 'C:\winget.exe' -Arguments @('list') -NoElevationRequired -SudoExe 'C:\fake\sudo.exe' | Out-Null

        $script:capturedWingetExe | Should -Be 'C:\winget.exe'
        ($script:capturedArgs -join ' ') | Should -Not -BeLike '*--inline*'
    }

    It 'REFUSES sudo in a non-interactive non-elevated session and surfaces an actionable error' {
        & $script:CaptureRunner
        Mock Test-OSyncProcessElevated { return $false }
        $script:fakeRunnerExit = 0

        $err = $null
        try {
            Invoke-OSyncWingetElevated -WingetExe 'C:\winget.exe' -Arguments @('uninstall', '--id', 'x') `
                -NonInteractive -SudoExe 'C:\fake\sudo.exe' | Out-Null
        }
        catch { $err = $_.Exception.Message }

        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*non-interactive*'
        # The runner (and therefore sudo) must never have been invoked.
        $script:runnerCalls | Should -Be 0
    }

    It 'uses sudo --inline with the absolute winget path when interactive and not elevated' {
        & $script:CaptureRunner
        Mock Test-OSyncProcessElevated { return $false }
        $script:fakeRunnerExit = -1978334967

        $r = Invoke-OSyncWingetElevated -WingetExe 'C:\Program Files\winget\winget.exe' `
            -Arguments @('uninstall', '--id', 'pkg.a', '--scope', 'machine') -SudoExe 'C:\fake\sudo.exe'

        $script:capturedWingetExe | Should -Be 'C:\fake\sudo.exe'
        $script:capturedArgs[0] | Should -Be '--inline'
        $script:capturedArgs[1] | Should -Be '"C:\Program Files\winget\winget.exe"'
        ($script:capturedArgs -join ' ') | Should -BeLike '*uninstall --id pkg.a --scope machine*'
        # Exit code propagates untouched (e.g. reboot-required success code).
        $r.ExitCode | Should -Be -1978334967
    }

    It 'propagates a UAC-cancel / sudo failure exit code unchanged' {
        & $script:CaptureRunner
        Mock Test-OSyncProcessElevated { return $false }
        $script:fakeRunnerExit = 1223   # ERROR_CANCELLED (UAC declined)

        $r = Invoke-OSyncWingetElevated -WingetExe 'C:\winget.exe' -Arguments @('install') -SudoExe 'C:\fake\sudo.exe'

        $r.ExitCode | Should -Be 1223
        $r.TimedOut | Should -Be $false
    }

    It 'throws an actionable error when sudo is unavailable in an interactive non-elevated session' {
        & $script:CaptureRunner
        Mock Test-OSyncProcessElevated { return $false }
        Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'sudo' }

        $err = $null
        try {
            Invoke-OSyncWingetElevated -WingetExe 'C:\winget.exe' -Arguments @('install') | Out-Null
        }
        catch { $err = $_.Exception.Message }

        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*sudo*'
        $script:runnerCalls | Should -Be 0
    }
}

Describe 'WingetApply: user-first install + whitelisted machine escalation (mocked runner)' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')

        $script:fixtureDir = Join-Path $PSScriptRoot 'fixtures\winget\7zip.7zip'

        $script:WritePortable = {
            param([string]$Root, [string]$Id)
            $pkgDir = Join-Path $Root ('winget\{0}' -f $Id)
            New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
            $stem = 'Tool_1.0.0_x64'
            [System.IO.File]::WriteAllText((Join-Path $pkgDir ($stem + '.yaml')),
                "PackageIdentifier: $Id`nPackageVersion: 1.0.0`nInstallers:`n- Architecture: x64`n  InstallerType: zip`n  NestedInstallerType: portable`n  InstallerUrl: https://example.invalid/tool.zip`n  InstallerSha256: cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc`nManifestType: merged`nManifestVersion: 1.12.0",
                (New-Object System.Text.UTF8Encoding($true)))
            [System.IO.File]::WriteAllBytes((Join-Path $pkgDir ($stem + '.zip')), [byte[]]@(1, 2, 3))
            ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $pkgDir ($stem + '.yaml')) `
                -IdDir $pkgDir -Id $Id -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $Root 'winget\packages.txt'), "$Id@1.0.0`r`n",
                (New-Object System.Text.UTF8Encoding($true)))
        }

        # Non-portable wix package built from the 7-Zip fixture.
        $script:WriteWixPkg = {
            param([string]$Root, [string]$Id)
            $pkgDir = Join-Path $Root ('winget\{0}' -f $Id)
            New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:fixtureDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') -Destination $pkgDir
            [System.IO.File]::WriteAllBytes((Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.msi'), [byte[]]@(1))
            ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') `
                -IdDir $pkgDir -Id $Id -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $Root 'winget\packages.txt'), "$Id@26.02`r`n",
                (New-Object System.Text.UTF8Encoding($true)))
        }

        # Package whose manifest declares an explicit user scope.
        $script:WriteUserScopedPkg = {
            param([string]$Root, [string]$Id)
            $pkgDir = Join-Path $Root ('winget\{0}' -f $Id)
            New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
            $stem = 'Tool_1.0.0_x64'
            [System.IO.File]::WriteAllText((Join-Path $pkgDir ($stem + '.yaml')),
                "PackageIdentifier: $Id`nPackageVersion: 1.0.0`nScope: user`nInstallers:`n- Architecture: x64`n  InstallerType: exe`n  InstallerUrl: https://example.invalid/tool.exe`n  InstallerSha256: cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc`nManifestType: merged`nManifestVersion: 1.12.0",
                (New-Object System.Text.UTF8Encoding($true)))
            [System.IO.File]::WriteAllBytes((Join-Path $pkgDir ($stem + '.exe')), [byte[]]@(1))
            ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $pkgDir ($stem + '.yaml')) `
                -IdDir $pkgDir -Id $Id -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $Root 'winget\packages.txt'), "$Id@1.0.0`r`n",
                (New-Object System.Text.UTF8Encoding($true)))
        }

        # MSIX/AppX-typed package (machine scope is impossible for those).
        $script:WriteMsixPkg = {
            param([string]$Root, [string]$Id)
            $pkgDir = Join-Path $Root ('winget\{0}' -f $Id)
            New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
            $stem = 'Tool_1.0.0_x64'
            [System.IO.File]::WriteAllText((Join-Path $pkgDir ($stem + '.yaml')),
                "PackageIdentifier: $Id`nPackageVersion: 1.0.0`nInstallers:`n- Architecture: x64`n  InstallerType: msix`n  InstallerUrl: https://example.invalid/tool.msix`n  InstallerSha256: cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc`nManifestType: merged`nManifestVersion: 1.12.0",
                (New-Object System.Text.UTF8Encoding($true)))
            [System.IO.File]::WriteAllBytes((Join-Path $pkgDir ($stem + '.msix')), [byte[]]@(1))
            ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $pkgDir ($stem + '.yaml')) `
                -IdDir $pkgDir -Id $Id -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $Root 'winget\packages.txt'), "$Id@1.0.0`r`n",
                (New-Object System.Text.UTF8Encoding($true)))
        }

        $script:NewConfig = {
            param([string]$StateDir)
            return [pscustomobject]@{
                role     = 'B'
                stateDir = $StateDir
                httpPort = 8788
                winget   = [pscustomobject]@{ architecture = 'x64' }
            }
        }

        # Records every Invoke-OSyncWingetInstall call (scope + product code)
        # and serves a per-call result queue for install invocations. The
        # machine retry goes through Invoke-OSyncWingetElevated; with an
        # (mocked) admin token that executor lands back on this same runner.
        $script:calls = @()
        $script:installQueue = @()

        Mock Resolve-OSyncWingetExePath { return 'C:\fake\winget.exe' }
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }
        Mock Stop-OSyncHttpServer { }
        Mock Test-OSyncProcessElevated { return $true }
        # Synthetic ARP snapshot so cleanup resolves a product code without
        # touching the real registry.
        Mock Get-OSyncWingetUninstallEntries {
            return @([pscustomobject]@{ Key = '{11111111-2222-3333-4444-555555555555}'; WinGetPackageIdentifier = $script:arpId })
        }
        Mock Invoke-OSyncWingetInstall {
            $script:calls += ,@($Arguments)
            if ($Arguments[0] -eq 'list') {
                # Live scope probes read 'absent' unless a test overrides.
                return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = '' }
            }
            if ($Arguments[0] -eq 'uninstall') {
                return [pscustomobject]@{ ExitCode = $script:cleanupExit; TimedOut = $false; Output = 'mocked cleanup' }
            }
            if ($script:installQueue.Count -gt 0) {
                $code = $script:installQueue[0]
                $script:installQueue = @($script:installQueue | Select-Object -Skip 1)
            }
            else {
                $code = 0
            }
            return [pscustomobject]@{ ExitCode = $code; TimedOut = $false; Output = ('mocked install output (exit {0})' -f $code) }
        }
    }

    BeforeEach {
        $script:calls = @()
        $script:installQueue = @()
        $script:cleanupExit = 0
        $script:arpId = 'synthetic.Portable'
    }

    It 'installs user-first on the first attempt and never retries machine on success' {
        $work = Join-Path $TestDrive 'work-user-first-ok'
        & $script:WritePortable $work 'synthetic.Portable'
        $script:installQueue = @(0)
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'state-user-first-ok')

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config $cfg

        $report.ok.Count | Should -Be 1
        $report.ok[0].Scope | Should -Be 'user'
        $report.ok[0].ScopeEscalated | Should -BeFalse
        @($report.ok[0].ScopeAttempts) | Should -HaveCount 1
        $report.ok[0].ScopeAttempts[0].Scope | Should -Be 'user'
        @($script:calls | Where-Object { $_[0] -eq 'install' }).Count | Should -Be 1
        @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 0
    }

    It 'escalates a portable user 0x80070005 to machine WITHOUT cleanup (access-denied is not a portable broken state) and reports ScopeEscalated with both attempts' {
        $work = Join-Path $TestDrive 'work-esc-portable'
        & $script:WritePortable $work 'synthetic.Portable'
        $script:installQueue = @(-2147024891, 0)   # user denies, machine succeeds
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'state-esc-portable')

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config $cfg

        $report.ok.Count | Should -Be 1
        $report.ok[0].Id | Should -Be 'synthetic.Portable'
        $report.ok[0].Scope | Should -Be 'machine'
        $report.ok[0].ScopeEscalated | Should -BeTrue
        @($report.ok[0].ScopeAttempts) | Should -HaveCount 2
        $report.ok[0].ScopeAttempts[0].Scope | Should -Be 'user'
        $report.ok[0].ScopeAttempts[0].ExitCode | Should -Be -2147024891
        $report.ok[0].ScopeAttempts[1].Scope | Should -Be 'machine'
        $report.failed.Count | Should -Be 0

        $installCalls = @($script:calls | Where-Object { $_[0] -eq 'install' })
        $installCalls.Count | Should -Be 2
        $installCalls[0] | Should -Contain 'user'
        $installCalls[1] | Should -Contain 'machine'
        # Same manifest dir used for both attempts.
        $installCalls[0][2] | Should -Be $installCalls[1][2]

        # 0x80070005 never triggers best-effort cleanup (portable broken
        # state is narrowly 052/054/057).
        @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 0
    }

    It 'escalates a non-portable no-applicable-installer (0x8A150010) WITHOUT any cleanup' {
        $work = Join-Path $TestDrive 'work-esc-nai'
        & $script:WriteWixPkg $work 'np.Pkg'
        $script:installQueue = @(-1978335216, 0)   # no applicable installer, then machine ok
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'state-esc-nai')

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config $cfg

        $report.ok.Count | Should -Be 1
        $report.ok[0].Scope | Should -Be 'machine'
        $report.ok[0].ScopeEscalated | Should -BeTrue
        # No-applicable-installer must NEVER trigger best-effort cleanup.
        @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 0
        @($script:calls | Where-Object { $_[0] -eq 'install' }).Count | Should -Be 2
    }

    It 'escalates a non-portable access-denied (0x80070005) but does NOT clean up' {
        $work = Join-Path $TestDrive 'work-esc-ad'
        & $script:WriteWixPkg $work 'np.Pkg'
        $script:installQueue = @(-2147024891, 0)
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'state-esc-ad')

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config $cfg

        $report.ok.Count | Should -Be 1
        $report.ok[0].Scope | Should -Be 'machine'
        $report.ok[0].ScopeEscalated | Should -BeTrue
        @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 0
    }

    It 'does NOT escalate a portable-only code (0x8A150052) for a non-portable package' {
        $work = Join-Path $TestDrive 'work-noesc-np052'
        & $script:WriteWixPkg $work 'np.Pkg'
        $script:installQueue = @(-1978335150)   # PORTABLE_INSTALL_FAILED on a wix package
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'state-noesc-np052')

        { Invoke-OSyncWingetApply -WorkDir $work -Config $cfg } |
            Should -Throw -ExpectedMessage '*np.Pkg*'

        @($script:calls | Where-Object { $_[0] -eq 'install' }).Count | Should -Be 1
        @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 0
    }

    It 'does NOT escalate when the manifest declares Scope: user (user-only gate)' {
        $work = Join-Path $TestDrive 'work-noesc-userscoped'
        & $script:WriteUserScopedPkg $work 'u.Pkg'
        $script:installQueue = @(-1978335216, 0)
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'state-noesc-userscoped')

        { Invoke-OSyncWingetApply -WorkDir $work -Config $cfg } |
            Should -Throw -ExpectedMessage '*u.Pkg*'

        # Exactly ONE install attempt (user); machine is forbidden.
        @($script:calls | Where-Object { $_[0] -eq 'install' }).Count | Should -Be 1
        @($script:calls | Where-Object { $_[0] -eq 'install' })[0] | Should -Contain 'user'
    }

    It 'does NOT escalate an MSIX/AppX package (user-only gate)' {
        $work = Join-Path $TestDrive 'work-noesc-msix'
        & $script:WriteMsixPkg $work 'msix.Pkg'
        $script:installQueue = @(-2147024891, 0)
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'state-noesc-msix')

        { Invoke-OSyncWingetApply -WorkDir $work -Config $cfg } |
            Should -Throw -ExpectedMessage '*msix.Pkg*'

        @($script:calls | Where-Object { $_[0] -eq 'install' }).Count | Should -Be 1
    }

    It 'does NOT escalate a deterministic failure (version not found) and keeps a single attempt' {
        $work = Join-Path $TestDrive 'work-noesc-deterministic'
        & $script:WritePortable $work 'synthetic.Portable'
        $script:installQueue = @(-1978335209)   # version not found
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'state-noesc-deterministic')

        { Invoke-OSyncWingetApply -WorkDir $work -Config $cfg } |
            Should -Throw -ExpectedMessage '*synthetic.Portable*'

        @($script:calls | Where-Object { $_[0] -eq 'install' }).Count | Should -Be 1
        @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 0
    }

    It 'escalates a portable 0x8A150054 (leftover ARP collision) with cleanup and succeeds' {
        $work = Join-Path $TestDrive 'work-esc-054'
        & $script:WritePortable $work 'synthetic.Portable'
        $script:arpId = 'synthetic.Portable'
        $script:installQueue = @(-1978335148, 0)
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'state-esc-054')

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config $cfg

        $report.ok.Count | Should -Be 1
        $report.ok[0].Scope | Should -Be 'machine'
        $report.ok[0].ScopeEscalated | Should -BeTrue
        @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 1
    }

    It 'records both scope attempts (with exit codes) in the log when user and machine both fail' {
        $work = Join-Path $TestDrive 'work-esc-both-fail'
        & $script:WritePortable $work 'synthetic.Portable'
        $script:arpId = 'synthetic.Portable'
        $script:installQueue = @(-2147024891, -2147024891)
        $cfg = & $script:NewConfig (Join-Path $TestDrive 'state-esc-both-fail')

        { Invoke-OSyncWingetApply -WorkDir $work -Config $cfg } |
            Should -Throw -ExpectedMessage '*synthetic.Portable*'

        # The aggregate throw discards the in-flight report, so capture the
        # failed entry via the log JSONL instead.
        $jsonl = Join-Path (Join-Path $cfg.stateDir 'run\logs') ('osync-{0}.jsonl' -f [DateTime]::UtcNow.ToString('yyyyMMdd'))
        $lines = @(Get-Content -LiteralPath $jsonl)
        $scoped = @($lines | Where-Object { $_ -match 'ScopeAttempts' })
        $scoped.Count | Should -BeGreaterThan 0
        ($scoped[-1] -match 'machine' -and $scoped[-1] -match 'user') | Should -BeTrue
    }

    It 'resolves the product code from an injected ARP snapshot and returns $null when absent' {
        $code = Get-OSyncWingetInstalledProductCode -PackageId 'synthetic.Portable' -UninstallEntries @(
            [pscustomobject]@{ Key = '{AAAA}'; WinGetPackageIdentifier = 'other.pkg' },
            [pscustomobject]@{ Key = '{11111111-2222-3333-4444-555555555555}'; WinGetPackageIdentifier = 'synthetic.Portable' }
        )
        $code | Should -Be '{11111111-2222-3333-4444-555555555555}'

        $missing = Get-OSyncWingetInstalledProductCode -PackageId 'synthetic.Portable' -UninstallEntries @(
            [pscustomobject]@{ Key = '{AAAA}'; WinGetPackageIdentifier = 'other.pkg' }
        )
        $missing | Should -BeNullOrEmpty
    }

    It 'resolves a product code only from the requested installation scope' {
        $entries = @(
            [pscustomobject]@{ Key = '{USER}'; WinGetPackageIdentifier = 'dual.Scope'; Scope = 'user' },
            [pscustomobject]@{ Key = '{MACHINE}'; WinGetPackageIdentifier = 'dual.Scope'; Scope = 'machine' }
        )

        Get-OSyncWingetInstalledProductCode -PackageId 'dual.Scope' -Scope 'machine' -UninstallEntries $entries | Should -Be '{MACHINE}'
        Get-OSyncWingetInstalledProductCode -PackageId 'dual.Scope' -Scope 'user' -UninstallEntries $entries | Should -Be '{USER}'
    }
}

Describe 'WingetApply: live scope detection + per-package migration confirmation' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')

        $script:fixtureDir = Join-Path $PSScriptRoot 'fixtures\winget\7zip.7zip'

        $script:Det = { param([string]$Status) return [pscustomobject]@{ Id = 'x'; Status = $Status; User = 'u'; Machine = 'm' } }

        $script:NewWork = {
            param([string]$Root, [string]$Id = 'mig.Pkg')
            $pkgDir = Join-Path $Root ('winget\{0}' -f $Id)
            New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:fixtureDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') -Destination $pkgDir
            [System.IO.File]::WriteAllBytes((Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.msi'), [byte[]]@(1))
            ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $pkgDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml') `
                -IdDir $pkgDir -Id $Id -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $Root 'winget\packages.txt'), "$Id@26.02`r`n",
                (New-Object System.Text.UTF8Encoding($true)))
        }

        $script:NewConfig = {
            param([string]$StateDir)
            return [pscustomobject]@{ role = 'B'; stateDir = $StateDir; httpPort = 8788;
                winget = [pscustomobject]@{ architecture = 'x64' } }
        }

        Mock Resolve-OSyncWingetExePath { return 'C:\fake\winget.exe' }
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }
        Mock Stop-OSyncHttpServer { }
        Mock Test-OSyncProcessElevated { return $true }
        Mock Get-OSyncWingetInstalledScope {
            $idx = [Math]::Min($script:detectCalls, $script:detectQueue.Count - 1)
            $script:detectCalls++
            return $script:detectQueue[$idx]
        }
        Mock Request-OSyncWingetMigrationConsent {
            $script:promptCount++
            return [bool]$script:consentAnswer
        }
        Mock Invoke-OSyncWingetInstall {
            $script:calls += ,@($Arguments)
            if ($Arguments[0] -eq 'uninstall') {
                return [pscustomobject]@{ ExitCode = $script:uninstallExit; TimedOut = $false; Output = 'mocked uninstall' }
            }
            if ($script:installQueue.Count -gt 0) {
                $code = $script:installQueue[0]
                $script:installQueue = @($script:installQueue | Select-Object -Skip 1)
            }
            else { $code = 0 }
            return [pscustomobject]@{ ExitCode = $code; TimedOut = $false; Output = 'mocked install' }
        }
    }

    BeforeEach {
        $script:calls = @()
        $script:detectQueue = @()
        $script:detectCalls = 0
        $script:installQueue = @()
        $script:uninstallExit = 0
        $script:consentAnswer = $false
        $script:promptCount = 0
    }

    Context 'Resolve-OSyncWingetMigrationDecision (pure)' {
        It 'maps every status/consent/non-interactive combination' {
            Resolve-OSyncWingetMigrationDecision -InstalledStatus 'machine' -Consent:$true | Should -Be 'confirmed'
            Resolve-OSyncWingetMigrationDecision -InstalledStatus 'machine' -Consent:$false | Should -Be 'declined'
            Resolve-OSyncWingetMigrationDecision -InstalledStatus 'machine' -NonInteractive | Should -Be 'deferred'
            Resolve-OSyncWingetMigrationDecision -InstalledStatus 'user' -Consent:$true | Should -Be 'confirmed'
            Resolve-OSyncWingetMigrationDecision -InstalledStatus 'both' -Consent:$true | Should -Be 'ambiguous'
            Resolve-OSyncWingetMigrationDecision -InstalledStatus 'multiple' | Should -Be 'ambiguous'
            Resolve-OSyncWingetMigrationDecision -InstalledStatus 'unknown' -NonInteractive | Should -Be 'ambiguous'
            Resolve-OSyncWingetMigrationDecision -InstalledStatus 'not-installed' | Should -Be 'confirmed'
        }
    }

    Context 'Get-OSyncWingetMigrationPromptText (pure)' {
        It 'names the package, both scopes and the no-backup warning' {
            $text = Get-OSyncWingetMigrationPromptText -Id 'pkg.a' -InstalledScope 'machine' -TargetScope 'user'
            $text | Should -BeLike '*pkg.a*'
            $text | Should -BeLike '*machine*'
            $text | Should -BeLike '*user*'
            $text | Should -BeLike '*LOSE*'
            $text | Should -BeLike '*no backup*'
            $text | Should -BeLike '*[y/N]*'
        }
    }

    It 'machine -> user: CONFIRMED migrates exactly (uninstall machine, verify, install user, re-verify) and writes state' {
        $work = Join-Path $TestDrive 'mig-confirm'
        & $script:NewWork $work 'mig.Pkg'
        $stateDir = Join-Path $TestDrive 'mig-confirm-state'
        $script:detectQueue = @((& $script:Det 'machine'), (& $script:Det 'not-installed'), (& $script:Det 'user'))
        $script:consentAnswer = $true
        $script:installQueue = @(0)

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig $stateDir)

        $uninstall = @($script:calls | Where-Object { $_[0] -eq 'uninstall' })
        $uninstall.Count | Should -Be 1
        $uninstall[0] | Should -Contain '--exact'
        $uninstall[0] | Should -Contain 'machine'
        $install = @($script:calls | Where-Object { $_[0] -eq 'install' })
        $install.Count | Should -Be 1
        $install[0] | Should -Contain 'user'

        $report.status | Should -Be 'ok'
        $report.migrations.Count | Should -Be 1
        $report.migrations[0].ScopeMigration | Should -Be 'completed'
        $report.migrations[0].InstalledScope | Should -Be 'machine'
        $report.migrations[0].TargetScope | Should -Be 'user'
        $report.ok.Count | Should -Be 1
        $report.ok[0].ScopeMigration | Should -Be 'completed'

        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.winget['mig.Pkg'].version | Should -Be '26.02'
    }

    It 'machine -> user: confirmed offline migration uninstalls by the exact scoped ARP product code' {
        $work = Join-Path $TestDrive 'mig-offline-product-code'
        & $script:NewWork $work 'mig.Pkg'
        $script:detectQueue = @((& $script:Det 'machine'), (& $script:Det 'not-installed'), (& $script:Det 'user'))
        $script:consentAnswer = $true
        $script:installQueue = @(0)
        Mock Get-OSyncWingetInstalledProductCode { return '{11111111-2222-3333-4444-555555555555}' }

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig (Join-Path $TestDrive 'mig-offline-product-code-state'))

        $uninstall = @($script:calls | Where-Object { $_[0] -eq 'uninstall' })
        $uninstall.Count | Should -Be 1
        $uninstall[0] | Should -Contain '--product-code'
        $uninstall[0] | Should -Contain '{11111111-2222-3333-4444-555555555555}'
        $uninstall[0] | Should -Contain 'machine'
        $uninstall[0] | Should -Not -Contain '--id'
        $uninstall[0] | Should -Not -Contain '--exact'
        $report.migrations[0].ScopeMigration | Should -Be 'completed'
        Should -Invoke Get-OSyncWingetInstalledProductCode -Times 1 -Scope It -ParameterFilter {
            $PackageId -eq 'mig.Pkg' -and $Scope -eq 'machine'
        }
    }

    It 'machine -> user: EMPTY input declines by default - no uninstall, no install, status deferred, server never started' {
        $work = Join-Path $TestDrive 'mig-decline'
        & $script:NewWork $work 'mig.Pkg'
        $script:detectQueue = @((& $script:Det 'machine'))
        $script:consentAnswer = $false

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig (Join-Path $TestDrive 'mig-decline-state'))

        @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 0
        @($script:calls | Where-Object { $_[0] -eq 'install' }).Count | Should -Be 0
        $report.status | Should -Be 'deferred'
        $report.migrations[0].ScopeMigration | Should -Be 'declined'
        Should -Invoke Start-OSyncHttpServer -Times 0 -Scope It
    }

    It 'machine -> user: NON-INTERACTIVE defers without prompting' {
        $work = Join-Path $TestDrive 'mig-ni'
        & $script:NewWork $work 'mig.Pkg'
        $script:detectQueue = @((& $script:Det 'machine'))

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig (Join-Path $TestDrive 'mig-ni-state')) -NonInteractive

        $script:promptCount | Should -Be 0
        @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 0
        @($script:calls | Where-Object { $_[0] -eq 'install' }).Count | Should -Be 0
        $report.status | Should -Be 'deferred'
        $report.migrations[0].ScopeMigration | Should -Be 'deferred'
    }

    It 'migration stops BEFORE any install when the uninstall fails; the failure surfaces' {
        $work = Join-Path $TestDrive 'mig-unfail'
        & $script:NewWork $work 'mig.Pkg'
        $script:detectQueue = @((& $script:Det 'machine'), (& $script:Det 'machine'))
        $script:consentAnswer = $true
        $script:uninstallExit = 1

        { Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig (Join-Path $TestDrive 'mig-unfail-state')) } |
            Should -Throw -ExpectedMessage '*mig.Pkg*'

        @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 1
        @($script:calls | Where-Object { $_[0] -eq 'install' }).Count | Should -Be 0
    }

    It 'migration stops BEFORE any install when the post-uninstall query still reports the old scope' {
        $work = Join-Path $TestDrive 'mig-still'
        & $script:NewWork $work 'mig.Pkg'
        $script:detectQueue = @((& $script:Det 'machine'), (& $script:Det 'machine'))
        $script:consentAnswer = $true
        $script:uninstallExit = 0

        { Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig (Join-Path $TestDrive 'mig-still-state')) } |
            Should -Throw -ExpectedMessage '*mig.Pkg*'

        @($script:calls | Where-Object { $_[0] -eq 'install' }).Count | Should -Be 0
    }

    It 'migration reports the intermediate state and writes NO success state when the new install fails' {
        $work = Join-Path $TestDrive 'mig-newfail'
        & $script:NewWork $work 'mig.Pkg'
        $stateDir = Join-Path $TestDrive 'mig-newfail-state'
        $script:detectQueue = @((& $script:Det 'machine'), (& $script:Det 'not-installed'), (& $script:Det 'not-installed'))
        $script:consentAnswer = $true
        $script:uninstallExit = 0
        $script:installQueue = @(1)

        { Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig $stateDir) } |
            Should -Throw -ExpectedMessage '*mig.Pkg*'

        # Uninstall ran, install attempted, but no success state was written.
        @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 1
        @($script:calls | Where-Object { $_[0] -eq 'install' }).Count | Should -Be 1
        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.winget.Contains('mig.Pkg') | Should -BeFalse
    }

    It 'both/multiple/unknown detection NEVER uninstalls and reports ambiguous' {
        foreach ($status in @('both', 'multiple', 'unknown')) {
            $work = Join-Path $TestDrive ('mig-amb-' + $status)
            & $script:NewWork $work 'mig.Pkg'
            $script:detectQueue = @((& $script:Det $status))
            $script:consentAnswer = $true

            $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig (Join-Path $TestDrive ('mig-amb-state-' + $status)))

            @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 0
            @($script:calls | Where-Object { $_[0] -eq 'install' }).Count | Should -Be 0
            $report.status | Should -Be 'deferred'
            $report.migrations[0].ScopeMigration | Should -Be 'ambiguous'

            $script:calls = @()
            $script:detectCalls = 0
        }
    }

    It 'NON-INTERACTIVE mixed round: machine package defers WITHOUT prompt/uninstall while other packages still install' {
        $work = Join-Path $TestDrive 'mig-ni-mixed'
        & $script:NewWork $work 'mig.Pkg'
        & $script:NewWork $work 'other.Pkg'
        # NewWork writes a single-entry packages.txt - list BOTH packages.
        [System.IO.File]::WriteAllText((Join-Path $work 'winget\packages.txt'), "mig.Pkg@26.02`r`nother.Pkg@26.02`r`n",
            (New-Object System.Text.UTF8Encoding($true)))
        $script:detectQueue = @((& $script:Det 'machine'), (& $script:Det 'not-installed'))
        $script:installQueue = @(0)

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig (Join-Path $TestDrive 'mig-ni-mixed-state')) -NonInteractive

        $script:promptCount | Should -Be 0
        @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 0
        $install = @($script:calls | Where-Object { $_[0] -eq 'install' })
        $install.Count | Should -Be 1
        ($install[0] -join ' ') | Should -BeLike '*other.Pkg*'

        $report.status | Should -Be 'deferred'
        $report.migrations[0].Id | Should -Be 'mig.Pkg'
        $report.migrations[0].ScopeMigration | Should -Be 'deferred'
        $report.migrations[0].InstalledScope | Should -Be 'machine'
        $report.migrations[0].TargetScope | Should -Be 'user'
        $report.migrations[0].UninstallAttempt | Should -BeNullOrEmpty
        $report.ok.Count | Should -Be 1
        $report.ok[0].Id | Should -Be 'other.Pkg'
    }

    It 'records an actionable failure (no sudo, round continues) when a non-interactive non-elevated process hits the machine retry' {
        $work = Join-Path $TestDrive 'mig-executor-refused'
        & $script:NewWork $work 'mig.Pkg'
        $script:detectQueue = @((& $script:Det 'not-installed'))
        $script:installQueue = @(-2147024891)
        # Not elevated + non-interactive: the elevation executor MUST refuse.
        # (Defined inside the It, the mock is scoped to this test.)
        Mock Test-OSyncProcessElevated { return $false }

        $err = $null
        try {
            Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig (Join-Path $TestDrive 'mig-executor-refused-state')) -NonInteractive | Out-Null
        }
        catch { $err = $_.Exception.Message }

        $err | Should -Not -BeNullOrEmpty
        $err | Should -BeLike '*mig.Pkg*'
        # Only the user attempt ran; the executor was never given a winget call.
        $install = @($script:calls | Where-Object { $_[0] -eq 'install' })
        $install.Count | Should -Be 1
        @($script:calls | Where-Object { $_[0] -eq 'uninstall' }).Count | Should -Be 0
    }

    It 'a healthy user package blocks the machine escalation behind a migration confirm (never best-effort cleaned)' {
        $work = Join-Path $TestDrive 'mig-healthy-user'
        & $script:NewWork $work 'mig.Pkg'
        $stateDir = Join-Path $TestDrive 'mig-healthy-user-state'
        # pass-1 detection: healthy user install; user attempt then fails.
        $script:detectQueue = @((& $script:Det 'user'), (& $script:Det 'not-installed'), (& $script:Det 'machine'))
        $script:consentAnswer = $true
        $script:installQueue = @(-2147024891, 0)

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config (& $script:NewConfig $stateDir)

        # Exactly ONE uninstall, and it is the migration's own exact-scope
        # uninstall (best-effort cleanup would lack --exact/--scope).
        $uninstall = @($script:calls | Where-Object { $_[0] -eq 'uninstall' })
        $uninstall.Count | Should -Be 1
        $uninstall[0] | Should -Contain '--exact'
        $uninstall[0] | Should -Contain 'user'
        $install = @($script:calls | Where-Object { $_[0] -eq 'install' })
        $install.Count | Should -Be 2
        $install[0] | Should -Contain 'user'
        $install[1] | Should -Contain 'machine'

        $report.migrations[0].ScopeMigration | Should -Be 'completed'
        $report.migrations[0].InstalledScope | Should -Be 'user'
        $report.migrations[0].TargetScope | Should -Be 'machine'
        $report.ok[0].Scope | Should -Be 'machine'
        $state = Get-OSyncState -Category winget -StateDir $stateDir
        $state.winget['mig.Pkg'].version | Should -Be '26.02'
    }
}
Describe 'WingetApply: user-first escalation end-to-end (real executor path + fake winget .cmd)' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\HttpServer.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetApply.ps1')

        # Fake winget: records every command line; uninstall and --scope
        # machine succeed, --scope user reports 0x8A150052
        # PORTABLE_INSTALL_FAILED (a portable broken-state error, so the
        # best-effort cleanup path is exercised end to end).
        $script:recordFile = Join-Path $TestDrive 'winget-e2e-args.txt'
        $script:fakeWinget = Join-Path $TestDrive 'fakewinget-e2e.cmd'
        $fake = @"
@echo off
echo %* >> "$($script:recordFile)"
echo %* | findstr /C:"list " >nul
if %errorlevel%==0 exit /b 0
echo %* | findstr /C:"uninstall" >nul
if %errorlevel%==0 exit /b 0
echo %* | findstr /C:"--scope machine" >nul
if %errorlevel%==0 exit /b 0
exit /b -1978335150
"@
        [System.IO.File]::WriteAllText($script:fakeWinget, $fake, [System.Text.Encoding]::ASCII)

        Mock Resolve-OSyncWingetExePath { return $script:fakeWinget }
        Mock Start-OSyncHttpServer { return [pscustomobject]@{ IsStopped = $false } }
        Mock Stop-OSyncHttpServer { }
        # Elevated token -> the executor runs winget directly (the real
        # Invoke-OSyncWingetInstall path against the fake winget .cmd).
        Mock Test-OSyncProcessElevated { return $true }
    }

    BeforeEach {
        Clear-Content -LiteralPath $script:recordFile -Force -ErrorAction SilentlyContinue
    }

    It 'portable user 0x8A150052 -> cleanup -> machine success: ScopeEscalated, actual machine scope, two logged attempts' {
        $work = Join-Path $TestDrive 'work-e2e-portable'
        $pkgDir = Join-Path $work 'winget\synthetic.Portable'
        New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
        $stem = 'Tool_1.0.0_x64'
        [System.IO.File]::WriteAllText((Join-Path $pkgDir ($stem + '.yaml')),
            "PackageIdentifier: synthetic.Portable`nPackageVersion: 1.0.0`nInstallers:`n- Architecture: x64`n  InstallerType: zip`n  NestedInstallerType: portable`n  InstallerUrl: https://example.invalid/tool.zip`n  InstallerSha256: cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc`nManifestType: merged`nManifestVersion: 1.12.0",
            (New-Object System.Text.UTF8Encoding($true)))
        [System.IO.File]::WriteAllBytes((Join-Path $pkgDir ($stem + '.zip')), [byte[]]@(1, 2, 3))
        ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $pkgDir ($stem + '.yaml')) `
            -IdDir $pkgDir -Id 'synthetic.Portable' -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $work 'winget\packages.txt'), "synthetic.Portable@1.0.0`r`n",
            (New-Object System.Text.UTF8Encoding($true)))

        $cfg = [pscustomobject]@{
            role     = 'B'
            stateDir = (Join-Path $TestDrive 'state-e2e-portable')
            httpPort = 8788
            winget   = [pscustomobject]@{ architecture = 'x64' }
        }

        $report = Invoke-OSyncWingetApply -WorkDir $work -Config $cfg

        # Real end-to-end path produced an escalation success.
        $report.ok.Count | Should -Be 1
        $report.ok[0].Id | Should -Be 'synthetic.Portable'
        $report.ok[0].ScopeEscalated | Should -BeTrue
        $report.ok[0].Scope | Should -Be 'machine'
        $report.failed.Count | Should -Be 0

        $recorded = Get-Content -LiteralPath $script:recordFile -Raw
        $recorded -match 'install .*--scope user' | Should -BeTrue
        $recorded -match 'install .*--scope machine' | Should -BeTrue
        $recorded -match 'uninstall' | Should -BeTrue

        # Log is observable: both attempts + escalation marker present.
        $jsonl = Join-Path (Join-Path $cfg.stateDir 'run\logs') ('osync-{0}.jsonl' -f [DateTime]::UtcNow.ToString('yyyyMMdd'))
        $raw = Get-Content -LiteralPath $jsonl -Raw
        $raw -match 'scope escalation from user to machine' | Should -BeTrue
        $raw -match 'ScopeEscalated' | Should -BeTrue
        $raw -match 'ScopeAttempts' | Should -BeTrue
    }
}