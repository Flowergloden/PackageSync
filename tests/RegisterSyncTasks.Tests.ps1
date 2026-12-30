#Requires -Version 5.1
# RegisterSyncTasks.Tests.ps1 - Pester 5 tests for src\Register-SyncTasks.ps1
# (winget-user-first-scope-migration):
#   - the packages task defaults to the registering ADMIN USER (S4U/Highest);
#   - SYSTEM remains an EXPLICIT choice (ServiceAccount/Highest);
#   - the packages action pins -Category winget,pip,npm AND -NonInteractive.
#
# The script is dot-sourced with the ScheduledTask cmdlets overridden by plain
# functions (Pester Mock does not intercept Register-ScheduledTask for
# dot-sourced code on Pester 5.9 / PS 5.1 - verified by probe); the script's
# Role switch runs on load, so assertions inspect what the overrides captured.

Describe 'Register-SyncTasks -Role B (packages principal + non-interactive)' {
    BeforeAll {
        $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
        $script:scriptPath = Join-Path $repoRoot 'src\Register-SyncTasks.ps1'

        # A B-role config with a TEMP stateDir (never the real C:\ProgramData)
        # and the micro launcher the script requires.
        $script:stateDir = Join-Path $TestDrive 'state'
        New-Item -ItemType Directory -Path (Join-Path $script:stateDir 'bin') -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $script:stateDir 'bin\launch-apply.ps1'), "# launcher`n", (New-Object System.Text.UTF8Encoding($true)))
        $cfgObj = Get-Content -LiteralPath (Join-Path $repoRoot 'config\packagesync.b.json') -Raw | ConvertFrom-Json
        $cfgObj.stateDir = $script:stateDir
        $script:cfgPath = Join-Path $TestDrive 'packagesync.b.json'
        ($cfgObj | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $script:cfgPath -Encoding UTF8

        # Capture everything the script feeds into the task cmdlets.
        $script:registered = @{}

        function New-ScheduledTaskAction {
            param($Execute, $Argument, $WorkingDirectory)
            return [pscustomobject]@{ Execute = $Execute; Arguments = $Argument; WorkingDirectory = $WorkingDirectory }
        }
        function New-ScheduledTaskTrigger {
            param(
                [switch]$AtStartup,
                [switch]$AtLogOn,
                [switch]$Once,
                [switch]$Daily,
                $At,
                $User,
                $RepetitionInterval,
                $RepetitionDuration
            )
            $boundary = $null
            if ($null -ne $At) {
                $boundary = ([datetime]$At).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss')
            }
            return [pscustomobject]@{
                AtStartup          = [bool]$AtStartup
                AtLogOn            = [bool]$AtLogOn
                Once               = [bool]$Once
                Daily              = [bool]$Daily
                At                 = $At
                User               = $User
                StartBoundary      = $boundary
                RepetitionInterval = $RepetitionInterval
                RepetitionDuration = $RepetitionDuration
            }
        }
        function New-ScheduledTaskPrincipal {
            param($UserId, $LogonType, $RunLevel)
            return [pscustomobject]@{ UserId = $UserId; LogonType = $LogonType; RunLevel = $RunLevel }
        }
        function New-ScheduledTaskSettingsSet { return [pscustomobject]@{ MultipleInstances = 'IgnoreNew' } }
        function Register-ScheduledTask {
            param($TaskName, $Action, $Trigger, $Principal, $Settings)
            $script:registered[$TaskName] = [pscustomobject]@{
                Action    = $Action
                Triggers  = @($Trigger)
                Principal = $Principal
                Settings  = $Settings
            }
            return $script:registered[$TaskName]
        }
        function Get-ScheduledTask {
            param($TaskName)
            $r = $script:registered[$TaskName]
            return [pscustomobject]@{
                State     = 'Ready'
                Principal = $r.Principal
                Actions   = @($r.Action)
                Triggers  = $r.Triggers
            }
        }
    }

    It 'default registration uses the admin User (S4U / Highest) and pins -Category + -NonInteractive' -Tag Fast {
        $script:registered = @{}
        . $script:scriptPath -Role B -ConfigPath $script:cfgPath -Tasks Packages

        $pkg = $script:registered['PakageSync-Apply-Packages']
        $pkg | Should -Not -BeNullOrEmpty
        # Principal: registering admin, S4U, Highest.
        $pkg.Principal.UserId | Should -Be "$env:USERDOMAIN\$env:USERNAME"
        $pkg.Principal.LogonType | Should -Be 'S4U'
        $pkg.Principal.RunLevel | Should -Be 'Highest'
        # Action: packages categories + explicit non-interactive apply.
        $pkg.Action.Arguments | Should -BeLike '*"-Category" "winget,pip,npm"*'
        $pkg.Action.Arguments | Should -BeLike '*"-NonInteractive"*'
        # AtStartup + 4-hourly anchors (00:00 default anchor, 4 h repetition).
        $pkg.Triggers.Count | Should -Be 2
        $startupTriggers = @($pkg.Triggers | Where-Object { $_.AtStartup })
        $startupTriggers.Count | Should -Be 1
        $repeatTriggers = @($pkg.Triggers | Where-Object { $_.Once })
        $repeatTriggers.Count | Should -Be 1
        $repeatTriggers[0].AtStartup | Should -Be $false
        ([datetime]$repeatTriggers[0].At).TimeOfDay | Should -Be ([TimeSpan]::Zero)
        $repeatTriggers[0].RepetitionInterval | Should -Be (New-TimeSpan -Hours 4)
        $repeatTriggers[0].RepetitionDuration | Should -Be (New-TimeSpan -Days 3650)
    }

    It 'explicit -PackagesTaskPrincipal SYSTEM keeps ServiceAccount / Highest' -Tag Fast {
        $script:registered = @{}
        . $script:scriptPath -Role B -ConfigPath $script:cfgPath -Tasks Packages -PackagesTaskPrincipal SYSTEM

        $pkg = $script:registered['PakageSync-Apply-Packages']
        $pkg.Principal.UserId | Should -Be 'SYSTEM'
        $pkg.Principal.LogonType | Should -Be 'ServiceAccount'
        $pkg.Principal.RunLevel | Should -Be 'Highest'
        # Non-interactive packages apply is pinned for SYSTEM too.
        $pkg.Action.Arguments | Should -BeLike '*"-NonInteractive"*'
    }
}
