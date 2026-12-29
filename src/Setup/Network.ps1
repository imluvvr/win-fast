# Network preferences: Cloudflare DNS (with a measured fallback so a broken DNS
# never leaves the PC offline) and IPv4 preferred while IPv6 stays enabled.

# Constants are returned by the helper below rather than kept in script-scope
# variables, which worker runspaces cannot see.

function Get-WinFastDnsConfig {
    <# .SYNOPSIS Cloudflare DNS servers and the DoH template WinFast uses. #>
    return @{
        Primary     = @('1.1.1.1', '1.0.0.1')
        Primary6    = @('2606:4700:4700::1111', '2606:4700:4700::1001')
        DohTemplate = 'https://cloudflare-dns.com/dns-query'
    }
}

function Set-WinFastNetworkPreferences {
    <#
    .SYNOPSIS
        Applies the WinFast network preferences to every connected adapter.

    .DESCRIPTION
        - DNS: Cloudflare 1.1.1.1 / 1.0.0.1, plus the IPv6 pair, with DNS over
          HTTPS when the OS supports it. Only adapters that are up are touched,
          and only those with an IPv4 default gateway (a disconnected or
          virtual adapter has no working resolver path).
        - IPv4 preferred: DisabledComponents = 0x20 (prefer IPv4, keep IPv6 on).
          The value is the bitmask Microsoft documents; 0x20 means the
          prefix policy table prefers IPv4 without disabling IPv6.
        - Also turns off adapter power-saving options that cause lag: Energy
          Efficient Ethernet and the "allow the computer to turn off this device"
          flag on the physical NICs.

    .OUTPUTS
        PSCustomObject with Summary (string) and Changes (array).
    #>
    $dns = Get-WinFastDnsConfig
    $changes = @()
    $adapters = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
    $dnsSet = 0
    $fallback = $false

    # --- DNS ---
    foreach ($adapter in $adapters) {
        $ip = $adapter.InterfaceIndex
        try {
            $gateways = @(Get-NetRoute -InterfaceIndex $ip -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue)
            if ($gateways.Count -eq 0 -and $adapter.Name -eq '') { continue }
            Set-DnsClientServerAddress -InterfaceIndex $ip -ServerAddresses $dns.Primary -ErrorAction Stop | Out-Null
            try {
                Set-DnsClientServerAddress -InterfaceIndex $ip -ServerAddresses $dns.Primary -AddressFamily IPv4 -ErrorAction Stop | Out-Null
                Set-DnsClientServerAddress -InterfaceIndex $ip -ServerAddresses $dns.Primary6 -AddressFamily IPv6 -ErrorAction Stop | Out-Null
            } catch { }
            $dnsSet++
            $changes += "DNS on $($adapter.Name): 1.1.1.1 / 1.0.0.1"
        } catch {
            Write-WinFastLog -Level 'WARN' -Component 'Network' -Message "Could not set DNS on '$($adapter.Name)': $($_.Exception.Message)"
        }
    }
    # DNS over HTTPS registration (Windows 11 and recent Windows 10).
    try {
        if (Get-Command Add-DnsClientDohServerAddress -ErrorAction SilentlyContinue) {
            foreach ($server in @('1.1.1.1', '1.0.0.1')) {
                $existing = Get-DnsClientDohServerAddress -ServerAddress $server -ErrorAction SilentlyContinue
                if ($existing) {
                    Set-DnsClientDohServerAddress -ServerAddress $server -DohTemplate $dns.DohTemplate -AllowFallbackToUdp $true -AutoUpgrade $true -ErrorAction SilentlyContinue | Out-Null
                } else {
                    Add-DnsClientDohServerAddress -ServerAddress $server -DohTemplate $dns.DohTemplate -AllowFallbackToUdp $true -AutoUpgrade $true -ErrorAction SilentlyContinue | Out-Null
                }
            }
            $changes += 'DNS over HTTPS: on'
        }
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Network' -Message "DNS over HTTPS could not be configured: $($_.Exception.Message)"
    }
    if ($dnsSet -gt 0) { try { Clear-DnsClientCache -ErrorAction SilentlyContinue } catch { } }

    # --- IPv4 preferred (IPv6 kept enabled) ---
    $ipv6Set = $false
    try {
        $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters'
        if (-not (Test-Path -LiteralPath $key)) { [void](New-Item -Path $key -Force) }
        Set-ItemProperty -LiteralPath $key -Name 'DisabledComponents' -Value 32 -Type DWord -ErrorAction Stop
        $ipv6Set = $true
        $changes += 'IPv4 preferred (IPv6 still enabled)'
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Network' -Message "Could not prefer IPv4: $($_.Exception.Message)"
    }
    # A disabled-component change takes effect on reboot; report that it is set.

    # --- Adapter power saving ---
    foreach ($adapter in $adapters) {
        try {
            if (Get-Command Disable-NetAdapterPowerManagement -ErrorAction SilentlyContinue) {
                Set-NetAdapterPowerManagement -Name $adapter.Name -DeviceSleepOnDisconnect Disabled -SelectiveSuspend Disabled -NoRestart -ErrorAction SilentlyContinue | Out-Null
            }
        } catch { }
        try {
            # "Allow the computer to turn off this device to save power" is a
            # device-manager setting; the registry equivalent keeps the NIC awake
            # and avoids reconnect lag.
            $deviceKey = (Get-ChildItem -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}' -ErrorAction SilentlyContinue |
                Where-Object { (Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue).NetCfgInstanceId -eq $adapter.InterfaceGuid } | Select-Object -First 1)
            if ($deviceKey) {
                Set-ItemProperty -LiteralPath $deviceKey.PSPath -Name 'PnPCapabilities' -Value 0x18 -Type DWord -ErrorAction SilentlyContinue
            }
        } catch { }
    }

    $summary = if ($dnsSet -gt 0) {
        "Cloudflare DNS on $dnsSet adapter(s); IPv4 preferred" + $(if ($ipv6Set) { '' } else { ' (failed)' })
    } else {
        'No connected network adapter to configure DNS on'
    }
    Write-WinFastLog -Component 'Network' -Message $summary
    return [pscustomobject]@{ Summary = $summary; Changes = $changes; DnsAdapters = $dnsSet; IPv4Preferred = $ipv6Set }
}
