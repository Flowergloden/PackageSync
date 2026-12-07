#Requires -Version 5.1
# Config.Tests.ps1 - Pester 5 tests for src\lib\Config.ps1 (Get-OSyncConfig).

Describe 'OfflineSync config loading (Get-OSyncConfig)' {
    BeforeAll {
        $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
        $modulePath = Join-Path $repoRoot 'src\OfflineSync.psd1'
        Import-Module $modulePath -Force

        $configPath = Join-Path $repoRoot 'config\packagesync.json'
        $testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('osync-config-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $testRoot -Force | Out-Null

        # Writes a mutated copy of the default config into $testRoot.
        function New-TestConfig {
            param([string]$OutFile, [scriptblock]$Mutate)
            $obj = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
            if ($null -ne $Mutate) { & $Mutate $obj }
            $obj | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $OutFile -Encoding UTF8
            return $OutFile
        }
    }

    AfterAll {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'happy path' {
        It 'loads the default A-role config and returns the full schema' {
            $config = Get-OSyncConfig -Path $configPath
            $config | Should -Not -BeNullOrEmpty
            $config.schemaVersion | Should -Be 1
            $config.role | Should -Be 'A'
            $config.repoRoot | Should -Be '\\10.40.28.151\home\OfflineRepo'
            $config.stagingRoot | Should -Be 'C:\PakageSync-staging'
            $config.httpBind | Should -Be '127.0.0.1'
            $config.httpPort | Should -Be 8788
            $config.verdaccioPort | Should -Be 4873
            $config.npm.aVerdaccioPort | Should -Be 4874
            $config.categories.winget | Should -BeTrue
            $config.categories.pip | Should -BeTrue
            $config.categories.npm | Should -BeTrue
            $config.categories.dotfiles | Should -BeTrue
            # winget.scope is no longer a config key (user-first policy is
            # fixed in code); the shipped config MUST NOT carry it.
            $config.winget.PSObject.Properties['scope'] | Should -BeNullOrEmpty
            $config.winget.architecture | Should -Be 'x64'
            $config.pip.downloadArgs.Count | Should -BeGreaterThan 0
            $config.pip.upgradeOnApply | Should -BeTrue
            $config.pip.allowSdist | Should -BeFalse
            $config.pins.chezmoi.version | Should -Be '2.72.0'
            $config.pins.bun.version | Should -Be '1.4.2'
            $config.paths.bunList | Should -Be 'manifests\bun-packages.txt'
        }

        It 'loads the B-role template config' {
            $config = Get-OSyncConfig -Path (Join-Path $repoRoot 'config\packagesync.b.json')
            $config.role | Should -Be 'B'
            $config.repoRoot | Should -Be 'C:\OfflineRepo'
            $config.stateDir | Should -Be 'C:\ProgramData\PakageSync'
        }

        It 'accepts a config with winget.proxy set and one without it' {
            $withProxy = Join-Path $testRoot 'with-proxy.json'
            New-TestConfig -OutFile $withProxy -Mutate { param($o) $o.winget | Add-Member -NotePropertyName proxy -NotePropertyValue 'http://10.0.0.1:3128' -Force }
            (Get-OSyncConfig -Path $withProxy).winget.proxy | Should -Be 'http://10.0.0.1:3128'

            $noProxy = Join-Path $testRoot 'no-proxy.json'
            New-TestConfig -OutFile $noProxy -Mutate { param($o) $o.winget.PSObject.Properties.Remove('proxy') }
            (Get-OSyncConfig -Path $noProxy).winget.PSObject.Properties['proxy'] | Should -BeNullOrEmpty
        }

        It 'throws when winget.proxy is not a string, naming the key' {
            $bad = Join-Path $testRoot 'bad-proxy.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.winget | Add-Member -NotePropertyName proxy -NotePropertyValue 3128 -Force }
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*winget.proxy*'
        }
    }

    Context 'failure paths' {
        It 'throws when the httpPort key is missing and the message names the key' {
            $bad = Join-Path $testRoot 'no-httpport.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.PSObject.Properties.Remove('httpPort') }
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*httpPort*'
        }

        It 'throws when a nested key is missing and the message names the key' {
            $bad = Join-Path $testRoot 'no-vcredist.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.pins.appInstaller.PSObject.Properties.Remove('vcRedistUrl') }
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*vcRedistUrl*'
        }

        It 'throws when the role is invalid and the message names the key' {
            $bad = Join-Path $testRoot 'bad-role.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.role = 'C' }
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*role*'
        }

        It 'throws when a port is out of range and the message names the key' {
            $bad = Join-Path $testRoot 'bad-port.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.httpPort = 99999 }
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*httpPort*'
        }

        It 'throws when pip is enabled but winget is not, naming categories.winget' {
            $bad = Join-Path $testRoot 'cross-field.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.categories.winget = $false }
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*categories.winget*'
        }

        It 'throws when a category value is not a boolean and the message names the key' {
            $bad = Join-Path $testRoot 'bad-category.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.categories.npm = 'yes' }
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*categories.npm*'
        }

        It 'throws when the file does not exist' {
            $bad = Join-Path $testRoot 'does-not-exist.json'
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*does-not-exist*'
        }

        It 'throws when the file is not valid JSON' {
            $bad = Join-Path $testRoot 'broken.json'
            Set-Content -LiteralPath $bad -Value '{ this is not json' -Encoding ASCII
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*valid JSON*'
        }
    }

    Context 'winget.scope legacy key (removed, tolerated)' {
        It 'parses a new config WITHOUT the winget.scope key' {
            $config = Get-OSyncConfig -Path $configPath
            $config | Should -Not -BeNullOrEmpty
            $config.winget.PSObject.Properties['scope'] | Should -BeNullOrEmpty
            # The fixed policy lives in code, not config: architecture remains
            # validated and present.
            $config.winget.architecture | Should -Be 'x64'
        }

        It 'still parses an old config that keeps winget.scope: machine' {
            $legacy = Join-Path $testRoot 'legacy-scope.json'
            New-TestConfig -OutFile $legacy -Mutate { param($o)
                $o.winget | Add-Member -NotePropertyName scope -NotePropertyValue 'machine' -Force
            }
            $config = Get-OSyncConfig -Path $legacy
            $config | Should -Not -BeNullOrEmpty
            $config.role | Should -Be 'A'
            # The key is tolerated for backward compatibility but never read.
            $config.winget.scope | Should -Be 'machine'
            $config.winget.architecture | Should -Be 'x64'
        }

        It 'still parses an old config that keeps winget.scope: user' {
            $legacy = Join-Path $testRoot 'legacy-scope-user.json'
            New-TestConfig -OutFile $legacy -Mutate { param($o)
                $o.winget | Add-Member -NotePropertyName scope -NotePropertyValue 'user' -Force
            }
            $config = Get-OSyncConfig -Path $legacy
            $config | Should -Not -BeNullOrEmpty
            $config.winget.scope | Should -Be 'user'
        }
    }

    Context 'bun section (optional, presence-gated)' {
        It 'validates a legacy config WITHOUT any bun keys (B-side compatibility red line)' {
            $legacy = Join-Path $testRoot 'legacy-no-bun.json'
            New-TestConfig -OutFile $legacy -Mutate { param($o)
                $o.pins.PSObject.Properties.Remove('bun')
                $o.paths.PSObject.Properties.Remove('bunList')
            }
            $config = Get-OSyncConfig -Path $legacy
            $config | Should -Not -BeNullOrEmpty
            Test-OSyncBunEnabled -Config $config | Should -BeFalse
        }

        It 'Test-OSyncBunEnabled returns true when pins.bun is present' {
            $config = Get-OSyncConfig -Path $configPath
            Test-OSyncBunEnabled -Config $config | Should -BeTrue
        }

        It 'throws when pins.bun is present but a sub-key is missing, naming the key' {
            $bad = Join-Path $testRoot 'bun-no-url.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.pins.bun.PSObject.Properties.Remove('url') }
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*pins.bun.url*'
        }

        It 'throws when a pins.bun sub-key is empty, naming the key' {
            $bad = Join-Path $testRoot 'bun-empty-sha.json'
            New-TestConfig -OutFile $bad -Mutate { param($o) $o.pins.bun.sha256 = '  ' }
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*pins.bun.sha256*'
        }
    }

    Context 'paths npmLocalDirs/pipLocalDirs (optional, presence-gated)' {
        It 'validates a legacy config without either key and without pins.bun (double-legacy)' {
            $legacy = Join-Path $testRoot 'legacy-no-localdirs.json'
            New-TestConfig -OutFile $legacy -Mutate { param($o)
                $o.pins.PSObject.Properties.Remove('bun')
                $o.paths.PSObject.Properties.Remove('bunList')
            }
            $config = Get-OSyncConfig -Path $legacy
            $config | Should -Not -BeNullOrEmpty
        }

        It 'validates paths.npmLocalDirs as an empty array' {
            $cfg = Join-Path $testRoot 'npm-empty.json'
            New-TestConfig -OutFile $cfg -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName npmLocalDirs -NotePropertyValue @() -Force
            }
            $config = Get-OSyncConfig -Path $cfg
            $config | Should -Not -BeNullOrEmpty
        }

        It 'validates paths.npmLocalDirs string array and preserves values' {
            $cfg = Join-Path $testRoot 'npm-values.json'
            New-TestConfig -OutFile $cfg -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName npmLocalDirs -NotePropertyValue @('D:\pkgs','manifests\local-npm') -Force
            }
            $config = Get-OSyncConfig -Path $cfg
            $config.paths.npmLocalDirs.Count | Should -Be 2
            $config.paths.npmLocalDirs[0] | Should -Be 'D:\pkgs'
            $config.paths.npmLocalDirs[1] | Should -Be 'manifests\local-npm'
        }

        It 'throws when paths.npmLocalDirs is a plain string, naming the key' {
            $bad = Join-Path $testRoot 'npm-string.json'
            New-TestConfig -OutFile $bad -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName npmLocalDirs -NotePropertyValue 'not-an-array' -Force
            }
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*paths.npmLocalDirs*'
        }

        It 'throws when paths.npmLocalDirs contains a whitespace-only element, naming the key' {
            $bad = Join-Path $testRoot 'npm-ws.json'
            New-TestConfig -OutFile $bad -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName npmLocalDirs -NotePropertyValue @('valid','  ') -Force
            }
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*paths.npmLocalDirs*'
        }

        It 'throws when paths.npmLocalDirs contains a non-string element, naming the key' {
            $bad = Join-Path $testRoot 'npm-int.json'
            New-TestConfig -OutFile $bad -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName npmLocalDirs -NotePropertyValue @('valid',123) -Force
            }
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*paths.npmLocalDirs*'
        }

        It 'throws when paths.pipLocalDirs is an object/hashtable, naming the key' {
            $bad = Join-Path $testRoot 'pip-object.json'
            New-TestConfig -OutFile $bad -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName pipLocalDirs -NotePropertyValue ([pscustomobject]@{foo='bar'}) -Force
            }
            $err = $null
            try { Get-OSyncConfig -Path $bad } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -BeLike '*paths.pipLocalDirs*'
        }

        It 'validates paths.pipLocalDirs as a single-element string array' {
            $cfg = Join-Path $testRoot 'pip-value.json'
            New-TestConfig -OutFile $cfg -Mutate { param($o)
                $o.paths | Add-Member -NotePropertyName pipLocalDirs -NotePropertyValue @('C:\wheels') -Force
            }
            $config = Get-OSyncConfig -Path $cfg
            $config.paths.pipLocalDirs.Count | Should -Be 1
            $config.paths.pipLocalDirs[0] | Should -Be 'C:\wheels'
        }
    }

    Context 'toolRoot stamping and path resolution' {
        It 'stamps toolRoot as the parent of the config file parent' {
            $config = Get-OSyncConfig -Path $configPath
            $config.toolRoot | Should -Be $repoRoot
        }

        It 'resolves relative paths.* against the tool root even when repoRoot is a DIFFERENT drive' {
            # Regression for the path-resolution fix: config.repoRoot is the
            # OUTPUT landing dir (D:\OfflineRepo - a different drive than the
            # temp tool root); the operator-edited manifests live under the
            # TOOL root and must be found there, never under repoRoot.
            $toolRoot = Join-Path $testRoot 'tool'
            New-Item -ItemType Directory -Path (Join-Path $toolRoot 'manifests') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $toolRoot 'manifests\winget-packages.txt') -Value '7zip.7zip@26.02' -Encoding UTF8

            $cfgPath = Join-Path $toolRoot 'config\packagesync.json'
            New-Item -ItemType Directory -Path (Split-Path -Parent $cfgPath) -Force | Out-Null
            New-TestConfig -OutFile $cfgPath -Mutate { param($o) $o.repoRoot = 'D:\OfflineRepo' }

            $config = Get-OSyncConfig -Path $cfgPath
            $config.toolRoot | Should -Be $toolRoot
            $config.repoRoot | Should -Be 'D:\OfflineRepo'

            $resolved = Resolve-OSyncConfigPath -Config $config -Path $config.paths.wingetWhitelist
            $resolved | Should -Be (Join-Path $toolRoot 'manifests\winget-packages.txt')
            Test-Path -LiteralPath $resolved -PathType Leaf | Should -BeTrue

            # The old (buggy) repoRoot-relative resolution would NOT find it.
            Test-Path -LiteralPath (Join-Path $config.repoRoot 'manifests\winget-packages.txt') -PathType Leaf | Should -BeFalse
        }

        It 'Resolve-OSyncConfigPath passes absolute paths through verbatim' {
            $config = Get-OSyncConfig -Path $configPath
            Resolve-OSyncConfigPath -Config $config -Path 'C:\some\absolute\file.txt' | Should -Be 'C:\some\absolute\file.txt'
        }
    }
}
