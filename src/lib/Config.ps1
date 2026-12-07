#Requires -Version 5.1
<#
  Config.ps1 - configuration loading and validation for PakageSync.
  Windows PowerShell 5.1 compatible: no PS7-only syntax.

  Get-OSyncConfig -Path <file> reads a packagesync JSON config and validates:
    - every required key is present and non-empty (the error names the key),
    - schemaVersion == 1, role is "A" or "B",
    - httpPort / verdaccioPort / npm.aVerdaccioPort are integers 1..65535,
    - categories.{winget,pip,npm,dotfiles} are booleans,
    - winget.architecture in {x64,x86,arm64},
      (winget.scope is NO LONGER a config key: regular packages prefer the
      A-side installed scope carried by the delivered package list, with a
      user-first fallback for legacy unscoped entries. Runtime bootstrap is
      fixed machine. The key is tolerated in old configs but never read.)
    - pip.downloadArgs is a non-empty array,
  and enforces the cross-field rule:
    categories.pip OR categories.npm enabled => categories.winget MUST be
    enabled (the runtime bootstrap payload - the Python/Node winget entries -
    lives under the winget category directory; Oracle m7 / Momus m6).
  Returns the parsed PSCustomObject with a DERIVED toolRoot NoteProperty
  (the parent of the config file's parent - the repo owning the operator
  manifests) stamped on it; Resolve-OSyncConfigPath resolves config.paths.*
  against that tool root (never config.repoRoot, the output landing dir).
  Optional local package directory arrays `paths.npmLocalDirs` and
  `paths.pipLocalDirs` gate whether npm/pip export also harvests pre-staged
  local packages. Either key may be absent or an empty array (both mean OFF
  because PowerShell 5.1 turns empty JSON arrays into `$null`). When present
  and non-null every element must be a non-empty, non-whitespace string.

#>

function Get-ONestedValue {
    # Walks a dotted path ("npm.aVerdaccioPort") on a PSCustomObject.
    # Returns $null when any segment is missing or the value is JSON null.
    param(
        [Parameter(Mandatory = $true)]$Object,
        [Parameter(Mandatory = $true)][string]$Path
    )
    $current = $Object
    foreach ($part in ($Path -split '\.')) {
        if ($null -eq $current) { return $null }
        if ($current.PSObject.Properties.Name -notcontains $part) { return $null }
        $current = $current.$part
    }
    return $current
}

function Assert-OPort {
    param($Value, [string]$Key)
    $number = 0
    $ok = $false
    try {
        $number = [int]$Value
        $ok = $true
    }
    catch {
        $ok = $false
    }
    if (-not $ok -or $number -lt 1 -or $number -gt 65535) {
        throw "Get-OSyncConfig: config key '$Key' must be an integer port number in 1-65535; got '$Value'."
    }
}

function Get-OSyncConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Get-OSyncConfig: config file not found: '$Path'."
    }

    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    $config = $null
    try {
        $config = $raw | ConvertFrom-Json
    }
    catch {
        throw "Get-OSyncConfig: config file '$Path' is not valid JSON: $($_.Exception.Message)"
    }

    # --- required keys (presence + non-empty strings) ---
    $requiredKeys = @(
        'schemaVersion', 'role', 'repoRoot', 'stagingRoot', 'httpBind',
        'httpPort', 'verdaccioPort', 'npm.aVerdaccioPort', 'stateDir',
        'winget.architecture',
        'pip.downloadArgs', 'pip.upgradeOnApply', 'pip.allowSdist',
        'paths.wingetWhitelist', 'paths.runtimeWhitelist', 'paths.requirements',
        'paths.npmList', 'paths.dotfilesSource',
        'pins.chezmoi.version', 'pins.chezmoi.url', 'pins.chezmoi.sha256',
        'pins.appInstaller.vcRedistUrl', 'pins.appInstaller.vcRedistSha256',
        'pins.npm.verdaccioVersion'
    )
    foreach ($key in $requiredKeys) {
        $value = Get-ONestedValue -Object $config -Path $key
        if ($null -eq $value) {
            throw "Get-OSyncConfig: config '$Path' is missing required key '$key'."
        }
        if ($value -is [string] -and $value.Trim().Length -eq 0) {
            throw "Get-OSyncConfig: config key '$key' is empty."
        }
    }

    # --- categories: each must be a boolean ---
    foreach ($cat in @('winget', 'pip', 'npm', 'dotfiles')) {
        $value = Get-ONestedValue -Object $config -Path "categories.$cat"
        if ($null -eq $value -or $value -isnot [bool]) {
            throw "Get-OSyncConfig: config key 'categories.$cat' must be true or false; got '$value'."
        }
    }

    # --- schemaVersion / role ---
    if ($config.schemaVersion -ne 1) {
        throw "Get-OSyncConfig: config key 'schemaVersion' must be 1; got '$($config.schemaVersion)'."
    }
    if ($config.role -notin @('A', 'B')) {
        throw "Get-OSyncConfig: config key 'role' must be 'A' or 'B'; got '$($config.role)'."
    }

    # --- ports ---
    Assert-OPort -Value $config.httpPort -Key 'httpPort'
    Assert-OPort -Value $config.verdaccioPort -Key 'verdaccioPort'
    Assert-OPort -Value $config.npm.aVerdaccioPort -Key 'npm.aVerdaccioPort'

    # --- winget settings ---
    # winget.scope is deliberately NOT validated (and not required): regular
    # packages use the per-entry A-side scope and the runtime bootstrap is
    # machine. Old locally-owned B configs may
    # still carry the key; ConvertFrom-Json leaves it on the object where it
    # is simply never read (tolerated, never enforced).
    if ($config.winget.architecture -notin @('x64', 'x86', 'arm64')) {
        throw "Get-OSyncConfig: config key 'winget.architecture' must be one of x64/x86/arm64; got '$($config.winget.architecture)'."
    }
    # winget.proxy is OPTIONAL (presence-gated): when set, A-side `winget
    # download` invocations pass it as --proxy. An absent or empty value
    # keeps winget's default (no explicit proxy).
    $wingetProxy = Get-ONestedValue -Object $config -Path 'winget.proxy'
    if ($null -ne $wingetProxy -and $wingetProxy -isnot [string]) {
        throw "Get-OSyncConfig: config key 'winget.proxy' must be a string when present; got '$($wingetProxy)'."
    }

    # --- pip settings ---
    if ($config.pip.downloadArgs -isnot [System.Array] -or $config.pip.downloadArgs.Count -eq 0) {
        throw "Get-OSyncConfig: config key 'pip.downloadArgs' must be a non-empty array of strings."
    }
    if ($config.pip.upgradeOnApply -isnot [bool]) {
        throw "Get-OSyncConfig: config key 'pip.upgradeOnApply' must be true or false; got '$($config.pip.upgradeOnApply)'."
    }
    if ($config.pip.allowSdist -isnot [bool]) {
        throw "Get-OSyncConfig: config key 'pip.allowSdist' must be true or false; got '$($config.pip.allowSdist)'."
    }

    # --- cross-field rule: pip or npm => winget ---
    if (($config.categories.pip -or $config.categories.npm) -and -not $config.categories.winget) {
        throw "Get-OSyncConfig: config key 'categories.winget' must be enabled when 'categories.pip' or 'categories.npm' is enabled (the runtime bootstrap payload lives in the winget category directory)."
    }

    # --- optional bun section (presence-gated feature; NEVER a required key) ---
    # The B-side config is locally owned and the tool self-refresh never
    # overwrites it, so an old config WITHOUT any bun keys MUST keep
    # validating (bun simply stays off). When pins.bun IS present its three
    # sub-keys must be non-empty.
    $bunPins = Get-ONestedValue -Object $config -Path 'pins.bun'
    if ($null -ne $bunPins) {
        foreach ($key in @('pins.bun.version', 'pins.bun.url', 'pins.bun.sha256')) {
            $value = Get-ONestedValue -Object $config -Path $key
            if ($null -eq $value -or ($value -is [string] -and $value.Trim().Length -eq 0)) {
                throw "Get-OSyncConfig: config key '$key' is missing or empty (required when 'pins.bun' is present; remove the whole 'pins.bun' section to disable bun)."
            }
        }
    }

    # --- optional local package directory arrays (presence-gated) ---
    # paths.npmLocalDirs / paths.pipLocalDirs are NEVER required: an absent
    # key OR an empty JSON array (which PowerShell 5.1 parses as `$null`) both
    # mean OFF. When present and non-null every element must be a non-empty,
    # non-whitespace string.
    foreach ($localDirKey in @('paths.npmLocalDirs', 'paths.pipLocalDirs')) {
        $localDirs = Get-ONestedValue -Object $config -Path $localDirKey
        if ($null -eq $localDirs) {
            continue
        }
        # ConvertFrom-Json unrolls a single-element JSON array into its lone
        # scalar element. Re-wrap it when the raw JSON was actually an array.
        if ($localDirs -isnot [System.Array]) {
            $leafName = ($localDirKey -split '\.')[-1]
            if ($raw -match "`"$([regex]::Escape($leafName))`"\s*:\s*\[") {
                $localDirs = @($localDirs)
            }
        }
        if ($localDirs -isnot [System.Array]) {
            throw "Get-OSyncConfig: config key '$localDirKey' must be an array of strings (use an empty array or remove the key to disable); got '$localDirs'."
        }
        for ($i = 0; $i -lt $localDirs.Count; $i++) {
            $element = $localDirs[$i]
            if ($null -eq $element -or $element -isnot [string] -or $element.Trim().Length -eq 0) {
                throw "Get-OSyncConfig: config key '$localDirKey' element at index $i must be a non-null, non-whitespace string; got '$element'."
            }
        }
    }

    # --- stamp the derived tool root (path-resolution fix) ---
    # config.paths.* are operator-edited INPUT files living in the TOOL repo
    # (manifests\...), NOT in the output landing dir config.repoRoot. The tool
    # root is the parent of the config file's parent ('<toolRoot>\config\
    # packagesync.json'). It is DERIVED - never a JSON key - and added as a
    # NoteProperty so the export libs can resolve paths.* via
    # Resolve-OSyncConfigPath. No code path serializes the whole config
    # object, so the extra property cannot leak into any JSON artifact.
    $fullConfigPath = (Resolve-Path -LiteralPath $Path).Path
    $configDir = Split-Path -Parent $fullConfigPath
    $toolRoot = Split-Path -Parent $configDir
    if ([string]::IsNullOrWhiteSpace($toolRoot)) { $toolRoot = $configDir }
    $config | Add-Member -NotePropertyName toolRoot -NotePropertyValue $toolRoot -Force

    return $config
}

function Test-OSyncBunEnabled {
    <#
      Presence-gated feature switch: bun support (the npm-category parallel
      frontend) is ON exactly when the config carries a 'pins.bun' section.
      'pins.bun' is NEVER a required key - an old, locally-owned B config
      without bun keys must keep validating and behaving exactly as before.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Config
    )
    return ($null -ne (Get-ONestedValue -Object $Config -Path 'pins.bun'))
}

function Resolve-OSyncConfigPath {
    <#
      Resolves a config.paths.* value against the TOOL root - the repo that
      owns the operator-edited manifests (the parent of the config file's
      parent), NOT config.repoRoot (the output landing dir):
        - an absolute/rooted path is used verbatim,
        - a relative path is joined to $Config.toolRoot.
      $Config.toolRoot is stamped by Get-OSyncConfig (derived, never a JSON
      key); when absent (hand-rolled configs in tests) it falls back to this
      module's repo root (src\lib -> two levels up).
      Returns the resolved path string; existence is NOT required - callers
      decide what a missing file means.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Config,

        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }

    $toolRoot = $null
    if ($null -ne $Config) {
        $prop = $Config.PSObject.Properties['toolRoot']
        if ($null -ne $prop) { $toolRoot = [string]$prop.Value }
    }
    if ([string]::IsNullOrWhiteSpace($toolRoot)) {
        $toolRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
    }
    return (Join-Path $toolRoot $Path)
}
