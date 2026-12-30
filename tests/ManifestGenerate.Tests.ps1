#Requires -Version 5.1
<#
.SYNOPSIS
    Pester 5 unit tests for src\lib\ManifestGenerate.ps1 - the A-side
    interactive manifest generator (Invoke-OSyncManifestGenerate, the core
    of src\Export-Manifests.ps1).

.DESCRIPTION
    External tools (winget / python / npm / bun) that are not mocked are
    FAKE .cmd stubs under $TestDrive (those cases are tagged Medium). Pure
    logic and mocked-orchestration cases are tagged Fast. Read-Host and the
    interactive picker are mocked for interactive flows. All manifest files
    live under $TestDrive - real manifests and real logs are never touched.

    Run:
      powershell -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester tests\ManifestGenerate.Tests.ps1 -PassThru"

.NOTES
    Pester 5 runs BeforeAll/It in their own script scopes: the lib files
    are dot-sourced and helper functions are defined INSIDE BeforeAll;
    data shared with the It blocks uses $script: scope (same pattern as
    the other test files in this plan).
#>

Describe 'ManifestGenerate' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Config.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\DotfilesApply.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestGenerate.ps1')

        # --- config helper: writes a full valid packagesync config JSON ---
        # The config lives at <ToolRoot>\config\packagesync.json so
        # Get-OSyncConfig derives toolRoot = <ToolRoot> (the parent of the
        # config file's parent) - the same layout as the real repo. repoRoot
        # is the separate OUTPUT landing dir (never the manifest location).
        function New-OTestConfigFile {
            param(
                [string]$ToolRoot,
                [string]$RepoRoot,
                # Opt-in: adds paths.bunList so the bun category is enabled
                # (bun is presence-gated on this key - the default test
                # config deliberately omits it so the skip path is testable).
                [switch]$IncludeBun
            )
            $paths = [ordered]@{
                wingetWhitelist  = 'manifests\winget-packages.txt'
                runtimeWhitelist = 'manifests\runtime-winget.txt'
                requirements     = 'manifests\requirements.txt'
                npmList          = 'manifests\npm-packages.txt'
                dotfilesSource   = 'manifests\dotfiles'
            }
            if ($IncludeBun) { $paths['bunList'] = 'manifests\bun-packages.txt' }
            $config = [ordered]@{
                schemaVersion = 1
                role          = 'A'
                repoRoot      = $RepoRoot
                stagingRoot   = (Join-Path $RepoRoot 'staging')
                httpBind      = '127.0.0.1'
                httpPort      = 8788
                verdaccioPort = 4873
                npm           = [ordered]@{ aVerdaccioPort = 4874 }
                categories    = [ordered]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true }
                paths         = $paths
                winget = [ordered]@{ scope = 'machine'; architecture = 'x64' }
                pip    = [ordered]@{
                    downloadArgs   = @('--only-binary=:all:')
                    upgradeOnApply = $true
                    allowSdist     = $false
                }
                stateDir = (Join-Path $RepoRoot 'state')
                pins = [ordered]@{
                    chezmoi = [ordered]@{
                        version = '2.72.0'
                        url     = 'https://example.invalid/chezmoi.zip'
                        sha256  = ('a' * 64)
                    }
                    appInstaller = [ordered]@{
                        vcRedistUrl    = 'https://example.invalid/vcredist'
                        vcRedistSha256 = ('e' * 64)
                    }
                    npm = [ordered]@{ verdaccioVersion = '6.10.2' }
                }
            }
            $configDir = Join-Path $ToolRoot 'config'
            New-Item -ItemType Directory -Path $configDir -Force | Out-Null
            $path = Join-Path $configDir 'packagesync.json'
            [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $config -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
            return $path
        }

        # Returns an isolated config object per It (toolRoot/repoRoot under
        # TestDrive, role A so real Write-OSyncLog writes to TestDrive logs).
        function New-OTestGeneratorConfig {
            param([switch]$IncludeBun)
            $toolRoot = Join-Path $TestDrive ('gen-tool-' + [guid]::NewGuid().ToString('N'))
            $repoRoot = Join-Path $TestDrive ('gen-repo-' + [guid]::NewGuid().ToString('N'))
            $cfgPath = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -IncludeBun:$IncludeBun
            return (Get-OSyncConfig -Path $cfgPath)
        }

        # Creates a standalone manifest file in its own TestDrive directory
        # (keeps *.bak-* counts isolated between Its) and returns its path.
        function New-OTestManifestFile {
            param([string]$FileName = 'winget-packages.txt', [string[]]$Lines = @())
            $dir = Join-Path $TestDrive ('manifest-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $path = Join-Path $dir $FileName
            Set-Content -LiteralPath $path -Value $Lines -Encoding UTF8
            return $path
        }

        function Get-OTestLogText {
            param($Config)
            $logDir = Join-Path $Config.repoRoot 'logs'
            $files = @(Get-ChildItem -LiteralPath $logDir -Filter '*.log' -ErrorAction SilentlyContinue)
            return (($files | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8 }) -join "`n")
        }

        # --- fake tool stubs (all under $TestDrive, never the real tools) ---
        # Fake winget: contract with Get-OSyncInstalledWinget - the argument
        # after '-o' is the export JSON path. The stub records that path into
        # <MarkerPath> (so tests can assert the temp file is cleaned up) and
        # writes <FixturePath> into it.
        function New-OFakeWinget {
            param(
                [string]$FixturePath,
                [string]$MarkerPath,
                [int]$ExitCode = 0
            )
            $content = @(
                '@echo off',
                'setlocal',
                'set OUT=',
                ':loop',
                'if "%~1"=="" goto run',
                'if /i "%~1"=="-o" (',
                '  set OUT=%~2',
                '  goto run',
                ')',
                'shift',
                'goto loop',
                ':run',
                'if "%OUT%"=="" exit /b 1',
                "echo(%OUT%>> `"$MarkerPath`"",
                "type `"$FixturePath`" > `"%OUT%`"",
                "exit /b $ExitCode"
            ) -join "`r`n"
            $path = Join-Path $TestDrive ("fakewinget-{0}.cmd" -f [guid]::NewGuid().ToString('N'))
            [System.IO.File]::WriteAllText($path, $content, [System.Text.Encoding]::ASCII)
            return $path
        }

        # Fake python / npm: prints <FixturePath> to stdout and exits with
        # <ExitCode> (npm ls may exit non-zero while still printing JSON).
        function New-OFakeTool {
            param(
                [string]$FixturePath,
                [int]$ExitCode = 0
            )
            $content = @(
                '@echo off',
                "type `"$FixturePath`"",
                "exit /b $ExitCode"
            ) -join "`r`n"
            $path = Join-Path $TestDrive ("faketool-{0}.cmd" -f [guid]::NewGuid().ToString('N'))
            [System.IO.File]::WriteAllText($path, $content, [System.Text.Encoding]::ASCII)
            return $path
        }
    }

    Describe 'ConvertFrom-OSyncSelectionText' {
        It 'parses all / none / single / list / range / mixed inputs' -Tag Fast {
            @(ConvertFrom-OSyncSelectionText -Text 'all' -Count 5) | Should -Be @(1, 2, 3, 4, 5)
            $none = ConvertFrom-OSyncSelectionText -Text 'none' -Count 5
            $null -ne $none | Should -BeTrue
            @($none).Count | Should -Be 0
            @(ConvertFrom-OSyncSelectionText -Text '3' -Count 5) | Should -Be @(3)
            @(ConvertFrom-OSyncSelectionText -Text '1,3,5' -Count 5) | Should -Be @(1, 3, 5)
            @(ConvertFrom-OSyncSelectionText -Text '2-4' -Count 5) | Should -Be @(2, 3, 4)
            @(ConvertFrom-OSyncSelectionText -Text '1,3,5-8' -Count 8) | Should -Be @(1, 3, 5, 6, 7, 8)
        }

        It 'is case-insensitive for all/none' -Tag Fast {
            @(ConvertFrom-OSyncSelectionText -Text 'ALL' -Count 3) | Should -Be @(1, 2, 3)
            $none = ConvertFrom-OSyncSelectionText -Text 'None' -Count 3
            $null -ne $none | Should -BeTrue
            @($none).Count | Should -Be 0
        }

        It 'returns $null for empty or whitespace input (keep current selection)' -Tag Fast {
            ($null -eq (ConvertFrom-OSyncSelectionText -Text '' -Count 5)) | Should -BeTrue
            ($null -eq (ConvertFrom-OSyncSelectionText -Text '   ' -Count 5)) | Should -BeTrue
        }

        It 'returns a REAL empty array (not $null) for none' -Tag Fast {
            $r = ConvertFrom-OSyncSelectionText -Text 'none' -Count 5
            $null -ne $r | Should -BeTrue
            @($r).Count | Should -Be 0
        }

        It 'sorts and de-duplicates the result' -Tag Fast {
            @(ConvertFrom-OSyncSelectionText -Text '3,1,3,2' -Count 5) | Should -Be @(1, 2, 3)
        }

        It 'throws on invalid tokens' -Tag Fast {
            { ConvertFrom-OSyncSelectionText -Text 'abc' -Count 5 } | Should -Throw -ExpectedMessage '*invalid selection token*'
            { ConvertFrom-OSyncSelectionText -Text '1,,2' -Count 5 } | Should -Throw -ExpectedMessage '*empty selection token*'
        }

        It 'throws on out-of-range indexes and ranges' -Tag Fast {
            { ConvertFrom-OSyncSelectionText -Text '0' -Count 5 } | Should -Throw -ExpectedMessage '*out of range*'
            { ConvertFrom-OSyncSelectionText -Text '6' -Count 5 } | Should -Throw -ExpectedMessage '*out of range*'
            { ConvertFrom-OSyncSelectionText -Text '1-6' -Count 5 } | Should -Throw -ExpectedMessage '*out of range*'
        }

        It 'throws on inverted ranges' -Tag Fast {
            { ConvertFrom-OSyncSelectionText -Text '7-3' -Count 10 } | Should -Throw -ExpectedMessage '*inverted range*'
        }

        It 'handles the Count = 0 boundary' -Tag Fast {
            $r = ConvertFrom-OSyncSelectionText -Text 'all' -Count 0
            $null -ne $r | Should -BeTrue
            @($r).Count | Should -Be 0
            $none = ConvertFrom-OSyncSelectionText -Text 'none' -Count 0
            $null -ne $none | Should -BeTrue
            @($none).Count | Should -Be 0
            { ConvertFrom-OSyncSelectionText -Text '1' -Count 0 } | Should -Throw -ExpectedMessage '*out of range*'
        }
    }

    Describe 'Resolve-OSyncWingetExePath' {
        It 'prefers the per-user App Execution Alias over the versioned WindowsApps binary' -Tag Fast {
            $alias = 'C:\Users\TestUser\AppData\Local\Microsoft\WindowsApps\winget.exe'
            $package = 'C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_1.29.380.0_x64__8wekyb3d8bbwe\winget.exe'
            $command = [pscustomobject]@{
                Source     = $alias
                Path       = $alias
                Definition = $alias
            }
            $packageItem = [pscustomobject]@{
                FullName  = $package
                Directory = [pscustomobject]@{ Name = 'Microsoft.DesktopAppInstaller_1.29.380.0_x64__8wekyb3d8bbwe' }
            }

            Mock Get-Command { $command } -ParameterFilter {
                $Name -eq 'winget' -and $CommandType -eq 'Application'
            }
            Mock Test-Path { $true } -ParameterFilter {
                $LiteralPath -eq $alias -and $PathType -eq 'Leaf'
            }
            Mock Get-Item { @($packageItem) } -ParameterFilter {
                $Path -like '*Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe*winget.exe'
            }

            Resolve-OSyncWingetExePath | Should -Be $alias
        }

        It 'falls back to the newest versioned WindowsApps binary without an alias' -Tag Fast {
            $expectedPackage = 'C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_1.29.380.0_x64__8wekyb3d8bbwe\winget.exe'
            $items = foreach ($v in @('1.28.0', '1.9.0', '1.29.380.0')) {
                [pscustomobject]@{
                    FullName  = "C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_${v}_x64__8wekyb3d8bbwe\winget.exe"
                    Directory = [pscustomobject]@{ Name = "Microsoft.DesktopAppInstaller_${v}_x64__8wekyb3d8bbwe" }
                }
            }

            Mock Get-Command { $null } -ParameterFilter {
                $Name -eq 'winget' -and $CommandType -eq 'Application'
            }
            Mock Get-Item { @($items) } -ParameterFilter {
                $Path -like '*Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe*winget.exe'
            }

            Resolve-OSyncWingetExePath | Should -Be $expectedPackage
        }

        It 'returns null when neither the alias nor a package binary exists' -Tag Fast {
            Mock Get-Command { $null } -ParameterFilter {
                $Name -eq 'winget' -and $CommandType -eq 'Application'
            }
            Mock Get-Item { @() } -ParameterFilter {
                $Path -like '*Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe*winget.exe'
            }

            Resolve-OSyncWingetExePath | Should -BeNullOrEmpty
        }
    }

    Describe 'Get-OSyncInstalledWinget' {
        BeforeAll {
            $script:WingetFixture = Join-Path $TestDrive 'winget-export.json'
            [System.IO.File]::WriteAllText($script:WingetFixture, '{"Sources":[{"Name":"winget","Packages":[{"PackageIdentifier":"7zip.7zip","Version":"26.02"},{"PackageIdentifier":"Microsoft.PowerToys"}]}]}', (New-Object System.Text.UTF8Encoding($false)))
            $script:WingetMarker = Join-Path $TestDrive 'winget-out.txt'
            $script:FakeWinget = New-OFakeWinget -FixturePath $script:WingetFixture -MarkerPath $script:WingetMarker
        }

        It 'parses Id/Version and leaves scope unknown when the list views are unreliable' -Tag Medium {
            $result = @(Get-OSyncInstalledWinget -WingetExePath $script:FakeWinget)
            $result.Count | Should -Be 2
            $result[0].Id | Should -Be '7zip.7zip'
            $result[0].Version | Should -Be '26.02'
            $result[1].Id | Should -Be 'Microsoft.PowerToys'
            $result[1].Version | Should -BeNullOrEmpty
            $result[0].Scope | Should -BeNullOrEmpty
            $result[1].Scope | Should -BeNullOrEmpty
        }

        It 'collects unambiguous user and machine scopes from two winget list views' -Tag Medium {
            $fake = Join-Path $TestDrive 'fakewinget-scopes.cmd'
            $content = @(
                '@echo off',
                'echo %*| findstr /C:"export" >nul',
                'if errorlevel 1 goto list',
                "type `"$script:WingetFixture`" > `"%~3`"",
                'exit /b 0',
                ':list',
                'echo %*| findstr /C:"--scope user" >nul',
                'if not errorlevel 1 echo 7-Zip 7zip.7zip 26.02',
                'echo %*| findstr /C:"--scope machine" >nul',
                'if not errorlevel 1 echo PowerToys Microsoft.PowerToys 1.0.0',
                'exit /b 0'
            ) -join "`r`n"
            [System.IO.File]::WriteAllText($fake, $content, [System.Text.Encoding]::ASCII)
            $result = @(Get-OSyncInstalledWinget -WingetExePath $fake)
            $result[0].Scope | Should -Be 'user'
            $result[1].Scope | Should -Be 'machine'
        }

        It 'throws when winget.exe cannot be resolved' -Tag Fast {
            Mock Resolve-OSyncWingetExePath { return $null }
            { Get-OSyncInstalledWinget } | Should -Throw -ExpectedMessage '*winget*'
        }

        It 'throws when winget export exits non-zero' -Tag Medium {
            $bad = New-OFakeWinget -FixturePath $script:WingetFixture -MarkerPath (Join-Path $TestDrive 'm2.txt') -ExitCode 2
            { Get-OSyncInstalledWinget -WingetExePath $bad } | Should -Throw -ExpectedMessage '*exit code 2*'
        }

        It 'throws when the export JSON cannot be parsed' -Tag Medium {
            $garbage = Join-Path $TestDrive 'garbage.json'
            [System.IO.File]::WriteAllText($garbage, 'not json at all', [System.Text.Encoding]::ASCII)
            $bad = New-OFakeWinget -FixturePath $garbage -MarkerPath (Join-Path $TestDrive 'm3.txt')
            { Get-OSyncInstalledWinget -WingetExePath $bad } | Should -Throw -ExpectedMessage '*parse*'
        }

        It 'removes the temporary export file in finally' -Tag Medium {
            $marker = Join-Path $TestDrive ('winget-marker-' + [guid]::NewGuid().ToString('N') + '.txt')
            $fake = New-OFakeWinget -FixturePath $script:WingetFixture -MarkerPath $marker
            $null = Get-OSyncInstalledWinget -WingetExePath $fake
            $recorded = @(Get-Content -LiteralPath $marker)
            $recorded.Count | Should -Be 1
            $recorded[0] | Should -Not -BeNullOrEmpty
            Test-Path -LiteralPath $recorded[0] | Should -BeFalse
        }
    }

    Describe 'Get-OSyncInstalledPip' {
        BeforeAll {
            $script:PipFixture = Join-Path $TestDrive 'freeze.txt'
            [System.IO.File]::WriteAllText($script:PipFixture, "six==1.17.0`r`nrequests==2.32.3`r`n-e git+https://example.invalid/x`r`npkg @ file:///C:/x`r`nbare-name`r`n", [System.Text.Encoding]::ASCII)
            $script:FakePython = New-OFakeTool -FixturePath $script:PipFixture
        }

        It 'parses name==version lines into Name/Version objects' -Tag Medium {
            $result = @(Get-OSyncInstalledPip -PythonPath $script:FakePython)
            $result.Count | Should -Be 2
            $result[0].Name | Should -Be 'six'
            $result[0].Version | Should -Be '1.17.0'
            $result[1].Name | Should -Be 'requests'
            $result[1].Version | Should -Be '2.32.3'
        }

        It 'skips non-pinned lines with a warning (never throws)' -Tag Medium {
            $w = @()
            $result = @(Get-OSyncInstalledPip -PythonPath $script:FakePython -WarningVariable w -WarningAction SilentlyContinue)
            @($w).Count | Should -Be 3
            $wText = ($w | ForEach-Object { $_.ToString() }) -join "`n"
            $wText | Should -Match 'skipping non-pinned pip freeze line'
            $wText | Should -Match ([regex]::Escape('-e git+https://example.invalid/x'))
            $wText | Should -Match ([regex]::Escape('pkg @ file:///C:/x'))
            $wText | Should -Match ([regex]::Escape('bare-name'))
            $result.Count | Should -Be 2
        }

        It 'throws when pip freeze exits non-zero' -Tag Medium {
            $bad = New-OFakeTool -FixturePath $script:PipFixture -ExitCode 1
            { Get-OSyncInstalledPip -PythonPath $bad } | Should -Throw -ExpectedMessage '*exit code 1*'
        }
    }

    Describe 'Get-OSyncInstalledNpm' {
        BeforeAll {
            $script:NpmFixture = Join-Path $TestDrive 'npm-ls.json'
            [System.IO.File]::WriteAllText($script:NpmFixture, '{"dependencies":{"is-odd":{"version":"3.0.1"},"@babel/core":{"version":"7.26.0"}}}', [System.Text.Encoding]::ASCII)
            $script:FakeNpm = New-OFakeTool -FixturePath $script:NpmFixture -ExitCode 1
        }

        It 'parses the dependencies JSON even when npm exits non-zero (stdout parseable wins)' -Tag Medium {
            $result = @(Get-OSyncInstalledNpm -NpmExe $script:FakeNpm)
            $result.Count | Should -Be 2
            $result[0].Name | Should -Be 'is-odd'
            $result[0].Version | Should -Be '3.0.1'
            $result[1].Name | Should -Be '@babel/core'
            $result[1].Version | Should -Be '7.26.0'
        }

        It 'throws when the stdout is not valid JSON' -Tag Medium {
            $garbage = Join-Path $TestDrive 'npm-garbage.json'
            [System.IO.File]::WriteAllText($garbage, 'npm ERR! something', [System.Text.Encoding]::ASCII)
            $bad = New-OFakeTool -FixturePath $garbage
            { Get-OSyncInstalledNpm -NpmExe $bad } | Should -Throw -ExpectedMessage '*JSON*'
        }
    }

    Describe 'Get-OSyncInstalledBun' {
        BeforeAll {
            # Real bun 1.4.0 output shape: a header line with the global
            # node_modules path + count, then tree-prefixed entries.
            $script:BunFixture = Join-Path $TestDrive 'bun-pm-ls.txt'
            [System.IO.File]::WriteAllText($script:BunFixture, "C:\Users\X\.bun\install\global node_modules (3)`r`n├── is-odd@3.0.1`r`n├── @babel/core@7.26.0`r`n└── unpinned-pkg`r`n", (New-Object System.Text.UTF8Encoding($false)))
            $script:FakeBun = New-OFakeTool -FixturePath $script:BunFixture
        }

        It 'parses the tree output: header line skipped, name/version split at the last @' -Tag Medium {
            $result = @(Get-OSyncInstalledBun -BunExe $script:FakeBun)
            $result.Count | Should -Be 3
            $result[0].Name | Should -Be 'is-odd'
            $result[0].Version | Should -Be '3.0.1'
            $result[1].Name | Should -Be '@babel/core'
            $result[1].Version | Should -Be '7.26.0'
            $result[2].Name | Should -Be 'unpinned-pkg'
            $result[2].Version | Should -BeNullOrEmpty
        }

        It 'parses entries even when the tree prefix is OEM-misdecoded (cp936 CJK garbage)' -Tag Medium {
            # bun always writes the tree prefix as UTF-8; under Windows
            # PowerShell 5.1 with the console OEM codepage (cp936 on zh-CN)
            # it decodes to CJK garbage, so the parser must not depend on
            # the literal box-drawing characters. The char codes below are
            # the ACTUAL misdecoding observed for '└── ' under cp936.
            $prefix = [string]([char]0x9239) + [char]0x65BA + [char]0x6522 + [char]0x9239 + [char]0x20AC + ' '
            $mojibake = Join-Path $TestDrive 'bun-pm-ls-mojibake.txt'
            [System.IO.File]::WriteAllText($mojibake, ($prefix + 'oh-my-openagent@4.19.4' + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
            $fake = New-OFakeTool -FixturePath $mojibake
            $result = @(Get-OSyncInstalledBun -BunExe $fake)
            $result.Count | Should -Be 1
            $result[0].Name | Should -Be 'oh-my-openagent'
            $result[0].Version | Should -Be '4.19.4'
        }

        It 'throws when bun pm ls -g exits non-zero' -Tag Medium {
            $bad = New-OFakeTool -FixturePath $script:BunFixture -ExitCode 1
            { Get-OSyncInstalledBun -BunExe $bad } | Should -Throw -ExpectedMessage '*exit code 1*'
        }

        It 'throws (never fails silently) when bun pm ls -g produces no output' -Tag Medium {
            $empty = Join-Path $TestDrive 'bun-empty.txt'
            [System.IO.File]::WriteAllText($empty, '', [System.Text.Encoding]::ASCII)
            $bad = New-OFakeTool -FixturePath $empty
            { Get-OSyncInstalledBun -BunExe $bad } | Should -Throw -ExpectedMessage '*no output*'
        }

        It 'parses entries emitted on stderr (2>&1 merge)' -Tag Medium {
            $errCmd = Join-Path $TestDrive ("fakebun-err-{0}.cmd" -f [guid]::NewGuid().ToString('N'))
            $content = @(
                '@echo off',
                "type `"$script:BunFixture`" 1>&2",
                'exit /b 0'
            ) -join "`r`n"
            [System.IO.File]::WriteAllText($errCmd, $content, [System.Text.Encoding]::ASCII)
            $savedEap = $ErrorActionPreference
            $ErrorActionPreference = 'Stop'
            try {
                $result = @(Get-OSyncInstalledBun -BunExe $errCmd)
            }
            finally {
                $ErrorActionPreference = $savedEap
            }
            $result.Count | Should -Be 3
            $result[0].Name | Should -Be 'is-odd'
            $result[2].Name | Should -Be 'unpinned-pkg'
        }
    }

    Describe 'Show-OSyncEntryPicker' {
        BeforeAll {
            $script:PickerEntries = @(
                [pscustomobject]@{ Key = 'a'; Display = 'A@1.0'; Preselected = $true; PinnedText = 'A@1.0' },
                [pscustomobject]@{ Key = 'b'; Display = 'B@2.0'; Preselected = $false; PinnedText = 'B@2.0' }
            )
        }

        It 'Enter keeps the preselection' -Tag Fast {
            Mock Read-Host { return '' }
            $result = @(Show-OSyncEntryPicker -Category 'winget' -Entries $script:PickerEntries)
            $result.Count | Should -Be 2
            $result[0].Selected | Should -BeTrue
            $result[1].Selected | Should -BeFalse
            $result[0].Key | Should -Be 'a'
            $result[0].PinnedText | Should -Be 'A@1.0'
        }

        It 'explicit numbers override the preselection' -Tag Fast {
            Mock Read-Host { return '2' }
            $result = @(Show-OSyncEntryPicker -Category 'winget' -Entries $script:PickerEntries)
            $result[0].Selected | Should -BeFalse
            $result[1].Selected | Should -BeTrue
        }

        It 'invalid input is warned about and re-asked until it parses' -Tag Fast {
            $script:ReadCount = 0
            Mock Read-Host {
                $script:ReadCount++
                if ($script:ReadCount -eq 1) { return 'bogus' }
                return '2'
            }
            $result = @(Show-OSyncEntryPicker -Category 'winget' -Entries $script:PickerEntries)
            $script:ReadCount | Should -Be 2
            $result[1].Selected | Should -BeTrue
        }
    }

    Describe 'New-OSyncManifestCandidates (candidate merge)' {
        It 'preselects installed entries already in the manifest; installed-only entries are not preselected' -Tag Fast {
            $existing = @([pscustomobject]@{ Key = '7zip.7zip'; Text = '7zip.7zip@24.08' })
            $entries = @(New-OSyncManifestCandidates -Category 'winget' -Existing $existing -Installed @(
                [pscustomobject]@{ Id = '7zip.7zip'; Version = '26.02' },
                [pscustomobject]@{ Id = 'Microsoft.PowerToys'; Version = '1.0.0' }
            ))
            $entries.Count | Should -Be 2
            $entries[0].Key | Should -Be '7zip.7zip'
            $entries[0].Preselected | Should -BeTrue
            $entries[0].PinnedText | Should -Be '7zip.7zip@26.02'
            $entries[1].Key | Should -Be 'microsoft.powertoys'
            $entries[1].Preselected | Should -BeFalse
            $entries[1].PinnedText | Should -Be 'Microsoft.PowerToys@1.0.0'
        }

        It 'writes the collected A-side scope into selected winget entries' -Tag Fast {
            $existing = @([pscustomobject]@{ Key = '7zip.7zip'; Text = '7zip.7zip@24.08' })
            $entries = @(New-OSyncManifestCandidates -Category 'winget' -Existing $existing -Installed @(
                [pscustomobject]@{ Id = '7zip.7zip'; Version = '26.02'; Scope = 'MACHINE' }
            ))
            $entries[0].PinnedText | Should -Be '7zip.7zip@26.02 machine'
        }

        It 'marks existing-only entries with (not installed) and keeps their original text as PinnedText' -Tag Fast {
            $existing = @([pscustomobject]@{ Key = 'foo.bar'; Text = 'Foo.Bar@1.0.0' })
            $entries = @(New-OSyncManifestCandidates -Category 'winget' -Existing $existing -Installed @(
                [pscustomobject]@{ Id = '7zip.7zip'; Version = '26.02' }
            ))
            $entries.Count | Should -Be 2
            $entries[1].Key | Should -Be 'foo.bar'
            $entries[1].Preselected | Should -BeTrue
            $entries[1].Display | Should -Be 'Foo.Bar@1.0.0 (not installed)'
            $entries[1].PinnedText | Should -Be 'Foo.Bar@1.0.0'
        }

        It 'matches keys case-insensitively (winget)' -Tag Fast {
            $existing = @([pscustomobject]@{ Key = '7zip.7zip'; Text = '7ZIP.7ZIP@24.08' })
            $entries = @(New-OSyncManifestCandidates -Category 'winget' -Existing $existing -Installed @(
                [pscustomobject]@{ Id = '7zip.7zip'; Version = '26.02' }
            ))
            $entries.Count | Should -Be 1
            $entries[0].Preselected | Should -BeTrue
            $entries[0].PinnedText | Should -Be '7zip.7zip@26.02'
        }

        It 'normalizes pip names per PEP 503 (case + runs of [-_.])' -Tag Fast {
            $existing = @([pscustomobject]@{ Key = 'my-pkg-name'; Text = 'My_Pkg.Name==1.0' })
            $entries = @(New-OSyncManifestCandidates -Category 'pip' -Existing $existing -Installed @(
                [pscustomobject]@{ Name = 'my-pkg-name'; Version = '2.0' }
            ))
            $entries.Count | Should -Be 1
            $entries[0].Key | Should -Be 'my-pkg-name'
            $entries[0].Preselected | Should -BeTrue
            $entries[0].PinnedText | Should -Be 'my-pkg-name==2.0'
        }

        It 'pins npm entries as name@Version' -Tag Fast {
            $existing = @([pscustomobject]@{ Key = 'is-odd'; Text = 'is-odd@3.0.1' })
            $entries = @(New-OSyncManifestCandidates -Category 'npm' -Existing $existing -Installed @(
                [pscustomobject]@{ Name = 'is-odd'; Version = '3.0.2' }
            ))
            $entries.Count | Should -Be 1
            $entries[0].Key | Should -Be 'is-odd'
            $entries[0].Preselected | Should -BeTrue
            $entries[0].PinnedText | Should -Be 'is-odd@3.0.2'
        }

        It 'pins bun entries as name@Version (bun list shares the npm list format)' -Tag Fast {
            $existing = @([pscustomobject]@{ Key = 'is-odd'; Text = 'is-odd@3.0.1' })
            $entries = @(New-OSyncManifestCandidates -Category 'bun' -Existing $existing -Installed @(
                [pscustomobject]@{ Name = 'is-odd'; Version = '3.0.2' }
            ))
            $entries.Count | Should -Be 1
            $entries[0].Key | Should -Be 'is-odd'
            $entries[0].Preselected | Should -BeTrue
            $entries[0].PinnedText | Should -Be 'is-odd@3.0.2'
        }
    }

    Describe 'writeback and generation orchestration' {
        It 'writes pinned entries and preserves human comments at the top' -Tag Fast {
            $path = New-OTestManifestFile -Lines @('# top comment', '7zip.7zip@24.08', '# middle comment', 'Microsoft.PowerToys')
            $selected = @(
                [pscustomobject]@{ PinnedText = '7zip.7zip@26.02' },
                [pscustomobject]@{ PinnedText = 'Microsoft.PowerToys@1.0.0' }
            )
            $result = Write-OSyncManifestGenerate -Path $path -SelectedEntries $selected -CommentLines @('# top comment', '# middle comment')
            $result.Changed | Should -BeTrue
            $lines = @(Get-Content -LiteralPath $path -Encoding UTF8)
            $lines[0] | Should -Be '# top comment'
            $lines[1] | Should -Be '# middle comment'
            $lines[2] | Should -Be ''
            $lines[3] | Should -Be '7zip.7zip@26.02'
            $lines[4] | Should -Be 'Microsoft.PowerToys@1.0.0'
        }

        It 'preserves the original text of surviving not-installed entries verbatim' -Tag Fast {
            $path = New-OTestManifestFile -Lines @('# c', 'Foo.Bar@1.0.0 # inline note')
            $selected = @(
                [pscustomobject]@{ PinnedText = '7zip.7zip@26.02' },
                [pscustomobject]@{ PinnedText = 'Foo.Bar@1.0.0 # inline note' }
            )
            $result = Write-OSyncManifestGenerate -Path $path -SelectedEntries $selected -CommentLines @('# c')
            $result.Changed | Should -BeTrue
            $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
            $text -match 'Foo\.Bar@1\.0\.0 # inline note' | Should -BeTrue
            $text -match '7zip\.7zip@26\.02' | Should -BeTrue
        }

        It 'does not write or back up when the selection is line-for-line identical' -Tag Fast {
            $path = New-OTestManifestFile -Lines @('# comment', '', '7zip.7zip@26.02')
            $selected = @([pscustomobject]@{ PinnedText = '7zip.7zip@26.02' })
            $result = Write-OSyncManifestGenerate -Path $path -SelectedEntries $selected -CommentLines @('# comment')
            $result.Changed | Should -BeFalse
            $result.BackupPath | Should -BeNullOrEmpty
            @(Get-ChildItem -LiteralPath (Split-Path -Parent $path) -Filter '*.bak-*' -ErrorAction SilentlyContinue).Count | Should -Be 0
            $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
            $text -match '7zip\.7zip@26\.02' | Should -BeTrue
        }

        It 'backs up and rewrites with UTF-8 BOM + CRLF when the content changes' -Tag Fast {
            $path = New-OTestManifestFile -Lines @('7zip.7zip@24.08')
            $selected = @([pscustomobject]@{ PinnedText = '7zip.7zip@26.02' })
            $result = Write-OSyncManifestGenerate -Path $path -SelectedEntries $selected -CommentLines @()
            $result.Changed | Should -BeTrue
            $result.BackupPath | Should -Match '\.bak-\d{8}T\d{6}Z$'
            Test-Path -LiteralPath $result.BackupPath | Should -BeTrue
            @(Get-ChildItem -LiteralPath (Split-Path -Parent $path) -Filter '*.bak-*').Count | Should -Be 1
            $bytes = [System.IO.File]::ReadAllBytes($path)
            ($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF) | Should -BeTrue
            $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
            $text -match "`r`n" | Should -BeTrue
            $text -match "(?<!`r)`n" | Should -BeFalse
            $text.Trim() | Should -Be '7zip.7zip@26.02'
        }

        It 'pins pip entries as name==version' -Tag Fast {
            $path = New-OTestManifestFile -FileName 'requirements.txt' -Lines @('six==1.16.0')
            $selected = @([pscustomobject]@{ PinnedText = 'six==1.17.0' })
            $result = Write-OSyncManifestGenerate -Path $path -SelectedEntries $selected -CommentLines @()
            $result.Changed | Should -BeTrue
            $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
            $text.Trim() | Should -Be 'six==1.17.0'
        }

        It 'pins npm entries as name@Version' -Tag Fast {
            $path = New-OTestManifestFile -FileName 'npm-packages.txt' -Lines @('lodash')
            $selected = @([pscustomobject]@{ PinnedText = 'lodash@4.17.21' })
            $result = Write-OSyncManifestGenerate -Path $path -SelectedEntries $selected -CommentLines @()
            $result.Changed | Should -BeTrue
            $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
            $text.Trim() | Should -Be 'lodash@4.17.21'
        }

        It 'pins bun entries as name@Version into bun-packages.txt' -Tag Fast {
            $path = New-OTestManifestFile -FileName 'bun-packages.txt' -Lines @('is-odd')
            $selected = @([pscustomobject]@{ PinnedText = 'is-odd@3.0.1' })
            $result = Write-OSyncManifestGenerate -Path $path -SelectedEntries $selected -CommentLines @()
            $result.Changed | Should -BeTrue
            $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
            $text.Trim() | Should -Be 'is-odd@3.0.1'
        }

        It 'skips writeback entirely when nothing is selected (manifest untouched, no backup)' -Tag Fast {
            Mock Read-Host { return 'none' }
            Mock Get-OSyncInstalledWinget { return @([pscustomobject]@{ Id = '7zip.7zip'; Version = '26.02' }) }
            $config = New-OTestGeneratorConfig
            $manifestsDir = Join-Path $config.toolRoot 'manifests'
            New-Item -ItemType Directory -Path $manifestsDir -Force | Out-Null
            $listPath = Join-Path $manifestsDir 'winget-packages.txt'
            Set-Content -LiteralPath $listPath -Value @('7zip.7zip@24.08') -Encoding UTF8

            $result = Invoke-OSyncManifestGenerate -Config $config -Category @('winget')
            $result['winget'].Selected | Should -Be 0
            $result['winget'].Changed | Should -BeFalse
            $text = [System.IO.File]::ReadAllText($listPath, [System.Text.Encoding]::UTF8)
            $text -match '7zip\.7zip@24\.08' | Should -BeTrue
            @(Get-ChildItem -LiteralPath $manifestsDir -Filter '*.bak-*' -ErrorAction SilentlyContinue).Count | Should -Be 0
            Get-OTestLogText -Config $config | Should -Match '未选中任何条目'
        }

        It 'creates the manifest on first generation (missing file = empty existing manifest)' -Tag Fast {
            Mock Read-Host { return 'all' }
            Mock Get-OSyncInstalledWinget {
                return @(
                    [pscustomobject]@{ Id = '7zip.7zip'; Version = '26.02' },
                    [pscustomobject]@{ Id = 'Microsoft.PowerToys'; Version = $null }
                )
            }
            $config = New-OTestGeneratorConfig
            $manifestsDir = Join-Path $config.toolRoot 'manifests'
            New-Item -ItemType Directory -Path $manifestsDir -Force | Out-Null
            $listPath = Join-Path $manifestsDir 'winget-packages.txt'

            $result = Invoke-OSyncManifestGenerate -Config $config -Category @('winget')
            $result['winget'].Changed | Should -BeTrue
            $result['winget'].BackupPath | Should -BeNullOrEmpty
            $text = [System.IO.File]::ReadAllText($listPath, [System.Text.Encoding]::UTF8)
            $text.Trim() | Should -Be "7zip.7zip@26.02`r`nMicrosoft.PowerToys"
            @(Get-ChildItem -LiteralPath $manifestsDir -Filter '*.bak-*' -ErrorAction SilentlyContinue).Count | Should -Be 0
        }

        It 'skips the bun category (Info log, no error, no file) when the config has no paths.bunList' -Tag Fast {
            $config = New-OTestGeneratorConfig
            $result = Invoke-OSyncManifestGenerate -Config $config -Category @('bun')
            $result['bun'].Selected | Should -Be 0
            $result['bun'].Changed | Should -BeFalse
            Get-OTestLogText -Config $config | Should -Match "no 'paths\.bunList'"
            $bunFile = Join-Path $config.toolRoot 'manifests\bun-packages.txt'
            Test-Path -LiteralPath $bunFile | Should -BeFalse
        }

        It 'expands selected directories and adds only selected files' -Tag Fast {
            # Real unmanaged listing, managed-path query, directory expansion
            # and chezmoi add batching run against a TestDrive destination
            # tree; only the external chezmoi process boundary and the
            # interactive picker are mocked.
            $source = Join-Path $TestDrive ('dotfiles-source-' + [guid]::NewGuid().ToString('N'))
            $destination = Join-Path $TestDrive ('dotfiles-dest-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $destination '.config\nested') -Force | Out-Null
            New-Item -ItemType Directory -Path $source -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $destination '.config\one.txt') -Value 'one' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $destination '.config\two.txt') -Value 'two' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $destination '.config\nested\managed.txt') -Value 'managed' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $destination '.gitconfig') -Value 'git' -Encoding UTF8

            $script:ChezmoiCalls = @()
            Mock Invoke-OSyncChezmoiTextCommand {
                param($ChezmoiExe, $Arguments, $TimeoutMs)
                $script:ChezmoiCalls += ,@($Arguments)
                if ($Arguments -contains 'unmanaged') {
                    return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Stdout = ".config`n.gitconfig"; Stderr = '' }
                }
                if ($Arguments -contains 'managed') {
                    return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Stdout = ".config\nested\managed.txt"; Stderr = '' }
                }
                return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Stdout = 'added selected files'; Stderr = '' }
            }
            Mock Show-OSyncEntryPicker {
                param($Category, $Entries, $Expanded)
                $isExpanded = [bool]$Expanded
                return @($Entries | ForEach-Object {
                    [pscustomobject]@{
                        Key         = $_.Key
                        Display     = $_.Display
                        Preselected = $_.Preselected
                        PinnedText  = $_.PinnedText
                        IsDirectory = $_.IsDirectory
                        Selected    = if ($isExpanded) { $_.Display -eq '.config\one.txt' } else { $_.Display -in @('.config', '.gitconfig') }
                    }
                })
            }

            $top = @(Get-OSyncUnmanagedDotfiles -ChezmoiExe 'fake-chezmoi.exe' -SourceDir $source -DestinationDir $destination)
            $top.Count | Should -Be 2
            $pickedTop = @(Show-OSyncEntryPicker -Category 'dotfiles' -Entries $top)
            $selectedTopLevel = @($pickedTop | Where-Object { $_.Selected })
            $selectedFiles = @($selectedTopLevel | Where-Object { -not [bool]$_.IsDirectory })
            $selectedDirectories = @($selectedTopLevel | Where-Object { [bool]$_.IsDirectory })

            $managedPaths = Get-OSyncManagedDotfilePaths -ChezmoiExe 'fake-chezmoi.exe' -SourceDir $source -DestinationDir $destination
            $expandedCandidates = @(Expand-OSyncUnmanagedDotfileDirectories -Entries $selectedDirectories -DestinationDir $destination -ManagedPaths $managedPaths)
            @($expandedCandidates | ForEach-Object Display) | Should -Contain '.config\one.txt'
            @($expandedCandidates | ForEach-Object Display) | Should -Contain '.config\two.txt'
            @($expandedCandidates | Where-Object { $_.Display -eq '.config\nested\managed.txt' }).Count | Should -Be 0

            $expandedPicked = @(Show-OSyncEntryPicker -Category 'dotfiles' -Entries $expandedCandidates -Expanded)
            $selectedFiles += @($expandedPicked | Where-Object { $_.Selected })
            $targetPaths = @($selectedFiles | ForEach-Object { [string]$_.PinnedText })
            Add-OSyncDotfilesWithChezmoi -ChezmoiExe 'fake-chezmoi.exe' -SourceDir $source -DestinationDir $destination -TargetPaths $targetPaths | Out-Null

            $addCall = @($script:ChezmoiCalls | Where-Object { $_ -contains 'add' })[0]
            $addCall | Should -Not -BeNullOrEmpty
            $addCall | Should -Contain (Join-Path $destination '.config\one.txt')
            $addCall | Should -Contain (Join-Path $destination '.gitconfig')
            $addCall | Should -Not -Contain (Join-Path $destination '.config\two.txt')
            $addCall | Should -Not -Contain (Join-Path $destination '.config\nested\managed.txt')
            $addCall | Should -Not -Contain (Join-Path $destination '.config')
            $addedTargets = @($addCall | Where-Object { $_ -like "$destination\*" })
            $addedTargets.Count | Should -Be 2
        }

        It 'batches long chezmoi add command lines' -Tag Fast {
            $script:ChezmoiCalls = @()
            Mock Invoke-OSyncChezmoiTextCommand {
                param($ChezmoiExe, $Arguments, $TimeoutMs)
                $script:ChezmoiCalls += ,@($Arguments)
                return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Stdout = ''; Stderr = '' }
            }

            $targetPaths = @(1..500 | ForEach-Object {
                ".config\long-folder\file-$($_)-$([string]('x' * 40)).json"
            })
            $result = Add-OSyncDotfilesWithChezmoi -ChezmoiExe 'fake-chezmoi.exe' -SourceDir (Join-Path $TestDrive 'source') -DestinationDir (Join-Path $TestDrive 'destination') -TargetPaths $targetPaths

            $result.BatchCount | Should -BeGreaterThan 1
            $script:ChezmoiCalls.Count | Should -Be $result.BatchCount
            @($script:ChezmoiCalls | ForEach-Object { (ConvertTo-OSyncQuotedArgs -ArgList $_).Length } | Where-Object { $_ -gt 24000 }).Count | Should -Be 0
        }

        It 'recursively expands files and skips managed paths' -Tag Fast {
            $destination = Join-Path $TestDrive 'dotfiles-destination'
            New-Item -ItemType Directory -Path (Join-Path $destination '.config\nested') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $destination '.config\one.txt') -Value 'one' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $destination '.config\nested\two.txt') -Value 'two' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $destination '.config\nested\managed.txt') -Value 'managed' -Encoding UTF8
            $entries = @([pscustomobject]@{ Display = '.config'; IsDirectory = $true })
            $managed = @{ '.config\nested\managed.txt' = $true }

            $expanded = @(Expand-OSyncUnmanagedDotfileDirectories -Entries $entries -DestinationDir $destination -ManagedPaths $managed)

            @($expanded | ForEach-Object Display) | Should -Contain '.config\one.txt'
            @($expanded | ForEach-Object Display) | Should -Contain '.config\nested\two.txt'
            @($expanded | Where-Object { $_.IsDirectory }).Count | Should -Be 0
            @($expanded | Where-Object { $_.Display -eq '.config\nested\managed.txt' }).Count | Should -Be 0
        }

        It 'requests files, directories and symlinks from chezmoi for top-level candidates' -Tag Fast {
            $destination = Join-Path $TestDrive 'unmanaged-destination'
            New-Item -ItemType Directory -Path (Join-Path $destination '.config') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $destination '.config\one.txt') -Value 'one' -Encoding UTF8
            $script:ChezmoiCalls = @()

            Mock Invoke-OSyncChezmoiTextCommand {
                param($ChezmoiExe, $Arguments, $TimeoutMs)
                $script:ChezmoiCalls += ,@($Arguments)
                if ($Arguments -contains 'unmanaged') {
                    return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Stdout = '.config'; Stderr = '' }
                }
                return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Stdout = ''; Stderr = '' }
            }

            $result = @(Get-OSyncUnmanagedDotfiles -ChezmoiExe 'fake-chezmoi.exe' -SourceDir (Join-Path $TestDrive 'unmanaged-source') -DestinationDir $destination)

            $result.Count | Should -Be 1
            $result[0].IsDirectory | Should -BeTrue
            $unmanagedCall = @($script:ChezmoiCalls | Where-Object { $_ -contains 'unmanaged' })[0]
            $unmanagedCall | Should -Contain '--include'
            $unmanagedCall | Should -Contain 'files,dirs,symlinks'
        }

        It 'rejects a dotfiles source state that equals the chezmoi destination' -Tag Fast {
            $config = New-OTestGeneratorConfig
            $config.paths.dotfilesSource = [Environment]::GetFolderPath('UserProfile')

            { Invoke-OSyncManifestGenerateDotfiles -Config $config } | Should -Throw '*equals the chezmoi destination*'
        }

        It 'includes dotfiles in the default category filter' -Tag Fast {
            $config = New-OTestGeneratorConfig
            Mock Invoke-OSyncManifestGenerateCategory {
                return @{ Selected = 0; Changed = $false; BackupPath = $null }
            }
            Mock Invoke-OSyncManifestGenerateDotfiles {
                return @{ Selected = 0; Changed = $false; BackupPath = $null }
            }

            $result = Invoke-OSyncManifestGenerate -Config $config

            $result.ContainsKey('winget') | Should -BeTrue
            $result.ContainsKey('pip') | Should -BeTrue
            $result.ContainsKey('npm') | Should -BeTrue
            $result.ContainsKey('dotfiles') | Should -BeTrue
        }

        It 'isolates a failing category and continues with the others' -Tag Fast {
            $config = New-OTestGeneratorConfig
            $manifestsDir = Join-Path $config.toolRoot 'manifests'
            New-Item -ItemType Directory -Path $manifestsDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $manifestsDir 'requirements.txt') -Value @('six==1.16.0') -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $manifestsDir 'npm-packages.txt') -Value @('is-odd@3.0.1') -Encoding UTF8
            Mock Read-Host { return 'all' }
            Mock Get-OSyncInstalledWinget { throw 'winget boom' }
            Mock Get-OSyncInstalledPip { return @([pscustomobject]@{ Name = 'six'; Version = '1.17.0' }) }
            Mock Get-OSyncInstalledNpm { return @([pscustomobject]@{ Name = 'is-odd'; Version = '3.0.2' }) }

            $result = Invoke-OSyncManifestGenerate -Config $config -Category @('winget', 'pip', 'npm')
            $result['winget'].Selected | Should -Be 0
            $result['pip'].Selected | Should -Be 1
            $result['npm'].Selected | Should -Be 1
            Get-OTestLogText -Config $config | Should -Match 'winget boom'
            $pipText = [System.IO.File]::ReadAllText((Join-Path $manifestsDir 'requirements.txt'), [System.Text.Encoding]::UTF8)
            $pipText.Trim() | Should -Be 'six==1.17.0'
            $npmText = [System.IO.File]::ReadAllText((Join-Path $manifestsDir 'npm-packages.txt'), [System.Text.Encoding]::UTF8)
            $npmText.Trim() | Should -Be 'is-odd@3.0.2'
        }
    }
}
