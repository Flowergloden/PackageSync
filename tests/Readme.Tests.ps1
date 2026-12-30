#Requires -Version 5.1
# Readme.Tests.ps1 - Pester 5 contract guard for README.md (operations manual).
#
# Asserts core section heading identity/uniqueness, behavioral criteria of key
# known limitations, OpenSpec operational contracts (package-apply-principal,
# winget-install-scope), same-line CLI examples matching on-disk script params,
# and the speed-tier runner documentation.
#
# QA seam (in-memory only): each checker accepts raw Markdown text, so failure
# scenarios mutate string copies and assert problems are reported without
# touching the repository file or environment variables.

Describe 'README.md operations manual contract' {
    BeforeAll {
        $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
        $script:ReadmePath = [System.IO.Path]::GetFullPath((Join-Path $repoRoot 'README.md'))
        if (-not (Test-Path -LiteralPath $script:ReadmePath -PathType Leaf)) {
            throw "README not found at '$script:ReadmePath'"
        }
        $script:ReadmeContent = [System.IO.File]::ReadAllText($script:ReadmePath)

        function Test-ReadmeAnyLine {
            param([string]$Text, [string[]]$Patterns)
            $lines = $Text -split "\r?\n"
            foreach ($line in $lines) {
                $ok = $true
                foreach ($p in $Patterns) {
                    if ($line -notmatch $p) { $ok = $false; break }
                }
                if ($ok) { return $true }
            }
            return $false
        }

        function Get-ReadmeHeadingProblems {
            param([string]$Text)
            $problems = New-Object System.Collections.Generic.List[string]
            $lines = $Text -split "\r?\n"
            $headingLines = @($lines | Where-Object { $_ -match '^#{2,3}\s+' })

            # Match section number + topic keywords, not full parenthetical wording.
            $required = @(
                @{ Label = '## 一、架构总览'; Pattern = '^##\s+一、架构总览' }
                @{ Label = '## 二、威胁模型'; Pattern = '^##\s+二、威胁模型' }
                @{ Label = '## 三、首次部署'; Pattern = '^##\s+三、首次部署' }
                @{ Label = '## 四、清单编辑指南'; Pattern = '^##\s+四、清单编辑指南' }
                @{ Label = '## 五、运维手册'; Pattern = '^##\s+五、运维手册' }
                @{ Label = '## 六、已知限制'; Pattern = '^##\s+六、已知限制' }
                @{ Label = '## 七、测试与速度分级'; Pattern = '^##\s+七、.*测试.*速度分级' }
                @{ Label = '### 3.1 A 端'; Pattern = '^###\s+3\.1\s.*A' }
                @{ Label = '### 3.2 B 端'; Pattern = '^###\s+3\.2\s.*B' }
                @{ Label = '### 3.3 降级路径'; Pattern = '^###\s+3\.3\s.*降级' }
                @{ Label = '### 4.1 winget'; Pattern = '^###\s+4\.1\s+winget' }
                @{ Label = '### 4.2 pip'; Pattern = '^###\s+4\.2\s+pip' }
                @{ Label = '### 4.3 npm'; Pattern = '^###\s+4\.3\s+npm' }
                @{ Label = '### 4.4 chezmoi'; Pattern = '^###\s+4\.4\s+chezmoi' }
                @{ Label = '### 4.5 bun'; Pattern = '^###\s+4\.5\s+bun' }
                @{ Label = '### 4.6 npm 本地私有包'; Pattern = '^###\s+4\.6\s+npm\s+本地私有包' }
                @{ Label = '### 4.7 pip 本地'; Pattern = '^###\s+4\.7\s+pip\s+本地' }
                @{ Label = '### 5.1 日志'; Pattern = '^###\s+5\.1\s+日志' }
                @{ Label = '### 5.2 手动运行'; Pattern = '^###\s+5\.2\s+手动运行' }
                @{ Label = '### 5.3 dotfiles'; Pattern = '^###\s+5\.3\s+dotfiles' }
                @{ Label = '### 5.4 下载失败'; Pattern = '^###\s+5\.4\s+下载失败' }
                @{ Label = '### 5.5 端口占用'; Pattern = '^###\s+5\.5\s+端口占用' }
                @{ Label = '### 5.6 运行时钉版'; Pattern = '^###\s+5\.6\s+运行时钉版' }
                @{ Label = '### 5.7 工具本体'; Pattern = '^###\s+5\.7\s+工具本体' }
            )

            foreach ($item in $required) {
                $hits = @($headingLines | Where-Object { $_ -match $item.Pattern })
                if ($hits.Count -ne 1) {
                    $problems.Add("Section '$($item.Label)' must match exactly 1 heading line, found $($hits.Count)")
                }
            }

            $topDuplicates = @($lines | Where-Object { $_ -match '^##\s+' } | Group-Object | Where-Object { $_.Count -gt 1 })
            foreach ($dup in $topDuplicates) {
                $problems.Add("Duplicate H2 heading: $($dup.Name)")
            }

            return @($problems.ToArray())
        }

        function Get-ReadmeLimitationProblems {
            param([string]$Text)
            $problems = New-Object System.Collections.Generic.List[string]
            $lines = $Text -split "\r?\n"
            $lLines = @($lines | Where-Object { $_ -match '^\s*\d+\.\s+\*\*L\d+' })

            $byId = @{}
            $counts = @{}
            foreach ($line in $lLines) {
                if ($line -match '^\s*\d+\.\s+\*\*L(\d+)') {
                    $id = [int]$Matches[1]
                    if (-not $counts.ContainsKey($id)) { $counts[$id] = 0; $byId[$id] = $line }
                    $counts[$id] = [int]$counts[$id] + 1
                }
            }

            foreach ($id in 1..27) {
                $cnt = if ($counts.ContainsKey($id)) { [int]$counts[$id] } else { 0 }
                if ($cnt -ne 1) { $problems.Add("Expected L$id exactly once, found $cnt times") }
            }

            # Behavioral criteria phrases (not topic label prefixes).
            $criteria = @(
                @{ Id = 1; Keywords = @('合成', 'fixture', '未经真实') }
                @{ Id = 4; Keywords = @('PATH', 'python.exe', '可解析') }
                @{ Id = 5; Keywords = @('source', '日志', '不阻断') }
                @{ Id = 6; Keywords = @('3010', '1638', '成功') }
                @{ Id = 7; Keywords = @('8788', '4873', '4874', '重新导出') }
                @{ Id = 8; Keywords = @('config', '永不覆盖') }
                @{ Id = 9; Keywords = @('首轮', '跳过', '绝不覆盖') }
                @{ Id = 10; Keywords = @('退出非零', '自愈', '自动重装') }
                @{ Id = 12; Keywords = @('runtime\tool', '手工复制') }
                @{ Id = 15; Keywords = @('--manifest', '纯清单', 'yaml') }
                @{ Id = 20; Keywords = @('BUN_CONFIG_REGISTRY', 'bunfig.toml') }
                @{ Id = 25; Keywords = @('npm-packages.txt', '报错') }
                @{ Id = 27; Keywords = @('0x8A150010', '重试一次', '不降级') }
            )
            foreach ($c in $criteria) {
                if (-not $byId.ContainsKey([int]$c.Id)) { continue }
                $line = [string]$byId[[int]$c.Id]
                foreach ($kw in $c.Keywords) {
                    if (-not $line.Contains($kw)) {
                        $problems.Add("L$($c.Id) is missing behavioral phrase '$kw'")
                    }
                }
            }

            return @($problems.ToArray())
        }

        function Get-ReadmeOpsContractProblems {
            param([string]$Text)
            $problems = New-Object System.Collections.Generic.List[string]

            # OpenSpec package-apply-principal: default admin User (S4U/Highest, non-interactive),
            # SYSTEM only via explicit -PackagesTaskPrincipal SYSTEM (ServiceAccount/Highest).
            $packagesChecks = @(
                @{ Desc = 'default admin User S4U Highest non-interactive packages task with explicit SYSTEM option'; Patterns = @('PakageSync-Apply-Packages', '管理员 User', 'S4U', 'Highest', '-NonInteractive', '-PackagesTaskPrincipal SYSTEM') }
                @{ Desc = 'explicit SYSTEM ServiceAccount Highest semantics'; Patterns = @('SYSTEM', 'ServiceAccount', 'Highest') }
                @{ Desc = 'SYSTEM not a default or automatic fallback'; Patterns = @('SYSTEM', '显式运维选项', '自动回退') }
            )
            foreach ($chk in $packagesChecks) {
                if (-not (Test-ReadmeAnyLine -Text $Text -Patterns $chk.Patterns)) {
                    $problems.Add("Missing packages-principal contract: $($chk.Desc)")
                }
            }

            # OpenSpec winget-install-scope: user-first whitelist retry + no elevation for Scope:user/MSIX.
            $scopeChecks = @(
                @{ Desc = 'B-side delivered scope whitelist machine retry once and elevation ban'; Patterns = @('B 端按交付 scope 安装', '0x8A150010', '0x80070005', '重试一次', '禁止提升') }
                @{ Desc = 'legacy winget.scope config key tolerated but ignored'; Patterns = @('winget\.scope', '容忍', '不再读取') }
            )
            foreach ($chk in $scopeChecks) {
                if (-not (Test-ReadmeAnyLine -Text $Text -Patterns $chk.Patterns)) {
                    $problems.Add("Missing scope contract: $($chk.Desc)")
                }
            }

            return @($problems.ToArray())
        }

        function Get-ReadmeCliProblems {
            param([string]$Text)
            $problems = New-Object System.Collections.Generic.List[string]

            $cliChecks = @(
                @{ Desc = 'A-side export CLI with ConfigPath and Category on one command line'; Patterns = @('Export-OfflineRepo\.ps1.*-ConfigPath', '-Category\s+winget,pip,npm,dotfiles') }
                @{ Desc = 'B-side bootstrap CLI with -WhatIf on the same command line'; Patterns = @('Install-OfflineBootstrap\.ps1.*-WhatIf') }
                @{ Desc = 'Register-SyncTasks -Role A command line'; Patterns = @('Register-SyncTasks\.ps1.*-Role\s+A') }
                @{ Desc = 'Register-SyncTasks -Role B command line'; Patterns = @('Register-SyncTasks\.ps1.*-Role\s+B') }
                @{ Desc = 'Register-SyncTasks -PackagesTaskPrincipal command line'; Patterns = @('Register-SyncTasks\.ps1.*-PackagesTaskPrincipal') }
                @{ Desc = 'Invoke-OfflineApply with -Category and -WhatIf on the same command line'; Patterns = @('Invoke-OfflineApply\.ps1', '-Category', '-WhatIf') }
            )
            foreach ($chk in $cliChecks) {
                $found = Test-ReadmeAnyLine -Text $Text -Patterns $chk.Patterns
                if (-not $found) { $problems.Add("Missing CLI line documentation: $($chk.Desc)") }
            }

            if (-not (Test-ReadmeAnyLine -Text $Text -Patterns @('C:\\ProgramData\\PakageSync\\run\\logs'))) {
                $problems.Add('Missing B-side log location C:\ProgramData\PakageSync\run\logs')
            }

            return @($problems.ToArray())
        }

        function Get-ReadmeSpeedDocProblems {
            param([string]$Text)
            $problems = New-Object System.Collections.Generic.List[string]

            $literals = @(
                'Invoke-OSyncTests.ps1', '`Fast`', '`Medium`', '`Slow`',
                '-VerifyTags', '-Tier', '-E2E', '-Path', '-RunFullRegression',
                'Winget', 'Publish', 'PipNpm', 'Dotfiles', 'FailureMatrix',
                'Invoke-E2E', 'Windows PowerShell 5.1', 'PowerShell 7'
            )
            foreach ($lit in $literals) {
                if (-not $Text.Contains($lit)) { $problems.Add("Speed-tier doc missing '$lit'") }
            }

            if (-not (Test-ReadmeAnyLine -Text $Text -Patterns @('It', '-Tag'))) {
                $problems.Add('Speed-tier doc must mention tagging It with -Tag')
            }
            if (-not (Test-ReadmeAnyLine -Text $Text -Patterns @('Describe', 'Context'))) {
                $problems.Add('Speed-tier doc must mention Describe/Context container tag rule')
            }

            return @($problems.ToArray())
        }
    }

    Context 'mandatory section headings' {
        It 'contains every core section heading exactly once and no duplicate H2 headings' -Tag Fast {
            $problems = @(Get-ReadmeHeadingProblems -Text $script:ReadmeContent)
            $problems | Should -BeNullOrEmpty
        }

        It 'QA seam (in-memory): deleting 4.5 or duplicating 六 heading is detected without touching README.md' -Tag Fast {
            $deleted = (($script:ReadmeContent -split "\r?\n") | Where-Object { $_ -notmatch '^###\s+4\.5\s' }) -join "`n"
            @(Get-ReadmeHeadingProblems -Text $deleted).Count | Should -BeGreaterThan 0

            $duplicated = $script:ReadmeContent.Replace('## 六、已知限制', "## 六、已知限制`n`n## 六、已知限制")
            $dupProblems = @(Get-ReadmeHeadingProblems -Text $duplicated)
            @($dupProblems | Where-Object { $_ -match '六、已知限制' }).Count | Should -BeGreaterThan 0

            [System.IO.File]::ReadAllText($script:ReadmePath) | Should -Be $script:ReadmeContent
        }
    }

    Context 'known limitations and OpenSpec operational contracts' {
        It 'L1-L27 appear once each and key limitations keep behavioral criteria phrases' -Tag Fast {
            $problems = @(Get-ReadmeLimitationProblems -Text $script:ReadmeContent)
            $problems | Should -BeNullOrEmpty
        }

        It 'QA seam (in-memory): stripping L9/L10 to topic labels is detected' -Tag Fast {
            $stripped = (($script:ReadmeContent -split "\r?\n") | ForEach-Object {
                if ($_ -match '^\d+\.\s+\*\*L9\.') { '9. **L9. chezmoi 首轮语义**' }
                elseif ($_ -match '^\d+\.\s+\*\*L10\.') { '10. **L10. runtime 升级与修复分离**' }
                else { $_ }
            }) -join "`n"
            $problems = @(Get-ReadmeLimitationProblems -Text $stripped)
            @($problems | Where-Object { $_ -like 'L9 *' -or $_ -like 'L10 *' }).Count | Should -BeGreaterThan 0
        }

        It 'documents package-apply-principal and winget-install-scope operational contracts' -Tag Fast {
            $problems = @(Get-ReadmeOpsContractProblems -Text $script:ReadmeContent)
            $problems | Should -BeNullOrEmpty
        }
    }

    Context 'CLI surface matches on-disk scripts' {
        It 'documents each CLI flag set on the same command line and log location' -Tag Fast {
            $problems = @(Get-ReadmeCliProblems -Text $script:ReadmeContent)
            $problems | Should -BeNullOrEmpty
        }

        It 'QA seam (in-memory): splitting bootstrap -WhatIf onto another line is detected' -Tag Fast {
            $split = (($script:ReadmeContent -split "\r?\n") | ForEach-Object {
                if ($_ -match 'Install-OfflineBootstrap\.ps1 -WhatIf') { $_ -replace ' -WhatIf', '' }
                else { $_ }
            }) -join "`n"
            # -WhatIf still appears many times in README overall, but not with bootstrap on one line.
            $split.Contains('-WhatIf') | Should -BeTrue
            $problems = @(Get-ReadmeCliProblems -Text $split)
            @($problems | Where-Object { $_ -like '*bootstrap*' }).Count | Should -BeGreaterThan 0
        }

        It 'documented CLI switches exist as real script parameters' -Tag Fast {
            $srcDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
            $bootstrap = [System.IO.File]::ReadAllText((Join-Path $srcDir 'Install-OfflineBootstrap.ps1'))
            $apply = [System.IO.File]::ReadAllText((Join-Path $srcDir 'Invoke-OfflineApply.ps1'))
            $export = [System.IO.File]::ReadAllText((Join-Path $srcDir 'Export-OfflineRepo.ps1'))
            $tasks = [System.IO.File]::ReadAllText((Join-Path $srcDir 'Register-SyncTasks.ps1'))

            ($bootstrap -match '\[switch\]\$WhatIf') | Should -BeTrue
            ($apply -match '\[switch\]\$WhatIf') | Should -BeTrue
            ($apply -match '\$Category\b') | Should -BeTrue
            ($export -match '\$ConfigPath\b') | Should -BeTrue
            ($export -match '\$Category\b') | Should -BeTrue
            ($tasks -match '\$PackagesTaskPrincipal\b') | Should -BeTrue
        }
    }

    Context 'speed tier documentation' {
        It 'documents Invoke-OSyncTests.ps1 and Fast/Medium/Slow tiers with tagging rules' -Tag Fast {
            $problems = @(Get-ReadmeSpeedDocProblems -Text $script:ReadmeContent)
            $problems | Should -BeNullOrEmpty
        }
    }
}
