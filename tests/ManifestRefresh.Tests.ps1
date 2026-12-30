#Requires -Version 5.1
Describe 'ManifestRefresh' {
    BeforeAll {
        foreach ($file in @('Util', 'Config', 'Logging', 'ManifestParse', 'ManifestGenerate', 'ManifestRefresh')) {
            . (Join-Path $PSScriptRoot "..\src\lib\$file.ps1")
        }
    }
    BeforeEach {
        $script:path = Join-Path $TestDrive 'packages.txt'
    }

    It 'updates only existing winget entries, preserving layout and making a byte-identical backup' -Tag Fast {
        $original = "# header`n  Vendor.App@1.0  # keep`n`nVendor.Missing@7`nVendor.Unknown@8"
        [IO.File]::WriteAllText($path, $original, (New-Object Text.UTF8Encoding($false)))
        $installed = @(
            [pscustomobject]@{ Id = 'vendor.app'; Version = '2.0' },
            [pscustomobject]@{ Id = 'Vendor.New'; Version = '9' },
            [pscustomobject]@{ Id = 'Vendor.Unknown'; Version = 'Unknown' }
        )
        $result = Update-OSyncManifestVersions -Path $path -Category winget -Installed $installed
        $result.Updated | Should -Be 1
        [IO.File]::ReadAllText($path) | Should -Be ($original.Replace('Vendor.App@1.0', 'Vendor.App@2.0'))
        [IO.File]::ReadAllText($result.BackupPath) | Should -Be $original
        [IO.File]::ReadAllBytes($path)[0] | Should -Be 35
        $again = Update-OSyncManifestVersions -Path $path -Category winget -Installed $installed
        $again.Changed | Should -BeFalse
        $again.BackupPath | Should -BeNullOrEmpty
        @(Get-ChildItem $TestDrive -Filter '*.bak-*').Count | Should -Be 1
    }

    It 'refreshes winget versions and scopes without overwriting unknown or conflicting scopes' -Tag Fast {
        $original = "Vendor.App@1.0 user # keep`nVendor.Other@3 machine`nVendor.Ambiguous@1 user"
        [IO.File]::WriteAllText($path, $original, (New-Object Text.UTF8Encoding($false)))
        $installed = @(
            [pscustomobject]@{ Id = 'Vendor.App'; Version = '2.0'; Scope = 'MACHINE' },
            [pscustomobject]@{ Id = 'Vendor.Other'; Version = '4.0'; Scope = $null },
            [pscustomobject]@{ Id = 'Vendor.Ambiguous'; Version = '2.0'; Scope = 'user' },
            [pscustomobject]@{ Id = 'Vendor.Ambiguous'; Version = '2.0'; Scope = 'machine' }
        )
        $result = Update-OSyncManifestVersions -Path $path -Category winget -Installed $installed
        $result.Updated | Should -Be 3
        [IO.File]::ReadAllText($path) | Should -Be "Vendor.App@2.0 machine # keep`nVendor.Other@4.0 machine`nVendor.Ambiguous@2.0 user"
    }

    It 'pins unpinned and scoped npm/bun entries without adding new packages' -Tag Fast -ForEach @('npm', 'bun') {
        [IO.File]::WriteAllText($path, "@scope/demo@1.0`r`nplain`r`nmissing@4`r`n", (New-Object Text.UTF8Encoding($true)))
        $installed = @([pscustomobject]@{ Name = '@scope/demo'; Version = '2.0' }, [pscustomobject]@{ Name = 'plain'; Version = '3' })
        $result = Update-OSyncManifestVersions -Path $path -Category $_ -Installed $installed
        $result.Updated | Should -Be 2
        [IO.File]::ReadAllText($path) | Should -Be "@scope/demo@2.0`r`nplain@3`r`nmissing@4`r`n"
        [IO.File]::ReadAllBytes($path)[0] | Should -Be 239
    }

    It 'normalizes pip names and retains extras, markers, ranges and direct references' -Tag Fast {
        $original = "My_Pkg[extra]==1.0 ; python_version >= '3.10' # note`ndemo`nrange>=1`nrange==1.*`nlocal @ file:///C:/local`n"
        [IO.File]::WriteAllText($path, $original)
        $installed = @([pscustomobject]@{ Name = 'my-pkg'; Version = '2.0' }, [pscustomobject]@{ Name = 'demo'; Version = '4.0' }, [pscustomobject]@{ Name = 'range'; Version = '3' })
        $result = Update-OSyncManifestVersions -Path $path -Category pip -Installed $installed
        $result.Updated | Should -Be 2
        [IO.File]::ReadAllText($path) | Should -Be ($original.Replace('==1.0', '==2.0').Replace("`ndemo`n", "`ndemo==4.0`n"))
    }

    It 'does not change hash-locked requirements' -Tag Fast {
        $original = 'demo==1.0 --hash=sha256:abc'
        [IO.File]::WriteAllText($path, $original)
        $result = Update-OSyncManifestVersions -Path $path -Category pip -Installed @([pscustomobject]@{ Name = 'demo'; Version = '2.0' })
        $result.Changed | Should -BeFalse
        [IO.File]::ReadAllText($path) | Should -Be $original
    }

    It 'preserves old pins for missing, empty, or conflicting installed versions' -Tag Fast {
        [IO.File]::WriteAllText($path, "Vendor.App@1`nVendor.Empty@5")
        $installed = @([pscustomobject]@{ Id = 'Vendor.App'; Version = '2' }, [pscustomobject]@{ Id = 'Vendor.App'; Version = '3' }, [pscustomobject]@{ Id = 'Vendor.Empty'; Version = $null })
        (Update-OSyncManifestVersions -Path $path -Category winget -Installed $installed).Changed | Should -BeFalse
        (Update-OSyncManifestVersions -Path $path -Category winget -Installed @()).Changed | Should -BeFalse
    }

    It 'rejects invalid lists before rewriting' -Tag Fast {
        [IO.File]::WriteAllText($path, 'invalid id')
        { Update-OSyncManifestVersions -Path $path -Category winget -Installed @() } | Should -Throw
        [IO.File]::ReadAllText($path) | Should -Be 'invalid id'
    }

    It 'parses a localized-style numeric version line from winget show output' -Tag Medium {
        $winget = Join-Path $TestDrive 'winget-show.cmd'
        [IO.File]::WriteAllText($winget, "@echo off`r`necho Found Vendor.Latest [Vendor.Latest]`r`necho Version: 8.7.6`r`nexit /b 0`r`n", [Text.Encoding]::ASCII)

        (Get-OSyncLatestWingetVersion -Id 'Vendor.Latest' -WingetExePath $winget) | Should -Be '8.7.6'
    }

    Context 'Invoke-OSyncManifestRefresh' {
        BeforeEach {
            Mock Read-Host { throw 'Refresh must never prompt' }
        }

        It 'refreshes npm and enabled bun using their own installed inventories without prompts' -Tag Fast {
            Mock Get-OSyncInstalledNpm { @([pscustomobject]@{ Name = '@scope/demo'; Version = '2.0' }) }
            Mock Get-OSyncInstalledBun { @([pscustomobject]@{ Name = 'bun-only'; Version = '3.0' }) }
            $bunPath = Join-Path $TestDrive 'bun.txt'
            [IO.File]::WriteAllText($path, '@scope/demo@1.0')
            [IO.File]::WriteAllText($bunPath, 'bun-only@1.0')
            $config = [pscustomobject]@{
                role      = 'A'
                repoRoot  = (Join-Path $TestDrive 'repo-npm')
                toolRoot  = "$TestDrive"
                paths     = [pscustomobject]@{ npmList = $path; bunList = $bunPath }
                pins      = [pscustomobject]@{ bun = [pscustomobject]@{ version = '1' } }
            }
            Invoke-OSyncManifestRefresh -Config $config -Category npm
            [IO.File]::ReadAllText($path) | Should -Be '@scope/demo@2.0'
            [IO.File]::ReadAllText($bunPath) | Should -Be 'bun-only@3.0'
        }

        It 'does not collect bun when its list is absent, empty or disabled' -Tag Fast -ForEach @('absent', 'empty', 'disabled') {
            Mock Get-OSyncInstalledNpm { @([pscustomobject]@{ Name = '@scope/demo'; Version = '2.0' }) }
            Mock Get-OSyncInstalledBun { @() }
            $bunPath = Join-Path $TestDrive 'optional-bun.txt'
            [IO.File]::WriteAllText($path, '@scope/demo@1.0')
            $pins = [pscustomobject]@{ bun = [pscustomobject]@{ version = '1' } }
            if ($_ -eq 'disabled') { $pins = [pscustomobject]@{} }
            $config = [pscustomobject]@{
                role     = 'A'
                repoRoot = (Join-Path $TestDrive 'repo-bun-skip')
                toolRoot = "$TestDrive"
                paths    = [pscustomobject]@{ npmList = $path; bunList = $bunPath }
                pins     = $pins
            }
            if ($_ -eq 'empty') { [IO.File]::WriteAllText($bunPath, '# empty') }
            Invoke-OSyncManifestRefresh -Config $config -Category npm
            Should -Invoke Get-OSyncInstalledBun -Times 0 -Exactly
        }

        It 'refreshes runtime whitelist from installed winget versions' -Tag Fast {
            Mock Get-OSyncInstalledWinget { @([pscustomobject]@{ Id = 'Vendor.App'; Version = '2.0' }) }
            Mock Get-OSyncLatestWingetVersion { '9.9.9' }
            [IO.File]::WriteAllText($path, 'Vendor.App@1.0')
            $config = [pscustomobject]@{
                role     = 'A'
                repoRoot = (Join-Path $TestDrive 'repo-runtime-installed')
                toolRoot = "$TestDrive"
                paths    = [pscustomobject]@{ runtimeWhitelist = $path }
            }
            Invoke-OSyncManifestRefresh -Config $config -Category runtime
            [IO.File]::ReadAllText($path) | Should -Be 'Vendor.App@2.0'
            Should -Invoke Get-OSyncLatestWingetVersion -Times 0 -Exactly
        }

        It 'resolves the current latest version for runtime entries not installed on A' -Tag Fast {
            Mock Get-OSyncInstalledWinget { @([pscustomobject]@{ Id = 'Vendor.App'; Version = '2.0' }) }
            Mock Get-OSyncLatestWingetVersion { param($Id) if ($Id -eq 'Vendor.Latest') { return '7.8.9' } return '0.0.0' }
            [IO.File]::WriteAllText($path, "Vendor.App@1.0`nVendor.Latest@0.1")
            $config = [pscustomobject]@{
                role     = 'A'
                repoRoot = (Join-Path $TestDrive 'repo-runtime-latest')
                toolRoot = "$TestDrive"
                paths    = [pscustomobject]@{ runtimeWhitelist = $path }
            }

            Invoke-OSyncManifestRefresh -Config $config -Category runtime

            [IO.File]::ReadAllText($path) | Should -Be "Vendor.App@2.0`nVendor.Latest@7.8.9"
            Should -Invoke Get-OSyncLatestWingetVersion -Times 1 -Exactly -ParameterFilter { $Id -eq 'Vendor.Latest' }
        }

        It 'propagates collection failures without rewriting the existing manifest' -Tag Fast {
            Mock Get-OSyncInstalledPip { throw 'collector unavailable' }
            [IO.File]::WriteAllText($path, 'demo==1.0')
            $config = [pscustomobject]@{
                role     = 'A'
                repoRoot = (Join-Path $TestDrive 'repo-pip-fail')
                toolRoot = "$TestDrive"
                paths    = [pscustomobject]@{ requirements = $path }
            }
            { Invoke-OSyncManifestRefresh -Config $config -Category pip } | Should -Throw '*collector unavailable*'
            [IO.File]::ReadAllText($path) | Should -Be 'demo==1.0'
        }
    }
}
