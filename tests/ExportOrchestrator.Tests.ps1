#Requires -Version 5.1
<#
.SYNOPSIS
    Pester 5 unit tests for src\lib\ExportOrchestrator.ps1 - the A-side
    export orchestration (Invoke-OSyncExport, the core of
    src\Export-OfflineRepo.ps1).

.DESCRIPTION
    Every category export (Export-OSyncWinget/Pip/Npm/Dotfiles/Runtime) is
    MOCKED - no network, no winget, no python. The contract functions
    (New-OSyncFilesManifest / Publish-OSyncIndex / Test-OSyncRepoIntegrity /
    Invoke-OSyncRobocopy) run for real on $TestDrive directories, so the
    tests verify the REAL orchestration semantics: call order, failure
    isolation, the integrity gate, and the publish order (index.json is the
    last file written/copied).

    Run:
      powershell -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester tests\ExportOrchestrator.Tests.ps1 -PassThru"
      pwsh      -NoProfile -Command "Invoke-Pester tests\ExportOrchestrator.Tests.ps1 -PassThru"

.NOTES
    Pester 5 runs BeforeAll/It in their own script scopes: the lib files are
    dot-sourced and helper functions are defined INSIDE BeforeAll; data
    shared with the It blocks uses $script: scope (same pattern as the other
    test files in this plan). The export mocks receive the real call
    arguments (param(...) in the mock body) and create one small file in
    their category dir, so the real manifest/index/integrity pipeline has
    real content to work on.
#>

Describe 'ExportOrchestrator' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Config.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestParse.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Winget.Common.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\WingetExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\NpmExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\DotfilesExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RuntimeExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RepoContract.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ExportOrchestrator.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestRefresh.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ManifestGenerate.ps1')
        $script:RefreshImplementation = ${function:Invoke-OSyncManifestRefresh}

        # --- config helper: writes a full valid packagesync config JSON ---
        # The config lives at <ToolRoot>\config\packagesync.json so
        # Get-OSyncConfig derives toolRoot = <ToolRoot> (the parent of the
        # config file's parent) - the same layout as the real repo. repoRoot
        # is the separate OUTPUT landing dir (never the manifest location).
        function New-OTestConfigFile {
            param(
                [string]$ToolRoot,
                [string]$RepoRoot,
                [string]$StagingRoot,
                [string]$Role = 'A',
                [hashtable]$Categories = @{ winget = $true; pip = $true; npm = $true; dotfiles = $true }
            )
            $config = [ordered]@{
                schemaVersion = 1
                role          = $Role
                repoRoot      = $RepoRoot
                stagingRoot   = $StagingRoot
                httpBind      = '127.0.0.1'
                httpPort      = 8788
                verdaccioPort = 4873
                npm           = [ordered]@{ aVerdaccioPort = 4874 }
                categories    = [ordered]@{
                    winget   = [bool]$Categories.winget
                    pip      = [bool]$Categories.pip
                    npm      = [bool]$Categories.npm
                    dotfiles = [bool]$Categories.dotfiles
                }
                paths = [ordered]@{
                    wingetWhitelist  = 'manifests\winget-packages.txt'
                    runtimeWhitelist = 'manifests\runtime-winget.txt'
                    requirements     = 'manifests\requirements.txt'
                    npmList          = 'manifests\npm-packages.txt'
                    dotfilesSource   = 'manifests\dotfiles'
                }
                winget = [ordered]@{ scope = 'machine'; architecture = 'x64' }
                pip    = [ordered]@{
                    downloadArgs    = @('--only-binary=:all:', '--platform', 'win_amd64', '--python-version', '3.12', '--implementation', 'cp', '--abi', 'cp312')
                    upgradeOnApply  = $true
                    allowSdist      = $false
                }
                stateDir = Join-Path $RepoRoot 'state'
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

        # --- repo helper: manifests under <ToolRoot>\manifests (paths.* are tool-root-relative) ---
        function New-OTestRepo {
            param([string]$ToolRoot)
            New-Item -ItemType Directory -Path (Join-Path $ToolRoot 'manifests\dotfiles') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $ToolRoot 'manifests\winget-packages.txt') -Value @('# test', '7zip.7zip@26.02') -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $ToolRoot 'manifests\runtime-winget.txt') -Value @('Python.Python.3.12@3.12.10', 'OpenJS.NodeJS.LTS@24.19.0') -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $ToolRoot 'manifests\requirements.txt') -Value 'six==1.17.0' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $ToolRoot 'manifests\npm-packages.txt') -Value 'is-odd@3.0.1' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $ToolRoot 'manifests\dotfiles\dot_bashrc') -Value 'export FOO=bar' -Encoding UTF8
        }

        # --- landing-zone helper: seeds <RepoRoot> with the payloads a
        # previous full export would have published (runtime\ plus the
        # runtime winget entries under winget\<Id>\; the runtime whitelist
        # written by New-OTestRepo is Python.Python.3.12 + OpenJS.NodeJS.LTS) ---
        function New-OTestPublishedRuntime {
            param([string]$RepoRoot)
            New-Item -ItemType Directory -Path (Join-Path $RepoRoot 'runtime\tool') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $RepoRoot 'runtime\runtime-winget.txt') -Value 'Python.Python.3.12@3.12.10' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $RepoRoot 'runtime\tool\README.md') -Value 'tool snapshot' -Encoding UTF8
            New-Item -ItemType Directory -Path (Join-Path $RepoRoot 'winget\Python.Python.3.12') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $RepoRoot 'winget\Python.Python.3.12\python.yaml') -Value 'PackageVersion: 3.12.10' -Encoding UTF8
            New-Item -ItemType Directory -Path (Join-Path $RepoRoot 'winget\OpenJS.NodeJS.LTS') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $RepoRoot 'winget\OpenJS.NodeJS.LTS\node.yaml') -Value 'PackageVersion: 24.19.0' -Encoding UTF8
        }

        $script:OkReport = [pscustomobject]@{ category = 'x'; ok = @(); failed = @() }
    }

    BeforeEach {
        Mock Invoke-OSyncManifestRefresh { }
        $script:CallLog = @()
        $script:FailCategory = $null

        # Each export mock records the call order, optionally throws (failure
        # isolation tests), and creates one small file in its category dir so
        # the real manifest/index/integrity pipeline has real content.
        Mock Export-OSyncWinget {
            param($ParsedList, $StagingDir, $Config)
            $script:CallLog += 'winget'
            if ($script:FailCategory -eq 'winget') { throw 'mock winget failure' }
            $dir = Join-Path $StagingDir 'winget'
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $dir 'packages.txt') -Value '7zip.7zip' -Encoding UTF8
            return $script:OkReport
        }
        Mock Export-OSyncPip {
            param($Config, $StagingDir)
            $script:CallLog += 'pip'
            if ($script:FailCategory -eq 'pip') { throw 'mock pip failure' }
            $dir = Join-Path $StagingDir 'pip'
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $dir 'requirements.txt') -Value 'six==1.17.0' -Encoding UTF8
            return $script:OkReport
        }
        Mock Export-OSyncNpm {
            param($Config, $StagingDir, $ConfigPath)
            $script:CallLog += 'npm'
            if ($script:FailCategory -eq 'npm') { throw 'mock npm failure' }
            $dir = Join-Path $StagingDir 'npm'
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $dir 'packages.txt') -Value 'is-odd@3.0.1' -Encoding UTF8
            return $script:OkReport
        }
        Mock Export-OSyncDotfiles {
            param($Config, $StagingDir)
            $script:CallLog += 'dotfiles'
            if ($script:FailCategory -eq 'dotfiles') { throw 'mock dotfiles failure' }
            $dir = Join-Path $StagingDir 'dotfiles'
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $dir 'chezmoi.toml') -Value '[data]' -Encoding UTF8
            return $script:OkReport
        }
        Mock Export-OSyncRuntime {
            param($Config, $StagingDir)
            $script:CallLog += 'runtime'
            if ($script:FailCategory -eq 'runtime') { throw 'mock runtime failure' }
            $dir = Join-Path $StagingDir 'runtime'
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $dir 'runtime-winget.txt') -Value 'Python.Python.3.12@3.12.10' -Encoding UTF8
            return $script:OkReport
        }

        # Pre-flight resolvers: fake success by default (per-test overrides below).
        Mock Resolve-OSyncPython { return 'C:\fake\python.exe' }
        Mock Resolve-OSyncWingetExePath { return 'C:\fake\winget.exe' }
        Mock Get-Command { [pscustomobject]@{ Name = $Name; Source = "C:\fake\$Name" } } -ParameterFilter { $Name -in @('node', 'npm') }
    }

    Context 'automatic manifest refresh before export' {
        It 'refreshes all inputs before any exporter and consumes new pins (Quiet=<Silent>)' -Tag 'Fast' -ForEach @(@{ Silent = $false }, @{ Silent = $true }) {
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-OTestRepo -ToolRoot $root
            $cfg = New-OTestConfigFile -ToolRoot $root -RepoRoot (Join-Path $root 'out') -StagingRoot (Join-Path $root 'staging')
            Mock Get-OSyncInstalledWinget {
                @([pscustomobject]@{ Id = '7zip.7zip'; Version = '26.03' }, [pscustomobject]@{ Id = 'Python.Python.3.12'; Version = '3.12.11' })
            }
            Mock Get-OSyncInstalledPip { @([pscustomobject]@{ Name = 'six'; Version = '1.18.0' }) }
            Mock Get-OSyncInstalledNpm { @([pscustomobject]@{ Name = 'is-odd'; Version = '3.0.2' }) }
            Mock Get-OSyncLatestWingetVersion { return '24.19.1' }
            Mock Invoke-OSyncManifestRefresh {
                param($Config, $Category)
                $script:CallLog += "refresh-$Category"
                & $script:RefreshImplementation -Config $Config -Category $Category
            }
            $report = Invoke-OSyncExport -ConfigPath $cfg -Quiet:$Silent
            $report.success | Should -BeTrue
            $expectedCalls = @('refresh-winget', 'refresh-pip', 'refresh-npm', 'refresh-runtime', 'winget', 'pip', 'npm', 'dotfiles', 'runtime')
            $script:CallLog.Count | Should -Be $expectedCalls.Count
            @($script:CallLog | Sort-Object) | Should -Be @($expectedCalls | Sort-Object)
            $lastRefreshIdx = -1
            $firstExportIdx = $script:CallLog.Count
            for ($i = 0; $i -lt $script:CallLog.Count; $i++) {
                if ($script:CallLog[$i] -like 'refresh-*') { $lastRefreshIdx = $i }
                elseif ($firstExportIdx -eq $script:CallLog.Count) { $firstExportIdx = $i }
            }
            $lastRefreshIdx | Should -BeGreaterOrEqual 0
            $lastRefreshIdx | Should -BeLessThan $firstExportIdx
            Should -Invoke Export-OSyncWinget -Times 1 -Exactly -ParameterFilter { $ParsedList[0].Version -eq '26.03' }
            (Get-Content (Join-Path $root 'manifests\requirements.txt') -Raw) | Should -Match 'six==1.18.0'
            (Get-Content (Join-Path $root 'manifests\npm-packages.txt') -Raw) | Should -Match 'is-odd@3.0.2'
            (Get-Content (Join-Path $root 'manifests\runtime-winget.txt') -Raw) | Should -Match 'Python.Python.3.12@3.12.11'
        }

        It 'isolates a <FailedKind> refresh failure and prevents publishing stale inputs' -Tag 'Fast' -ForEach @(@{ FailedKind = 'pip' }, @{ FailedKind = 'runtime' }) {
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-OTestRepo -ToolRoot $root
            $cfg = New-OTestConfigFile -ToolRoot $root -RepoRoot (Join-Path $root 'out') -StagingRoot (Join-Path $root 'staging')
            $script:RefreshFailure = $FailedKind
            Mock Invoke-OSyncManifestRefresh {
                param($Config, $Category)
                if ($Category -eq $script:RefreshFailure) { throw 'cannot collect installed versions' }
            }
            $report = Invoke-OSyncExport -ConfigPath $cfg -Quiet
            $report.success | Should -BeFalse
            $report.published | Should -BeFalse
            $report.categories[$FailedKind].error | Should -Match 'manifest refresh failed'
            $report.failedCategories | Should -Contain $FailedKind
            $script:CallLog | Should -Not -Contain $FailedKind
            $script:CallLog | Should -Contain 'npm'
            Test-Path (Join-Path $root 'out\index.json') | Should -BeFalse
        }

        It 'refreshes only the selected categories and leaves reused runtime unchanged' -Tag 'Medium' {
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-OTestRepo -ToolRoot $root
            $out = Join-Path $root 'out'
            New-OTestPublishedRuntime -RepoRoot $out
            $cfg = New-OTestConfigFile -ToolRoot $root -RepoRoot $out -StagingRoot (Join-Path $root 'staging')
            $report = Invoke-OSyncExport -ConfigPath $cfg -Category pip -SkipRuntime -Quiet
            $report.success | Should -BeTrue
            Should -Invoke Invoke-OSyncManifestRefresh -Times 1 -Exactly
            Should -Invoke Invoke-OSyncManifestRefresh -Times 1 -Exactly -ParameterFilter { $Category -eq 'pip' }
        }
    }
    Context 'happy path - full export -> integrity -> publish' {
        It 'exports all enabled categories, publishes, and writes formal index.json last' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo'
            $stagingRoot = Join-Path $TestDrive 'staging'
            $toolRoot = Join-Path $TestDrive 'tool'
            New-OTestRepo -ToolRoot $toolRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot

            $script:WriteRcPaths = @()
            $script:RealWriteRcTextFile = ${function:Write-RcTextFile}
            Mock Write-RcTextFile {
                param($Path, $Text)
                & $script:RealWriteRcTextFile -Path $Path -Text $Text
                $script:WriteRcPaths += $Path
            }

            $report = Invoke-OSyncExport -ConfigPath $cfg -Category 'winget,pip,npm,dotfiles'

            # single report object - no leaked Write-OSyncLog paths
            $report -is [System.Array] | Should -Be $false
            @($report).Count | Should -Be 1
            $report.GetType().Name | Should -Be 'PSCustomObject'

            # exported set is complete (sibling export order is not pinned)
            @($script:CallLog | Sort-Object) | Should -Be @(@('winget', 'pip', 'npm', 'dotfiles', 'runtime') | Sort-Object)
            $script:CallLog.Count | Should -Be 5

            # staging: generation dir named like the index exportedAtUtc
            $report.success | Should -Be $true
            $report.published | Should -Be $true
            $report.failedCategories.Count | Should -Be 0
            $report.stagingDir | Should -Match '\\\d{8}T\d{6}Z$'
            (Split-Path -Leaf $report.stagingDir) | Should -Match '^\d{8}T\d{6}Z$'

            # every category dir manifested; index.json exists in staging root
            foreach ($cat in @('winget', 'pip', 'npm', 'dotfiles', 'runtime')) {
                Test-Path -LiteralPath (Join-Path $report.stagingDir "$cat\files.json") | Should -Be $true
            }
            Test-Path -LiteralPath (Join-Path $report.stagingDir 'index.json') | Should -Be $true
            Test-Path -LiteralPath (Join-Path $report.stagingDir 'export-report.json') | Should -Be $true

            # publish: all category dirs + index.json in repoRoot
            foreach ($cat in @('winget', 'pip', 'npm', 'dotfiles', 'runtime')) {
                Test-Path -LiteralPath (Join-Path $repoRoot "$cat\files.json") | Should -Be $true
            }
            Test-Path -LiteralPath (Join-Path $repoRoot 'index.json') | Should -Be $true

            # write-event order via Write-RcTextFile: staging index.json after
            # every staging files.json, and formal repo index.json is the last
            # Write-RcTextFile target of the run (publish writes payloads via
            # Copy-Item and index.json via Write-RcTextFile last).
            $stagingIndex = Join-Path $report.stagingDir 'index.json'
            $stagingIndexPos = [System.Array]::LastIndexOf($script:WriteRcPaths, $stagingIndex)
            $stagingIndexPos | Should -BeGreaterOrEqual 0
            foreach ($cat in @('winget', 'pip', 'npm', 'dotfiles', 'runtime')) {
                $stagingFilesJson = Join-Path $report.stagingDir "$cat\files.json"
                $filesPos = [System.Array]::IndexOf($script:WriteRcPaths, $stagingFilesJson)
                $filesPos | Should -BeGreaterOrEqual 0
                $filesPos | Should -BeLessThan $stagingIndexPos
            }
            $repoIndex = Join-Path $repoRoot 'index.json'
            $script:WriteRcPaths[$script:WriteRcPaths.Count - 1] | Should -Be $repoIndex
            [System.Array]::LastIndexOf($script:WriteRcPaths, $repoIndex) | Should -BeGreaterThan $stagingIndexPos

            # integrity reported OK
            $report.integrity.overall | Should -Be 'OK'
        }

        It 'keeps only the newest 3 staging generations and never touches .verdaccio-a' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo2'
            $stagingRoot = Join-Path $TestDrive 'staging2'
            $toolRoot = Join-Path $TestDrive 'tool2'
            New-OTestRepo -ToolRoot $toolRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot

            # 5 pre-existing generations + the A-side-only tool dir
            foreach ($i in 1..5) {
                New-Item -ItemType Directory -Path (Join-Path $stagingRoot ("20260903T0{0}0000Z" -f $i)) -Force | Out-Null
            }
            New-Item -ItemType Directory -Path (Join-Path $stagingRoot '.verdaccio-a') -Force | Out-Null

            $report = Invoke-OSyncExport -ConfigPath $cfg -Category 'winget,pip,npm,dotfiles'

            $report.success | Should -Be $true
            # the 3 oldest generations were removed (descending iteration)
            $report.cleanup.removed.Count | Should -Be 3
            foreach ($old in @('20260903T010000Z', '20260903T020000Z', '20260903T030000Z')) {
                $report.cleanup.removed | Should -Contain $old
            }
            $report.cleanup.kept.Count | Should -Be 3
            $report.cleanup.kept | Should -Contain (Split-Path -Leaf $report.stagingDir)

            $remaining = @(Get-ChildItem -LiteralPath $stagingRoot -Directory | Where-Object { $_.Name -match '^\d{8}T\d{6}Z$' })
            $remaining.Count | Should -Be 3
            Test-Path -LiteralPath (Join-Path $stagingRoot '.verdaccio-a') | Should -Be $true
        }
    }

    Context 'failure isolation and gates' {
        It 'a failing category does not block the others, and publish is aborted' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo3'
            $stagingRoot = Join-Path $TestDrive 'staging3'
            $toolRoot = Join-Path $TestDrive 'tool3'
            New-OTestRepo -ToolRoot $toolRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot
            $script:FailCategory = 'pip'

            $report = Invoke-OSyncExport -ConfigPath $cfg -Category 'winget,pip,npm,dotfiles'

            # all other categories still ran
            $script:CallLog | Should -Contain 'winget'
            $script:CallLog | Should -Contain 'npm'
            $script:CallLog | Should -Contain 'dotfiles'
            $script:CallLog | Should -Contain 'runtime'

            # pip recorded as failed
            $report.categories.pip.status | Should -Be 'failed'
            $report.categories.pip.error | Should -BeLike '*mock pip failure*'
            $report.failedCategories | Should -Be @('pip')

            # publish aborted: nothing landed in repoRoot
            $report.published | Should -Be $false
            $report.success | Should -Be $false
            Test-Path -LiteralPath (Join-Path $repoRoot 'index.json') | Should -Be $false
            Test-Path -LiteralPath (Join-Path $repoRoot 'winget') | Should -Be $false
        }

        It 'integrity gate: an Incomplete staging repo aborts the publish' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo4'
            $stagingRoot = Join-Path $TestDrive 'staging4'
            $toolRoot = Join-Path $TestDrive 'tool4'
            New-OTestRepo -ToolRoot $toolRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot

            # Remove a manifested payload after Publish-OSyncIndex wrote
            # index.json so the REAL Test-OSyncRepoIntegrity finds it missing.
            $script:RealPublishIndex = ${function:Publish-OSyncIndex}
            Mock Publish-OSyncIndex {
                param($StagingDir)
                $idx = & $script:RealPublishIndex -StagingDir $StagingDir
                Remove-Item -LiteralPath (Join-Path $StagingDir 'winget\packages.txt') -Force
                return $idx
            }

            $report = Invoke-OSyncExport -ConfigPath $cfg -Category 'winget,pip,npm,dotfiles'

            $report.integrity.overall | Should -Be 'Incomplete'
            $report.integrity.categories.winget.Status | Should -Be 'Incomplete'
            $report.failedCategories.Count | Should -Be 0
            $report.published | Should -Be $false
            $report.success | Should -Be $false
            Test-Path -LiteralPath (Join-Path $repoRoot 'index.json') | Should -Be $false
            Test-Path -LiteralPath (Join-Path $repoRoot 'winget') | Should -Be $false
        }
    }

    Context 'category selection' {
        It 'disabled categories are not exported and get no index key' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo5'
            $stagingRoot = Join-Path $TestDrive 'staging5'
            $toolRoot = Join-Path $TestDrive 'tool5'
            New-OTestRepo -ToolRoot $toolRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot -Categories @{ winget = $true; pip = $true; npm = $false; dotfiles = $true }

            $report = Invoke-OSyncExport -ConfigPath $cfg -Category 'winget,pip,npm,dotfiles'

            $report.success | Should -Be $true
            @($script:CallLog | Sort-Object) | Should -Be @(@('winget', 'pip', 'dotfiles', 'runtime') | Sort-Object)
            $script:CallLog.Count | Should -Be 4
            $script:CallLog | Should -Not -Contain 'npm'

            # index.json in repoRoot has no npm key
            $index = Get-Content -LiteralPath (Join-Path $repoRoot 'index.json') -Raw | ConvertFrom-Json
            $index.categories.PSObject.Properties.Name | Should -Not -Contain 'npm'
            $index.categories.PSObject.Properties.Name | Should -Contain 'winget'
            $index.categories.PSObject.Properties.Name | Should -Contain 'pip'
            $index.categories.PSObject.Properties.Name | Should -Contain 'dotfiles'
            $index.categories.PSObject.Properties.Name | Should -Contain 'runtime'
            Test-Path -LiteralPath (Join-Path $repoRoot 'npm') | Should -Be $false
        }

        It '-Category filters which categories run (runtime still runs)' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo6'
            $stagingRoot = Join-Path $TestDrive 'staging6'
            $toolRoot = Join-Path $TestDrive 'tool6'
            New-OTestRepo -ToolRoot $toolRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot

            $report = Invoke-OSyncExport -ConfigPath $cfg -Category 'pip'

            $report.success | Should -Be $true
            @($script:CallLog | Sort-Object) | Should -Be @('pip', 'runtime')
            $script:CallLog.Count | Should -Be 2
            Test-Path -LiteralPath (Join-Path $repoRoot 'pip') | Should -Be $true
            Test-Path -LiteralPath (Join-Path $repoRoot 'winget') | Should -Be $false
        }

        It 'no categories enabled: reports success without any staging work' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo7'
            $stagingRoot = Join-Path $TestDrive 'staging7'
            $toolRoot = Join-Path $TestDrive 'tool7'
            New-OTestRepo -ToolRoot $toolRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot -Categories @{ winget = $false; pip = $false; npm = $false; dotfiles = $false }

            $report = Invoke-OSyncExport -ConfigPath $cfg -Category 'winget,pip,npm,dotfiles'

            $report.success | Should -Be $true
            $report.published | Should -Be $false
            $report.note | Should -BeLike '*nothing to export*'
            $script:CallLog.Count | Should -Be 0
            @(Get-ChildItem -LiteralPath $stagingRoot -Directory -ErrorAction SilentlyContinue).Count | Should -Be 0
        }

        It 'unknown -Category value throws' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo8'
            $stagingRoot = Join-Path $TestDrive 'staging8'
            $toolRoot = Join-Path $TestDrive 'tool8'
            New-OTestRepo -ToolRoot $toolRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot

            $err = $null
            try { Invoke-OSyncExport -ConfigPath $cfg -Category 'foo' } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*unknown -Category*'
        }
    }

    Context 'config and pre-flight gates' {
        It 'role B config is rejected with an explicit error' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo9'
            $stagingRoot = Join-Path $TestDrive 'staging9'
            $toolRoot = Join-Path $TestDrive 'tool9'
            New-OTestRepo -ToolRoot $toolRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot -Role 'B'

            $err = $null
            try { Invoke-OSyncExport -ConfigPath $cfg -Category 'winget,pip,npm,dotfiles' } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike "*role must be 'A'*"
        }

        It 'pre-flight: missing node is an explicit error before any staging work' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo10'
            $stagingRoot = Join-Path $TestDrive 'staging10'
            $toolRoot = Join-Path $TestDrive 'tool10'
            New-OTestRepo -ToolRoot $toolRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot

            Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'node' }
            Mock Get-Command { [pscustomobject]@{ Name = 'npm'; Source = 'C:\fake\npm' } } -ParameterFilter { $Name -eq 'npm' }

            $err = $null
            try { Invoke-OSyncExport -ConfigPath $cfg -Category 'winget,pip,npm,dotfiles' } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*node (npm category)*'
            $err.Exception.Message | Should -Not -BeLike '*npm (npm category)*'
            # no staging generation was created
            @(Get-ChildItem -LiteralPath $stagingRoot -Directory -ErrorAction SilentlyContinue).Count | Should -Be 0
        }

        It 'pre-flight: missing python is an explicit error' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo11'
            $stagingRoot = Join-Path $TestDrive 'staging11'
            $toolRoot = Join-Path $TestDrive 'tool11'
            New-OTestRepo -ToolRoot $toolRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot

            Mock Resolve-OSyncPython { throw 'Resolve-OSyncPython: no usable python interpreter' }

            $err = $null
            try { Invoke-OSyncExport -ConfigPath $cfg -Category 'winget,pip,npm,dotfiles' } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*python*'
        }
    }

    Context '-SkipRuntime (reuse previously published runtime payloads)' {
        It 'reuses repoRoot payloads, never calls Export-OSyncRuntime, and publishes with an intact trust chain' -Tag 'Medium' {
            $repoRoot = Join-Path $TestDrive 'repo12'
            $stagingRoot = Join-Path $TestDrive 'staging12'
            $toolRoot = Join-Path $TestDrive 'tool12'
            New-OTestRepo -ToolRoot $toolRoot
            New-OTestPublishedRuntime -RepoRoot $repoRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot

            $report = Invoke-OSyncExport -ConfigPath $cfg -Category 'winget,pip,npm,dotfiles' -SkipRuntime

            $report.success | Should -Be $true
            $report.published | Should -Be $true
            # runtime export was NOT called; all other category exports ran
            @($script:CallLog | Sort-Object) | Should -Be @(@('winget', 'pip', 'npm', 'dotfiles') | Sort-Object)
            $script:CallLog.Count | Should -Be 4
            $report.categories.runtime.status | Should -Be 'ok'
            $report.categories.runtime.report.reused | Should -Be $true
            $report.categories.runtime.report.runtimeWingetIds | Should -Be @('Python.Python.3.12', 'OpenJS.NodeJS.LTS')

            # reused payloads re-manifested into the new staging generation
            Test-Path -LiteralPath (Join-Path $report.stagingDir 'runtime\files.json') | Should -Be $true
            Test-Path -LiteralPath (Join-Path $report.stagingDir 'runtime\tool\README.md') | Should -Be $true
            Test-Path -LiteralPath (Join-Path $report.stagingDir 'winget\Python.Python.3.12\python.yaml') | Should -Be $true
            Test-Path -LiteralPath (Join-Path $report.stagingDir 'winget\OpenJS.NodeJS.LTS\node.yaml') | Should -Be $true

            # trust chain: index lists runtime and the integrity gate passed
            $report.integrity.overall | Should -Be 'OK'
            $index = Get-Content -LiteralPath (Join-Path $repoRoot 'index.json') -Raw | ConvertFrom-Json
            $index.categories.PSObject.Properties.Name | Should -Contain 'runtime'

            # published landing zone carries the reused payloads
            Test-Path -LiteralPath (Join-Path $repoRoot 'runtime\tool\README.md') | Should -Be $true
            Test-Path -LiteralPath (Join-Path $repoRoot 'winget\Python.Python.3.12\python.yaml') | Should -Be $true
        }

        It 'prefers the latest successful local generation for -SkipRuntime' -Tag 'Medium' {
            $repoRoot = Join-Path $TestDrive 'repo-local-runtime'
            $stagingRoot = Join-Path $TestDrive 'staging-local-runtime'
            $toolRoot = Join-Path $TestDrive 'tool-local-runtime'
            New-OTestRepo -ToolRoot $toolRoot
            $localGen = Join-Path $stagingRoot '20261101T000000Z'
            New-OTestPublishedRuntime -RepoRoot $localGen
            [System.IO.File]::WriteAllText((Join-Path $localGen 'export-report.json'),
                (@{ success = $true; stagingDir = $localGen } | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($true)))
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot

            $report = Invoke-OSyncExport -ConfigPath $cfg -Category 'winget,pip,npm,dotfiles' -SkipRuntime -Quiet

            $report.success | Should -BeTrue
            $report.categories.runtime.report.reusedFrom | Should -Be $localGen
            Test-Path -LiteralPath (Join-Path $report.stagingDir 'runtime\tool\README.md') | Should -BeTrue
        }

        It 'throws fail-fast when no previous runtime payload exists (no staging work)' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo13'
            $stagingRoot = Join-Path $TestDrive 'staging13'
            $toolRoot = Join-Path $TestDrive 'tool13'
            New-OTestRepo -ToolRoot $toolRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot

            $err = $null
            try { Invoke-OSyncExport -ConfigPath $cfg -Category 'pip' -SkipRuntime } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*-SkipRuntime*previously published runtime payload*'
            # nothing ran and no staging generation was created
            $script:CallLog.Count | Should -Be 0
            @(Get-ChildItem -LiteralPath $stagingRoot -Directory -ErrorAction SilentlyContinue).Count | Should -Be 0
        }

        It 'throws fail-fast naming the missing runtime winget payload(s)' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo14'
            $stagingRoot = Join-Path $TestDrive 'staging14'
            $toolRoot = Join-Path $TestDrive 'tool14'
            New-OTestRepo -ToolRoot $toolRoot
            # runtime\ exists, but the winget\ payload dirs do not
            New-Item -ItemType Directory -Path (Join-Path $repoRoot 'runtime') -Force | Out-Null
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot

            $err = $null
            try { Invoke-OSyncExport -ConfigPath $cfg -Category 'pip' -SkipRuntime } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*runtime winget payload(s) missing*'
            $err.Exception.Message | Should -BeLike '*Python.Python.3.12*'
            $err.Exception.Message | Should -BeLike '*OpenJS.NodeJS.LTS*'
            $script:CallLog.Count | Should -Be 0
            @(Get-ChildItem -LiteralPath $stagingRoot -Directory -ErrorAction SilentlyContinue).Count | Should -Be 0
        }
    }

    Context 'no-change export' {
        It 'reports success without publishing or advancing the formal index' -Tag 'Fast' {
            $repoRoot = Join-Path $TestDrive 'repo-noop'
            $stagingRoot = Join-Path $TestDrive 'staging-noop'
            $toolRoot = Join-Path $TestDrive 'tool-noop'
            New-OTestRepo -ToolRoot $toolRoot
            $cfg = New-OTestConfigFile -ToolRoot $toolRoot -RepoRoot $repoRoot -StagingRoot $stagingRoot
            $first = Invoke-OSyncExport -ConfigPath $cfg -Quiet
            $indexPath = Join-Path $repoRoot 'index.json'
            $before = [System.IO.File]::ReadAllBytes($indexPath)
            $beforeMtime = (Get-Item -LiteralPath $indexPath).LastWriteTimeUtc
            # Free the same-second staging generation name without sleeping.
            Remove-Item -LiteralPath $first.stagingDir -Recurse -Force

            $second = Invoke-OSyncExport -ConfigPath $cfg -Quiet

            $first.published | Should -BeTrue
            $second.success | Should -BeTrue
            $second.published | Should -BeFalse
            $second.noOp | Should -BeTrue
            $second.publishedCategories | Should -BeNullOrEmpty
            [System.IO.File]::ReadAllBytes($indexPath) | Should -Be $before
            (Get-Item -LiteralPath $indexPath).LastWriteTimeUtc | Should -Be $beforeMtime
            foreach ($plan in $second.publication.Values) {
                $plan.copiedFiles | Should -Be 0
                $plan.deletedFiles | Should -Be 0
            }
        }
    }
}

Describe 'ExportOrchestrator: content-based incremental publication' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\RepoContract.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\ExportOrchestrator.ps1')
        $script:PublishTestConfig = [pscustomobject]@{ role = 'A'; repoRoot = $null; consoleEcho = $false }
    }

    BeforeEach {
        $script:publishRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:publishRepo = Join-Path $script:publishRoot 'repo'
        $script:publishStaging = Join-Path $script:publishRoot 'staging'
        $script:PublishTestConfig.repoRoot = $script:publishRepo
        foreach ($root in @($script:publishRepo, $script:publishStaging)) {
            New-Item -ItemType Directory -Path (Join-Path $root 'winget\pkg') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $root 'pip') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $root 'winget\pkg\same.yaml'), 'same')
            [System.IO.File]::WriteAllText((Join-Path $root 'pip\requirements.txt'), 'six==1.17.0')
            $null = New-OSyncFilesManifest -Dir (Join-Path $root 'winget')
            $null = New-OSyncFilesManifest -Dir (Join-Path $root 'pip')
            $null = Publish-OSyncIndex -StagingDir $root
        }
    }

    It 'reuses identical content even when timestamps differ' -Tag 'Fast' {
        (Get-Item -LiteralPath (Join-Path $script:publishStaging 'winget\pkg\same.yaml')).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(1)
        $null = New-OSyncFilesManifest -Dir (Join-Path $script:publishStaging 'winget')

        $plan = Get-OSyncPublishCategoryPlan -Category winget -StagingDir $script:publishStaging -RepoRoot $script:publishRepo

        $plan.changed | Should -BeFalse
        $plan.copy.Count | Should -Be 0
        $plan.reuse.Count | Should -Be 1
        $plan.reusedBytes | Should -Be 4
    }

    It 'plans additions, changes, deletions and missing-target repairs by content' -Tag 'Fast' {
        [System.IO.File]::WriteAllText((Join-Path $script:publishRepo 'winget\pkg\change.yaml'), 'old')
        [System.IO.File]::WriteAllText((Join-Path $script:publishRepo 'winget\pkg\delete.yaml'), 'delete')
        $null = New-OSyncFilesManifest -Dir (Join-Path $script:publishRepo 'winget')
        $null = Publish-OSyncIndex -StagingDir $script:publishRepo
        [System.IO.File]::WriteAllText((Join-Path $script:publishStaging 'winget\pkg\change.yaml'), 'new')
        [System.IO.File]::WriteAllText((Join-Path $script:publishStaging 'winget\pkg\new.yaml'), 'new-file')
        $null = New-OSyncFilesManifest -Dir (Join-Path $script:publishStaging 'winget')
        Remove-Item -LiteralPath (Join-Path $script:publishRepo 'winget\pkg\same.yaml') -Force

        $plan = Get-OSyncPublishCategoryPlan -Category winget -StagingDir $script:publishStaging -RepoRoot $script:publishRepo

        @($plan.copy.relativePath | Sort-Object) | Should -Be @('pkg/change.yaml', 'pkg/new.yaml', 'pkg/same.yaml')
        $plan.delete.relativePath | Should -Be 'pkg/delete.yaml'
        $plan.repairReasons | Should -Contain 'target missing: pkg/same.yaml'
    }

    It 'falls back to a full category plan when the published manifest is damaged' -Tag 'Fast' {
        [System.IO.File]::WriteAllText((Join-Path $script:publishRepo 'winget\files.json'), '{broken')

        $plan = Get-OSyncPublishCategoryPlan -Category winget -StagingDir $script:publishStaging -RepoRoot $script:publishRepo

        $plan.mode | Should -Be 'full'
        $plan.changed | Should -BeTrue
        $plan.copy.Count | Should -Be 1
        $plan.fallbackReason | Should -Match 'unreadable'
    }

    It 'writes only changed payloads, deletes stale files and preserves unchanged index records' -Tag 'Fast' {
        [System.IO.File]::WriteAllText((Join-Path $script:publishRepo 'winget\pkg\delete.yaml'), 'delete')
        $null = New-OSyncFilesManifest -Dir (Join-Path $script:publishRepo 'winget')
        $null = Publish-OSyncIndex -StagingDir $script:publishRepo
        $oldIndex = [System.IO.File]::ReadAllText((Join-Path $script:publishRepo 'index.json')) | ConvertFrom-Json
        $oldPipRecord = $oldIndex.categories.pip.sha256
        $sameTarget = Join-Path $script:publishRepo 'pip\requirements.txt'
        $sameMtime = (Get-Item -LiteralPath $sameTarget).LastWriteTimeUtc
        [System.IO.File]::WriteAllText((Join-Path $script:publishStaging 'winget\pkg\same.yaml'), 'changed')
        $null = New-OSyncFilesManifest -Dir (Join-Path $script:publishStaging 'winget')
        $null = Publish-OSyncIndex -StagingDir $script:publishStaging

        $result = Invoke-OSyncIncrementalPublish -StagingDir $script:publishStaging -RepoRoot $script:publishRepo -Config $script:PublishTestConfig

        $result.published | Should -BeTrue
        $result.publishedCategories | Should -Be @('winget')
        $result.plans.winget.copiedFiles | Should -Be 1
        $result.plans.winget.deletedFiles | Should -Be 1
        Test-Path -LiteralPath (Join-Path $script:publishRepo 'winget\pkg\delete.yaml') | Should -BeFalse
        (Get-Item -LiteralPath $sameTarget).LastWriteTimeUtc | Should -Be $sameMtime
        $newIndex = [System.IO.File]::ReadAllText((Join-Path $script:publishRepo 'index.json')) | ConvertFrom-Json
        $newIndex.categories.pip.sha256 | Should -Be $oldPipRecord
        $newIndex.categories.winget.sha256 | Should -Not -Be $oldIndex.categories.winget.sha256
    }

    It 'returns a successful no-op plan without touching the formal index' -Tag 'Fast' {
        $indexPath = Join-Path $script:publishRepo 'index.json'
        $before = [System.IO.File]::ReadAllBytes($indexPath)
        $sentinelMtime = [datetime]::SpecifyKind([datetime]'2020-01-01T00:00:00', [System.DateTimeKind]::Utc)
        (Get-Item -LiteralPath $indexPath).LastWriteTimeUtc = $sentinelMtime

        $result = Invoke-OSyncIncrementalPublish -StagingDir $script:publishStaging -RepoRoot $script:publishRepo -Config $script:PublishTestConfig

        $result.noOp | Should -BeTrue
        $result.published | Should -BeFalse
        [System.IO.File]::ReadAllBytes($indexPath) | Should -Be $before
        (Get-Item -LiteralPath $indexPath).LastWriteTimeUtc | Should -Be $sentinelMtime
    }

    It 'does not advance the index when a payload copy fails' -Tag 'Fast' {
        [System.IO.File]::WriteAllText((Join-Path $script:publishStaging 'winget\pkg\same.yaml'), 'changed')
        $null = New-OSyncFilesManifest -Dir (Join-Path $script:publishStaging 'winget')
        $null = Publish-OSyncIndex -StagingDir $script:publishStaging
        $indexPath = Join-Path $script:publishRepo 'index.json'
        $before = [System.IO.File]::ReadAllText($indexPath)
        Mock Copy-Item { throw 'injected copy failure' } -ParameterFilter { $LiteralPath -like '*\staging\winget\pkg\*' }

        { Invoke-OSyncIncrementalPublish -StagingDir $script:publishStaging -RepoRoot $script:publishRepo -Config $script:PublishTestConfig } | Should -Throw -ExpectedMessage '*injected copy failure*'
        [System.IO.File]::ReadAllText($indexPath) | Should -Be $before
    }

    It 'does not advance the index when a stale-file deletion fails' -Tag 'Fast' {
        [System.IO.File]::WriteAllText((Join-Path $script:publishRepo 'winget\pkg\delete.yaml'), 'delete')
        $null = New-OSyncFilesManifest -Dir (Join-Path $script:publishRepo 'winget')
        $null = Publish-OSyncIndex -StagingDir $script:publishRepo
        $null = Publish-OSyncIndex -StagingDir $script:publishStaging
        $indexPath = Join-Path $script:publishRepo 'index.json'
        $before = [System.IO.File]::ReadAllText($indexPath)
        Mock Remove-Item { throw 'injected delete failure' } -ParameterFilter { $LiteralPath -like '*\repo\winget\pkg\delete.yaml' }

        { Invoke-OSyncIncrementalPublish -StagingDir $script:publishStaging -RepoRoot $script:publishRepo -Config $script:PublishTestConfig } | Should -Throw -ExpectedMessage '*injected delete failure*'
        [System.IO.File]::ReadAllText($indexPath) | Should -Be $before
    }
}

Describe 'ExportOrchestrator: category selection and refresh target pure rules' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\ExportOrchestrator.ps1')
    }

    It 'trims whitespace and drops empty comma-separated entries in requested categories' -Tag 'Fast' {
        $categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true }
        $sel = Get-OSyncExportCategorySelection -Category ' pip , , winget ,' -Categories $categories
        $sel.Requested | Should -Be @('pip', 'winget')
        $sel.Enabled | Should -Be @('pip', 'winget')
    }

    It 'intersects requested categories with enabled config.categories' -Tag 'Fast' {
        $categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $false; dotfiles = $true }
        $sel = Get-OSyncExportCategorySelection -Category 'winget,pip,npm,dotfiles' -Categories $categories
        $sel.Requested | Should -Be @('winget', 'pip', 'npm', 'dotfiles')
        @($sel.Enabled | Sort-Object) | Should -Be @('dotfiles', 'pip', 'winget')
    }

    It 'returns an empty enabled set when every requested category is disabled in config' -Tag 'Fast' {
        $categories = [pscustomobject]@{ winget = $false; pip = $false; npm = $false; dotfiles = $false }
        $sel = Get-OSyncExportCategorySelection -Category 'winget,npm' -Categories $categories
        $sel.Requested.Count | Should -Be 2
        $sel.Enabled.Count | Should -Be 0
    }

    It 'returns empty requested and enabled sets for an empty category string' -Tag 'Fast' {
        $categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true }
        $sel = Get-OSyncExportCategorySelection -Category ' , ' -Categories $categories
        $sel.Requested.Count | Should -Be 0
        $sel.Enabled.Count | Should -Be 0
    }

    It 'throws on unknown category values without being masked by config toggles' -Tag 'Fast' {
        $categories = [pscustomobject]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true }
        { Get-OSyncExportCategorySelection -Category 'winget, bogus ,unknown2' -Categories $categories } |
            Should -Throw -ExpectedMessage "*unknown -Category value(s): 'bogus, unknown2'*"
    }

    It 'refresh targets exclude dotfiles and include runtime unless SkipRuntime is set' -Tag 'Fast' {
        $refresh = @(Get-OSyncExportRefreshCategories -Enabled @('winget', 'pip', 'dotfiles'))
        @($refresh | Sort-Object) | Should -Be @('pip', 'runtime', 'winget')
    }

    It 'refresh targets with SkipRuntime omit runtime and dotfiles' -Tag 'Fast' {
        $refresh = @(Get-OSyncExportRefreshCategories -Enabled @('winget', 'dotfiles') -SkipRuntime)
        $refresh | Should -Be @('winget')
    }

    It 'refresh targets are empty when only dotfiles is enabled and SkipRuntime is set' -Tag 'Fast' {
        @(Get-OSyncExportRefreshCategories -Enabled @('dotfiles') -SkipRuntime).Count | Should -Be 0
    }
}
