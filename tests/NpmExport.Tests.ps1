#Requires -Version 5.1
<#
  NpmExport.Tests.ps1 - Pester 5 tests for src\lib\NpmExport.ps1.

  Speed tiers: Fast tests run in-process (pure helpers, yml/list/state logic,
  and Export-OSyncNpm wiring with server/port/robocopy/Start-Sleep mocked and an
  in-process .ps1 fake for the one-shot tool install). Medium tests are local
  integrations that either execute the fake npm.cmd child process (which calls
  findstr) or bind/probe real loopback TcpListener/TcpClient ports. None of the
  tests start Verdaccio, access the network or touch real scheduled tasks.

  Run:
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester tests\NpmExport.Tests.ps1 -PassThru"
    pwsh      -NoProfile -Command "Invoke-Pester tests\NpmExport.Tests.ps1 -PassThru"
#>

BeforeAll {
    # Import the real module: it dot-sources every lib\*.ps1 (incl.
    # NpmExport.ps1 and its Util/Config/ManifestParse dependencies).
    Import-Module (Join-Path $PSScriptRoot '..\src\OfflineSync.psd1') -Force

    # One shared temp root per run; every test builds its own files.
    $script:neRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('osync-ne-tests-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:neRoot -Force | Out-Null

    # --- fake npm.cmd (dispatches on the arguments, output driven by env) ---
    #   args contain "engines"  -> echo %FAKE_NPM_ENGINES%
    #   args contain "version"  -> echo %FAKE_NPM_VERSION%
    #   anything else (install) -> exit silently with %FAKE_NPM_EXIT%
    $script:fakeBin = Join-Path $script:neRoot 'fake-bin'
    New-Item -ItemType Directory -Path $script:fakeBin -Force | Out-Null
    $fakeNpm = @'
@echo off
rem When FAKE_NPM_ARGSLOG is defined, append this invocation's args to it.
if defined FAKE_NPM_ARGSLOG echo %*>> "%FAKE_NPM_ARGSLOG%"
echo %* | findstr /C:"engines" >nul
if not errorlevel 1 goto engines
echo %* | findstr /C:"version" >nul
if not errorlevel 1 goto version
goto end
:engines
if defined FAKE_NPM_ENGINES echo %FAKE_NPM_ENGINES%
exit /b %FAKE_NPM_EXIT%
:version
if defined FAKE_NPM_VERSION echo %FAKE_NPM_VERSION%
exit /b %FAKE_NPM_EXIT%
:end
exit /b %FAKE_NPM_EXIT%
'@
    [System.IO.File]::WriteAllText((Join-Path $script:fakeBin 'npm.cmd'), $fakeNpm, [System.Text.Encoding]::ASCII)

    $script:neSavedEnv = @{}
    foreach ($name in @('PATH', 'FAKE_NPM_ENGINES', 'FAKE_NPM_VERSION', 'FAKE_NPM_EXIT', 'FAKE_NPM_ARGSLOG')) {
        $val = [Environment]::GetEnvironmentVariable($name, 'Process')
        $script:neSavedEnv[$name] = @{ Exists = ($null -ne $val); Value = $val }
    }
    $script:originalPath = $env:PATH
    $env:PATH = $script:fakeBin + ';' + $env:PATH

    # --- helpers (Pester 5 runs It blocks in child scopes of BeforeAll,
    # --- so functions must be defined here, not at file top level) ---

    function Reset-NewFakeEnv {
        $env:FAKE_NPM_ENGINES = $null
        $env:FAKE_NPM_VERSION = $null
        $env:FAKE_NPM_EXIT = $null
        $env:FAKE_NPM_ARGSLOG = $null
    }

    function New-NeTempFile {
        param([string]$Name, [string]$Content)
        $p = Join-Path $script:neRoot $Name
        $parent = Split-Path -Parent $p
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }
        [System.IO.File]::WriteAllText($p, $Content, (New-Object System.Text.UTF8Encoding($false)))
        return $p
    }

    # A config JSON shaped like the real config\packagesync.json (with the
    # pins.npm.verdaccioVersion value given) - used for Write-OSyncNpmPin
    # and Export-OSyncNpm tests.
    function New-NeConfigJson {
        param([string]$VerdaccioVersion)
        $text = @"
{
  "schemaVersion": 1,
  "role": "A",
  "repoRoot": "D:\\OfflineRepo",
  "stagingRoot": "D:\\PakageSync-staging",
  "httpPort": 8788,
  "verdaccioPort": 4873,
  "npm": {
    "aVerdaccioPort": 4874
  },
  "paths": {
    "runtimeWhitelist": "manifests\\runtime-winget.txt",
    "npmList": "manifests\\npm-packages.txt"
  },
  "pins": {
    "npm": {
      "verdaccioVersion": "$VerdaccioVersion"
    }
  }
}
"@
        return $text
    }

    # A synthetic in-memory config object for Export-OSyncNpm. All paths are
    # absolute so Resolve-OSyncConfigPath uses them verbatim (absolute paths
    # never resolve against the tool root).
    # Optional bun parallel-frontend fixture: -BunEnabled mirrors the bun
    # section of config\packagesync.json (version 1.4.2 / sha256 PIN-ME) and
    # -BunListPath adds the 'paths.bunList' key. An absent 'pins.bun' section
    # (= the current baseline config shape) means bun is disabled.
    # Optional npm local-package fixture: -NpmLocalDirs adds the
    # 'paths.npmLocalDirs' key (presence-gated; passing an EMPTY array is
    # legal and must behave exactly like the absent key). The key is only
    # added when the parameter is actually bound, so the default config
    # shape stays identical to the pre-local baseline.
    function New-NeConfig {
        param(
            [string]$VerdaccioVersion,
            [string]$NpmListPath,
            [string]$RuntimeWhitelistPath,
            [string]$RepoRoot,
            [string]$StagingRoot,
            [string]$BunListPath,
            [switch]$BunEnabled,
            [object[]]$NpmLocalDirs
        )
        $paths = [pscustomobject]@{
            npmList          = $NpmListPath
            runtimeWhitelist = $RuntimeWhitelistPath
        }
        if (-not [string]::IsNullOrWhiteSpace($BunListPath)) {
            $paths | Add-Member -NotePropertyName bunList -NotePropertyValue $BunListPath -Force
        }
        if ($PSBoundParameters.ContainsKey('NpmLocalDirs')) {
            # The parameter is typed [object[]], so it is already an array
            # (empty, single-element, or multi-element). Avoid double-wrapping.
            $paths | Add-Member -NotePropertyName npmLocalDirs -NotePropertyValue $NpmLocalDirs -Force
        }
        $pins = [pscustomobject]@{
            npm = [pscustomobject]@{ verdaccioVersion = $VerdaccioVersion }
        }
        if ($BunEnabled) {
            $pins | Add-Member -NotePropertyName bun -NotePropertyValue ([pscustomobject]@{
                version = '1.4.2'
                url     = 'https://github.com/oven-sh/bun/releases/download/bun-v1.4.2/bun-windows-x64.zip'
                sha256  = 'PIN-ME'
            }) -Force
        }
        return [pscustomobject]@{
            schemaVersion  = 1
            role           = 'A'
            repoRoot       = $RepoRoot
            stagingRoot    = $StagingRoot
            verdaccioPort  = 4873
            npm            = [pscustomobject]@{ aVerdaccioPort = 4874 }
            paths          = $paths
            pins           = $pins
        }
    }
}

AfterAll {
    foreach ($entry in $script:neSavedEnv.GetEnumerator()) {
        $val = if ($entry.Value.Exists) { $entry.Value.Value } else { $null }
        [Environment]::SetEnvironmentVariable($entry.Key, $val, 'Process')
    }
    if (Test-Path -LiteralPath $script:neRoot) {
        Remove-Item -LiteralPath $script:neRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'New-OSyncVerdaccioAYaml' {
    It 'points storage at the staging storage dir with forward slashes' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioAYaml -StorageDir 'D:\gen\npm\storage' -Port 4874
        $yaml | Should -Match 'storage:\s*D:/gen/npm/storage'
    }

    It 'contains the npmjs uplink url' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioAYaml -StorageDir 'D:\gen\npm\storage' -Port 4874
        $yaml | Should -Match '(?m)^\s+url:\s*https://registry\.npmjs\.org\s*$'
    }

    It 'proxies both scoped and unscoped packages to npmjs' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioAYaml -StorageDir 'D:\gen\npm\storage' -Port 4874
        $yaml | Should -Match '(?m)^\s+proxy:\s*npmjs\s*$'
        ([regex]::Matches($yaml, '(?m)^\s+proxy:\s*npmjs\s*$')).Count | Should -Be 2
    }

    It 'listens on the one-shot A port' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioAYaml -StorageDir 'D:\gen\npm\storage' -Port 4874
        $yaml | Should -Match '(?m)^listen:\s*127\.0\.0\.1:4874\s*$'
    }

    It 'honors a custom uplink url' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioAYaml -StorageDir 'D:\x' -Port 4874 -UplinkUrl 'https://mirror.example/'
        $yaml | Should -Match 'url:\s*https://mirror\.example/'
    }

    It 'allows anonymous publish ($all) on both scoped and unscoped package rules' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioAYaml -StorageDir 'D:\gen\npm\storage' -Port 4874
        $yaml | Should -Match '(?m)^\s+publish:\s*\$all\s*$'
        ([regex]::Matches($yaml, '(?m)^\s+publish:\s*\$all\s*$')).Count | Should -Be 2
    }

    It 'sets max_body_size to 100mb so local private tarballs do not hit the default 413 limit' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioAYaml -StorageDir 'D:\gen\npm\storage' -Port 4874
        $yaml | Should -Match '(?m)^max_body_size:\s*100mb\s*$'
    }
}

Describe 'New-OSyncVerdaccioBYaml' {
    It 'uses the relative storage path ./storage' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioBYaml -Port 4873
        $yaml | Should -Match '(?m)^\s*storage:\s*\./storage\s*$'
    }

    It 'listens on the B port' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioBYaml -Port 4873
        $yaml | Should -Match '(?m)^listen:\s*127\.0\.0\.1:4873\s*$'
    }

    It 'disables the web UI' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioBYaml -Port 4873
        $yaml | Should -Match '(?m)^web:\s*$'
        $yaml | Should -Match '(?m)^\s+enable:\s*false\s*$'
    }

    It 'has access $all for the ** rule and no other package rules' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioBYaml -Port 4873
        $yaml | Should -Match '(?m)^\s+access:\s*\$all\s*$'
        ([regex]::Matches($yaml, '(?m)^\s+access:')).Count | Should -Be 1
    }

    It 'contains no uplinks, proxy or publish keys' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioBYaml -Port 4873
        $yaml | Should -Not -Match '(?im)^\s*(uplinks|proxy|publish)\s*:'
    }
}

Describe 'Test-OSyncVerdaccioBYaml (leak assertion)' {
    It 'accepts a valid B config' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioBYaml -Port 4873
        Test-OSyncVerdaccioBYaml -Content $yaml | Should -Be $true
    }

    It 'rejects content with a proxy key' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioBYaml -Port 4873
        $tampered = $yaml + "`nproxy: npmjs`n"
        Test-OSyncVerdaccioBYaml -Content $tampered | Should -Be $false
    }

    It 'rejects content with an uplinks key' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioBYaml -Port 4873
        $tampered = $yaml + "`nuplinks:`n  npmjs:`n    url: https://registry.npmjs.org`n"
        Test-OSyncVerdaccioBYaml -Content $tampered | Should -Be $false
    }

    It 'rejects content with a publish key' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioBYaml -Port 4873
        $tampered = $yaml + "`npublish: \$all`n"
        Test-OSyncVerdaccioBYaml -Content $tampered | Should -Be $false
    }

    It 'rejects an absolute storage path' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioBYaml -Port 4873
        $tampered = $yaml -replace 'storage:\s*\./storage', 'storage: C:\snapshot\storage'
        Test-OSyncVerdaccioBYaml -Content $tampered | Should -Be $false
    }

    It 'rejects content without a storage line' -Tag 'Fast' {
        $yaml = (New-OSyncVerdaccioBYaml -Port 4873) -replace '(?m)^storage:.*\r?\n', ''
        Test-OSyncVerdaccioBYaml -Content $yaml | Should -Be $false
    }

    It 'rejects empty content' -Tag 'Fast' {
        Test-OSyncVerdaccioBYaml -Content '' | Should -Be $false
    }

    It 'does not false-positive on a comment mentioning proxy' -Tag 'Fast' {
        $yaml = New-OSyncVerdaccioBYaml -Port 4873
        $commented = $yaml -replace '(?m)^(storage:)', "# a comment about proxy and uplinks`n`$1"
        Test-OSyncVerdaccioBYaml -Content $commented | Should -Be $true
    }
}

Describe 'Resolve-OSyncNpmVerdaccioVersion' {
    BeforeEach { Reset-NewFakeEnv }
    AfterEach { Reset-NewFakeEnv }

    It 'passes an already-pinned version through untouched' -Tag 'Fast' {
        Resolve-OSyncNpmVerdaccioVersion -Version '5.9.1' | Should -Be '5.9.1'
    }

    It 'resolves PIN-ME via npm view' -Tag 'Medium' {
        $env:FAKE_NPM_VERSION = '6.10.2'
        Resolve-OSyncNpmVerdaccioVersion -Version 'PIN-ME' | Should -Be '6.10.2'
    }

    It 'throws when npm view fails' -Tag 'Medium' {
        $env:FAKE_NPM_VERSION = '6.10.2'
        $env:FAKE_NPM_EXIT = '1'
        $err = $null
        try { Resolve-OSyncNpmVerdaccioVersion -Version 'PIN-ME' | Out-Null }
        catch { $err = $_ }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -BeLike "*npm view verdaccio version*"
    }

    It 'throws on a non-semver npm output' -Tag 'Medium' {
        $env:FAKE_NPM_VERSION = 'not-a-version'
        $err = $null
        try { Resolve-OSyncNpmVerdaccioVersion -Version 'PIN-ME' | Out-Null }
        catch { $err = $_ }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -BeLike '*unexpected version output*'
    }
}

Describe 'Write-OSyncNpmPin (pin-in-place write-back)' {
    It 'replaces the PIN-ME value and keeps everything else byte-identical' -Tag 'Fast' {
        $cfgPath = New-NeTempFile -Name 'pin\packagesync.json' -Content (New-NeConfigJson 'PIN-ME')
        Write-OSyncNpmPin -ConfigPath $cfgPath -Version '6.10.2'
        $text = [System.IO.File]::ReadAllText($cfgPath)
        $text | Should -Match '    "verdaccioVersion": "6\.10\.2"'
        $text | Should -Not -Match 'PIN-ME'
        $text | Should -Match '"repoRoot": "D:\\\\OfflineRepo"'
        $text | Should -Match '"aVerdaccioPort": 4874'
        # Indentation of the surrounding lines is preserved.
        $text | Should -Match '  "pins": \{'
    }

    It 'preserves a UTF-8 BOM' -Tag 'Fast' {
        $cfgPath = New-NeTempFile -Name 'pin\with-bom.json' -Content (New-NeConfigJson 'PIN-ME')
        # Force a BOM on the file (the real config has one).
        $bytes = [System.IO.File]::ReadAllBytes($cfgPath)
        $withBom = New-Object byte[] ($bytes.Length + 3)
        [Array]::Copy($bytes, 0, $withBom, 3, $bytes.Length)
        $withBom[0] = 0xEF; $withBom[1] = 0xBB; $withBom[2] = 0xBF
        [System.IO.File]::WriteAllBytes($cfgPath, $withBom)

        Write-OSyncNpmPin -ConfigPath $cfgPath -Version '6.10.2'
        $after = [System.IO.File]::ReadAllBytes($cfgPath)
        $after[0] | Should -Be 0xEF
        $after[1] | Should -Be 0xBB
        $after[2] | Should -Be 0xBF
    }

    It 'falls back to a full round-trip when the key literal is absent' -Tag 'Fast' {
        $json = (New-NeConfigJson 'PIN-ME') -replace '"verdaccioVersion"\s*:\s*"[^"]*"\r?\n', ''
        $cfgPath = New-NeTempFile -Name 'pin\no-key.json' -Content $json
        Write-OSyncNpmPin -ConfigPath $cfgPath -Version '6.10.2'
        $obj = [System.IO.File]::ReadAllText($cfgPath) | ConvertFrom-Json
        $obj.pins.npm.verdaccioVersion | Should -Be '6.10.2'
    }

    It 'refuses a non-semver version' -Tag 'Fast' {
        $cfgPath = New-NeTempFile -Name 'pin\bad.json' -Content (New-NeConfigJson 'PIN-ME')
        $err = $null
        try { Write-OSyncNpmPin -ConfigPath $cfgPath -Version 'latest' | Out-Null }
        catch { $err = $_ }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -BeLike '*refusing to pin*'
    }
}

Describe 'Test-OSyncNpmNodeCompat (engines cross-assertion)' {
    BeforeEach { Reset-NewFakeEnv }
    AfterEach { Reset-NewFakeEnv }

    It 'accepts pinned node 24 for engines >=22' -Tag 'Medium' {
        $env:FAKE_NPM_ENGINES = '{"node":">=22"}'
        $r = Test-OSyncNpmNodeCompat -VerdaccioVersion '6.10.2' -PinnedNodeMajor 24
        $r.Compatible | Should -Be $true
        $r.EnginesNode | Should -Be '>=22'
    }

    It 'rejects pinned node 18 for engines ^20' -Tag 'Medium' {
        $env:FAKE_NPM_ENGINES = '{"node":"^20.0.0"}'
        $r = Test-OSyncNpmNodeCompat -VerdaccioVersion '6.10.2' -PinnedNodeMajor 18
        $r.Compatible | Should -Be $false
    }

    It 'accepts 24 inside >=12 <25' -Tag 'Medium' {
        $env:FAKE_NPM_ENGINES = '{"node":">=12 <25"}'
        $r = Test-OSyncNpmNodeCompat -VerdaccioVersion '6.10.2' -PinnedNodeMajor 24
        $r.Compatible | Should -Be $true
    }

    It 'rejects 26 outside >=12 <25' -Tag 'Medium' {
        $env:FAKE_NPM_ENGINES = '{"node":">=12 <25"}'
        $r = Test-OSyncNpmNodeCompat -VerdaccioVersion '6.10.2' -PinnedNodeMajor 26
        $r.Compatible | Should -Be $false
    }

    It 'rejects unparsable engines output (fail-safe)' -Tag 'Medium' {
        $env:FAKE_NPM_ENGINES = 'not json at all'
        $r = Test-OSyncNpmNodeCompat -VerdaccioVersion '6.10.2' -PinnedNodeMajor 24
        $r.Compatible | Should -Be $false
        $r.Reason | Should -BeLike '*not parseable*'
    }

    It 'treats missing engines data as compatible (no constraint)' -Tag 'Medium' {
        $env:FAKE_NPM_ENGINES = $null
        $r = Test-OSyncNpmNodeCompat -VerdaccioVersion '6.10.2' -PinnedNodeMajor 24
        $r.Compatible | Should -Be $true
        $r.EnginesNode | Should -Be ''
    }
}

Describe 'Export-OSyncNpm pin-in-place flow (no server)' {
    BeforeEach {
        Reset-NewFakeEnv
        InModuleScope OfflineSync -ArgumentList (Join-Path $TestDrive 'node-placeholder.exe'), $TestDrive {
            param($nodePath, $drive)
            $script:NeFakeNodePath = $nodePath
            $script:NeTestDrivePath = $drive
            Mock Get-ONodeExe { return $script:NeFakeNodePath }
            Mock Get-ONpmExportLocalWorkRoot {
                $dir = Join-Path $script:NeTestDrivePath ('ne-local-' + [guid]::NewGuid().ToString('N'))
                New-Item -ItemType Directory -Path $dir -Force | Out-Null
                return $dir
            }
        }
    }
    AfterEach { Reset-NewFakeEnv }

    It 'resolves PIN-ME, writes the pin back into the config file, then fails at the (fake) install - never starts a server' -Tag 'Medium' {
        $env:FAKE_NPM_VERSION = '6.10.2'
        $env:FAKE_NPM_ENGINES = '{"node":">=22"}'
        $cfgPath = New-NeTempFile -Name 'export\config.json' -Content (New-NeConfigJson 'PIN-ME')
        $npmList = New-NeTempFile -Name 'export\npm-list.txt' -Content 'is-odd@3.0.1'
        $runtime = New-NeTempFile -Name 'export\runtime-winget.txt' -Content "OpenJS.NodeJS.LTS@24.19.0`n"
        $repoRoot = Join-Path $script:neRoot 'export\repo'
        $stagingRoot = Join-Path $script:neRoot 'export\staging-root'
        $stagingDir = Join-Path $script:neRoot 'export\gen1'
        $cfg = New-NeConfig -VerdaccioVersion 'PIN-ME' -NpmListPath $npmList `
            -RuntimeWhitelistPath $runtime -RepoRoot $repoRoot -StagingRoot $stagingRoot

        $err = $null
        try { Export-OSyncNpm -Config $cfg -StagingDir $stagingDir -ConfigPath $cfgPath | Out-Null }
        catch { $err = $_ }

        # Pin-in-place happened BEFORE the install step failed.
        $text = [System.IO.File]::ReadAllText($cfgPath)
        $text | Should -Match '"verdaccioVersion": "6\.10\.2"'
        $text | Should -Not -Match 'PIN-ME'
        # The fake npm install produced no real verdaccio -> clean early throw.
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -BeLike '*verdaccio*entry script not found*'
    }

    It 'fails fast on an incompatible engines range before any install' -Tag 'Medium' {
        $env:FAKE_NPM_ENGINES = '{"node":">=30"}'
        $cfgPath = New-NeTempFile -Name 'export2\config.json' -Content (New-NeConfigJson '6.10.2')
        $npmList = New-NeTempFile -Name 'export2\npm-list.txt' -Content 'is-odd@3.0.1'
        $runtime = New-NeTempFile -Name 'export2\runtime-winget.txt' -Content "OpenJS.NodeJS.LTS@24.19.0`n"
        $cfg = New-NeConfig -VerdaccioVersion '6.10.2' -NpmListPath $npmList `
            -RuntimeWhitelistPath $runtime -RepoRoot (Join-Path $script:neRoot 'export2\repo') `
            -StagingRoot (Join-Path $script:neRoot 'export2\staging-root')

        $err = $null
        try { Export-OSyncNpm -Config $cfg -StagingDir (Join-Path $script:neRoot 'export2\gen1') -ConfigPath $cfgPath | Out-Null }
        catch { $err = $_ }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -BeLike '*cross-assertion failed*'
        $err.Exception.Message | Should -BeLike '*incompatible*'
    }

    It 'fails when the runtime whitelist has no pinned Node entry' -Tag 'Medium' {
        $env:FAKE_NPM_ENGINES = '{"node":">=22"}'
        $cfgPath = New-NeTempFile -Name 'export3\config.json' -Content (New-NeConfigJson '6.10.2')
        $npmList = New-NeTempFile -Name 'export3\npm-list.txt' -Content 'is-odd@3.0.1'
        $runtime = New-NeTempFile -Name 'export3\runtime-winget.txt' -Content "Python.Python.3.12@3.12.10`n"
        $cfg = New-NeConfig -VerdaccioVersion '6.10.2' -NpmListPath $npmList `
            -RuntimeWhitelistPath $runtime -RepoRoot (Join-Path $script:neRoot 'export3\repo') `
            -StagingRoot (Join-Path $script:neRoot 'export3\staging-root')

        $err = $null
        try { Export-OSyncNpm -Config $cfg -StagingDir (Join-Path $script:neRoot 'export3\gen1') -ConfigPath $cfgPath | Out-Null }
        catch { $err = $_ }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -BeLike '*no *OpenJS.NodeJS*entry*'
    }
}

Describe 'Export-OSyncNpm with a UNC staging root (no server)' {
    BeforeEach {
        Reset-NewFakeEnv
        InModuleScope OfflineSync -ArgumentList (Join-Path $TestDrive 'node-placeholder.exe'), $TestDrive {
            param($nodePath, $drive)
            $script:NeFakeNodePath = $nodePath
            $script:NeTestDrivePath = $drive
            Mock Get-ONodeExe { return $script:NeFakeNodePath }
            Mock Get-ONpmExportLocalWorkRoot {
                $dir = Join-Path $script:NeTestDrivePath ('ne-local-' + [guid]::NewGuid().ToString('N'))
                New-Item -ItemType Directory -Path $dir -Force | Out-Null
                return $dir
            }
        }
    }
    AfterEach { Reset-NewFakeEnv }

    # The UNC-looking stagingRoot ('\\fake-share\osync-staging') is NEVER
    # created on disk - only the LOCAL temp paths get exercised. FAKE_NPM_EXIT
    # makes the fake npm abort the verdaccio install, so the export throws
    # right after the install attempt (before any server/UNC-side write) and
    # the recorded npm args prove the --prefix was local.
    It 'installs the one-shot verdaccio with a LOCAL --prefix when stagingRoot is a UNC path' -Tag 'Medium' {
        $env:FAKE_NPM_ENGINES = '{"node":">=22"}'
        $env:FAKE_NPM_EXIT = '1'
        $argsLog = Join-Path $script:neRoot 'unc-export\npm-args.log'
        $env:FAKE_NPM_ARGSLOG = $argsLog
        $npmList = New-NeTempFile -Name 'unc-export\npm-list.txt' -Content 'is-odd@3.0.1'
        $runtime = New-NeTempFile -Name 'unc-export\runtime-winget.txt' -Content "OpenJS.NodeJS.LTS@24.19.0`n"
        $cfg = New-NeConfig -VerdaccioVersion '6.10.2' -NpmListPath $npmList `
            -RuntimeWhitelistPath $runtime -RepoRoot (Join-Path $script:neRoot 'unc-export\repo') `
            -StagingRoot '\\fake-share\osync-staging'

        $err = $null
        try { Export-OSyncNpm -Config $cfg -StagingDir (Join-Path $script:neRoot 'unc-export\gen1') | Out-Null }
        catch { $err = $_ }

        # The fake npm failed the verdaccio install - the export must have
        # aborted right there, before starting any server.
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -BeLike '*npm install verdaccio@6.10.2*failed*'

        # The failed invocation was the tool install; its --prefix must be a
        # LOCAL temp path, never a UNC one (npm arborist 'realpathCached'
        # infinitely recurses on UNC prefixes).
        $installLine = @(Get-Content -LiteralPath $argsLog -ErrorAction Stop |
            Where-Object { $_ -like 'install --prefix*' } | Select-Object -Last 1)
        $installLine.Count | Should -Be 1
        $prefix = [regex]::Match($installLine[0], 'install --prefix\s+(\S+)').Groups[1].Value
        $prefix | Should -Not -Be ''
        $prefix | Should -Not -Match '^\\\\'
        $prefix.StartsWith([System.IO.Path]::GetTempPath(), [System.StringComparison]::OrdinalIgnoreCase) | Should -Be $true
        $prefix.StartsWith($TestDrive, [System.StringComparison]::OrdinalIgnoreCase) | Should -Be $true
    }

    It 'resolves PIN-ME and still installs with a LOCAL --prefix under a UNC stagingRoot' -Tag 'Medium' {
        $env:FAKE_NPM_VERSION = '6.10.2'
        $env:FAKE_NPM_ENGINES = '{"node":">=22"}'
        # FAKE_NPM_EXIT intentionally left undefined: the version-view call
        # then exits 0 while the install call exits 1 (last findstr missed) -
        # same abort-after-install semantics as the existing pin-in-place test.
        $argsLog = Join-Path $script:neRoot 'unc-export2\npm-args.log'
        $env:FAKE_NPM_ARGSLOG = $argsLog
        $cfgPath = New-NeTempFile -Name 'unc-export2\config.json' -Content (New-NeConfigJson 'PIN-ME')
        $npmList = New-NeTempFile -Name 'unc-export2\npm-list.txt' -Content 'is-odd@3.0.1'
        $runtime = New-NeTempFile -Name 'unc-export2\runtime-winget.txt' -Content "OpenJS.NodeJS.LTS@24.19.0`n"
        $cfg = New-NeConfig -VerdaccioVersion 'PIN-ME' -NpmListPath $npmList `
            -RuntimeWhitelistPath $runtime -RepoRoot (Join-Path $script:neRoot 'unc-export2\repo') `
            -StagingRoot '\\fake-share\osync-staging'

        $err = $null
        try { Export-OSyncNpm -Config $cfg -StagingDir (Join-Path $script:neRoot 'unc-export2\gen1') -ConfigPath $cfgPath | Out-Null }
        catch { $err = $_ }

        # Pin-in-place wrote the resolved version before the install failed.
        ([System.IO.File]::ReadAllText($cfgPath)) | Should -Match '"verdaccioVersion": "6\.10\.2"'
        $err | Should -Not -BeNullOrEmpty

        $installLine = @(Get-Content -LiteralPath $argsLog -ErrorAction Stop |
            Where-Object { $_ -like 'install --prefix*' } | Select-Object -Last 1)
        $installLine.Count | Should -Be 1
        $prefix = [regex]::Match($installLine[0], 'install --prefix\s+(\S+)').Groups[1].Value
        $prefix | Should -Not -Match '^\\\\'
        $prefix.StartsWith([System.IO.Path]::GetTempPath(), [System.StringComparison]::OrdinalIgnoreCase) | Should -Be $true
        $prefix.StartsWith($TestDrive, [System.StringComparison]::OrdinalIgnoreCase) | Should -Be $true
    }
}

Describe 'Get-ONpmExportLocalWorkRoot (npm scratch path selection)' {
    # Both npm-touching call sites of Export-OSyncNpm (the verdaccio install
    # and the warm-up installs/cache) place their --prefix/--cache dirs under
    # this root, so a local result here means every npm prefix stays local
    # even when stagingRoot is UNC (not reachable in a no-server unit test).
    # The helper is module-internal (OfflineSync.psm1 only exports *-OSync*
    # functions), so it is reached via InModuleScope - the same scope from
    # which Export-OSyncNpm calls it.
    It 'returns a fresh non-UNC path under the OS temp dir' -Tag 'Fast' {
        $root = InModuleScope OfflineSync { Get-ONpmExportLocalWorkRoot }
        try {
            $root | Should -Not -BeNullOrEmpty
            $root | Should -Not -Match '^\\\\'
            $root | Should -BeLike ('{0}*' -f [System.IO.Path]::GetTempPath())
            $root | Should -BeLike '*osync-npm-export-*'
            Test-Path -LiteralPath $root -PathType Container | Should -Be $true
        }
        finally {
            if (Test-Path -LiteralPath $root -PathType Container) {
                Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    It 'returns a distinct root on every call' -Tag 'Fast' {
        $a = InModuleScope OfflineSync { Get-ONpmExportLocalWorkRoot }
        $b = InModuleScope OfflineSync { Get-ONpmExportLocalWorkRoot }
        try {
            $a | Should -Not -Be $b
        }
        finally {
            Remove-Item -LiteralPath $a -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $b -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'port checks (Medium loopback integration)' {
    It 'Test-OSyncPortListening is true when a listener is bound' -Tag 'Medium' {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Parse('127.0.0.1'), 0)
        try {
            $listener.Start()
            $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
            Test-OSyncPortListening -Port $port | Should -Be $true
        }
        finally {
            $listener.Stop()
        }
    }

    It 'Test-OSyncPortListening is false on a free port' -Tag 'Medium' {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Parse('127.0.0.1'), 0)
        try {
            $listener.Start()
            $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
            $listener.Stop()
            Test-OSyncPortListening -Port $port | Should -Be $false
        }
        finally {
            $listener.Stop()
        }
    }

    It 'Wait-OSyncPortListening times out when nothing listens' -Tag 'Medium' {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Parse('127.0.0.1'), 0)
        try {
            $listener.Start()
            $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
            $listener.Stop()
        }
        finally {
            $listener.Stop()
        }
        # Wait-OSyncPortListening polls with a Stopwatch deadline internally.
        Wait-OSyncPortListening -Port $port -TimeoutSeconds 1 | Should -Be $false
    }
}

Describe 'bun manifest merge and delivery rules (pure)' {
    It 'puts npm entries first, dedups names case-insensitively and appends bun-only entries' -Tag 'Fast' {
        $npm = @(
            [pscustomobject]@{ Name = 'is-odd'; Version = '3.0.1' },
            [pscustomobject]@{ Name = 'Left-Pad'; Version = '1.3.0' }
        )
        $bun = @(
            [pscustomobject]@{ Name = 'IS-ODD'; Version = '9.9.9' },
            [pscustomobject]@{ Name = 'bun-only-pkg'; Version = '1.0.0' },
            [pscustomobject]@{ Name = 'BUN-ONLY-PKG'; Version = '2.0.0' }
        )
        $plan = InModuleScope OfflineSync -ArgumentList ([pscustomobject]@{ Npm = $npm; Bun = $bun }) {
            param($x)
            Get-ONpmBunMergePlan -BunEnabled $true -BunListPath 'C:\bun.txt' -BunFileExists $true -NpmEntries $x.Npm -BunEntries $x.Bun
        }
        $names = @($plan.Entries | ForEach-Object { $_.Name })
        ($names -join ',') | Should -Be 'is-odd,Left-Pad,bun-only-pkg'
        $plan.Entries[0].Version | Should -Be '3.0.1'
        $plan.Added.Count | Should -Be 1
        $plan.Added[0].Name | Should -Be 'bun-only-pkg'
        $plan.Merged | Should -BeTrue
        $plan.ListPath | Should -Be 'C:\bun.txt'
    }

    It 'skips merge when bun is disabled or the list path is absent' -Tag 'Fast' {
        $npm = @([pscustomobject]@{ Name = 'is-odd'; Version = '3.0.1' })
        $bun = @([pscustomobject]@{ Name = 'bun-extra'; Version = '1.0.0' })
        $disabled = InModuleScope OfflineSync -ArgumentList ([pscustomobject]@{ Npm = $npm; Bun = $bun }) {
            param($x)
            Get-ONpmBunMergePlan -BunEnabled $false -BunListPath $null -BunFileExists $false -NpmEntries $x.Npm -BunEntries $x.Bun
        }
        $disabled.Merged | Should -BeFalse
        $disabled.Entries.Count | Should -Be 1
        $disabled.Added.Count | Should -Be 0
        $disabled.ListPath | Should -BeNullOrEmpty

        $noKey = InModuleScope OfflineSync -ArgumentList ([pscustomobject]@{ Npm = $npm; Bun = $bun }) {
            param($x)
            Get-ONpmBunMergePlan -BunEnabled $true -BunListPath $null -BunFileExists $false -NpmEntries $x.Npm -BunEntries $x.Bun
        }
        $noKey.Merged | Should -BeFalse
        $noKey.Entries.Count | Should -Be 1
        $noKey.ListPath | Should -BeNullOrEmpty
    }

    It 'keeps the configured missing list path for reporting without merging or delivering' -Tag 'Fast' {
        $npm = @([pscustomobject]@{ Name = 'is-odd'; Version = '3.0.1' })
        $bun = @([pscustomobject]@{ Name = 'bun-extra'; Version = '1.0.0' })
        $missing = InModuleScope OfflineSync -ArgumentList ([pscustomobject]@{ Npm = $npm; Bun = $bun }) {
            param($x)
            Get-ONpmBunMergePlan -BunEnabled $true -BunListPath 'C:\missing-bun.txt' -BunFileExists $false -NpmEntries $x.Npm -BunEntries $x.Bun
        }
        $missing.Merged | Should -BeFalse
        $missing.Entries.Count | Should -Be 1
        $missing.Added.Count | Should -Be 0
        $missing.ListPath | Should -Be 'C:\missing-bun.txt'
    }

    It 'treats an empty parsed bun list like a skipped merge without delivery' -Tag 'Fast' {
        $npm = @([pscustomobject]@{ Name = 'is-odd'; Version = '3.0.1' })
        $empty = InModuleScope OfflineSync -ArgumentList $npm {
            param($entries)
            Get-ONpmBunMergePlan -BunEnabled $true -BunListPath 'C:\empty-bun.txt' -BunFileExists $true -NpmEntries $entries -BunEntries @()
        }
        $empty.Merged | Should -BeFalse
        $empty.Entries.Count | Should -Be 1
        $empty.Added.Count | Should -Be 0
    }

    It 'still delivers a non-empty bun manifest when every entry duplicates npm (zero added)' -Tag 'Fast' {
        $npm = @([pscustomobject]@{ Name = 'is-odd'; Version = '3.0.1' })
        $bun = @([pscustomobject]@{ Name = 'IS-ODD'; Version = '4.0.0' })
        $allDup = InModuleScope OfflineSync -ArgumentList ([pscustomobject]@{ Npm = $npm; Bun = $bun }) {
            param($x)
            Get-ONpmBunMergePlan -BunEnabled $true -BunListPath 'C:\dup-bun.txt' -BunFileExists $true -NpmEntries $x.Npm -BunEntries $x.Bun
        }
        $allDup.Merged | Should -BeTrue
        $allDup.Added.Count | Should -Be 0
        $allDup.Entries.Count | Should -Be 1
        $allDup.Entries[0].Version | Should -Be '3.0.1'
    }
}

Describe 'Export-OSyncNpm bun wiring' {
    BeforeEach {
        $script:bunToolScript = Join-Path $TestDrive ('fake-npm-tool-' + [guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($script:bunToolScript,
            'param([Parameter(ValueFromRemainingArguments=$true)]$Remaining) $global:LASTEXITCODE = 0',
            (New-Object System.Text.UTF8Encoding($false)))
        InModuleScope OfflineSync -ArgumentList $script:bunToolScript, $TestDrive {
            param($toolScript, $drive)
            $script:BunToolScript = $toolScript
            $script:BunDrive = $drive
            $script:BunSpecs = @()
            Mock Get-ONpmExe { return $script:BunToolScript }
            Mock Test-OSyncNpmNodeCompat { return [pscustomobject]@{ Compatible = $true; EnginesNode = '>=22'; Reason = 'ok' } }
            Mock Get-ONodeExe { return (Join-Path $script:BunDrive 'node.exe') }
            Mock Test-OSyncPortListening { return $false }
            Mock Wait-OSyncPortListening { return $true }
            Mock Start-OVerdaccioProcess { return [pscustomobject]@{ Id = 12345 } }
            Mock Stop-OVerdaccioProcess { }
            Mock Start-Sleep { }
            Mock Invoke-OSyncRobocopy {
                param([string]$Source, [string]$Destination)
                New-Item -ItemType Directory -Path $Destination -Force | Out-Null
                return 0
            }
            Mock Get-ONpmExportLocalWorkRoot {
                $dir = Join-Path $script:BunDrive ('bun-local-' + [guid]::NewGuid().ToString('N'))
                New-Item -ItemType Directory -Path (Join-Path $dir 'verdaccio-a\node_modules\verdaccio\bin') -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $dir 'verdaccio-a\node_modules\verdaccio\bin\verdaccio'), 'fake entry')
                return $dir
            }
            Mock Invoke-ONpmInstall {
                param([string]$NpmExe, [string]$Spec, [string]$Registry, [string]$Prefix, [string]$CacheDir)
                $script:BunSpecs += $Spec
                return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
            }
        }
    }

    It 'warms merged specs in order and delivers bun-packages.txt verbatim' -Tag 'Fast' {
        $npmList = New-NeTempFile -Name ('bun-wire-' + [guid]::NewGuid().ToString('N') + '\npm.txt') -Content "is-odd@3.0.1`nleft-pad@1.3.0"
        $bunList = New-NeTempFile -Name ('bun-wire-' + [guid]::NewGuid().ToString('N') + '\bun.txt') -Content "is-odd@3.0.1`nbun-only-pkg@1.0.0"
        $runtime = New-NeTempFile -Name ('bun-wire-' + [guid]::NewGuid().ToString('N') + '\runtime.txt') -Content "OpenJS.NodeJS.LTS@24.19.0`n"
        $root = Join-Path $TestDrive ('bun-wire-' + [guid]::NewGuid().ToString('N'))
        $stagingDir = Join-Path $root 'gen1'
        $cfg = New-NeConfig -VerdaccioVersion '6.10.2' -NpmListPath $npmList `
            -RuntimeWhitelistPath $runtime -RepoRoot (Join-Path $root 'repo') `
            -StagingRoot (Join-Path $root 'staging-root') -BunListPath $bunList -BunEnabled

        $report = Export-OSyncNpm -Config $cfg -StagingDir $stagingDir
        $specs = @(InModuleScope OfflineSync { @($script:BunSpecs) })
        ($specs -join ',') | Should -Be 'is-odd@3.0.1,left-pad@1.3.0,bun-only-pkg@1.0.0'
        $report.bun.enabled | Should -BeTrue
        $report.bun.entriesAdded | Should -Be 1
        $report.bun.delivered | Should -Be (Join-Path $stagingDir 'npm\bun-packages.txt')
        [System.IO.File]::ReadAllText((Join-Path $stagingDir 'npm\bun-packages.txt')) | Should -BeExactly ([System.IO.File]::ReadAllText($bunList))
    }

    It 'wires a missing bun list through the baseline warm and skips delivery without error' -Tag 'Fast' {
        $root = Join-Path $TestDrive ('bun-missing-wire-' + [guid]::NewGuid().ToString('N'))
        $bunList = Join-Path $root 'missing-bun.txt'
        $npmList = New-NeTempFile -Name ('bun-mw-' + [guid]::NewGuid().ToString('N') + '\npm.txt') -Content 'is-odd@3.0.1'
        $runtime = New-NeTempFile -Name ('bun-mw-' + [guid]::NewGuid().ToString('N') + '\runtime.txt') -Content "OpenJS.NodeJS.LTS@24.19.0`n"
        $stagingDir = Join-Path $root 'gen1'
        $cfg = New-NeConfig -VerdaccioVersion '6.10.2' -NpmListPath $npmList `
            -RuntimeWhitelistPath $runtime -RepoRoot (Join-Path $root 'repo') `
            -StagingRoot (Join-Path $root 'staging-root') -BunListPath $bunList -BunEnabled

        $report = Export-OSyncNpm -Config $cfg -StagingDir $stagingDir
        $specs = @(InModuleScope OfflineSync { @($script:BunSpecs) })
        ($specs -join ',') | Should -Be 'is-odd@3.0.1'
        $report.bun.enabled | Should -BeTrue
        $report.bun.listPath | Should -Be $bunList
        $report.bun.entriesAdded | Should -Be 0
        $report.bun.delivered | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $stagingDir 'npm\bun-packages.txt') | Should -BeFalse
    }
}

Describe 'Read-ONpmPackageJson' {
    # The local-package discovery reader: package.json -> { Name, Version },
    # throwing NAMING THE DIR on any problem so the caller can record a
    # failed entry and keep going with the remaining package dirs.
    It 'returns name and version from a valid package.json' -Tag 'Fast' {
        $dir = Join-Path $script:neRoot 'readpkg\ok'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'), '{ "name": "my-pkg", "version": "1.2.3" }', (New-Object System.Text.UTF8Encoding($false)))
        $pkg = InModuleScope OfflineSync -ArgumentList $dir {
            param($dir)
            Read-ONpmPackageJson -PackageDir $dir
        }
        $pkg.Name | Should -Be 'my-pkg'
        $pkg.Version | Should -Be '1.2.3'
    }

    It 'throws naming the dir when package.json is missing' -Tag 'Fast' {
        $dir = Join-Path $script:neRoot 'readpkg\missing'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $err = $null
        try {
            InModuleScope OfflineSync -ArgumentList $dir {
                param($dir)
                Read-ONpmPackageJson -PackageDir $dir
            } | Out-Null
        }
        catch { $err = $_ }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -BeLike "*$dir*"
    }

    It 'throws naming the dir when version is missing' -Tag 'Fast' {
        $dir = Join-Path $script:neRoot 'readpkg\nover'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'), '{ "name": "my-pkg" }', (New-Object System.Text.UTF8Encoding($false)))
        $err = $null
        try {
            InModuleScope OfflineSync -ArgumentList $dir {
                param($dir)
                Read-ONpmPackageJson -PackageDir $dir
            } | Out-Null
        }
        catch { $err = $_ }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -BeLike "*version*"
        $err.Exception.Message | Should -BeLike "*$dir*"
    }

    It 'throws naming the dir when the JSON is malformed' -Tag 'Fast' {
        $dir = Join-Path $script:neRoot 'readpkg\bad'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'), '{ not json', (New-Object System.Text.UTF8Encoding($false)))
        $err = $null
        try {
            InModuleScope OfflineSync -ArgumentList $dir {
                param($dir)
                Read-ONpmPackageJson -PackageDir $dir
            } | Out-Null
        }
        catch { $err = $_ }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -BeLike "*not valid JSON*"
    }
}

Describe 'Get-ONpmLocalPackageDirs' {
    # Discovery semantics: a configured dir that itself holds package.json IS
    # one package dir; otherwise only IMMEDIATE subdirs are scanned; a dir
    # yielding nothing is a Warning entry; a missing dir is an Error entry;
    # candidates are de-duplicated by LOWERCASED package name (first wins).
    It 'treats a dir containing package.json as one package dir' -Tag 'Fast' {
        $dir = Join-Path $script:neRoot 'disc\self'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'), '{ "name": "self-pkg", "version": "1.0.0" }', (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $dir {
            param($dir)
            Get-ONpmLocalPackageDirs -Dirs @($dir)
        })
        $r.Count | Should -Be 1
        $r[0].Name | Should -Be 'self-pkg'
        $r[0].Version | Should -Be '1.0.0'
        $r[0].Dir | Should -Be $dir
        $r[0].Error | Should -BeNullOrEmpty
        $r[0].Warning | Should -BeNullOrEmpty
    }

    It 'scans immediate subdirs only (non-recursive)' -Tag 'Fast' {
        $parent = Join-Path $script:neRoot 'disc\parent'
        $child = Join-Path $parent 'child-pkg'
        $grandchild = Join-Path $child 'grandchild-pkg'
        New-Item -ItemType Directory -Path $grandchild -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $child 'package.json'), '{ "name": "child-pkg", "version": "2.0.0" }', (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $grandchild 'package.json'), '{ "name": "grandchild-pkg", "version": "3.0.0" }', (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $parent {
            param($parent)
            Get-ONpmLocalPackageDirs -Dirs @($parent)
        })
        $r.Count | Should -Be 1
        $r[0].Name | Should -Be 'child-pkg'
    }

    It 'reports a missing dir as an Error entry' -Tag 'Fast' {
        $missing = Join-Path $script:neRoot 'disc\missing'
        $r = @(InModuleScope OfflineSync -ArgumentList $missing {
            param($missing)
            Get-ONpmLocalPackageDirs -Dirs @($missing)
        })
        $r.Count | Should -Be 1
        $r[0].Error | Should -Not -BeNullOrEmpty
        $r[0].Error | Should -BeLike '*not found*'
        $r[0].Name | Should -BeNullOrEmpty
    }

    It 'reports a dir with no package.json as a Warning entry' -Tag 'Fast' {
        $empty = Join-Path $script:neRoot 'disc\empty'
        New-Item -ItemType Directory -Path $empty -Force | Out-Null
        $r = @(InModuleScope OfflineSync -ArgumentList $empty {
            param($empty)
            Get-ONpmLocalPackageDirs -Dirs @($empty)
        })
        $r.Count | Should -Be 1
        $r[0].Warning | Should -Not -BeNullOrEmpty
        $r[0].Error | Should -BeNullOrEmpty
        $r[0].Name | Should -BeNullOrEmpty
    }

    It 'dedups by lowercased name - first wins, later gets a Warning entry' -Tag 'Fast' {
        $dirA = Join-Path $script:neRoot 'disc\a'
        $dirB = Join-Path $script:neRoot 'disc\b'
        New-Item -ItemType Directory -Path $dirA -Force | Out-Null
        New-Item -ItemType Directory -Path $dirB -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dirA 'package.json'), '{ "name": "Dup-Pkg", "version": "1.0.0" }', (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $dirB 'package.json'), '{ "name": "dup-pkg", "version": "9.9.9" }', (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $dirA, $dirB {
            param($dirA, $dirB)
            Get-ONpmLocalPackageDirs -Dirs @($dirA, $dirB)
        })
        $r.Count | Should -Be 2
        $r[0].Name | Should -Be 'Dup-Pkg'
        $r[0].Version | Should -Be '1.0.0'
        $r[0].Warning | Should -BeNullOrEmpty
        $r[1].Name | Should -Be 'dup-pkg'
        $r[1].Warning | Should -BeLike '*duplicate*'
    }
# --- deps-manifest-dir discovery ---
    # A package.json that lacks name/version but has a non-empty
    # 'dependencies' object becomes a "deps-manifest" entry (Deps
    # property = array of 'name@spec' strings, Warning explaining the
    # treatment). Invalid JSON or no dependencies at all are still
    # Error entries; publishable packages (name+version present) are
    # unchanged.
    It 'treats a deps-only package.json as a Deps entry (no name/version, has dependencies)' -Tag 'Fast' {
        $dir = Join-Path $script:neRoot 'depsdisc\ok'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'),
            '{ "dependencies": { "@opencode-ai/plugin": "1.18.21", "is-odd": "^3.0.0" } }',
            (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $dir {
            param($dir)
            Get-ONpmLocalPackageDirs -Dirs @($dir)
        })
        $r.Count | Should -Be 1
        $r[0].Name | Should -BeNullOrEmpty
        $r[0].Version | Should -BeNullOrEmpty
        $r[0].Error | Should -BeNullOrEmpty
        $r[0].Warning | Should -BeLike '*no name/version*treated as a dependency manifest*'
        $r[0].Deps | Should -Not -BeNullOrEmpty
        @($r[0].Deps).Count | Should -Be 2
        @($r[0].Deps | Where-Object { $_ -eq '@opencode-ai/plugin@1.18.21' }).Count | Should -Be 1
        @($r[0].Deps | Where-Object { $_ -eq 'is-odd@^3.0.0' }).Count | Should -Be 1
    }

    It 'keeps a publishable package.json (name+version) unchanged - no Deps entry' -Tag 'Fast' {
        $dir = Join-Path $script:neRoot 'depsdisc\publishable'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'),
            '{ "name": "my-pkg", "version": "1.0.0", "dependencies": { "is-odd": "^3.0.0" } }',
            (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $dir {
            param($dir)
            Get-ONpmLocalPackageDirs -Dirs @($dir)
        })
        $r.Count | Should -Be 1
        $r[0].Name | Should -Be 'my-pkg'
        $r[0].Version | Should -Be '1.0.0'
        $r[0].Deps | Should -BeNullOrEmpty
        $r[0].Error | Should -BeNullOrEmpty
        $r[0].Warning | Should -BeNullOrEmpty
    }

    It 'reports an Error mentioning both requirements when package.json has no name/version AND no dependencies' -Tag 'Fast' {
        $dir = Join-Path $script:neRoot 'depsdisc\nodeps'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'),
            '{ "description": "no deps, no name" }',
            (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $dir {
            param($dir)
            Get-ONpmLocalPackageDirs -Dirs @($dir)
        })
        $r.Count | Should -Be 1
        $r[0].Error | Should -Not -BeNullOrEmpty
        $r[0].Error | Should -BeLike '*publishable package needs name+version*'
        $r[0].Error | Should -BeLike '*dependency manifest needs a non-empty*dependencies*object*'
        $r[0].Deps | Should -BeNullOrEmpty
    }

    It 'reports an Error mentioning both requirements when dependencies is empty' -Tag 'Fast' {
        $dir = Join-Path $script:neRoot 'depsdisc\emptydeps'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'),
            '{ "dependencies": {} }',
            (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $dir {
            param($dir)
            Get-ONpmLocalPackageDirs -Dirs @($dir)
        })
        $r.Count | Should -Be 1
        $r[0].Error | Should -Not -BeNullOrEmpty
        $r[0].Error | Should -BeLike '*publishable package needs name+version*'
        $r[0].Error | Should -BeLike '*dependency manifest needs a non-empty*dependencies*object*'
        $r[0].Deps | Should -BeNullOrEmpty
    }

    It 'does NOT attempt deps fallback on invalid JSON - Error as before' -Tag 'Fast' {
        $dir = Join-Path $script:neRoot 'depsdisc\invalidjson'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'),
            '{ this is not json',
            (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $dir {
            param($dir)
            Get-ONpmLocalPackageDirs -Dirs @($dir)
        })
        $r.Count | Should -Be 1
        $r[0].Error | Should -Not -BeNullOrEmpty
        $r[0].Error | Should -BeLike '*not valid JSON*'
        $r[0].Deps | Should -BeNullOrEmpty
    }
    # --- devDependencies harvest + workspace recursion (2026-10) ---
    # The original deps fallback only looked at 'dependencies', so a
    # package.json that declares its build toolchain in 'devDependencies'
    # (e.g. the understand-anything monorepo root) was rejected as an Error.
    # devDependencies are now harvested too, and a monorepo workspace
    # (pnpm-workspace.yaml / package.json workspaces / lerna.json) is walked
    # via its declared glob patterns so nested members are warmed.

    It 'treats a devDependencies-only package.json as a Deps entry (build toolchain)' -Tag 'Fast' {
        $dir = Join-Path $script:neRoot 'workspacedisc\devonly'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'),
            '{ "name": "root", "devDependencies": { "typescript": "^5.7.0", "vitest": "^3.1.0" } }',
            (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $dir {
            param($dir)
            Get-ONpmLocalPackageDirs -Dirs @($dir)
        })
        $r.Count | Should -Be 1
        $r[0].Error | Should -BeNullOrEmpty
        $r[0].Deps | Should -Not -BeNullOrEmpty
        @($r[0].Deps).Count | Should -Be 2
        @($r[0].Deps | Where-Object { $_ -eq 'typescript@^5.7.0' }).Count | Should -Be 1
        @($r[0].Deps | Where-Object { $_ -eq 'vitest@^3.1.0' }).Count | Should -Be 1
    }

    It 'combines dependencies and devDependencies for the deps fallback' -Tag 'Fast' {
        $dir = Join-Path $script:neRoot 'workspacedisc\both'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'),
            '{ "dependencies": { "fuse.js": "^7.1.0" }, "devDependencies": { "typescript": "^5.7.0" } }',
            (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $dir {
            param($dir)
            Get-ONpmLocalPackageDirs -Dirs @($dir)
        })
        $r.Count | Should -Be 1
        @($r[0].Deps).Count | Should -Be 2
        @($r[0].Deps | Where-Object { $_ -eq 'fuse.js@^7.1.0' }).Count | Should -Be 1
        @($r[0].Deps | Where-Object { $_ -eq 'typescript@^5.7.0' }).Count | Should -Be 1
    }

    It 'mentions devDependencies in the both-shapes Error when neither is present' -Tag 'Fast' {
        $dir = Join-Path $script:neRoot 'workspacedisc\nodeps2'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'),
            '{ "name": "root" }',
            (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $dir {
            param($dir)
            Get-ONpmLocalPackageDirs -Dirs @($dir)
        })
        $r.Count | Should -Be 1
        $r[0].Error | Should -BeLike '*devDependencies*'
    }

    It 'does NOT recurse into a non-workspace package dir (immediate subdirs only)' -Tag 'Fast' {
        $root = Join-Path $script:neRoot 'workspacedisc\plainroot'
        $nested = Join-Path $root 'packages\deep-pkg'
        New-Item -ItemType Directory -Path $nested -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $root 'package.json'),
            '{ "name": "plain-root", "version": "1.0.0" }',
            (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $nested 'package.json'),
            '{ "dependencies": { "should-not-be-seen": "1.0.0" } }',
            (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $root {
            param($root)
            Get-ONpmLocalPackageDirs -Dirs @($root)
        })
        # Only the root itself (a publishable package) is discovered - the
        # self-dir short-circuit means no workspace walk happens either.
        $r.Count | Should -Be 1
        $r[0].Name | Should -Be 'plain-root'
        @($r | Where-Object { @($_.Deps) -contains 'should-not-be-seen@1.0.0' }).Count | Should -Be 0
    }

    It 'recursively discovers nested workspace members declared in pnpm-workspace.yaml (root has no top-level package.json)' -Tag 'Fast' {
        $root = Join-Path $script:neRoot 'workspacedisc\pnpm'
        $core = Join-Path $root 'packages\core'
        $deep = Join-Path $root 'understand-anything-plugin\packages\dashboard'
        New-Item -ItemType Directory -Path $core -Force | Out-Null
        New-Item -ItemType Directory -Path $deep -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $root 'pnpm-workspace.yaml'),
            "packages:`n  - 'packages/*'`n  - 'understand-anything-plugin/packages/*'`nallowBuilds:`n  esbuild: true`n",
            (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $core 'package.json'),
            '{ "name": "@x/core", "version": "0.1.0", "dependencies": { "fuse.js": "^7.1.0" } }',
            (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $deep 'package.json'),
            '{ "name": "@x/dashboard", "version": "0.1.0", "devDependencies": { "vite": "^6.4.2" } }',
            (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $root {
            param($root)
            Get-ONpmLocalPackageDirs -Dirs @($root)
        })
        # Two workspace members, both harvested (workspace packages are never published).
        $r.Count | Should -Be 2
        $allDeps = @($r | ForEach-Object { @($_.Deps) })
        @($allDeps | Where-Object { $_ -eq 'fuse.js@^7.1.0' }).Count | Should -Be 1
        @($allDeps | Where-Object { $_ -eq 'vite@^6.4.2' }).Count | Should -Be 1
        @($r | Where-Object { $_.Name }).Count | Should -Be 0
    }

    It 'harvests a workspace member that only declares devDependencies' -Tag 'Fast' {
        $root = Join-Path $script:neRoot 'workspacedisc\wsdev'
        $pkg = Join-Path $root 'packages\lib'
        New-Item -ItemType Directory -Path $pkg -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $root 'pnpm-workspace.yaml'), "packages:`n  - 'packages/*'`n", (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $pkg 'package.json'),
            '{ "name": "@x/lib", "version": "1.0.0", "devDependencies": { "vitest": "^3.1.0" } }',
            (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $root {
            param($root)
            Get-ONpmLocalPackageDirs -Dirs @($root)
        })
        $r.Count | Should -Be 1
        @($r[0].Deps) | Should -Contain 'vitest@^3.1.0'
    }

    It 'honors workspace glob exclusions (!pattern) and nested ** patterns' -Tag 'Fast' {
        $root = Join-Path $script:neRoot 'workspacedisc\wsexclude'
        $keep = Join-Path $root 'plugins\a\pkg-a'
        $drop = Join-Path $root 'plugins\excluded\pkg-b'
        New-Item -ItemType Directory -Path $keep -Force | Out-Null
        New-Item -ItemType Directory -Path $drop -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $root 'pnpm-workspace.yaml'),
            "packages:`n  - 'plugins/**'`n  - '!plugins/excluded/**'`n",
            (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $keep 'package.json'),
            '{ "dependencies": { "a-dep": "1.0.0" } }', (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $drop 'package.json'),
            '{ "dependencies": { "b-dep": "1.0.0" } }', (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $root {
            param($root)
            Get-ONpmLocalPackageDirs -Dirs @($root)
        })
        $allDeps = @($r | ForEach-Object { @($_.Deps) })
        @($allDeps | Where-Object { $_ -eq 'a-dep@1.0.0' }).Count | Should -Be 1
        @($allDeps | Where-Object { $_ -eq 'b-dep@1.0.0' }).Count | Should -Be 0
    }

    It 'reads the package.json workspaces array shape' -Tag 'Fast' {
        $root = Join-Path $script:neRoot 'workspacedisc\wsjson'
        $pkg = Join-Path $root 'packages\web'
        New-Item -ItemType Directory -Path $pkg -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $root 'package.json'),
            '{ "private": true, "workspaces": [ "packages/*" ] }',
            (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $pkg 'package.json'),
            '{ "dependencies": { "react": "^19.0.0" } }', (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $root {
            param($root)
            Get-ONpmLocalPackageDirs -Dirs @($root)
        })
        # The root package.json has no name/version -> its own deps fallback
        # (workspaces is not a dependency field) -> Error; the member is harvested.
        $allDeps = @($r | ForEach-Object { @($_.Deps) })
        @($allDeps | Where-Object { $_ -eq 'react@^19.0.0' }).Count | Should -Be 1
    }

    It 'does not double-harvest a workspace member that is also an immediate subdir' -Tag 'Fast' {
        $root = Join-Path $script:neRoot 'workspacedisc\wsdedup'
        $cfg = Join-Path $root 'cfg'
        New-Item -ItemType Directory -Path $cfg -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $root 'pnpm-workspace.yaml'), "packages:`n  - 'cfg'`n", (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $cfg 'package.json'),
            '{ "dependencies": { "only-once": "1.0.0" } }', (New-Object System.Text.UTF8Encoding($false)))
        $r = @(InModuleScope OfflineSync -ArgumentList $root {
            param($root)
            Get-ONpmLocalPackageDirs -Dirs @($root)
        })
        @($r).Count | Should -Be 1
        @(@($r[0].Deps) | Where-Object { $_ -eq 'only-once@1.0.0' }).Count | Should -Be 1
    }
}

Describe 'Test-ONpmPackageInStorage' {
    # Belt-and-braces publish verification: the name-level dir must exist
    # under the one-shot storage; scoped names map to the two-level
    # '@scope\name' path.
    It 'is true when the name-level dir exists under storage' -Tag 'Fast' {
        $storage = Join-Path $script:neRoot 'storage\ok'
        New-Item -ItemType Directory -Path (Join-Path $storage 'my-pkg') -Force | Out-Null
        InModuleScope OfflineSync -ArgumentList $storage {
            param($storage)
            Test-ONpmPackageInStorage -StorageDir $storage -Name 'my-pkg'
        } | Should -BeTrue
    }

    It 'maps a scoped name to the two-level @scope\name path' -Tag 'Fast' {
        $storage = Join-Path $script:neRoot 'storage\scoped'
        New-Item -ItemType Directory -Path (Join-Path $storage '@my-scope\my-pkg') -Force | Out-Null
        InModuleScope OfflineSync -ArgumentList $storage {
            param($storage)
            Test-ONpmPackageInStorage -StorageDir $storage -Name '@my-scope/my-pkg'
        } | Should -BeTrue
    }

    It 'is false when the package is not in storage' -Tag 'Fast' {
        $storage = Join-Path $script:neRoot 'storage\missing'
        New-Item -ItemType Directory -Path $storage -Force | Out-Null
        InModuleScope OfflineSync -ArgumentList $storage {
            param($storage)
            Test-ONpmPackageInStorage -StorageDir $storage -Name 'not-there'
        } | Should -BeFalse
    }
}

Describe 'Invoke-ONpmPublish' {
    # The real publish helper against the fake npm.cmd (args logged via
    # FAKE_NPM_ARGSLOG): --access public is MANDATORY (npm defaults scoped
    # publishes to restricted, which Verdaccio rejects), --userconfig carries
    # the one-shot dummy-auth npmrc (npm refuses credential-less publish
    # client-side while Verdaccio publish: $all accepts any credential) and
    # --no-update-notifier keeps the npm packument out of the storage
    # snapshot; the registry URL must be the one-shot A registry.
    BeforeEach { Reset-NewFakeEnv }
    AfterEach { Reset-NewFakeEnv }

    It 'publishes with --access public and the dummy-auth --userconfig against the given registry' -Tag 'Medium' {
        $argsLog = Join-Path $script:neRoot ('publish-args-' + [guid]::NewGuid().ToString('N') + '.log')
        $env:FAKE_NPM_ARGSLOG = $argsLog
        $env:FAKE_NPM_EXIT = '0'
        $npmCmd = Join-Path $script:fakeBin 'npm.cmd'
        $userConfig = Join-Path $TestDrive 'publish.npmrc'
        $r = InModuleScope OfflineSync -ArgumentList $npmCmd, $userConfig {
            param($npmCmd, $userConfig)
            Invoke-ONpmPublish -NpmExe $npmCmd -PackageDir 'D:\pkg-a' -Registry 'http://127.0.0.1:4874' -UserConfig $userConfig
        }
        $r.ExitCode | Should -Be 0
        $line = [System.IO.File]::ReadAllText($argsLog)
        $line | Should -BeLike '*publish D:\pkg-a*'
        $line | Should -BeLike '*--registry http://127.0.0.1:4874*'
        $line | Should -BeLike "*--userconfig $userConfig*"
        $line | Should -BeLike '*--access public*'
        $line | Should -BeLike '*--ignore-scripts*'
        $line | Should -BeLike '*--no-audit*'
        $line | Should -BeLike '*--no-fund*'
        $line | Should -BeLike '*--no-update-notifier*'
        $line | Should -BeLike '*--loglevel error*'
    }

    It 'returns the exit code and output on failure' -Tag 'Medium' {
        $env:FAKE_NPM_EXIT = '1'
        $npmCmd = Join-Path $script:fakeBin 'npm.cmd'
        $r = InModuleScope OfflineSync -ArgumentList $npmCmd {
            param($npmCmd)
            Invoke-ONpmPublish -NpmExe $npmCmd -PackageDir 'D:\pkg-a' -Registry 'http://127.0.0.1:4874' -UserConfig (Join-Path $TestDrive 'publish.npmrc')
        }
        $r.ExitCode | Should -Be 1
    }
}

Describe 'local candidate, deps spec and delivery rules (pure)' {
    It 'classifies discovery results into failed, deps, publishable and warning-only buckets in order' -Tag 'Fast' {
        $discovered = @(
            [pscustomobject]@{ Dir = 'C:\err'; Name = $null; Version = $null; Error = 'not found'; Warning = $null; Deps = $null },
            [pscustomobject]@{ Dir = 'C:\deps'; Name = $null; Version = $null; Error = $null; Warning = 'deps fallback'; Deps = @('a@1.0.0') },
            [pscustomobject]@{ Dir = 'C:\warn'; Name = 'w'; Version = '1.0.0'; Error = $null; Warning = 'duplicate'; Deps = $null },
            [pscustomobject]@{ Dir = 'C:\ok'; Name = 'ok'; Version = '2.0.0'; Error = $null; Warning = $null; Deps = $null }
        )
        $g = InModuleScope OfflineSync -ArgumentList ([pscustomobject]@{ Items = $discovered }) {
            param($x)
            Get-ONpmLocalCandidateGroups -Discovered @($x.Items)
        }
        $g.Failed.Count | Should -Be 1
        $g.Failed[0].SourceDir | Should -Be 'C:\err'
        $g.Failed[0].Error | Should -Be 'not found'
        $g.DepsCandidates.Count | Should -Be 1
        $g.DepsCandidates[0].Dir | Should -Be 'C:\deps'
        $g.Candidates.Count | Should -Be 1
        $g.Candidates[0].Name | Should -Be 'ok'
        $g.LogMessages.Count | Should -Be 3
        ($g.LogMessages -join '|') | Should -Be 'local package discovery: not found|local package discovery: deps fallback|local package discovery: duplicate'
    }

    It 'splits scoped, unscoped and empty version specs and filters invalid or duplicate names with original indices' -Tag 'Fast' {
        $candidates = @(
            [pscustomobject]@{ Dir = 'C:\a'; Deps = @('Is-Odd@9.9', '@Scope/Pkg@1.0', 'pkg-b@file:../x', 'pkg-c@npm:@scope/legacy', 'broken', 'noSpec@') },
            [pscustomobject]@{ Dir = 'C:\b'; Deps = @('@scope/pkg@2.0', 'other@1.0') }
        )
        $items = @(InModuleScope OfflineSync -ArgumentList ([pscustomobject]@{ Items = $candidates }) {
            param($x)
            Get-ONpmDepsWarmPlan -Candidates @($x.Items) -WarmNames @{ 'is-odd' = $true }
        })
        $items.Count | Should -Be 8
        ($items.Status -join ',') | Should -Be 'skipped-duplicate,,skipped-invalid-spec,skipped-invalid-spec,skipped-invalid-spec,,skipped-duplicate,'
        @($items | Where-Object { $_.Action -eq 'warm' }).Count | Should -Be 3
        ($items | Where-Object { $_.Action -eq 'warm' } | ForEach-Object { $_.WarmSpec }) -join ',' | Should -Be '@Scope/Pkg@1.0,noSpec,other@1.0'
        $items[1].Name | Should -Be '@Scope/Pkg'
        $items[4].Name | Should -Be 'broken'
        $items[4].Spec | Should -Be 'broken'
        ($items | ForEach-Object { $_.Index }) -join ',' | Should -Be '1,2,3,4,5,6,7,8'
    }

    It 'builds local delivery lines and merged section for published packages and warmed deps' -Tag 'Fast' {
        $pub = @([pscustomobject]@{ Name = 'my-pkg'; Version = '1.2.3'; SourceDir = 'C:\src\my-pkg' })
        $ok = @([pscustomobject]@{ Name = '@s/dep'; Spec = '@s/dep@1.0.0'; SourceDir = 'C:\cfg'; Status = 'warmed' })
        $bad = @([pscustomobject]@{ Name = 'bad'; Spec = 'bad@1.0.0'; SourceDir = 'C:\cfg'; Status = 'failed' })
        $r = InModuleScope OfflineSync -ArgumentList ([pscustomobject]@{ P = $pub; O = $ok; B = $bad }) {
            param($x)
            Merge-ONpmLocalResults -Enabled $true -Dirs @('C:\src', 'C:\cfg') -Published $x.P -Failed $x.B -DepsOk $x.O -DepsFailed $x.B -NpmDir 'C:\staging\npm'
        }
        $r.ListPath | Should -Be 'C:\staging\npm\local-packages.txt'
        $r.Section.published.Count | Should -Be 1
        $r.Section.failed.Count | Should -Be 1
        $r.Section.deps.Count | Should -Be 2
        $r.Content | Should -Match 'my-pkg@1\.2\.3  # local: C:\\src\\my-pkg'
        $r.Content | Should -Match '@s/dep@1\.0\.0  # deps: C:\\cfg'
    }

    It 'produces deps-only delivery content without # local lines' -Tag 'Fast' {
        $ok = @([pscustomobject]@{ Name = 'only-dep'; Spec = 'only-dep@^1.0.0'; SourceDir = 'C:\cfg'; Status = 'warmed' })
        $r = InModuleScope OfflineSync -ArgumentList $ok {
            param($deps)
            Merge-ONpmLocalResults -Enabled $true -Dirs @('C:\cfg') -Published @() -Failed @() -DepsOk @($deps) -DepsFailed @() -NpmDir 'C:\npm'
        }
        $r.ListPath | Should -Be 'C:\npm\local-packages.txt'
        $r.Content | Should -Match 'only-dep@\^1\.0\.0  # deps: '
        $r.Content | Should -Not -Match '# local: '
    }

    It 'does not produce local-packages.txt content when nothing was published or warmed' -Tag 'Fast' {
        $r = InModuleScope OfflineSync {
            Merge-ONpmLocalResults -Enabled $false -Dirs @() -Published @() -Failed @() -DepsOk @() -DepsFailed @() -NpmDir 'C:\staging\npm'
        }
        $r.ListPath | Should -BeNullOrEmpty
        $r.Content | Should -BeNullOrEmpty
        $r.Section.enabled | Should -BeFalse
        $r.Section.listPath | Should -BeNullOrEmpty
    }
}

Describe 'Export-OSyncNpm local package prewarm wiring' {
    BeforeAll {
        function New-LocalPkgDir {
            param([string]$Parent, [string]$Name, [string]$Version, [string]$Json = $null)
            $dir = Join-Path $Parent $Name
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            if ([string]::IsNullOrWhiteSpace($Json)) {
                $Json = '{"name":"' + $Name + '","version":"' + $Version + '"}'
            }
            [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'), $Json, (New-Object System.Text.UTF8Encoding($false)))
            return $dir
        }

        function New-DepsManifestDir {
            param([string]$Parent, [string]$DirName, [string]$DepsJson)
            $dir = Join-Path $Parent $DirName
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $dir 'package.json'), ('{ "dependencies": ' + $DepsJson + ' }'), (New-Object System.Text.UTF8Encoding($false)))
            return $dir
        }

        function New-LocalExportFixture {
            param(
                [string]$Name,
                [string[]]$NpmLocalDirs,
                [switch]$NoNpmLocalDirs,
                [string]$NpmListContent = 'is-odd@3.0.1'
            )
            $root = Join-Path $TestDrive ('local-fx-' + $Name + '-' + [guid]::NewGuid().ToString('N'))
            $npmList = Join-Path $root 'npm-list.txt'
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            [System.IO.File]::WriteAllText($npmList, $NpmListContent, (New-Object System.Text.UTF8Encoding($false)))
            $runtime = Join-Path $root 'runtime-winget.txt'
            [System.IO.File]::WriteAllText($runtime, "OpenJS.NodeJS.LTS@24.19.0`n", (New-Object System.Text.UTF8Encoding($false)))
            $cfgArgs = @{
                VerdaccioVersion     = '6.10.2'
                NpmListPath          = $npmList
                RuntimeWhitelistPath = $runtime
                RepoRoot             = Join-Path $root 'repo'
                StagingRoot          = Join-Path $root 'staging-root'
            }
            if (-not $NoNpmLocalDirs) { $cfgArgs.NpmLocalDirs = $NpmLocalDirs }
            return [pscustomobject]@{
                Config     = (New-NeConfig @cfgArgs)
                StagingDir = (Join-Path $root 'gen1')
                NpmList    = $npmList
                Root       = $root
            }
        }

        function New-LocalStorageMarker {
            param([string]$StagingDir, [string[]]$Names)
            foreach ($n in @($Names)) {
                $p = Join-Path $StagingDir ('npm\storage\' + $n.Replace('/', '\'))
                New-Item -ItemType Directory -Path $p -Force | Out-Null
            }
        }
    }

    BeforeEach {
        $toolScript = Join-Path $TestDrive ('local-fake-tool-' + [guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($toolScript,
            'param([Parameter(ValueFromRemainingArguments=$true)]$Remaining) $global:LASTEXITCODE = 0',
            (New-Object System.Text.UTF8Encoding($false)))
        InModuleScope OfflineSync -ArgumentList $toolScript, $TestDrive {
            param($scriptPath, $drive)
            $script:LocalToolScript = $scriptPath
            $script:LocalDrive = $drive
            $script:LocalPublishCalls = @()
            $script:LocalInstallCalls = @()
            $script:LocalRobocopyCalls = @()
            $script:LocalCallOrder = @()
            $script:LocalPublishFailOnCall = 0
            $script:LocalInstallFailSpecs = @()
            Mock Get-ONpmExe { return $script:LocalToolScript }
            Mock Test-OSyncNpmNodeCompat { return [pscustomobject]@{ Compatible = $true; EnginesNode = '>=22'; Reason = 'ok' } }
            Mock Get-ONodeExe { return (Join-Path $script:LocalDrive 'node.exe') }
            Mock Test-OSyncPortListening { return $false }
            Mock Wait-OSyncPortListening { return $true }
            Mock Start-OVerdaccioProcess { return [pscustomobject]@{ Id = 12345 } }
            Mock Stop-OVerdaccioProcess { }
            Mock Start-Sleep { }
            Mock Invoke-OSyncRobocopy {
                param([string]$Source, [string]$Destination, [string[]]$ExtraArgs = @())
                $script:LocalRobocopyCalls += [pscustomobject]@{ Source = $Source; Destination = $Destination; ExtraArgs = @($ExtraArgs) }
                New-Item -ItemType Directory -Path $Destination -Force | Out-Null
                return 0
            }
            Mock Get-ONpmExportLocalWorkRoot {
                $dir = Join-Path $script:LocalDrive ('local-work-' + [guid]::NewGuid().ToString('N'))
                New-Item -ItemType Directory -Path (Join-Path $dir 'verdaccio-a\node_modules\verdaccio\bin') -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $dir 'verdaccio-a\node_modules\verdaccio\bin\verdaccio'), 'fake entry')
                return $dir
            }
            Mock Invoke-ONpmPublish {
                param([string]$NpmExe, [string]$PackageDir, [string]$Registry, [string]$UserConfig, [bool]$Echo = $false)
                $script:LocalPublishCalls += [pscustomobject]@{ PackageDir = $PackageDir; Registry = $Registry; UserConfig = $UserConfig; Echo = $Echo }
                $script:LocalNpmrcContent = [System.IO.File]::ReadAllText($UserConfig)
                $script:LocalCallOrder += ('publish:' + (Split-Path -Leaf $PackageDir))
                if ($script:LocalPublishFailOnCall -gt 0 -and @($script:LocalPublishCalls).Count -eq $script:LocalPublishFailOnCall) {
                    return [pscustomobject]@{ ExitCode = 1; Output = @('npm ERR! E402 private package') }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = @('ok') }
            }
            Mock Invoke-ONpmInstall {
                param([string]$NpmExe, [string]$Spec, [string]$Registry, [string]$Prefix, [string]$CacheDir, [bool]$Echo = $false)
                $script:LocalInstallCalls += [pscustomobject]@{ Spec = $Spec; Registry = $Registry; Prefix = $Prefix; CacheDir = $CacheDir; Echo = $Echo }
                $script:LocalCallOrder += ('install:' + $Spec)
                if (@($script:LocalInstallFailSpecs) -contains $Spec) {
                    return [pscustomobject]@{ ExitCode = 1; Output = @('npm ERR! 404 not found') }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = @('ok') }
            }
        }
    }

    It 'publishes all local packages before install-verifying with fresh caches and delivers local-packages.txt' -Tag 'Fast' {
        $srcRoot = Join-Path $TestDrive ('src-' + [guid]::NewGuid().ToString('N'))
        $selfDir = New-LocalPkgDir -Parent $srcRoot -Name 'local-self' -Version '1.0.0'
        $parentDir = Join-Path $srcRoot 'children'
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        $childDir = New-LocalPkgDir -Parent $parentDir -Name 'local-child' -Version '2.0.0'
        $fx = New-LocalExportFixture -Name 'happy' -NpmLocalDirs @($selfDir, $parentDir) -NpmListContent "is-odd@3.0.1`nleft-pad@1.3.0"
        New-LocalStorageMarker -StagingDir $fx.StagingDir -Names @('local-self', 'local-child')

        $report = Export-OSyncNpm -Config $fx.Config -StagingDir $fx.StagingDir

        $order = @(InModuleScope OfflineSync { @($script:LocalCallOrder) })
        $publishIdx = @(for ($i = 0; $i -lt $order.Count; $i++) { if ($order[$i] -like 'publish:*') { $i } })
        $localInstallIdx = @(for ($i = 0; $i -lt $order.Count; $i++) { if ($order[$i] -like 'install:local-*') { $i } })
        $publishIdx.Count | Should -Be 2
        $localInstallIdx.Count | Should -Be 2
        ($publishIdx[-1] -lt $localInstallIdx[0]) | Should -BeTrue

        $pubs = @(InModuleScope OfflineSync { @($script:LocalPublishCalls) })
        $pubs.Count | Should -Be 2
        foreach ($p in $pubs) {
            $p.Registry | Should -Be 'http://127.0.0.1:4874'
            $p.PackageDir | Should -Not -Be $selfDir
            $p.PackageDir | Should -Not -Be $childDir
            $p.PackageDir | Should -BeLike '*local-pkg-*'
        }
        $pubs[0].UserConfig | Should -BeLike '*publish.npmrc'
        $pubs[1].UserConfig | Should -Be $pubs[0].UserConfig
        $npmrcText = InModuleScope OfflineSync { $script:LocalNpmrcContent }
        $npmrcText | Should -Match '//127\.0\.0\.1:4874/:_auth="dXNlcjpwYXNz"'

        $installs = @(InModuleScope OfflineSync { @($script:LocalInstallCalls) })
        $localInstalls = @($installs | Where-Object { $_.Spec -like 'local-*' })
        $localInstalls.Count | Should -Be 2
        $localInstalls[0].CacheDir | Should -Not -Be $localInstalls[1].CacheDir
        $localInstalls[0].Prefix | Should -BeLike '*install-local-*'

        $report.local.enabled | Should -BeTrue
        $report.local.published.Count | Should -Be 2
        $report.local.failed.Count | Should -Be 0
        $report.warmed.Count | Should -Be 2
        @($report.warmed | Where-Object { $_.Name -like 'local-*' }).Count | Should -Be 0
        [System.IO.File]::ReadAllText((Join-Path $fx.StagingDir 'npm\packages.txt')) | Should -BeExactly ([System.IO.File]::ReadAllText($fx.NpmList))
        Test-OSyncVerdaccioBYaml -Content ([System.IO.File]::ReadAllText((Join-Path $fx.StagingDir 'npm\verdaccio-b.yml'))) | Should -BeTrue

        $listPath = Join-Path $fx.StagingDir 'npm\local-packages.txt'
        $parsed = @(Read-OSyncNpmList -Path $listPath)
        $parsed.Count | Should -Be 2
        ([System.IO.File]::ReadAllText($listPath)) | Should -Match '# local: '
    }

    It 'records publish, install-verify and deps warm failures without stopping remaining work' -Tag 'Fast' {
        $srcRoot = Join-Path $TestDrive ('src-fail-' + [guid]::NewGuid().ToString('N'))
        $dirA = New-LocalPkgDir -Parent $srcRoot -Name 'pkg-pubfail' -Version '1.0.0'
        $dirB = New-LocalPkgDir -Parent $srcRoot -Name 'pkg-instfail' -Version '2.0.0'
        $depsDir = New-DepsManifestDir -Parent $srcRoot -DirName 'cfg-deps' -DepsJson '{"will-fail":"1.0.0","will-ok":"2.0.0","skip-colon":"file:../x"}'
        $fx = New-LocalExportFixture -Name 'failures' -NpmLocalDirs @($dirA, $dirB, $depsDir)
        New-LocalStorageMarker -StagingDir $fx.StagingDir -Names @('pkg-instfail')
        InModuleScope OfflineSync {
            $script:LocalPublishFailOnCall = 1
            $script:LocalInstallFailSpecs = @('pkg-instfail@2.0.0', 'will-fail@1.0.0')
        }

        $report = Export-OSyncNpm -Config $fx.Config -StagingDir $fx.StagingDir
        $report.local.failed.Count | Should -Be 3
        @($report.local.failed | Where-Object { $_.Name -eq 'pkg-pubfail' -and $_.Error -like '*npm publish failed*' }).Count | Should -Be 1
        @($report.local.failed | Where-Object { $_.Name -eq 'pkg-instfail' -and $_.Error -like '*install-verify failed*' }).Count | Should -Be 1
        @($report.local.failed | Where-Object { $_.Name -eq 'will-fail' -and $_.Error -like '*deps warm failed*' }).Count | Should -Be 1

        $installs = @(InModuleScope OfflineSync { @($script:LocalInstallCalls) })
        @($installs | Where-Object { $_.Spec -eq 'pkg-pubfail@1.0.0' }).Count | Should -Be 0
        @($installs | Where-Object { $_.Spec -eq 'pkg-instfail@2.0.0' }).Count | Should -Be 1
        $report.local.published.Count | Should -Be 1
        @($report.local.deps | Where-Object { $_.Status -eq 'warmed' }).Count | Should -Be 1
        @($report.local.deps | Where-Object { $_.Status -eq 'failed' }).Count | Should -Be 1
        @($report.local.deps | Where-Object { $_.Name -eq 'skip-colon' -and $_.Status -eq 'skipped-invalid-spec' }).Count | Should -Be 1
        @($installs | Where-Object { $_.Spec -eq 'will-ok@2.0.0' }).Count | Should -Be 1
        @($installs | Where-Object { $_.Spec -eq 'will-fail@1.0.0' }).Count | Should -Be 1
        @($installs | Where-Object { $_.Spec -like 'skip-colon*' }).Count | Should -Be 0
        @($report.local.deps | Where-Object { $_.Name -eq 'will-ok' -and $_.Spec -eq 'will-ok@2.0.0' -and $_.Status -eq 'warmed' }).Count | Should -Be 1
        Test-Path -LiteralPath (Join-Path $fx.StagingDir 'npm\local-packages.txt') | Should -BeTrue
    }

    It 'keeps absent and empty paths.npmLocalDirs gates identical to baseline with zero publishes' -Tag 'Fast' {
        $fx1 = New-LocalExportFixture -Name 'gateoff' -NoNpmLocalDirs
        $fx2 = New-LocalExportFixture -Name 'gateempty' -NpmLocalDirs @()
        $r1 = Export-OSyncNpm -Config $fx1.Config -StagingDir $fx1.StagingDir
        $r2 = Export-OSyncNpm -Config $fx2.Config -StagingDir $fx2.StagingDir
        $r1.local.enabled | Should -BeFalse
        $r2.local.enabled | Should -BeFalse
        $r1.local.listPath | Should -BeNullOrEmpty
        $r2.local.listPath | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $fx1.StagingDir 'npm\local-packages.txt') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $fx2.StagingDir 'npm\local-packages.txt') | Should -BeFalse
        $pubs = @(InModuleScope OfflineSync { @($script:LocalPublishCalls) })
        $pubs.Count | Should -Be 0
    }

    It 'copies a UNC source to local scratch and publishes only the local copy' -Tag 'Fast' {
        $uncDir = '\fake-share\pkg'
        $fx = New-LocalExportFixture -Name 'unc' -NpmLocalDirs @($uncDir)
        New-LocalStorageMarker -StagingDir $fx.StagingDir -Names @('unc-pkg')
        InModuleScope OfflineSync {
            Mock Get-ONpmLocalPackageDirs {
                param([string[]]$Dirs)
                return @([pscustomobject]@{ Dir = '\fake-share\pkg'; Name = 'unc-pkg'; Version = '1.0.0'; Error = $null; Warning = $null })
            }
        }

        $report = Export-OSyncNpm -Config $fx.Config -StagingDir $fx.StagingDir
        $robos = @(InModuleScope OfflineSync { @($script:LocalRobocopyCalls) })
        $localRobos = @($robos | Where-Object { $_.Source -eq $uncDir })
        $localRobos.Count | Should -Be 1
        $pubs = @(InModuleScope OfflineSync { @($script:LocalPublishCalls) })
        $pubs.Count | Should -Be 1
        $pubs[0].PackageDir | Should -Not -Match '^\\'
        $pubs[0].PackageDir | Should -BeLike '*local-pkg-*'
        $report.local.published[0].SourceDir | Should -Be $uncDir
    }
}

Describe 'npm stable registry metadata reuse' {
    BeforeEach {
        $script:stableRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:previousNpm = Join-Path $script:stableRoot 'previous\npm'
        $script:currentNpm = Join-Path $script:stableRoot 'current\npm'
        foreach ($npmDir in @($script:previousNpm, $script:currentNpm)) {
            New-Item -ItemType Directory -Path (Join-Path $npmDir 'storage\demo') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $npmDir 'packages.txt'), 'demo@1.0.0')
            [System.IO.File]::WriteAllBytes((Join-Path $npmDir 'storage\demo\demo-1.0.0.tgz'), [byte[]]@(1, 2, 3, 4))
        }
        [System.IO.File]::WriteAllText((Join-Path $script:previousNpm 'storage\.verdaccio-db.json'), '{"secret":"stable"}')
        [System.IO.File]::WriteAllText((Join-Path $script:currentNpm 'storage\.verdaccio-db.json'), '{"secret":"random"}')
        [System.IO.File]::WriteAllText((Join-Path $script:previousNpm 'storage\demo\package.json'), '{"_rev":"stable"}')
        [System.IO.File]::WriteAllText((Join-Path $script:currentNpm 'storage\demo\package.json'), '{"_rev":"random"}')
    }

    It 'reuses the database and package metadata when manifests and tarballs are unchanged' -Tag 'Fast' {        $result = Restore-OSyncNpmStableMetadata -CurrentNpmDir $script:currentNpm -PreviousNpmDir $script:previousNpm

        $result.stabilized | Should -BeTrue
        $result.restoredFiles | Should -Be 2
        [System.IO.File]::ReadAllText((Join-Path $script:currentNpm 'storage\.verdaccio-db.json')) | Should -Be '{"secret":"stable"}'
        [System.IO.File]::ReadAllText((Join-Path $script:currentNpm 'storage\demo\package.json')) | Should -Be '{"_rev":"stable"}'
    }

    It 'keeps current metadata when a tarball actually changes' -Tag 'Fast' {        [System.IO.File]::WriteAllBytes((Join-Path $script:currentNpm 'storage\demo\demo-1.0.0.tgz'), [byte[]]@(1, 2, 3, 5))

        $result = Restore-OSyncNpmStableMetadata -CurrentNpmDir $script:currentNpm -PreviousNpmDir $script:previousNpm

        $result.stabilized | Should -BeFalse
        $result.reason | Should -Match 'tarball changed'
        [System.IO.File]::ReadAllText((Join-Path $script:currentNpm 'storage\.verdaccio-db.json')) | Should -Be '{"secret":"random"}'
        [System.IO.File]::ReadAllText((Join-Path $script:currentNpm 'storage\demo\package.json')) | Should -Be '{"_rev":"random"}'
    }
}
