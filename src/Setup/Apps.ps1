# The app catalog page: browse the WinUtil categories, tick apps, install them
# quietly with WinGet (falling back to Chocolatey when an entry has no WinGet id).

function Get-WinFastAppCategories {
    <#
    .SYNOPSIS
        Catalog categories in display order with their app counts.
    #>
    $catalog = Get-WinFastAppCatalog
    $properties = @($catalog.PSObject.Properties)
    $groups = $properties.Value | Group-Object -Property category | Sort-Object Name
    $categories = @([pscustomobject]@{ Name = 'All apps'; Count = $properties.Count })
    foreach ($group in $groups) { $categories += [pscustomobject]@{ Name = $group.Name; Count = $group.Count } }
    return $categories
}

function Get-WinFastFilteredApps {
    <#
    .SYNOPSIS
        The apps to show for a category (or 'All apps') and a search text.
    #>
    param([string]$Category = 'All apps', [string]$Search = '')
    $catalog = Get-WinFastAppCatalog
    $needle = if ($Search) { $Search.Trim() } else { '' }
    $apps = @()
    foreach ($property in $catalog.PSObject.Properties) {
        $entry = $property.Value
        if ($Category -and $Category -ne 'All apps' -and $entry.category -ne $Category) { continue }
        if ($needle) {
            $hit = ($entry.name -like "*$needle*") -or ($entry.description -like "*$needle*") -or ($property.Name -like "*$needle*")
            if (-not $hit) { continue }
        }
        $apps += [pscustomobject]@{
            Id = $property.Name
            Name = $entry.name
            Category = $entry.category
            Description = $entry.description
            Winget = $entry.winget
            Choco = $entry.choco
            Foss = [bool]$entry.foss
            Link = $entry.link
        }
    }
    return @($apps | Sort-Object Name)
}

function Get-WinFastAppIconBytes {
    <#
    .SYNOPSIS
        PNG bytes of an app's 48x48 icon, or $null when the catalog has none.

    .DESCRIPTION
        Icons ship inside the compiled script as a base64 map, so there are no
        side files to lose when the script is copied to a USB stick. The map is
        parsed once and cached in the shared state.
    #>
    param([Parameter(Mandatory)][string]$AppId)
    $state = $global:WinFast
    if ($null -eq $state) { return $null }
    if ($null -eq $state.IconMap) {
        $map = @{}
        try {
            if ($WinFastIconJson) {
                $parsed = $WinFastIconJson | ConvertFrom-Json
                foreach ($property in $parsed.PSObject.Properties) { $map[$property.Name.ToLowerInvariant()] = [string]$property.Value }
            }
        } catch {
            Write-WinFastLog -Level 'WARN' -Component 'Apps' -Message "Icon map could not be read: $($_.Exception.Message)"
        }
        $state.IconMap = [hashtable]::Synchronized($map)
    }
    $key = $AppId.ToLowerInvariant()
    if (-not $state.IconMap.ContainsKey($key)) { return $null }
    try { return [Convert]::FromBase64String([string]$state.IconMap[$key]) } catch { return $null }
}

function Install-WinFastApps {
    <#
    .SYNOPSIS
        Installs the chosen apps silently, one at a time, reporting progress.

    .DESCRIPTION
        WinGet is the primary source for every entry that has a WinGet id.
        Chocolatey is used for entries that have only a choco id, and when a
        WinGet install fails for an entry that also has a choco id it is retried
        through Chocolatey. A failed app does not stop the rest.

    .PARAMETER AppIds
        Catalog ids (lower-case keys of config/apps.json).

    .PARAMETER OnProgress
        Optional scriptblock receiving (percent, message).

    .OUTPUTS
        PSCustomObject with Installed, Failed and Results.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$AppIds,
        [scriptblock]$OnProgress
    )
    $catalog = Get-WinFastAppCatalog
    $ids = @($AppIds | Where-Object { $_ -and $catalog.PSObject.Properties[$_] } | Select-Object -Unique)
    $total = [Math]::Max($ids.Count, 1)
    $index = 0
    $results = @()
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    $choco = Get-Command choco.exe -ErrorAction SilentlyContinue
    if (-not $winget -and -not $choco) {
        throw 'Neither WinGet nor Chocolatey is available to install apps.'
    }
    if (-not $winget) {
        # WinGet ships with Windows 10 1809+ behind App Installer; ask Windows to
        # repair it before falling back to Chocolatey, which is the more
        # "optional" path.
        try {
            $null = Install-WinFastWinget
            $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
        } catch { }
    }

    foreach ($id in $ids) {
        $index++
        $entry = $catalog.PSObject.Properties[$id].Value
        $name = [string]$entry.name
        $percent = [int]([math]::Floor($index * 100 / $total))
        if ($OnProgress) { try { & $OnProgress $percent "Installing $name ($index of $ids.Count)..." } catch { } }
        $ok = $false
        $detail = ''
        $wingetId = [string]$entry.winget
        if ($winget -and $wingetId) {
            $arguments = @('install', '--id', $wingetId, '--exact', '--source', 'winget', '--accept-package-agreements', '--accept-source-agreements', '--silent', '--disable-interactivity')
            $run = Invoke-WinFastNative -FilePath $winget.Source -Arguments $arguments -TimeoutSeconds 1200 -Component 'Apps'
            # 0 ok; 3010/1641 installed pending restart; -1978335135 already installed.
            $ok = ($run.ExitCode -eq 0 -or $run.ExitCode -eq 3010 -or $run.ExitCode -eq 1641 -or $run.ExitCode -eq -1978335135)
            $detail = "WinGet exit $($run.ExitCode)"
        }
        if (-not $ok -and $choco -and [string]$entry.choco -and [string]$entry.choco -ne 'na') {
            $run = Invoke-WinFastNative -FilePath $choco.Source -Arguments @('install', ('--yes'), ('--no-progress'), [string]$entry.choco) -TimeoutSeconds 1200 -Component 'Apps'
            $ok = ($run.ExitCode -eq 0 -or $run.ExitCode -eq 3010 -or $run.ExitCode -eq 1641)
            $detail += "; Choco exit $($run.ExitCode)"
        }
        if (-not $wingetId -and -not $choco -and -not $ok) { $detail = 'No WinGet or Chocolatey id for this app' }
        $results += [pscustomobject]@{ Id = $id; Name = $name; Ok = $ok; Detail = $detail }
        Write-WinFastLog -Component 'Apps' -Level $(if ($ok) { 'INFO' } else { 'WARN' }) -Message "$name $(if ($ok) { 'installed' } else { 'failed' }) ($detail)."
    }
    $installed = @($results | Where-Object { $_.Ok }).Count
    $failed = @($results | Where-Object { -not $_.Ok }).Count
    return [pscustomobject]@{ Installed = $installed; Failed = $failed; Results = $results }
}

function Install-WinFastWinget {
    <#
    .SYNOPSIS
        Makes sure WinGet is usable, installing it from its GitHub release when absent.

    .DESCRIPTION
        WinGet is an app (Microsoft.DesktopAppInstaller) rather than a built-in
        tool, and its 1.0 MSIX bundle can be installed directly when the Store
        has never provided it. That is what the module-based repair cannot do on
        a machine that has no Store.
    #>
    $existing = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($existing) { return $existing.Source }
    try {
        $release = Invoke-WinFastNvidiaText -Url 'https://api.github.com/repos/microsoft/winget-cli/releases/latest' -UserAgent 'WinFast'
        $match = [regex]::Match($release, '"browser_download_url"\s*:\s*"([^"]+\.msixbundle)"')
        if ($match.Success) {
            $bundle = Join-Path (Join-Path (Get-WinFastCacheDir) 'downloads') 'Microsoft.DesktopAppInstaller.msixbundle'
            [void](Save-WinFastDownload -Url $match.Groups[1].Value -Destination $bundle)
            $ps = Get-WinFastPowerShellExe
            $cmd = "Add-AppxPackage -Path `"$bundle`" -ForceApplicationShutdown"
            $inner = $cmd
            $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($inner))
            if ($ps) { $null = Invoke-WinFastNative -FilePath $ps -Arguments @('-NoProfile', '-NonInteractive', '-Command', "Add-AppxPackage -Path `"$bundle`"") -TimeoutSeconds 300 -Component 'Apps' }
        }
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Apps' -Message "Could not install WinGet: $($_.Exception.Message)"
    }
    $again = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($again) { return $again.Source }
    return $null
}

function Test-WinFastRebootPending {
    <#
    .SYNOPSIS
        Whether Windows or an installer has marked a restart as pending.
    #>
    $pending = $false
    foreach ($check in @(
        @{ Scope = 'Machine'; Key = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending' },
        @{ Scope = 'Machine'; Key = 'SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired' })) {
        $path = if ($check.Scope -eq 'Machine') { "HKLM:\$($check.Key)" } else { "HKCU:\$($check.Key)" }
        if (Test-Path -LiteralPath $path) { $pending = $true }
    }
    $value = Get-WinFastRegistryValue -Scope Machine -KeyPath 'SYSTEM\CurrentControlSet\Control\Session Manager' -Name 'PendingFileRenameOperations'
    if ($value) { $pending = $true }
    return $pending
}
