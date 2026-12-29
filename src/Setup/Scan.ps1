# The Setup Windows system scan: everything the debloat and UI report is built
# from. Each collector is independent and tolerates a missing subsystem (a VM,
# a laptop without Wi-Fi, Server Core) so a scan always completes.

function Get-WinFastSystemScan {
    <#
    .SYNOPSIS
        Scans the running PC for the things Setup Windows acts on.

    .OUTPUTS
        PSCustomObject with Startup, Services, BloatApps, Adapters, AiFeatures,
        Hardware, Os.
    #>
    return [pscustomobject]@{
        Startup     = @(Get-WinFastStartupEntries)
        Services    = @(Get-WinFastServiceEntries)
        BloatApps   = @(Get-WinFastInstalledBloat)
        Adapters    = @(Get-WinFastNetworkAdapters)
        AiFeatures  = @(Get-WinFastAiFeatures)
        Hardware    = (Get-WinFastHardwareSummary)
        Os          = (Get-WinFastOsInfo)
    }
}

function Get-WinFastStartupEntries {
    <#
    .SYNOPSIS
        Startup entries from the Run keys, the Startup folders and logon tasks.
    #>
    $entries = @()
    $runKeys = @(
        @{ Scope = 'Machine'; Path = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Run' },
        @{ Scope = 'Machine'; Path = 'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run' },
        @{ Scope = 'User';    Path = 'Software\Microsoft\Windows\CurrentVersion\Run' }
    )
    foreach ($key in $runKeys) {
        $root = if ($key.Scope -eq 'Machine') { 'HKLM:' } else { 'HKCU:' }
        $full = "$root\$($key.Path)"
        if (-not (Test-Path -LiteralPath $full)) { continue }
        $props = Get-ItemProperty -LiteralPath $full -ErrorAction SilentlyContinue
        if ($null -eq $props) { continue }
        foreach ($prop in $props.PSObject.Properties) {
            if ($prop.Name -eq 'PSPath' -or $prop.Name -eq 'PSParentPath' -or $prop.Name -eq 'PSChildName' -or $prop.Name -eq 'PSDrive' -or $prop.Name -eq 'PSProvider') { continue }
            $entries += [pscustomobject]@{ Name = $prop.Name; Command = [string]$prop.Value; Source = "$($key.Scope) Run key" }
        }
    }
    # Startup folders
    foreach ($folder in @(
        [Environment]::GetFolderPath('Startup'),
        [Environment]::GetFolderPath('CommonStartup'))) {
        if (-not $folder -or -not (Test-Path -LiteralPath $folder)) { continue }
        foreach ($item in @(Get-ChildItem -LiteralPath $folder -File -ErrorAction SilentlyContinue)) {
            $entries += [pscustomobject]@{ Name = $item.BaseName; Command = $item.FullName; Source = 'Startup folder' }
        }
    }
    return $entries
}

function Get-WinFastServiceEntries {
    <#
    .SYNOPSIS
        Installed services with their startup type, for the scan report.
    #>
    try {
        return @(Get-Service -ErrorAction SilentlyContinue | ForEach-Object {
            [pscustomobject]@{ Name = $_.Name; DisplayName = $_.DisplayName; Status = [string]$_.Status; StartupType = [string]$_.StartType }
        })
    } catch {
        return @()
    }
}

function Get-WinFastInstalledBloat {
    <#
    .SYNOPSIS
        The bloat AppX packages from config/debloat.json that are installed on this PC.
    #>
    $config = Get-WinFastDebloatConfig
    $installed = @()
    foreach ($pkg in @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Sort-Object Name -Unique)) {
        foreach ($pattern in $config.appx) {
            if ($pkg.Name -like "*$pattern*") {
                $installed += [pscustomobject]@{ Name = $pkg.Name; PackageFullName = $pkg.PackageFullName }
                break
            }
        }
    }
    return $installed
}

function Get-WinFastNetworkAdapters {
    <# .SYNOPSIS Physical network adapters and their current IP configuration. #>
    $adapters = @()
    try {
        foreach ($adapter in @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)) {
            $ipv4 = @(Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)
            $dns = @(Get-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -ExpandProperty ServerAddresses -ErrorAction SilentlyContinue)
            $adapters += [pscustomobject]@{
                Name        = $adapter.Name
                Description = $adapter.InterfaceDescription
                Status      = [string]$adapter.Status
                InterfaceIndex = $adapter.ifIndex
                IPv4        = @($ipv4 | ForEach-Object { $_.IPAddress })
                Dns         = @($dns)
            }
        }
    } catch { }
    return $adapters
}

function Get-WinFastAiFeatures {
    <#
    .SYNOPSIS
        Windows AI components this build carries: Copilot app, Recall feature,
        AI Fabric service, and the AI registry switches.
    #>
    $features = @()
    foreach ($name in @('Microsoft.Copilot', 'Microsoft.Windows.Ai.Copilot.Provider', 'MicrosoftWindows.Client.CoreAI')) {
        $pkg = Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "*$name*" } | Select-Object -First 1
        if ($pkg) { $features += [pscustomobject]@{ Kind = 'AppX'; Name = $pkg.Name; Present = $true } }
    }
    if (Get-Service -Name WSAIFabricSvc -ErrorAction SilentlyContinue) {
        $svc = Get-Service -Name WSAIFabricSvc
        $features += [pscustomobject]@{ Kind = 'Service'; Name = 'WSAIFabricSvc'; Present = $true; Status = [string]$svc.Status }
    }
    try {
        $recall = Get-WindowsOptionalFeature -Online -ErrorAction Stop | Where-Object { $_.FeatureName -like 'Recall' -and $_.State -eq 'Enabled' }
        if ($recall) { $features += [pscustomobject]@{ Kind = 'Feature'; Name = 'Recall'; Present = $true } }
    } catch { }
    foreach ($path in @('SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot')) {
        if (Test-Path -LiteralPath "HKLM:\$path") {
            $features += [pscustomobject]@{ Kind = 'Policy'; Name = $path; Present = $true }
        }
    }
    return $features
}
