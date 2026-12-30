#Requires -Version 5.1
# Config.Tests.ps1 - Pester 5 tests for src\lib\Config.ps1 (Get-OSyncConfig).

Describe 'OfflineSync config loading (Get-OSyncConfig)' {
    BeforeAll {
        $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
        $modulePath = Join-Path $repoRoot 'src\OfflineSync.psd1'
        Import-Module $modulePath -Force

        $script:TestRoot = Join-Path $TestDrive 'config-cases'
        $script:BaselineRepoRoot = Join-Path $TestDrive 'baseline-repo'
        $script:BaselineStagingRoot = Join-Path $TestDrive 'baseline-staging'

        # Builds a fresh self-contained baseline config (never reads untracked
        # machine-owned config\packagesync*.json) and applies optional $Mutate.
        function New-TestConfig {
            param([string]$OutFile, [scriptblock]$Mutate)
            $baseline = [ordered]@{
                schemaVersion = 1
                role          = 'A'
                repoRoot      = $script:BaselineRepoRoot
                stagingRoot   = $script:BaselineStagingRoot
                httpBind      = '127.0.0.1'
                httpPort      = 8788
                verdaccioPort = 4873
                stateDir      = (Join-Path $TestDrive 'state')
                npm           = [ordered]@{ aVerdaccioPort = 4874 }
                categories    = [ordered]@{ winget = $true; pip = $true; npm = $true; dotfiles = $true }
                winget        = [ordered]@{ architecture = 'x64' }
                pip           = [ordered]@{
                    downloadArgs   = @('--only-binary=:all:')
                    upgradeOnApply = $true
                    allowSdist     = $false
                }
                paths = [ordered]@{
                    wingetWhitelist  = 'manifests\winget-packages.txt'
                    runtimeWhitelist = 'manifests\runtime-winget.txt'
                    requirements     = 'manifests\requirements.txt'
                    npmList          = 'manifests\npm-packages.txt'
                    bunList          = 'manifests\bun-packages.txt'
                    dotfilesSource   = 'manifests\dotfiles'
                    npmLocalDirs     = @('manifests\local-npm')
                    pipLocalDirs     = @('manifests\local-wheels')
                }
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
                    bun = [ordered]@{
                        version = '1.4.2'
                        url     = 'https://example.invalid/bun.zip'
                        sha256  = ('b' * 64)
                    }
                }
            }
            $obj = ($baseline | ConvertTo-Json -Depth 10) | ConvertFrom-Json
            if ($null -ne $Mutate) { & $Mutate $obj }
            $parent = Split-Path -Parent $OutFile
            if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent)) {
                New-Item -ItemType Directory -Path $parent -Force | Out-Null
            }
            $obj | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $OutFile -Encoding UTF8
            return $OutFile
        }
    }

    Context 'happy path' {
        It 'loads a valid A-role config and returns the full schema' -Tag Fast {
            $cfgPath = New-TestConfig -OutFile (Join-Path $script:TestRoot 'happy\config\packagesync.json')
            $config = Get-OSyncConfig -Path $cfgPath
            $config | Should -Not -BeNullOrEmpty
            $config.schemaVersion | Should -Be 1
            $config.role | Should -Be 'A'
            $config.repoRoot | Should -Be $script:BaselineRepoRoot
            $config.stagingRoot | Should -Be $script:BaselineStagingRoot
            $config.httpBind | Should -Be '127.0.0.1'
            $config.httpPort | Should -Be 8788
            $config.verdaccioPort | Should -Be 4873
            $config.npm.aVerdaccioPort | Should -Be 4874
            $config.categories.winget | Should -BeTrue
            $config.categories.pip | Should -BeTrue
            $config.categories.npm | Should -BeTrue
            $config.categories.dotfiles | Should -BeTrue
            # Baseline omits winget.scope: the policy lives in code and
            # per-entry manifest scopes, not in a config-level scope key.
            $config.winget.PSObject.Properties['scope'] | Should -BeNullOrEmpty
            $config.winget.architecture | Should -Be 'x64'
            $config.pip.downloadArgs.Count | Should -BeGreaterThan 0
            $config.pip.upgradeOnApply | Should -BeTrue
            $config.pip.allowSdist | Should -BeFalse
            $config.pins.chezmoi.version | Should -Be '2.72.0'
            $config.pins.bun.version | Should -Be '1.4.2'
            $config.paths.bunList | Should -Be 'manifests\bun-packages.txt'
        }

        It 'loads a B-role config' -Tag Fast {
            $bRepo = Join-Path $TestDrive 'b-repo'
            $bState = Join-Path $TestDrive 'b-state'
            $cfgPath = New-TestConfig -OutFile (Join-Path $script:TestRoot 'b-role\config\packagesync.json') -Mutate {
                param($o)
                $o.role = 'B'
                $o.repoRoot = $bRepo
                $o.stateDir = $bState
            }.GetNewClosure()
            $config = Get-OSyncConfig -Path $cfgPath
            $config.role | Should -Be 'B'
            $config.repoRoot | Should -Be $bRepo
            $config.stateDir | Should -Be $bState
        }

        It 'accepts a config with winget.proxy set and one without it' -Tag Fast {
            $withProxy = Join-Path $script:TestRoot 'with-proxy.json'
            New-TestConfig -OutFile $withProxy -Mutate { param($o) $o.winget | Add-Member -NotePropertyName proxy -NotePropertyValue 'http://10.0.0.1:3128' -Force } | Out-Null
            (Get-OSyncConfig -Path $withProxy).winget.proxy | Should -Be 'http://10.0.0.1:3128'

            $noProxy = Join-Path $script:TestRoot 'no-proxy.json'
            New-TestConfig -OutFile $noProxy -Mutate { param($o) $o.winget.PSObject.Properties.Remove('proxy') } | Out-Null
            (Get-OSyncConfig -Path $noProxy).winget.PSObject.Properties['proxy'] | Should -BeNullOrEmpty
        }

        It 'throws when winget.proxy is not a string, naming the key' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'bad-proxy.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.winget | Add-Member -NotePropertyName proxy -NotePropertyValue 3128 -Force } | Out-Null
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*winget.proxy*'
        }
    }

    Context 'failure paths' {
        It 'throws when the httpPort key is missing and the message names the key' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'no-httpport.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.PSObject.Properties.Remove('httpPort') } | Out-Null
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*httpPort*'
        }

        It 'throws when a nested key is missing and the message names the key' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'no-vcredist.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.pins.appInstaller.PSObject.Properties.Remove('vcRedistUrl') } | Out-Null
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*vcRedistUrl*'
        }

        It 'throws when the role is invalid and the message names the key' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'bad-role.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.role = 'C' } | Out-Null
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*role*'
        }

        It 'throws when a port is out of range and the message names the key' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'bad-port.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.httpPort = 99999 } | Out-Null
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*httpPort*'
        }

        It 'throws when pip is enabled but winget is not, naming categories.winget' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'cross-field.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.categories.winget = $false } | Out-Null
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*categories.winget*'
        }

        It 'throws when a category value is not a boolean and the message names the key' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'bad-category.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.categories.npm = 'yes' } | Out-Null
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*categories.npm*'
        }

        It 'throws when the file does not exist' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'does-not-exist.json'
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*does-not-exist*'
        }

        It 'throws when the file is not valid JSON' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'broken.json'
            Set-Content -LiteralPath $bad -Value '{ this is not json' -Encoding ASCII
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*valid JSON*'
        }
    }

    Context 'winget.scope legacy key (removed, tolerated)' {
        It 'still parses an old config that keeps winget.scope: machine' -Tag Fast {
            $legacy = Join-Path $script:TestRoot 'legacy-scope.json'
            New-TestConfig -OutFile $legacy -Mutate { param($o)
                $o.winget | Add-Member -NotePropertyName scope -NotePropertyValue 'machine' -Force
            } | Out-Null
            $config = Get-OSyncConfig -Path $legacy
            $config | Should -Not -BeNullOrEmpty
            $config.role | Should -Be 'A'
            # The key is tolerated for backward compatibility but never read.
            $config.winget.scope | Should -Be 'machine'
            $config.winget.architecture | Should -Be 'x64'
        }

        It 'still parses an old config that keeps winget.scope: user' -Tag Fast {
            $legacy = Join-Path $script:TestRoot 'legacy-scope-user.json'
            New-TestConfig -OutFile $legacy -Mutate { param($o)
                $o.winget | Add-Member -NotePropertyName scope -NotePropertyValue 'user' -Force
            } | Out-Null
            $config = Get-OSyncConfig -Path $legacy
            $config | Should -Not -BeNullOrEmpty
            $config.winget.scope | Should -Be 'user'
        }
    }

    Context 'bun section (optional, presence-gated)' {
        It 'validates a legacy config WITHOUT any bun keys (B-side compatibility red line)' -Tag Fast {
            $legacy = Join-Path $script:TestRoot 'legacy-no-bun.json'
            New-TestConfig -OutFile $legacy -Mutate { param($o)
                $o.pins.PSObject.Properties.Remove('bun')
                $o.paths.PSObject.Properties.Remove('bunList')
            } | Out-Null
            $config = Get-OSyncConfig -Path $legacy
            $config | Should -Not -BeNullOrEmpty
            Test-OSyncBunEnabled -Config $config | Should -BeFalse
        }

        It 'Test-OSyncBunEnabled returns true when pins.bun is present' -Tag Fast {
            $cfgPath = New-TestConfig -OutFile (Join-Path $script:TestRoot 'bun-present.json')
            $config = Get-OSyncConfig -Path $cfgPath
            Test-OSyncBunEnabled -Config $config | Should -BeTrue
        }

        It 'throws when pins.bun is present but a sub-key is missing, naming the key' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'bun-no-url.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.pins.bun.PSObject.Properties.Remove('url') } | Out-Null
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*pins.bun.url*'
        }

        It 'throws when a pins.bun sub-key is empty, naming the key' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'bun-empty-sha.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.pins.bun.sha256 = '  ' } | Out-Null
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*pins.bun.sha256*'
        }
    }

    Context 'paths npmLocalDirs/pipLocalDirs (optional, presence-gated)' {
        It 'validates a legacy config without npmLocalDirs, pipLocalDirs or pins.bun (double-legacy)' -Tag Fast {
            $legacy = Join-Path $script:TestRoot 'legacy-no-localdirs.json'
            New-TestConfig -OutFile $legacy -Mutate { param($o)
                $o.pins.PSObject.Properties.Remove('bun')
                $o.paths.PSObject.Properties.Remove('bunList')
                $o.paths.PSObject.Properties.Remove('npmLocalDirs')
                $o.paths.PSObject.Properties.Remove('pipLocalDirs')
            } | Out-Null
            $config = Get-OSyncConfig -Path $legacy
            $config | Should -Not -BeNullOrEmpty
            $config.paths.PSObject.Properties['npmLocalDirs'] | Should -BeNullOrEmpty
            $config.paths.PSObject.Properties['pipLocalDirs'] | Should -BeNullOrEmpty
            @($config.paths.npmLocalDirs | Where-Object { $null -ne $_ }).Count | Should -Be 0
            @($config.paths.pipLocalDirs | Where-Object { $null -ne $_ }).Count | Should -Be 0
            Test-OSyncBunEnabled -Config $config | Should -BeFalse
        }

        It 'validates paths.npmLocalDirs as an empty array' -Tag Fast {
            $cfg = Join-Path $script:TestRoot 'npm-empty.json'
            New-TestConfig -OutFile $cfg -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName npmLocalDirs -NotePropertyValue @() -Force
            } | Out-Null
            $config = Get-OSyncConfig -Path $cfg
            $config | Should -Not -BeNullOrEmpty
            $config.paths.npmLocalDirs | Should -BeNullOrEmpty
            @($config.paths.npmLocalDirs | Where-Object { $null -ne $_ }).Count | Should -Be 0
        }

        It 'validates paths.npmLocalDirs string array and preserves values' -Tag Fast {
            $cfg = Join-Path $script:TestRoot 'npm-values.json'
            New-TestConfig -OutFile $cfg -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName npmLocalDirs -NotePropertyValue @('D:\pkgs','manifests\local-npm') -Force
            } | Out-Null
            $config = Get-OSyncConfig -Path $cfg
            $config.paths.npmLocalDirs.Count | Should -Be 2
            $config.paths.npmLocalDirs[0] | Should -Be 'D:\pkgs'
            $config.paths.npmLocalDirs[1] | Should -Be 'manifests\local-npm'
        }

        It 'throws when paths.npmLocalDirs is a plain string, naming the key' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'npm-string.json'
            New-TestConfig -OutFile $bad -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName npmLocalDirs -NotePropertyValue 'not-an-array' -Force
            } | Out-Null
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*paths.npmLocalDirs*'
        }

        It 'throws when paths.npmLocalDirs contains a whitespace-only element, naming the key' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'npm-ws.json'
            New-TestConfig -OutFile $bad -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName npmLocalDirs -NotePropertyValue @('valid','  ') -Force
            } | Out-Null
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*paths.npmLocalDirs*'
        }

        It 'throws when paths.npmLocalDirs contains a non-string element, naming the key' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'npm-int.json'
            New-TestConfig -OutFile $bad -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName npmLocalDirs -NotePropertyValue @('valid',123) -Force
            } | Out-Null
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*paths.npmLocalDirs*'
        }

        It 'throws when paths.pipLocalDirs is an object/hashtable, naming the key' -Tag Fast {
            $bad = Join-Path $script:TestRoot 'pip-object.json'
            New-TestConfig -OutFile $bad -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName pipLocalDirs -NotePropertyValue ([pscustomobject]@{foo='bar'}) -Force
            } | Out-Null
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*paths.pipLocalDirs*'
        }

        It 'validates paths.pipLocalDirs as a single-element string array' -Tag Fast {
            $cfg = Join-Path $script:TestRoot 'pip-value.json'
            New-TestConfig -OutFile $cfg -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName pipLocalDirs -NotePropertyValue @('C:\wheels') -Force
            } | Out-Null
            $config = Get-OSyncConfig -Path $cfg
            $config.paths.pipLocalDirs.Count | Should -Be 1
            $config.paths.pipLocalDirs[0] | Should -Be 'C:\wheels'
        }
    }

    Context 'toolRoot stamping and path resolution' {
        It 'stamps toolRoot as the parent of the config file parent' -Tag Fast {
            $expectedToolRoot = Join-Path $script:TestRoot 'tool-stamp'
            $cfgPath = New-TestConfig -OutFile (Join-Path $expectedToolRoot 'config\packagesync.json')
            $config = Get-OSyncConfig -Path $cfgPath
            $config.toolRoot | Should -Be $expectedToolRoot
        }

        It 'resolves relative paths.* against the tool root even when repoRoot is a DIFFERENT drive' -Tag Fast {
            # config.repoRoot is the OUTPUT landing dir (D:\OfflineRepo - a
            # different drive than the temp tool root); operator-edited
            # manifests live under toolRoot and must resolve there.
            $toolRoot = Join-Path $script:TestRoot 'tool'
            New-Item -ItemType Directory -Path (Join-Path $toolRoot 'manifests') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $toolRoot 'manifests\winget-packages.txt') -Value '7zip.7zip@26.02' -Encoding UTF8

            $cfgPath = Join-Path $toolRoot 'config\packagesync.json'
            New-TestConfig -OutFile $cfgPath -Mutate { param($o) $o.repoRoot = 'D:\OfflineRepo' } | Out-Null

            $config = Get-OSyncConfig -Path $cfgPath
            $config.toolRoot | Should -Be $toolRoot
            $config.repoRoot | Should -Be 'D:\OfflineRepo'

            $resolved = Resolve-OSyncConfigPath -Config $config -Path $config.paths.wingetWhitelist
            $resolved | Should -Be (Join-Path $toolRoot 'manifests\winget-packages.txt')
            Test-Path -LiteralPath $resolved -PathType Leaf | Should -BeTrue

            # The old (buggy) repoRoot-relative resolution would NOT find it.
            Test-Path -LiteralPath (Join-Path $config.repoRoot 'manifests\winget-packages.txt') -PathType Leaf | Should -BeFalse
        }

        It 'Resolve-OSyncConfigPath passes absolute paths through verbatim' -Tag Fast {
            $cfgPath = New-TestConfig -OutFile (Join-Path $script:TestRoot 'abs-path.json')
            $config = Get-OSyncConfig -Path $cfgPath
            Resolve-OSyncConfigPath -Config $config -Path 'C:\some\absolute\file.txt' | Should -Be 'C:\some\absolute\file.txt'
        }
    }
}
