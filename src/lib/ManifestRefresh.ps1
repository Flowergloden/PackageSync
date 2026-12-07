#Requires -Version 5.1
# Non-interactive refresh: the manifest remains the allowlist, never an inventory.
function Update-OSyncManifestVersions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][ValidateSet('winget', 'pip', 'npm', 'bun')][string]$Category,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][array]$Installed
    )

    # Validate before writing; do not silently repair malformed input.
    switch ($Category) {
        'winget' { $null = Read-OSyncWingetList -Path $Path }
        'pip'    { $null = Read-OSyncRequirements -Path $Path }
        default  { $null = Read-OSyncNpmList -Path $Path }
    }
    $versions = @{}
    $scopes = @{}
    foreach ($package in $Installed) {
        $name = if ($Category -eq 'winget') { [string]$package.Id } else { [string]$package.Name }
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        $key = if ($Category -eq 'pip') { ConvertTo-OSyncPep503Name -Name $name } else { $name.ToLowerInvariant() }
        $version = [string]$package.Version
        if (-not [string]::IsNullOrWhiteSpace($version) -and
            $version -notmatch '[\s@#;]' -and $version -ne 'unknown') {
            # Multiple installations with conflicting versions cannot safely be pinned.
            if ($versions.ContainsKey($key) -and $versions[$key] -ne $version) { $versions[$key] = $null }
            else { $versions[$key] = $version }
        }
        if ($Category -eq 'winget') {
            $scope = [string]$package.Scope
            if ($scope -match '^(?i:user|machine)$') {
                $scope = $scope.ToLowerInvariant()
                if ($scopes.ContainsKey($key) -and $scopes[$key] -ne $scope) { $scopes[$key] = $null }
                else { $scopes[$key] = $scope }
            }
        }
    }

    $original = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    # Retain each original newline, comments, indentation and final-newline state.
    $parts = [regex]::Split($original, '(\r\n|\n|\r)')
    $updated = 0
    # Hashes are tied to the old payload; leave hash-locked requirements untouched.
    $hashLocked = $Category -eq 'pip' -and $original -match '--hash(?:=|\s)'
    for ($i = 0; $i -lt $parts.Count; $i += 2) {
        $pattern = if ($Category -eq 'pip') {
            '^(?<indent>\s*)(?<name>[A-Za-z0-9][A-Za-z0-9._-]*)(?<extras>\[[^\]]+\])?(?:==[^\s;#*=]+)?(?<suffix>\s*(?:;[^#]*)?(?:#.*)?)$'
        } elseif ($Category -eq 'winget') {
            '^(?<indent>\s*)(?<name>[^\s@#]+)(?:@(?<version>[^\s#]+))?(?<scope>\s+(?i:user|machine))?(?<suffix>\s*(?:#.*)?)$'
        } else {
            '^(?<indent>\s*)(?<name>@[^\s/@]+/[^\s@#]+|[^\s@#]+)(?:@[^\s#]+)?(?<suffix>\s*(?:#.*)?)$'
        }
        if ($hashLocked -or $parts[$i] -notmatch $pattern) { continue }
        $name = $Matches['name']
        $indent = $Matches['indent']
        $suffix = $Matches['suffix']
        $extras = $Matches['extras']
        $key = if ($Category -eq 'pip') { ConvertTo-OSyncPep503Name -Name $name } else { $name.ToLowerInvariant() }

        if ($Category -eq 'winget') {
            $version = $Matches['version']
            if ($versions.ContainsKey($key) -and -not [string]::IsNullOrWhiteSpace([string]$versions[$key])) {
                $version = [string]$versions[$key]
            }
            $scope = ([string]$Matches['scope']).Trim().ToLowerInvariant()
            if ($scopes.ContainsKey($key) -and -not [string]::IsNullOrWhiteSpace([string]$scopes[$key])) {
                $scope = [string]$scopes[$key]
            }
            $pin = $name
            if (-not [string]::IsNullOrWhiteSpace($version)) { $pin += "@$version" }
            if (-not [string]::IsNullOrWhiteSpace($scope)) { $pin += " $scope" }
        }
        else {
            if (-not $versions.ContainsKey($key) -or [string]::IsNullOrWhiteSpace([string]$versions[$key])) { continue }
            $pin = if ($Category -eq 'pip') { "$name$extras==$($versions[$key])" } else { "$name@$($versions[$key])" }
        }
        $line = "$indent$pin$suffix"
        if ($line -cne $parts[$i]) { $parts[$i] = $line; $updated++ }
    }
    $backupPath = $null
    if ($updated -gt 0) {
        $backupPath = "$Path.bak-$([datetime]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ'))-$([guid]::NewGuid().ToString('N'))"
        Copy-Item -LiteralPath $Path -Destination $backupPath -ErrorAction Stop
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191
        [System.IO.File]::WriteAllText($Path, ($parts -join ''), (New-Object System.Text.UTF8Encoding($bom)))
    }
    return [pscustomobject]@{ Changed = ($updated -gt 0); Updated = $updated; BackupPath = $backupPath }
}

function Get-OSyncLatestWingetVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $false)][string]$WingetExePath
    )

    if ([string]::IsNullOrWhiteSpace($WingetExePath)) {
        $WingetExePath = Resolve-OSyncWingetExePath
    }
    if ([string]::IsNullOrWhiteSpace($WingetExePath)) {
        throw "Get-OSyncLatestWingetVersion: winget.exe not found while resolving the latest version of '$Id'."
    }

    $oldEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = (& $WingetExePath show --id $Id -e --source winget --accept-source-agreements --disable-interactivity 2>&1 | Out-String)
        $exitCode = $LASTEXITCODE
    }
    catch {
        throw "Get-OSyncLatestWingetVersion: winget show failed for '$Id': $($_.Exception.Message)"
    }
    finally {
        $ErrorActionPreference = $oldEap
    }
    if ($exitCode -ne 0) {
        throw "Get-OSyncLatestWingetVersion: winget show failed for '$Id' with exit code $exitCode."
    }

    $match = [regex]::Match($output, '(?m)^\s*[^:\r\n：]+[:：]\s*(?<version>\d[^\s]*)\s*$')
    if (-not $match.Success) {
        throw "Get-OSyncLatestWingetVersion: could not parse the latest version of '$Id' from winget show output."
    }
    return $match.Groups['version'].Value.Trim()
}

function Resolve-OSyncRuntimeWingetVersions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][array]$Installed
    )

    $entries = @(Read-OSyncWingetList -Path $Path)
    $versions = @{}
    foreach ($package in $Installed) {
        $id = [string]$package.Id
        $version = [string]$package.Version
        if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($version) -or
            $version -match '[\s@#;]' -or $version -eq 'unknown') { continue }
        $key = $id.ToLowerInvariant()
        if ($versions.ContainsKey($key) -and $versions[$key] -ne $version) { $versions[$key] = $null }
        else { $versions[$key] = $version }
    }

    $resolved = @()
    foreach ($entry in $entries) {
        $key = $entry.Id.ToLowerInvariant()
        $version = $null
        if ($versions.ContainsKey($key)) { $version = [string]$versions[$key] }
        if ([string]::IsNullOrWhiteSpace($version)) {
            $version = Get-OSyncLatestWingetVersion -Id $entry.Id
        }
        $resolved += [pscustomobject]@{ Id = $entry.Id; Version = $version }
    }
    return $resolved
}

function Invoke-OSyncManifestRefresh {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][ValidateSet('winget', 'pip', 'npm', 'runtime')][string]$Category
    )

    $targets = switch ($Category) {
        'winget' { @{ Kind = 'winget'; PathKey = 'wingetWhitelist' } }
        'pip' { @{ Kind = 'pip'; PathKey = 'requirements' } }
        'npm' {
            @{ Kind = 'npm'; PathKey = 'npmList' }
            if (Test-OSyncBunEnabled -Config $Config) { @{ Kind = 'bun'; PathKey = 'bunList' } }
        }
        'runtime' { @{ Kind = 'winget'; PathKey = 'runtimeWhitelist' } }
    }
    foreach ($target in $targets) {
        $rawPath = [string](Get-ONestedValue -Object $Config -Path "paths.$($target.PathKey)")
        if ($target.Kind -eq 'bun' -and [string]::IsNullOrWhiteSpace($rawPath)) { continue }
        $path = Resolve-OSyncConfigPath -Config $Config -Path $rawPath
        if ($target.Kind -eq 'bun') {
            # Missing/empty bun lists are legal and do not require a local bun executable.
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
            if (@(Read-OSyncNpmList -Path $path).Count -eq 0) { continue }
        }
        Write-OSyncLog -Category 'export' -Level Info -Message "manifest refresh: '$Category' collecting installed $($target.Kind) versions$(if ($target.Kind -eq 'winget') { '/scopes' }) for '$path'." -Config $Config | Out-Null
        $installed = switch ($target.Kind) {
            'winget' { Get-OSyncInstalledWinget }
            'pip' { Get-OSyncInstalledPip }
            'npm' { Get-OSyncInstalledNpm }
            'bun' { Get-OSyncInstalledBun }
        }
        if ($Category -eq 'runtime') {
            Write-OSyncLog -Category 'export' -Level Info -Message "manifest refresh: resolving latest winget versions for runtime entries without a usable A-side installed version." -Config $Config | Out-Null
            $installed = @(Resolve-OSyncRuntimeWingetVersions -Path $path -Installed @($installed))
        }
        $result = Update-OSyncManifestVersions -Path $path -Category $target.Kind -Installed @($installed)
        Write-OSyncLog -Category 'export' -Level Info -Message "manifest refresh: '$path' updated $($result.Updated) entries (backup '$($result.BackupPath)')." -Config $Config | Out-Null
    }
}
