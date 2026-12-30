#Requires -Version 5.1
<#
.SYNOPSIS
    Pester 5 unit tests for src\lib\PipApply.ps1 - the B-side pip offline
    apply (--no-index wheel-repo install).

.DESCRIPTION
    Invoke-OSyncPipApply orchestration mocks Resolve-OSyncApplyPython /
    Invoke-OSyncPipInstall / Invoke-OSyncPipList at the process boundary and
    uses REAL state/logging under $TestDrive (Fast). Invoke-OSyncPipInstall /
    Invoke-OSyncPipList wrapper tests run TestDrive .cmd stubs via cmd.exe
    (local process seam, Medium) to verify exit codes and stderr capture;
    they never invoke real Python or the network. Machine PATH resolution
    mocks Get-OSyncMachinePath and never reads the real registry.

    Run:
      powershell -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester tests\PipApply.Tests.ps1 -PassThru"
      pwsh      -NoProfile -Command "Invoke-Pester tests\PipApply.Tests.ps1 -PassThru"

.NOTES
    Pester 5 runs BeforeAll/It in their own script scopes: the lib files are
    dot-sourced and helper functions are defined INSIDE BeforeAll; data shared
    with the It blocks uses $script: scope (same pattern as the other test
    files in this plan).
#>

Describe 'PipApply' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\Logging.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\State.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipExport.ps1')
        . (Join-Path $PSScriptRoot '..\src\lib\PipApply.ps1')

        # Work copy: <work>\pip\requirements.txt (the todo-7 export product
        # shape - wheels + requirements.txt in the pip category dir).
        $script:WorkDir = Join-Path $TestDrive 'work'
        New-Item -ItemType Directory -Path (Join-Path $script:WorkDir 'pip') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:WorkDir 'pip\requirements.txt') -Value @('six==1.17.0', 'isodate==0.7.2') -Encoding UTF8

        # Minimal valid config shape consumed by Invoke-OSyncPipApply
        # (Get-OSyncConfig validation is todo-11 territory).
        function New-OTestConfig {
            param(
                [bool]$UpgradeOnApply = $true,
                [string]$StateDir = (Join-Path $TestDrive 'state')
            )
            return [pscustomobject]@{
                role     = 'B'
                stateDir = $StateDir
                pip      = [pscustomobject]@{ upgradeOnApply = $UpgradeOnApply }
            }
        }

        # The exact command the plan pins (todo 14):
        #   python -m pip install --no-index --find-links=<WorkDir>\pip
        #       -r <WorkDir>\pip\requirements.txt [--upgrade]
        $script:ExpectedBase = @(
            '-m', 'pip', 'install',
            '--no-index',
            '--find-links', (Join-Path $script:WorkDir 'pip'),
            '-r', (Join-Path $script:WorkDir 'pip\requirements.txt')
        )
    }

    Context 'Get-OSyncPipApplyArgs - command assembly' {
        It 'assembles the pinned offline command without --upgrade by default' -Tag 'Fast' {
            $args = Get-OSyncPipApplyArgs -WorkDir $script:WorkDir -UpgradeOnApply $false
            ($args -join ' ') | Should -Be ($script:ExpectedBase -join ' ')
            $args | Should -Contain '--no-index'
            $args | Should -Not -Contain '--upgrade'
        }

        It 'appends --upgrade when UpgradeOnApply is true' -Tag 'Fast' {
            $args = Get-OSyncPipApplyArgs -WorkDir $script:WorkDir -UpgradeOnApply $true
            $args | Should -Contain '--upgrade'
            ($args -join ' ') | Should -Be (($script:ExpectedBase + '--upgrade') -join ' ')
        }

        It 'points --find-links and -r at the WorkDir pip directory' -Tag 'Fast' {
            $args = Get-OSyncPipApplyArgs -WorkDir $script:WorkDir -UpgradeOnApply $false
            $i = [array]::IndexOf($args, '--find-links')
            $i | Should -BeGreaterThan 0
            $args[$i + 1] | Should -Be (Join-Path $script:WorkDir 'pip')
            $j = [array]::IndexOf($args, '-r')
            $j | Should -BeGreaterThan 0
            $args[$j + 1] | Should -Be (Join-Path $script:WorkDir 'pip\requirements.txt')
        }

        It 'never contains --index-url or any network source parameter' -Tag 'Fast' {
            $args = Get-OSyncPipApplyArgs -WorkDir $script:WorkDir -UpgradeOnApply $true
            $joined = $args -join ' '
            $joined | Should -Not -Match '--index-url'
            $joined | Should -Not -Match '--extra-index-url'
            $joined | Should -Not -Match 'https?://'
        }
    }

    Context 'Resolve-OSyncApplyPython - HKLM machine PATH re-derivation' {
        It 'resolves python.exe from the HKLM machine PATH' -Tag 'Fast' {
            Mock Get-OSyncMachinePath { 'C:\tools;C:\Program Files\Python312' }
            Mock Test-OSyncPythonInterpreter {
                param([string]$PythonPath)
                return ($PythonPath -eq 'C:\Program Files\Python312\python.exe')
            }
            Resolve-OSyncApplyPython | Should -Be 'C:\Program Files\Python312\python.exe'
        }

        It 'skips machine PATH directories without a working python.exe' -Tag 'Fast' {
            Mock Get-OSyncMachinePath { 'C:\no-python;C:\Program Files\Python312' }
            Mock Test-OSyncPythonInterpreter {
                param([string]$PythonPath)
                return ($PythonPath -eq 'C:\Program Files\Python312\python.exe')
            }
            Resolve-OSyncApplyPython | Should -Be 'C:\Program Files\Python312\python.exe'
        }

        It 'falls back to the pinned C:\Program Files\Python312\python.exe when the machine PATH has no python' -Tag 'Fast' {
            Mock Get-OSyncMachinePath { 'C:\tools' }
            Mock Test-OSyncPythonInterpreter {
                param([string]$PythonPath)
                return ($PythonPath -eq 'C:\Program Files\Python312\python.exe')
            }
            Resolve-OSyncApplyPython | Should -Be 'C:\Program Files\Python312\python.exe'
        }

        It 'throws an explicit error mentioning the bootstrap when nothing resolves' -Tag 'Fast' {
            Mock Get-OSyncMachinePath { 'C:\tools' }
            Mock Test-OSyncPythonInterpreter { $false }
            { Resolve-OSyncApplyPython } | Should -Throw -ExpectedMessage '*bootstrap*'
        }

        It 'throws when the machine PATH cannot be read' -Tag 'Fast' {
            Mock Get-OSyncMachinePath { $null }
            Mock Test-OSyncPythonInterpreter { $false }
            { Resolve-OSyncApplyPython } | Should -Throw -ExpectedMessage '*bootstrap*'
        }
    }

    Context 'Invoke-OSyncPipInstall / Invoke-OSyncPipList (TestDrive .cmd process seam)' {
        It 'captures native stderr without throwing under ErrorActionPreference=Stop' -Tag 'Medium' {
            # A .cmd that writes to stderr and exits 0 stands in for pip's
            # progress/warning chatter. With EAP=Stop, PS 5.1 would otherwise
            # turn that stderr into a terminating NativeCommandError.
            $stubPy = Join-Path $TestDrive 'stubpy.cmd'
            Set-Content -LiteralPath $stubPy -Value @('@echo some-stderr-text 1>&2', '@exit /b 0') -Encoding ASCII
            $savedEap = $ErrorActionPreference
            $ErrorActionPreference = 'Stop'
            try {
                $r = Invoke-OSyncPipInstall -PythonPath $stubPy -Arguments @('-m', 'pip', 'install', '--no-index')
                $r.ExitCode | Should -Be 0
                $r.Output | Should -BeLike '*some-stderr-text*'
            }
            finally {
                $ErrorActionPreference = $savedEap
            }
        }

        It 'reports a non-zero exit code from the native call' -Tag 'Medium' {
            $stubPy = Join-Path $TestDrive 'failpy.cmd'
            Set-Content -LiteralPath $stubPy -Value '@exit /b 7' -Encoding ASCII
            $r = Invoke-OSyncPipList -PythonPath $stubPy
            $r.ExitCode | Should -Be 7
        }
    }

    Context 'Invoke-OSyncPipApply (mocked python invocation)' {
        It 'installs with the assembled args and writes the pip list snapshot to state.pip' -Tag 'Fast' {
            Mock Resolve-OSyncApplyPython { 'C:\Program Files\Python312\python.exe' }
            Mock Invoke-OSyncPipInstall {
                param([string]$PythonPath, [string[]]$Arguments)
                $script:CapturedInstallArgs = @($Arguments)
                return [pscustomobject]@{ ExitCode = 0; Output = 'Successfully installed six-1.17.0 isodate-0.7.2' }
            }
            Mock Invoke-OSyncPipList {
                return [pscustomobject]@{
                    ExitCode = 0
                    Output   = '[{"name":"pip","version":"25.0.1"},{"name":"six","version":"1.17.0"},{"name":"isodate","version":"0.7.2"}]'
                }
            }

            $cfg = New-OTestConfig
            $result = Invoke-OSyncPipApply -WorkDir $script:WorkDir -Config $cfg

            $result.status | Should -Be 'ok'
            $result.packages | Should -Be 3
            ($script:CapturedInstallArgs -join ' ') | Should -Be (($script:ExpectedBase + '--upgrade') -join ' ')

            $state = Get-OSyncState -Category pip -StateDir $cfg.stateDir
            $state.pip['six'].version | Should -Be '1.17.0'
            $state.pip['isodate'].version | Should -Be '0.7.2'
            $state.pip['pip'].version | Should -Be '25.0.1'
        }

        It 'omits --upgrade when config.pip.upgradeOnApply is false' -Tag 'Fast' {
            Mock Resolve-OSyncApplyPython { 'python.exe' }
            Mock Invoke-OSyncPipInstall {
                param([string]$PythonPath, [string[]]$Arguments)
                $script:CapturedNoUpgradeArgs = @($Arguments)
                return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
            }
            Mock Invoke-OSyncPipList { return [pscustomobject]@{ ExitCode = 0; Output = '[]' } }

            $null = Invoke-OSyncPipApply -WorkDir $script:WorkDir -Config (New-OTestConfig -UpgradeOnApply $false)
            ($script:CapturedNoUpgradeArgs -join ' ') | Should -Be ($script:ExpectedBase -join ' ')
        }

        It 'does NOT update state and throws when pip install fails' -Tag 'Fast' {
            Mock Resolve-OSyncApplyPython { 'python.exe' }
            Mock Invoke-OSyncPipInstall {
                return [pscustomobject]@{
                    ExitCode = 1
                    Output   = 'ERROR: Could not find a version that satisfies the requirement six==1.17.0 (from versions: none)'
                }
            }
            # Behavior-based guard (learnings: Should -Invoke -Times can see
            # stale history across re-mocks): the snapshot must never run.
            Mock Invoke-OSyncPipList { throw 'Invoke-OSyncPipList must not be called on install failure' }

            # Dedicated state dir: the happy-path test already wrote records
            # into the shared default $TestDrive\state.
            $cfg = New-OTestConfig -StateDir (Join-Path $TestDrive 'state-fail-install')
            { Invoke-OSyncPipApply -WorkDir $script:WorkDir -Config $cfg } |
                Should -Throw -ExpectedMessage '*pip install failed*exit code 1*state NOT updated*'

            $state = Get-OSyncState -Category pip -StateDir $cfg.stateDir
            $state.pip.Keys.Count | Should -Be 0
        }

        It 'does NOT update state and throws when the pip list snapshot fails' -Tag 'Fast' {
            Mock Resolve-OSyncApplyPython { 'python.exe' }
            Mock Invoke-OSyncPipInstall { return [pscustomobject]@{ ExitCode = 0; Output = 'ok' } }
            Mock Invoke-OSyncPipList { return [pscustomobject]@{ ExitCode = 2; Output = 'ERROR: broken' } }

            $cfg = New-OTestConfig -StateDir (Join-Path $TestDrive 'state-fail-list')
            { Invoke-OSyncPipApply -WorkDir $script:WorkDir -Config $cfg } |
                Should -Throw -ExpectedMessage '*pip list*state NOT updated*'

            $state = Get-OSyncState -Category pip -StateDir $cfg.stateDir
            $state.pip.Keys.Count | Should -Be 0
        }

        It 'throws mentioning the bootstrap when no python can be resolved' -Tag 'Fast' {
            Mock Resolve-OSyncApplyPython { throw 'Resolve-OSyncApplyPython: no usable python interpreter found ... bootstrap ... incomplete' }
            { Invoke-OSyncPipApply -WorkDir $script:WorkDir -Config (New-OTestConfig) } |
                Should -Throw -ExpectedMessage '*bootstrap*'
        }

        It 'throws when requirements.txt is missing from the work copy' -Tag 'Fast' {
            $badWork = Join-Path $TestDrive 'no-requirements'
            { Invoke-OSyncPipApply -WorkDir $badWork -Config (New-OTestConfig) } |
                Should -Throw -ExpectedMessage '*requirements.txt*'
        }

        It 'uses the -PythonPath override (QA seam) without consulting the machine PATH' -Tag 'Fast' {
            Mock Resolve-OSyncApplyPython { throw 'Resolve-OSyncApplyPython must not be called when -PythonPath is given' }
            Mock Test-OSyncPythonInterpreter { $true }
            Mock Invoke-OSyncPipInstall {
                param([string]$PythonPath, [string[]]$Arguments)
                $script:CapturedOverridePython = $PythonPath
                return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
            }
            Mock Invoke-OSyncPipList { return [pscustomobject]@{ ExitCode = 0; Output = '[]' } }

            $null = Invoke-OSyncPipApply -WorkDir $script:WorkDir -Config (New-OTestConfig) -PythonPath 'C:\venv\Scripts\python.exe'
            $script:CapturedOverridePython | Should -Be 'C:\venv\Scripts\python.exe'
        }

        It 'rejects an unusable -PythonPath override' -Tag 'Fast' {
            Mock Test-OSyncPythonInterpreter { $false }
            { Invoke-OSyncPipApply -WorkDir $script:WorkDir -Config (New-OTestConfig) -PythonPath 'C:\nope\python.exe' } |
                Should -Throw -ExpectedMessage '*override*'
        }

        It 'returns a SINGLE summary object - no leaked log paths in the pipeline' -Tag 'Fast' {
            # Regression: Write-OSyncLog RETURNS the JSONL path string; a bare
            # call leaks it into the success stream and the caller would get
            # [logpath, logpath, ..., summary] instead of the summary.
            Mock Resolve-OSyncApplyPython { 'python.exe' }
            Mock Invoke-OSyncPipInstall { return [pscustomobject]@{ ExitCode = 0; Output = 'ok' } }
            Mock Invoke-OSyncPipList { return [pscustomobject]@{ ExitCode = 0; Output = '[{"name":"six","version":"1.17.0"}]' } }

            $result = Invoke-OSyncPipApply -WorkDir $script:WorkDir -Config (New-OTestConfig)
            $result -is [System.Array] | Should -BeFalse
            $result.GetType().Name | Should -Be 'PSCustomObject'
            @($result).Count | Should -Be 1
            ($result | Where-Object { $_ -is [string] }) | Should -BeNullOrEmpty
        }
    }

    Context 'ConvertFrom-OSyncPipListOutput - pure output parsing (0 mocks)' {
        It 'locates the JSON array line among interleaved stderr and returns entries' -Tag 'Fast' {
            $out = "WARNING: upgrade notice`r`n  [{`"name`":`"six`",`"version`":`"1.17.0`"}]`r`n"
            $items = @(ConvertFrom-OSyncPipListOutput -Output $out)
            $items.Count | Should -Be 1
            $items[0].name | Should -Be 'six'
            $items[0].version | Should -Be '1.17.0'
        }

        It 'returns an empty array for an empty pip list' -Tag 'Fast' {
            @(ConvertFrom-OSyncPipListOutput -Output '[]').Count | Should -Be 0
        }

        It 'throws when no JSON array line is present' -Tag 'Fast' {
            { ConvertFrom-OSyncPipListOutput -Output 'ERROR: broken' } |
                Should -Throw -ExpectedMessage '*could not locate the JSON array*'
        }

        It 'throws a descriptive error when the JSON array is malformed' -Tag 'Fast' {
            { ConvertFrom-OSyncPipListOutput -Output '[{bad json]' } |
                Should -Throw -ExpectedMessage '*not valid JSON*'
        }
    }

    Context 'Get-OSyncPipApplyStep - pure install/list to state/error mapping (0 mocks)' {
        It 'install failure -> FailInstall with empty snapshot, state NOT updated error and original output' -Tag 'Fast' {
            $s = Get-OSyncPipApplyStep -InstallResult ([pscustomobject]@{ ExitCode = 1; Output = 'ERROR: no wheel' })
            $s.Action | Should -Be 'FailInstall'
            $s.ExitCode | Should -Be 1
            $s.Output | Should -Be 'ERROR: no wheel'
            $s.Snapshot.Count | Should -Be 0
            $s.ErrorMessage | Should -BeLike '*pip install failed*exit code 1*state NOT updated*'
        }

        It 'install success without a list result -> RunList (list stage must still run)' -Tag 'Fast' {
            $s = Get-OSyncPipApplyStep -InstallResult ([pscustomobject]@{ ExitCode = 0; Output = 'ok' })
            $s.Action | Should -Be 'RunList'
            $s.Snapshot.Count | Should -Be 0
        }

        It 'list failure after successful install -> FailList with empty snapshot and state NOT updated error' -Tag 'Fast' {
            $s = Get-OSyncPipApplyStep -InstallResult ([pscustomobject]@{ ExitCode = 0; Output = 'ok' }) `
                -ListResult ([pscustomobject]@{ ExitCode = 2; Output = 'ERROR: broken' })
            $s.Action | Should -Be 'FailList'
            $s.ExitCode | Should -Be 2
            $s.Snapshot.Count | Should -Be 0
            $s.ErrorMessage | Should -BeLike '*pip list*state NOT updated*'
        }

        It 'both exit 0 -> RecordState with the parsed package snapshot' -Tag 'Fast' {
            $s = Get-OSyncPipApplyStep -InstallResult ([pscustomobject]@{ ExitCode = 0; Output = 'ok' }) `
                -ListResult ([pscustomobject]@{ ExitCode = 0; Output = '[{"name":"six","version":"1.17.0"}]' })
            $s.Action | Should -Be 'RecordState'
            $s.Snapshot.Count | Should -Be 1
            $s.Snapshot[0].name | Should -Be 'six'
            $s.Snapshot[0].version | Should -Be '1.17.0'
        }
    }
}