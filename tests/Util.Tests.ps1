#Requires -Version 5.1
<#
  Util.Tests.ps1 - Pester 5 tests for src\lib\Util.ps1.

  Focus: the bounded retry with backoff in Invoke-OSyncDownload. Production
  hit transient HTTP 503s from the corporate proxy's CONNECT tunnel
  (github.com chezmoi zip, aka.ms/getwinget msixbundle) that cleared minutes
  later: one retry-less Invoke-WebRequest call aborted the whole export
  category on a blip. These tests pin the fix: 3 attempts total (initial + 2
  retries), 5s then 15s backoff, retry on ANY Invoke-WebRequest exception,
  and the ORIGINAL exception rethrown after the final failed attempt so
  callers/error messages are unchanged.

  Util.ps1 is dot-sourced (not module-imported) so Mock Invoke-WebRequest
  intercepts the real call - same pattern as tests\DotfilesExport.Tests.ps1.
  Start-Sleep is mocked to a no-op so the suite is fast; no network is ever
  touched; downloads land under $TestDrive.

  Run:
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester tests\Util.Tests.ps1 -PassThru"
    pwsh      -NoProfile -Command "Invoke-Pester tests\Util.Tests.ps1 -PassThru"
#>

Describe 'Invoke-OSyncDownload' {

    BeforeAll {
        # Dot-source the real utility library so the function under test IS the
        # production code; the mocks below land in this same scope and
        # intercept its internal Invoke-WebRequest / Start-Sleep calls.
        . (Join-Path $PSScriptRoot '..\src\lib\Util.ps1')
    }

    BeforeEach {
        # Per-It knob: how many leading Invoke-WebRequest calls must fail.
        $script:FailFirstAttempts = 0
        $script:DownloadAttempt = 0

        # Retry delays must not slow the suite down: sleep becomes a no-op.
        Mock Start-Sleep { }

        # Mock the download: fail the first N calls with the proxy tunnel 503
        # observed in production, then "download" by materializing OutFile
        # exactly like the real cmdlet would (the function under test
        # pre-creates the parent directory before the first attempt).
        Mock Invoke-WebRequest {
            param($Uri, $OutFile)
            $script:DownloadAttempt++
            if ($script:DownloadAttempt -le $script:FailFirstAttempts) {
                throw 'The proxy tunnel request to proxy http://10.255.243.177:3128 failed with status code 503'
            }
            [System.IO.File]::WriteAllText($OutFile, 'downloaded payload')
        }
    }

    It 'succeeds on the 2nd attempt after one transient failure' -Tag Fast {
        $script:FailFirstAttempts = 1
        $outFile = Join-Path $TestDrive 'retry-once\retry-once.bin'

        $w = @()
        $result = Invoke-OSyncDownload -Uri 'https://github.com/twpayne/chezmoi/releases/download/v2.72.0/chezmoi_2.72.0_windows_amd64.zip' -OutFile $outFile -WarningVariable w -WarningAction SilentlyContinue

        $result | Should -BeOfType System.IO.FileInfo
        Test-Path -LiteralPath $outFile -PathType Leaf | Should -BeTrue
        $result.FullName | Should -Be ([System.IO.Path]::GetFullPath($outFile))
        Should -Invoke Invoke-WebRequest -Times 2
        Should -Invoke Start-Sleep -Times 1 -ParameterFilter { $Seconds -eq 5 }
        @($w).Count | Should -Be 1
        ($w -join '') | Should -Match 'attempt 1 of 3'
        ($w -join '') | Should -Match 'retrying in 5s'
    }

    It 'succeeds on the first attempt (single call, no retries)' -Tag Fast {
        $script:FailFirstAttempts = 0
        $outFile = Join-Path $TestDrive 'first-try\first-try.bin'

        $w = @()
        $result = Invoke-OSyncDownload -Uri 'https://aka.ms/getwinget' -OutFile $outFile -WarningVariable w -WarningAction SilentlyContinue

        $result | Should -BeOfType System.IO.FileInfo
        Test-Path -LiteralPath $outFile -PathType Leaf | Should -BeTrue
        $result.FullName | Should -Be ([System.IO.Path]::GetFullPath($outFile))
        Should -Invoke Invoke-WebRequest -Times 1
        Should -Invoke Start-Sleep -Times 0
        @($w).Count | Should -Be 0
    }

    It 'rethrows the original exception after all 3 attempts fail' -Tag Fast {
        $script:FailFirstAttempts = 99
        $outFile = Join-Path $TestDrive 'always-fail\always-fail.bin'
        $script:DownloadWarnings = @()

        { Invoke-OSyncDownload -Uri 'https://github.com/example/payload.bin' -OutFile $outFile -WarningVariable script:DownloadWarnings -WarningAction SilentlyContinue } |
            Should -Throw -ExpectedMessage '*proxy tunnel*503*'

        Should -Invoke Invoke-WebRequest -Times 3
        Should -Invoke Start-Sleep -Times 1 -ParameterFilter { $Seconds -eq 5 }
        Should -Invoke Start-Sleep -Times 1 -ParameterFilter { $Seconds -eq 15 }
        @($script:DownloadWarnings).Count | Should -Be 2
        ($script:DownloadWarnings -join '') | Should -Match 'retrying in 5s'
        ($script:DownloadWarnings -join '') | Should -Match 'retrying in 15s'
    }
}
