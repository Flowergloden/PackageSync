#Requires -Version 5.1
<#
.SYNOPSIS
    Pester 5 unit tests for src\lib\WingetExport.ps1.

.DESCRIPTION
    Golden YAML rewrite tests (real captured winget download manifest +
    synthetic multi-installer fixture), leak assertion tests, packages.txt
    filtering, and export-loop behavior driven through a FAKE winget (a .cmd
    stub that seeds fixture files into the per-package download directory).
    NO network is touched by any test.

    Run:
      powershell -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester tests\WingetExport.Tests.ps1 -PassThru"

.NOTES
    Pester 5 runs BeforeAll/It in their own script scopes, so helper functions
    are defined INSIDE BeforeAll and data is shared via $script: scope.
#>

Describe 'WingetExport: URL building and percent-encoding' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
    }

    It 'percent-encodes space, # and + in a path segment' -Tag 'Fast' {
        ConvertTo-OSyncUrlPathSegment -Segment 'Sample App#1+v2.exe' |
            Should -Be 'Sample%20App%231%2Bv2.exe'
    }

    It 'keeps unreserved characters (dots, dashes, underscores) untouched' -Tag 'Fast' {
        ConvertTo-OSyncUrlPathSegment -Segment 'plain-name_1.0.0.msi' |
            Should -Be 'plain-name_1.0.0.msi'
    }

    It 'builds the localhost URL for a nested Dependencies file with forward slashes' -Tag 'Fast' {
        Get-OSyncWingetLocalUrl -RelativePath 'Dependencies\Sample Dep_2.0.0_Machine_X64_msi_en-US.msi' `
            -Id 'synthetic.SampleApp' -HttpBind '127.0.0.1' -HttpPort 8788 |
            Should -Be 'http://127.0.0.1:8788/winget/synthetic.SampleApp/Dependencies/Sample%20Dep_2.0.0_Machine_X64_msi_en-US.msi'
    }
}

Describe 'WingetExport: golden rewrite of the real captured 7zip manifest' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        $script:goldSrc = Join-Path $PSScriptRoot 'fixtures\winget\7zip.7zip'
    }

    BeforeEach {
        $script:goldDir = Join-Path $TestDrive ('7zip-' + [guid]::NewGuid().ToString('N'))
        Copy-Item -Recurse -Force -LiteralPath $script:goldSrc -Destination $script:goldDir

        # The real installer binary is not committed; create an empty sibling
        # with the observed stem so the stem-mapping rule finds it.
        $script:goldInstaller = Join-Path $script:goldDir '7-Zip_26.02_Machine_X64_wix_zh-CN.msi'
        [System.IO.File]::WriteAllBytes($script:goldInstaller, [byte[]]@(1, 2, 3))

        $script:goldYaml = Join-Path $script:goldDir '7-Zip_26.02_Machine_X64_wix_zh-CN.yaml'
        $script:goldOriginal = [System.IO.File]::ReadAllText($script:goldYaml, [System.Text.Encoding]::UTF8)
    }

    It 'rewrites the InstallerUrl to the localhost URL whose path matches the on-disk filename' -Tag 'Fast' {
        $rewritten = ConvertTo-OSyncWingetYamlContent -YamlPath $script:goldYaml -IdDir $script:goldDir `
            -Id '7zip.7zip' -HttpBind '127.0.0.1' -HttpPort 8788

        $rewritten -match '(?m)^  InstallerUrl: http://127\.0\.0\.1:8788/winget/7zip\.7zip/7-Zip_26\.02_Machine_X64_wix_zh-CN\.msi\s*$' |
            Should -BeTrue
        Test-OSyncWingetYamlNoLeak -Text $rewritten | Should -BeTrue
        Test-OSyncWingetYamlNoLeak -Text ([System.IO.File]::ReadAllText($script:goldYaml, [System.Text.Encoding]::UTF8)) | Should -BeTrue
    }

    It 'never touches InstallerSha256' -Tag 'Fast' {
        $beforeHashes = @([regex]::Matches($script:goldOriginal, '(?m)^\s*InstallerSha256:\s*([0-9a-fA-F]+)\s*$') | ForEach-Object { $_.Groups[1].Value })
        $beforeHashes.Count | Should -Be 1

        $rewritten = ConvertTo-OSyncWingetYamlContent -YamlPath $script:goldYaml -IdDir $script:goldDir `
            -Id '7zip.7zip' -HttpBind '127.0.0.1' -HttpPort 8788

        $afterHashes = @([regex]::Matches($rewritten, '(?m)^\s*InstallerSha256:\s*([0-9a-fA-F]+)\s*$') | ForEach-Object { $_.Groups[1].Value })
        $afterHashes | Should -Be $beforeHashes
        $afterHashes | Should -Be @('db407a4f6d4999e5c7bc00ce8a882be94717b56e7fa68140fe3f12605d91643e')
    }

    It 'leaves non-installer URLs (DocumentUrl, PackageUrl) untouched' -Tag 'Fast' {
        $rewritten = ConvertTo-OSyncWingetYamlContent -YamlPath $script:goldYaml -IdDir $script:goldDir `
            -Id '7zip.7zip' -HttpBind '127.0.0.1' -HttpPort 8788

        $rewritten -match 'DocumentUrl: https://7-zip\.org/faq\.html' | Should -BeTrue
        $rewritten -match 'PackageUrl: https://7-zip\.org/download\.html' | Should -BeTrue
    }

    It 'has exactly one installer URL after rewrite (the merged manifest single Installer node)' -Tag 'Fast' {
        $rewritten = ConvertTo-OSyncWingetYamlContent -YamlPath $script:goldYaml -IdDir $script:goldDir `
            -Id '7zip.7zip' -HttpBind '127.0.0.1' -HttpPort 8788

        $urls = @(Get-OSyncWingetYamlUrls -Text $rewritten)
        $urls.Count | Should -Be 1
        $urls[0] | Should -Be 'http://127.0.0.1:8788/winget/7zip.7zip/7-Zip_26.02_Machine_X64_wix_zh-CN.msi'
        Test-OSyncWingetYamlNoLeak -Text $rewritten | Should -BeTrue
    }

    It 'leak assertion: original (external github URL) fails, rewritten passes' -Tag 'Fast' {
        Test-OSyncWingetYamlNoLeak -Text $script:goldOriginal | Should -BeFalse

        $rewritten = ConvertTo-OSyncWingetYamlContent -YamlPath $script:goldYaml -IdDir $script:goldDir `
            -Id '7zip.7zip' -HttpBind '127.0.0.1' -HttpPort 8788
        Test-OSyncWingetYamlNoLeak -Text $rewritten | Should -BeTrue
    }
}

Describe 'WingetExport: synthetic multi-installer fixture (incl. Dependencies and FallbackUrls)' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        $script:synSrc = Join-Path $PSScriptRoot 'fixtures\winget\synthetic.SampleApp'
        $script:synLocal = 'http://127.0.0.1:8788/winget/synthetic.SampleApp/Sample%20App_1.0.0_Machine_X64_exe_en-US.exe'
    }

    BeforeEach {
        $script:synDir = Join-Path $TestDrive ('syn-' + [guid]::NewGuid().ToString('N'))
        Copy-Item -Recurse -Force -LiteralPath $script:synSrc -Destination $script:synDir

        $script:synYaml = Join-Path $script:synDir 'Sample App_1.0.0_Machine_X64_exe_en-US.yaml'
        $script:synDepYaml = Join-Path $script:synDir 'Dependencies\Sample Dep_2.0.0_Machine_X64_msi_en-US.yaml'
        $script:synOriginal = [System.IO.File]::ReadAllText($script:synYaml, [System.Text.Encoding]::UTF8)
    }

    It 'extracts 5 installer URLs from the original (3 InstallerUrl + 2 InstallerFallbackUrls items)' -Tag 'Fast' {
        @(Get-OSyncWingetYamlUrls -Text $script:synOriginal).Count | Should -Be 5
    }

    It 'replaces ALL InstallerUrl scalars and ALL InstallerFallbackUrls list items' -Tag 'Fast' {
        $rewritten = ConvertTo-OSyncWingetYamlContent -YamlPath $script:synYaml -IdDir $script:synDir `
            -Id 'synthetic.SampleApp' -HttpBind '127.0.0.1' -HttpPort 8788

        $urls = @(Get-OSyncWingetYamlUrls -Text $rewritten)
        $urls.Count | Should -Be 5
        @($urls | Where-Object { $_ -ne $script:synLocal }).Count | Should -Be 0

        # No external installer URL may remain anywhere in the file.
        $rewritten -match 'cdn\.example\.com' | Should -BeFalse
        $rewritten -match 'fallback[12]\.example\.com' | Should -BeFalse
        Test-OSyncWingetYamlNoLeak -Text $rewritten | Should -BeTrue
    }

    It 'preserves every InstallerSha256 byte-identical' -Tag 'Fast' {
        $beforeHashes = @([regex]::Matches($script:synOriginal, '(?m)^\s*InstallerSha256:\s*([0-9a-fA-F]+)\s*$') | ForEach-Object { $_.Groups[1].Value })
        $beforeHashes.Count | Should -Be 3

        $rewritten = ConvertTo-OSyncWingetYamlContent -YamlPath $script:synYaml -IdDir $script:synDir `
            -Id 'synthetic.SampleApp' -HttpBind '127.0.0.1' -HttpPort 8788

        $afterHashes = @([regex]::Matches($rewritten, '(?m)^\s*InstallerSha256:\s*([0-9a-fA-F]+)\s*$') | ForEach-Object { $_.Groups[1].Value })
        $afterHashes | Should -Be $beforeHashes
    }

    It 'rewrites the Dependencies subdirectory manifest with a Dependencies path segment' -Tag 'Fast' {
        $dep = ConvertTo-OSyncWingetYamlContent -YamlPath $script:synDepYaml -IdDir $script:synDir `
            -Id 'synthetic.SampleApp' -HttpBind '127.0.0.1' -HttpPort 8788

        $dep -match '(?m)^  InstallerUrl: http://127\.0\.0\.1:8788/winget/synthetic\.SampleApp/Dependencies/Sample%20Dep_2\.0\.0_Machine_X64_msi_en-US\.msi\s*$' |
            Should -BeTrue
        Test-OSyncWingetYamlNoLeak -Text $dep | Should -BeTrue
    }

    It 'leak assertion: original synthetic fails, rewritten synthetic passes' -Tag 'Fast' {
        Test-OSyncWingetYamlNoLeak -Text $script:synOriginal | Should -BeFalse
        $rewritten = ConvertTo-OSyncWingetYamlContent -YamlPath $script:synYaml -IdDir $script:synDir `
            -Id 'synthetic.SampleApp' -HttpBind '127.0.0.1' -HttpPort 8788
        Test-OSyncWingetYamlNoLeak -Text $rewritten | Should -BeTrue
    }

    It 'rewrites flow-style InstallerFallbackUrls: [a, b] sequences too' -Tag 'Fast' {
        $flowDir = Join-Path $TestDrive ('flow-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $flowDir -Force | Out-Null
        $flowYaml = Join-Path $flowDir 'Flow_1.0.0_Machine_X64_exe_en-US.yaml'
        $flowText = @(
            'PackageIdentifier: flow.Test',
            'PackageVersion: 1.0.0',
            'Installers:',
            '- Architecture: x64',
            '  InstallerType: exe',
            '  InstallerUrl: https://c.example/Flow_1.0.0_Machine_X64_exe_en-US.exe',
            "  InstallerFallbackUrls: ['https://a.example/flow.exe', ""https://b.example/flow2.exe""]",
            '  InstallerSha256: 6666666666666666666666666666666666666666666666666666666666666666'
        ) -join "`r`n"
        [System.IO.File]::WriteAllText($flowYaml, $flowText, (New-Object System.Text.UTF8Encoding($true)))
        [System.IO.File]::WriteAllBytes((Join-Path $flowDir 'Flow_1.0.0_Machine_X64_exe_en-US.exe'), [byte[]]@(9))

        $rewritten = ConvertTo-OSyncWingetYamlContent -YamlPath $flowYaml -IdDir $flowDir `
            -Id 'flow.Test' -HttpBind '127.0.0.1' -HttpPort 8788

        $urls = @(Get-OSyncWingetYamlUrls -Text $rewritten)
        $urls.Count | Should -Be 3
        @($urls | Where-Object { $_ -ne 'http://127.0.0.1:8788/winget/flow.Test/Flow_1.0.0_Machine_X64_exe_en-US.exe' }).Count |
            Should -Be 0
        Test-OSyncWingetYamlNoLeak -Text $rewritten | Should -BeTrue
    }

    It 'throws when a manifest has no sibling installer file (cannot map -> no rewrite)' -Tag 'Fast' {
        $brokenSrc = Join-Path $PSScriptRoot 'fixtures\winget\synthetic.BrokenManifest'
        $brokenDir = Join-Path $TestDrive ('broken-' + [guid]::NewGuid().ToString('N'))
        Copy-Item -Recurse -Force -LiteralPath $brokenSrc -Destination $brokenDir

        { ConvertTo-OSyncWingetYamlContent -YamlPath (Join-Path $brokenDir 'Broken.yaml') `
                -IdDir $brokenDir -Id 'synthetic.BrokenManifest' -HttpBind '127.0.0.1' -HttpPort 8788 } |
            Should -Throw -ExpectedMessage '*no on-disk installer*'
    }
}

Describe 'WingetExport: packages.txt content (only successful IDs)' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')

        $script:pkgList = @(
            [pscustomobject]@{ Id = '7zip.7zip'; Version = '26.02'; Line = 1 },
            [pscustomobject]@{ Id = 'Foo.Bar999'; Version = $null; Line = 2 },
            [pscustomobject]@{ Id = 'OpenJS.NodeJS.LTS'; Version = $null; Line = 3 }
        )
    }

    It 'writes pinned successful IDs as Id@version and drops failed IDs' -Tag 'Fast' {
        $lines = @(Get-OSyncWingetPackagesTxtContent -ParsedList $script:pkgList -OkIds @('7zip.7zip', 'OpenJS.NodeJS.LTS'))
        $lines.Count | Should -Be 2
        $lines[0] | Should -Be '7zip.7zip@26.02'
        $lines[1] | Should -Be 'OpenJS.NodeJS.LTS'
        ($lines -join "`n") -match 'Foo\.Bar999' | Should -BeFalse
    }

    It 'writes the actual successful scope when it differs from the requested scope' -Tag 'Fast' {
        $list = @([pscustomobject]@{ Id = '7zip.7zip'; Version = '26.02'; Scope = 'user'; Line = 1 })
        $lines = @(Get-OSyncWingetPackagesTxtContent -ParsedList $list -OkIds @('7zip.7zip') -OkScopes @{
            '7zip.7zip' = @{ Scope = 'machine' }
        })
        $lines[0] | Should -Be '7zip.7zip@26.02 machine'
    }

    It 'writes unpinned successful IDs as bare Id and writes nothing when all failed' -Tag 'Fast' {
        $lines = @(Get-OSyncWingetPackagesTxtContent -ParsedList $script:pkgList -OkIds @('OpenJS.NodeJS.LTS'))
        $lines.Count | Should -Be 1
        $lines[0] | Should -Be 'OpenJS.NodeJS.LTS'

        @(Get-OSyncWingetPackagesTxtContent -ParsedList $script:pkgList -OkIds @()).Count | Should -Be 0
    }
}

Describe 'WingetExport: bounded retry for transient download failures' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')

        $script:retryDir = Join-Path $TestDrive 'retry-download'
        $script:retryConfig = [pscustomobject]@{
            role     = 'A'
            repoRoot = (Join-Path $TestDrive 'retry-logs')
            stateDir = (Join-Path $TestDrive 'retry-state')
        }
    }

    BeforeEach {
        $script:retryAttempt = 0
        $script:retryFailuresBeforeSuccess = 0
        $script:retryExitCode = -1978335123
        New-Item -ItemType Directory -Path $script:retryDir -Force | Out-Null

        Mock Invoke-OSyncWingetDownload {
            $script:retryAttempt++
            if ($script:retryAttempt -le $script:retryFailuresBeforeSuccess) {
                return [pscustomobject]@{
                    ExitCode = $script:retryExitCode
                    TimedOut = $false
                    Output   = 'transient failure'
                }
            }
            return [pscustomobject]@{
                ExitCode = 0
                TimedOut = $false
                Output   = 'downloaded'
            }
        }
        Mock Start-Sleep { }
    }

    It 'retries service-unavailable once and succeeds on the second attempt' -Tag 'Fast' {
        $script:retryFailuresBeforeSuccess = 1

        $result = Invoke-OSyncWingetDownloadWithRetry `
            -WingetExe 'C:\fake\winget.exe' -Arguments @('download') `
            -DownloadDir $script:retryDir -Id 'synthetic.Retry' -Version '1.0.0' `
            -Scope 'user' -Config $script:retryConfig

        $result.ExitCode | Should -Be 0
        $result.Attempts | Should -Be 2
        $result.Output | Should -Match 'transient failure'
        $result.Output | Should -Match 'downloaded'
        Should -Invoke Invoke-OSyncWingetDownload -Times 2
        Should -Invoke Start-Sleep -Times 1 -ParameterFilter { $Seconds -eq 5 }
    }

    It 'returns immediately for deterministic version-not-found failures' -Tag 'Fast' {
        $script:retryFailuresBeforeSuccess = 99
        $script:retryExitCode = -1978335209

        $result = Invoke-OSyncWingetDownloadWithRetry `
            -WingetExe 'C:\fake\winget.exe' -Arguments @('download') `
            -DownloadDir $script:retryDir -Id 'synthetic.BadVersion' -Version '9.9.9' `
            -Scope 'machine' -Config $script:retryConfig

        $result.ExitCode | Should -Be -1978335209
        $result.Attempts | Should -Be 1
        Should -Invoke Invoke-OSyncWingetDownload -Times 1
        Should -Invoke Start-Sleep -Times 0
    }

    It 'stops after 3 transient failures with 5s then 15s backoff' -Tag 'Fast' {
        $script:retryFailuresBeforeSuccess = 99

        $result = Invoke-OSyncWingetDownloadWithRetry `
            -WingetExe 'C:\fake\winget.exe' -Arguments @('download') `
            -DownloadDir $script:retryDir -Id 'synthetic.AlwaysFail' -Version '1.0.0' `
            -Scope 'user' -Config $script:retryConfig

        $result.ExitCode | Should -Be -1978335123
        $result.Attempts | Should -Be 3
        Should -Invoke Invoke-OSyncWingetDownload -Times 3
        Should -Invoke Start-Sleep -Times 2
        Should -Invoke Start-Sleep -Times 1 -ParameterFilter { $Seconds -eq 5 }
        Should -Invoke Start-Sleep -Times 1 -ParameterFilter { $Seconds -eq 15 }
    }
}
Describe 'WingetExport: dependency-level no-suitable-installer detection' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
    }

    It 'matches the observed exit code -1978334972 (0x8A150104)' -Tag 'Fast' {
        Test-OSyncWingetDependencyInstallerMissing -ExitCode -1978334972 -Output '' | Should -BeTrue
    }

    It 'matches the English output text' -Tag 'Fast' {
        Test-OSyncWingetDependencyInstallerMissing -ExitCode 1 `
            -Output 'No suitable installer found for manifest Microsoft.VCRedist.2015+.x64 with version 14.52.37029.0' | Should -BeTrue
    }

    It 'matches the Chinese output text' -Tag 'Fast' {
        Test-OSyncWingetDependencyInstallerMissing -ExitCode 1 `
            -Output '找不到与程序包清单的安装程序 Microsoft.VCRedist.2015+.x64 版本 14.52.37029.0' | Should -BeTrue
    }

    It 'does not match the package-level no-applicable-installer result' -Tag 'Fast' {
        Test-OSyncWingetDependencyInstallerMissing -ExitCode -1978335216 -Output 'No applicable installer found' | Should -BeFalse
    }

    It 'does not match an unrelated download failure' -Tag 'Fast' {
        Test-OSyncWingetDependencyInstallerMissing -ExitCode -1978335224 -Output 'InternetOpenUrl() failed. 0x80072efd' | Should -BeFalse
    }
}

Describe 'WingetExport: export loop with a fake winget (no network)' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')

        $script:synFix = Join-Path $PSScriptRoot 'fixtures\winget\synthetic.SampleApp'
        $script:brokenFix = Join-Path $PSScriptRoot 'fixtures\winget\synthetic.BrokenManifest'

        # Fake winget: a .cmd stub. Contract with Invoke-OSyncWingetDownload:
        # --download-directory <quoted path> is the LAST argument. The stub
        # seeds the fixture files into that directory, fails with exit 1 for
        # Foo.Bar999, and exits 0 for anything that is not a download call.
        $script:fakeWinget = Join-Path $TestDrive 'fakewinget.cmd'
        $script:fakeLog = Join-Path $TestDrive 'fakewinget.args.log'
        $fakeContent = @(
            '@echo off',
            'set DIR=',
            "set LOG=$($script:fakeLog)",
            'echo %*>>"%LOG%"',
            'echo %*| findstr /C:"download" >nul',
            'if errorlevel 1 exit /b 0',
            'for %%A in (%*) do set DIR=%%~A',
            'echo %*| findstr /C:"Foo.Bar999" >nul',
            'if not errorlevel 1 exit /b 1',
            'echo %*| findstr /C:"synthetic.MachineScope" >nul',
            'if errorlevel 1 goto check_depmissing',
            'echo %*| findstr /C:"--scope user" >nul',
            'if errorlevel 1 goto normal_download',
            'echo No applicable installer found',
            'exit /b 1',
            ':check_depmissing',
            'echo %*| findstr /C:"synthetic.DepMissing" >nul',
            'if errorlevel 1 goto normal_download',
            'echo %*| findstr /C:"--scope user" >nul',
            'if errorlevel 1 goto normal_download',
            'echo No suitable installer found for manifest Microsoft.VCRedist.2015+.x64 with version 14.52.37029.0',
            'exit /b -1978334972',
            ':normal_download',
            'echo %*| findstr /C:"synthetic.BrokenManifest" >nul',
            'if not errorlevel 1 goto broken',
            'if not exist "%DIR%" mkdir "%DIR%"',
            "xcopy /E /I /Y `"$($script:synFix)\*`" `"%DIR%`" >nul",
            'exit /b 0',
            ':broken',
            'if not exist "%DIR%" mkdir "%DIR%"',
            "xcopy /E /I /Y `"$($script:brokenFix)\*`" `"%DIR%`" >nul",
            'exit /b 0'
        ) -join "`r`n"
        [System.IO.File]::WriteAllText($script:fakeWinget, $fakeContent, [System.Text.Encoding]::ASCII)

        $script:testConfig = [pscustomobject]@{
            role     = 'A'
            repoRoot = (Join-Path $TestDrive 'repo')
            stateDir = 'C:\ProgramData\PakageSync'
            httpBind = '127.0.0.1'
            httpPort = 8788
            winget   = [pscustomobject]@{ scope = 'machine'; architecture = 'x64' }
        }
    }

    BeforeEach {
        if (Test-Path -LiteralPath $script:fakeLog) { Remove-Item -LiteralPath $script:fakeLog -Force }
    }

    It 'records Foo.Bar999 in failed, continues with the next package, and writes only successful IDs to packages.txt' -Tag 'Medium' {
        $staging = Join-Path $TestDrive 'staging'
        $list = @(
            [pscustomobject]@{ Id = 'Foo.Bar999'; Version = $null; Line = 1 },
            [pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = '1.0.0'; Line = 2 }
        )

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $script:testConfig -WingetExePath $script:fakeWinget

        $report.failed.Count | Should -Be 1
        $report.failed[0].Id | Should -Be 'Foo.Bar999'
        $report.failed[0].ExitCode | Should -Be 1

        $report.ok.Count | Should -Be 1
        $report.ok[0].Id | Should -Be 'synthetic.SampleApp'

        # Later package was processed despite the earlier failure.
        $stagedYaml = Join-Path $staging 'winget\synthetic.SampleApp\Sample App_1.0.0_Machine_X64_exe_en-US.yaml'
        Test-Path -LiteralPath $stagedYaml | Should -BeTrue
        $stagedText = [System.IO.File]::ReadAllText($stagedYaml, [System.Text.Encoding]::UTF8)
        Test-OSyncWingetYamlNoLeak -Text $stagedText | Should -BeTrue

        # packages.txt contains ONLY the successful ID.
        $packagesTxt = [System.IO.File]::ReadAllText((Join-Path $staging 'winget\packages.txt'), [System.Text.Encoding]::UTF8)
        $packagesTxt.Trim() | Should -Be 'synthetic.SampleApp@1.0.0 user'

        # Export report JSON exists and parses.
        $reportJson = [System.IO.File]::ReadAllText((Join-Path $staging 'reports\winget-export-report.json'), [System.Text.Encoding]::UTF8)
        $parsed = $reportJson | ConvertFrom-Json
        $parsed.category | Should -Be 'winget'
        $parsed.failed.Count | Should -Be 1
        Test-Path -LiteralPath (Join-Path $staging 'winget\export-report.json') | Should -BeFalse
    }

    It 'downloads user-first; a user-scope no-applicable-installer failure retries once as machine and reports Scope/ScopeAttempts' -Tag 'Medium' {
        $staging = Join-Path $TestDrive 'staging-machine-scope'
        $list = @(
            [pscustomobject]@{ Id = 'synthetic.MachineScope'; Version = '1.0.0'; Line = 1 }
        )

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $script:testConfig -WingetExePath $script:fakeWinget

        $report.failed.Count | Should -Be 0
        $report.ok.Count | Should -Be 1
        $report.ok[0].Id | Should -Be 'synthetic.MachineScope'
        $report.ok[0].Scope | Should -Be 'machine'
        @($report.ok[0].ScopeAttempts) | Should -Be @('user', 'machine')
        Test-Path -LiteralPath (Join-Path $staging 'winget\synthetic.MachineScope\Sample App_1.0.0_Machine_X64_exe_en-US.yaml') | Should -BeTrue

        $invocations = @(Get-Content -LiteralPath $script:fakeLog)
        $scopeInvocations = @($invocations | Where-Object { $_ -match 'synthetic\.MachineScope' -and $_ -match '--scope (user|machine)' })
        $scopeInvocations.Count | Should -Be 2
        $scopeInvocations[0] | Should -Match '--scope user'
        $scopeInvocations[1] | Should -Match '--scope machine'
        @($invocations | Where-Object { $_ -match 'synthetic\.MachineScope' -and $_ -match '--scope user' }).Count | Should -Be 1
        @($invocations | Where-Object { $_ -match 'synthetic\.MachineScope' -and $_ -match '--scope machine' }).Count | Should -Be 1
        @($invocations | Where-Object { $_ -match 'synthetic\.MachineScope' -and $_ -match '--source winget' }).Count | Should -Be 2
    }

    It 'never retries machine when the first user attempt succeeds' -Tag 'Medium' {
        $staging = Join-Path $TestDrive 'staging-user-first'
        $list = @(
            [pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = '1.0.0'; Line = 1 }
        )

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $script:testConfig -WingetExePath $script:fakeWinget

        $report.failed.Count | Should -Be 0
        $report.ok[0].Scope | Should -Be 'user'
        @($report.ok[0].ScopeAttempts) | Should -Be @('user')

        $invocations = @(Get-Content -LiteralPath $script:fakeLog)
        @($invocations | Where-Object { $_ -match 'synthetic\.SampleApp' -and $_ -match '--scope user' }).Count | Should -Be 1
        @($invocations | Where-Object { $_ -match 'synthetic\.SampleApp' -and $_ -match '--scope machine' }).Count | Should -Be 0
    }
    It 'retries once as machine when a pinned dependency has no suitable installer at user scope' -Tag 'Medium' {
        $staging = Join-Path $TestDrive 'staging-dep-missing'
        $list = @(
            [pscustomobject]@{ Id = 'synthetic.DepMissing'; Version = '1.0.0'; Line = 1 }
        )

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $script:testConfig -WingetExePath $script:fakeWinget

        $report.failed.Count | Should -Be 0
        $report.ok.Count | Should -Be 1
        $report.ok[0].Id | Should -Be 'synthetic.DepMissing'
        $report.ok[0].Scope | Should -Be 'machine'
        @($report.ok[0].ScopeAttempts) | Should -Be @('user', 'machine')

        $invocations = @(Get-Content -LiteralPath $script:fakeLog)
        @($invocations | Where-Object { $_ -match 'synthetic\.DepMissing' -and $_ -match '--scope user' }).Count | Should -Be 1
        @($invocations | Where-Object { $_ -match 'synthetic\.DepMissing' -and $_ -match '--scope machine' }).Count | Should -Be 1
    }

    It 'passes --proxy to winget download when config.winget.proxy is set' -Tag 'Medium' {
        $staging = Join-Path $TestDrive 'staging-proxy'
        $proxyConfig = [pscustomobject]@{
            role     = 'A'
            repoRoot = (Join-Path $TestDrive 'repo')
            stateDir = 'C:\ProgramData\PakageSync'
            httpBind = '127.0.0.1'
            httpPort = 8788
            winget   = [pscustomobject]@{ scope = 'machine'; architecture = 'x64'; proxy = 'http://10.0.0.1:3128' }
        }
        $list = @(
            [pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = '1.0.0'; Line = 1 }
        )

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $proxyConfig -WingetExePath $script:fakeWinget

        $report.failed.Count | Should -Be 0
        $invocations = @(Get-Content -LiteralPath $script:fakeLog)
        @($invocations | Where-Object { $_ -match 'synthetic\.SampleApp' -and $_ -match '--proxy http://10\.0\.0\.1:3128' }).Count | Should -Be 1
    }

    It 'omits --proxy when config.winget.proxy is absent' -Tag 'Medium' {
        $staging = Join-Path $TestDrive 'staging-no-proxy'
        $list = @(
            [pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = '1.0.0'; Line = 1 }
        )

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $script:testConfig -WingetExePath $script:fakeWinget

        $report.failed.Count | Should -Be 0
        $invocations = @(Get-Content -LiteralPath $script:fakeLog)
        @($invocations | Where-Object { $_ -match '--proxy' }).Count | Should -Be 0
    }

    It 'uses the A-side machine scope directly and delivers that target to B' -Tag 'Medium' {
        $staging = Join-Path $TestDrive 'staging-preferred-machine'
        $list = @([pscustomobject]@{ Id = 'synthetic.MachineScope'; Version = '1.0.0'; Scope = 'machine'; Line = 1 })

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging -Config $script:testConfig -WingetExePath $script:fakeWinget

        $report.ok[0].Scope | Should -Be 'machine'
        @($report.ok[0].ScopeAttempts) | Should -Be @('machine')
        $packagesTxt = [System.IO.File]::ReadAllText((Join-Path $staging 'winget\packages.txt'), [System.Text.Encoding]::UTF8)
        $packagesTxt.Trim() | Should -Be 'synthetic.MachineScope@1.0.0 machine'
        $invocations = @(Get-Content -LiteralPath $script:fakeLog)
        @($invocations | Where-Object { $_ -match 'synthetic\.MachineScope' -and $_ -match '--scope user' }).Count | Should -Be 0
        @($invocations | Where-Object { $_ -match 'synthetic\.MachineScope' -and $_ -match '--scope machine' }).Count | Should -Be 1
    }

    It 'classifies the winget service-unavailable exit code in failure reports' -Tag 'Fast' {
        Get-OSyncWingetDownloadFailureReason -ExitCode -1978335123 |
            Should -Be 'winget service unavailable'
        Get-OSyncWingetDownloadFailureReason -ExitCode -1978335209 |
            Should -Be 'version not found'
    }
    It 'fails the WHOLE export (throws) when a manifest cannot be rewritten/leak-asserted' -Tag 'Medium' {
        $staging = Join-Path $TestDrive 'staging-broken'
        $list = @(
            [pscustomobject]@{ Id = 'synthetic.BrokenManifest'; Version = $null; Line = 1 }
        )

        { Export-OSyncWinget -ParsedList $list -StagingDir $staging `
                -Config $script:testConfig -WingetExePath $script:fakeWinget } |
            Should -Throw -ExpectedMessage '*synthetic.BrokenManifest*'
    }
}

Describe 'WingetExport: incremental reuse of unchanged pinned packages (P1)' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RepoContract.ps1')

        $script:synFix = Join-Path $PSScriptRoot 'fixtures\winget\synthetic.SampleApp'

        # Fake winget that FAILS every download: a successful export with this
        # stub proves the payload came from reuse, not from `winget download`.
        $script:fakeFailAll = Join-Path $TestDrive 'fakewinget-failall.cmd'
        [System.IO.File]::WriteAllText($script:fakeFailAll,
            "@echo off`r`necho %*| findstr /C:`"download`" >nul`r`nif errorlevel 1 exit /b 0`r`nexit /b 1",
            [System.Text.Encoding]::ASCII)

        # Fake winget that seeds the synthetic fixture into the download dir.
        $script:fakeOk = Join-Path $TestDrive 'fakewinget-ok.cmd'
        $okContent = @(
            '@echo off',
            'set DIR=',
            'echo %*| findstr /C:"download" >nul',
            'if errorlevel 1 exit /b 0',
            'for %%A in (%*) do set DIR=%%~A',
            'if not exist "%DIR%" mkdir "%DIR%"',
            "xcopy /E /I /Y `"$($script:synFix)\*`" `"%DIR%`" >nul",
            'exit /b 0'
        ) -join "`r`n"
        [System.IO.File]::WriteAllText($script:fakeOk, $okContent, [System.Text.Encoding]::ASCII)

        # Builds a "previous published repo" for synthetic.SampleApp@1.0.0:
        # fixture payload, URLs rewritten to 127.0.0.1:8788, winget\files.json.
        $script:NewPrevRepo = {
            param([string]$RepoRoot)
            $wingetDir = Join-Path $RepoRoot 'winget'
            New-Item -ItemType Directory -Path $wingetDir -Force | Out-Null
            $pkgDir = Join-Path $wingetDir 'synthetic.SampleApp'
            Copy-Item -Recurse -Force -LiteralPath $script:synFix -Destination $pkgDir
            Get-ChildItem -LiteralPath $pkgDir -Recurse -Filter '*.yaml' -File | ForEach-Object {
                ConvertTo-OSyncWingetYamlContent -YamlPath $_.FullName -IdDir $pkgDir `
                    -Id 'synthetic.SampleApp' -HttpBind '127.0.0.1' -HttpPort 8788 | Out-Null
            }
            New-OSyncFilesManifest -Dir $wingetDir | Out-Null
        }

        $script:NewReuseConfig = {
            param([string]$RepoRoot, [int]$Port = 8788, [string]$StagingRoot = $null)
            $cfg = [pscustomobject]@{
                role     = 'A'
                repoRoot = $RepoRoot
                stateDir = 'C:\ProgramData\PakageSync'
                httpBind = '127.0.0.1'
                httpPort = $Port
                winget   = [pscustomobject]@{ architecture = 'x64' }
            }
            if (-not [string]::IsNullOrWhiteSpace($StagingRoot)) {
                $cfg | Add-Member -NotePropertyName stagingRoot -NotePropertyValue $StagingRoot
            }
            return $cfg
        }

        # Builds a complete LOCAL previous generation: rewritten payload,
        # files.json, orchestrator root report AND the per-category report
        # (reports\winget-export-report.json) whose ok entries prove the
        # user-first scope policy (Scope + ScopeAttempts beginning with user).
        $script:NewPrevLocalExport = {
            param([string]$GenDir)
            & $script:NewPrevRepo $GenDir
            [System.IO.File]::WriteAllText((Join-Path $GenDir 'export-report.json'),
                (@{ success = $true; stagingDir = $GenDir } | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($true)))
            $reportsDir = Join-Path $GenDir 'reports'
            New-Item -ItemType Directory -Path $reportsDir -Force | Out-Null
            $wingetReport = @{
                category = 'winget'
                ok       = @(@{
                    Id            = 'synthetic.SampleApp'
                    Version       = '1.0.0'
                    Scope         = 'user'
                    ScopeAttempts = @('user')
                })
                reused   = @()
                failed   = @()
            }
            [System.IO.File]::WriteAllText((Join-Path $reportsDir 'winget-export-report.json'),
                ($wingetReport | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($true)))
        }
    }

    It 'reuses the previous payload when the pinned version is unchanged AND the local report proves user-first (works even with a dead winget)' -Tag 'Medium' {
        $repo = Join-Path $TestDrive 'repo-reuse'
        & $script:NewPrevRepo $repo
        $localRoot = Join-Path $TestDrive 'reuse-local-generations'
        & $script:NewPrevLocalExport (Join-Path $localRoot '20261101T000000Z')
        $cfg = & $script:NewReuseConfig $repo 8788 $localRoot
        $staging = Join-Path $TestDrive 'staging-reuse'
        $list = @([pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = '1.0.0'; Line = 1 })

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $cfg -WingetExePath $script:fakeFailAll

        $report.ok.Count | Should -Be 1
        $report.reused.Count | Should -Be 1
        $report.reused[0].Id | Should -Be 'synthetic.SampleApp'
        $report.reused[0].Scope | Should -Be 'user'
        @($report.reused[0].ScopeAttempts) | Should -Be @('user')
        $report.failed.Count | Should -Be 0

        # Payload staged verbatim (top-level YAML + Dependencies installer).
        $stagedYaml = Join-Path $staging 'winget\synthetic.SampleApp\Sample App_1.0.0_Machine_X64_exe_en-US.yaml'
        Test-Path -LiteralPath $stagedYaml | Should -BeTrue
        Test-OSyncWingetYamlNoLeak -Text ([System.IO.File]::ReadAllText($stagedYaml, [System.Text.Encoding]::UTF8)) | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $staging 'winget\synthetic.SampleApp\Dependencies\Sample Dep_2.0.0_Machine_X64_msi_en-US.msi') | Should -BeTrue

        # Reused IDs still land in packages.txt.
        $packagesTxt = [System.IO.File]::ReadAllText((Join-Path $staging 'winget\packages.txt'), [System.Text.Encoding]::UTF8)
        $packagesTxt.Trim() | Should -Be 'synthetic.SampleApp@1.0.0 user'
    }

    It 're-downloads (never reuses) when the local previous report is old and lacks scope fields' -Tag 'Medium' {
        $repo = Join-Path $TestDrive 'repo-oldreport'
        & $script:NewPrevRepo $repo
        $localRoot = Join-Path $TestDrive 'oldreport-generations'
        $localGen = Join-Path $localRoot '20261101T000000Z'
        & $script:NewPrevRepo $localGen
        [System.IO.File]::WriteAllText((Join-Path $localGen 'export-report.json'),
            (@{ success = $true; stagingDir = $localGen } | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($true)))
        $reportsDir = Join-Path $localGen 'reports'
        New-Item -ItemType Directory -Path $reportsDir -Force | Out-Null
        # OLD report shape: ok entries without Scope/ScopeAttempts.
        [System.IO.File]::WriteAllText((Join-Path $reportsDir 'winget-export-report.json'),
            (@{ category = 'winget'; ok = @(@{ Id = 'synthetic.SampleApp'; Version = '1.0.0' }); reused = @(); failed = @() } | ConvertTo-Json -Depth 5),
            (New-Object System.Text.UTF8Encoding($true)))
        $cfg = & $script:NewReuseConfig $repo 8788 $localRoot
        $staging = Join-Path $TestDrive 'staging-oldreport'
        $list = @([pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = '1.0.0'; Line = 1 })

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $cfg -WingetExePath $script:fakeOk

        $report.reused.Count | Should -Be 0
        $report.ok.Count | Should -Be 1
        $report.ok[0].Scope | Should -Be 'user'
    }

    It 're-downloads (never reuses) when the local previous report proves a machine-first attempt' -Tag 'Medium' {
        $repo = Join-Path $TestDrive 'repo-machinereport'
        & $script:NewPrevRepo $repo
        $localRoot = Join-Path $TestDrive 'machinereport-generations'
        $localGen = Join-Path $localRoot '20261101T000000Z'
        & $script:NewPrevRepo $localGen
        [System.IO.File]::WriteAllText((Join-Path $localGen 'export-report.json'),
            (@{ success = $true; stagingDir = $localGen } | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($true)))
        $reportsDir = Join-Path $localGen 'reports'
        New-Item -ItemType Directory -Path $reportsDir -Force | Out-Null
        $wingetReport = @{
            category = 'winget'
            ok       = @(@{ Id = 'synthetic.SampleApp'; Version = '1.0.0'; Scope = 'machine'; ScopeAttempts = @('machine') })
            reused   = @()
            failed   = @()
        }
        [System.IO.File]::WriteAllText((Join-Path $reportsDir 'winget-export-report.json'),
            ($wingetReport | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($true)))
        $cfg = & $script:NewReuseConfig $repo 8788 $localRoot
        $staging = Join-Path $TestDrive 'staging-machinereport'
        $list = @([pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = '1.0.0'; Line = 1 })

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $cfg -WingetExePath $script:fakeOk

        $report.reused.Count | Should -Be 0
        $report.ok.Count | Should -Be 1
    }

    It 'falls back to download when the pinned version changed' -Tag 'Medium' {
        $repo = Join-Path $TestDrive 'repo-ver'
        & $script:NewPrevRepo $repo
        $cfg = & $script:NewReuseConfig $repo
        $staging = Join-Path $TestDrive 'staging-ver'
        $list = @([pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = '2.0.0'; Line = 1 })

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $cfg -WingetExePath $script:fakeOk

        $report.reused.Count | Should -Be 0
        $report.ok.Count | Should -Be 1
        $report.failed.Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $staging 'winget\synthetic.SampleApp\Sample App_1.0.0_Machine_X64_exe_en-US.yaml') | Should -BeTrue
    }

    It 'never reuses an UNPINNED entry even when a previous payload exists' -Tag 'Medium' {
        $repo = Join-Path $TestDrive 'repo-unpinned'
        & $script:NewPrevRepo $repo
        $cfg = & $script:NewReuseConfig $repo
        $staging = Join-Path $TestDrive 'staging-unpinned'
        $list = @([pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = $null; Line = 1 })

        # failall stub: the download MUST be attempted (and therefore fails).
        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $cfg -WingetExePath $script:fakeFailAll

        $report.ok.Count | Should -Be 0
        $report.reused.Count | Should -Be 0
        $report.failed.Count | Should -Be 1
    }

    It 'falls back to download when the previous payload is corrupted (files.json hash mismatch)' -Tag 'Medium' {
        $repo = Join-Path $TestDrive 'repo-corrupt'
        & $script:NewPrevRepo $repo
        # Flip a byte in the installer AFTER files.json was written.
        $exe = Join-Path $repo 'winget\synthetic.SampleApp\Sample App_1.0.0_Machine_X64_exe_en-US.exe'
        $bytes = [System.IO.File]::ReadAllBytes($exe)
        $bytes[0] = ($bytes[0] -bxor 0xFF)
        [System.IO.File]::WriteAllBytes($exe, $bytes)

        $cfg = & $script:NewReuseConfig $repo
        $staging = Join-Path $TestDrive 'staging-corrupt'
        $list = @([pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = '1.0.0'; Line = 1 })

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $cfg -WingetExePath $script:fakeFailAll

        $report.ok.Count | Should -Be 0
        $report.reused.Count | Should -Be 0
        $report.failed.Count | Should -Be 1
    }

    It 'falls back to download when config.httpPort changed (baked URLs decoupled)' -Tag 'Medium' {
        $repo = Join-Path $TestDrive 'repo-port'
        & $script:NewPrevRepo $repo
        $cfg = & $script:NewReuseConfig $repo 9999
        $staging = Join-Path $TestDrive 'staging-port'
        $list = @([pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = '1.0.0'; Line = 1 })

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $cfg -WingetExePath $script:fakeOk

        $report.reused.Count | Should -Be 0
        $report.ok.Count | Should -Be 1
        $stagedYaml = Join-Path $staging 'winget\synthetic.SampleApp\Sample App_1.0.0_Machine_X64_exe_en-US.yaml'
        ([System.IO.File]::ReadAllText($stagedYaml, [System.Text.Encoding]::UTF8)) -match ':9999/' | Should -BeTrue
    }

    It 'first run (no previous repo at all) downloads normally' -Tag 'Medium' {
        $repo = Join-Path $TestDrive 'repo-firstrun'   # never created
        $cfg = & $script:NewReuseConfig $repo
        $staging = Join-Path $TestDrive 'staging-firstrun'
        $list = @([pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = '1.0.0'; Line = 1 })

        $report = Export-OSyncWinget -ParsedList $list -StagingDir $staging `
            -Config $cfg -WingetExePath $script:fakeOk

        $report.reused.Count | Should -Be 0
        $report.ok.Count | Should -Be 1
        $report.failed.Count | Should -Be 0
    }

    It 'reuses from the latest successful local export without reading repoRoot' -Tag 'Medium' {
        $repo = Join-Path $TestDrive 'repo-local-only'
        $localRoot = Join-Path $TestDrive 'local-generations'
        & $script:NewPrevLocalExport (Join-Path $localRoot '20261101T000000Z')
        $cfg = & $script:NewReuseConfig $repo 8788 $localRoot
        $list = @([pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = '1.0.0'; Line = 1 })

        $report = Export-OSyncWinget -ParsedList $list -StagingDir (Join-Path $TestDrive 'staging-local') `
            -Config $cfg -WingetExePath $script:fakeFailAll

        $report.reused.Count | Should -Be 1
        $report.reused[0].Scope | Should -Be 'user'
        $report.failed.Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $repo 'winget') | Should -BeFalse
    }

    It 're-downloads when the local previous report is damaged (no provenance, even with a repoRoot payload)' -Tag 'Medium' {
        $repo = Join-Path $TestDrive 'repo-damaged-local'
        & $script:NewPrevRepo $repo
        $localRoot = Join-Path $TestDrive 'damaged-local-generations'
        $localGen = Join-Path $localRoot '20261101T000000Z'
        New-Item -ItemType Directory -Path $localGen -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $localGen 'export-report.json'), '{broken')
        $cfg = & $script:NewReuseConfig $repo 8788 $localRoot
        $list = @([pscustomobject]@{ Id = 'synthetic.SampleApp'; Version = '1.0.0'; Line = 1 })

        $report = Export-OSyncWinget -ParsedList $list -StagingDir (Join-Path $TestDrive 'staging-damaged-local') `
            -Config $cfg -WingetExePath $script:fakeOk

        # The provenance gate refuses the unprovable candidate (the damaged
        # report proves nothing); a real user-first download replaces reuse.
        $report.reused.Count | Should -Be 0
        $report.ok.Count | Should -Be 1
        $report.ok[0].Scope | Should -Be 'user'
        $report.failed.Count | Should -Be 0
    }
}
