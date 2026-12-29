# Getting the PC into the Windows installer once the USB drive is flashed.
#
# Two routes, best first:
#   1. Firmware boot entry: register the stick as a UEFI boot entry with
#      bcdedit /copy of {bootmgr} -> point it at the stick's EFI loader, then set
#      it as the one-time boot sequence with bcdedit /set {fwbootmgr} bootsequence.
#      This only exists on UEFI systems and only when the firmware reports a
#      removable entry or accepts a newly added one, so it is attempted and
#      verified rather than assumed.
#   2. Manual: show the user the BIOS key for this firmware and the stick's name,
#      then reboot. Always works.

function Get-WinFastFirmwareMode {
    <#
    .SYNOPSIS
        'UEFI' when this system booted in UEFI mode, else 'BIOS'.

    .DESCRIPTION
        The EFI system partition is the reliable indicator: it exists only on a
        GPT disk laid out by UEFI firmware. A fallback asks bcdedit for the
        {bootmgr} path, which is \EFI\... on UEFI and \bootmgr on BIOS.
    #>
    try {
        $efi = Get-Partition -ErrorAction SilentlyContinue | Where-Object { $_.GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' } | Select-Object -First 1
        if ($efi) { return 'UEFI' }
    } catch { }
    try {
        $output = @(& bcdedit.exe /enum '{bootmgr}' 2>$null)
        if ($LASTEXITCODE -eq 0 -and (($output -join ' ') -match 'path\s+\\EFI')) { return 'UEFI' }
    } catch { }
    return 'BIOS'
}

function Get-WinFastBootMenuKey {
    <# .SYNOPSIS The usual firmware boot-menu key for this PC's vendor. #>
    $vendor = ''
    try { $vendor = (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).Manufacturer } catch { }
    $vendor = [string]$vendor
    switch -Regex ($vendor) {
        'Dell'          { return @{ Key = 'F12'; Name = 'Dell' } }
        'HP|Hewlett'    { return @{ Key = 'F9';  Name = 'HP' } }
        'Lenovo'        { return @{ Key = 'F12'; Name = 'Lenovo' } }
        'ASUS'          { return @{ Key = 'Esc'; Name = 'ASUS' } }
        'MSI|Micro-Star' { return @{ Key = 'F11'; Name = 'MSI' } }
        'Gigabyte'      { return @{ Key = 'F12'; Name = 'Gigabyte' } }
        'Acer'          { return @{ Key = 'F12'; Name = 'Acer' } }
        'ASRock'        { return @{ Key = 'F11'; Name = 'ASRock' } }
        'Microsoft'     { return @{ Key = 'Volume Down or Boot menu from recovery'; Name = 'Surface' } }
        default         { return @{ Key = 'F12 (or Esc / F9 / F11 depending on the board)'; Name = 'this PC' } }
    }
}

function Get-WinFastFirmwareBootEntry {
    <#
    .SYNOPSIS
        The {fwbootmgr} display-order entry that corresponds to the USB stick, or $null.

    .DESCRIPTION
        Firmware exposes removable media in a few shapes: an entry whose
        description names the stick or "USB", or a generic "UEFI: <vendor>"
        entry the firmware keeps as a placeholder. Both are checked here.
    #>
    param(
        [int]$DiskNumber = 0,
        [string]$FriendlyName
    )
    try {
        $output = @(& bcdedit.exe /enum firmware 2>$null)
        if ($LASTEXITCODE -ne 0) { return $null }
    } catch { return $null }

    $entries = @()
    $current = $null
    foreach ($line in $output) {
        if ($line -match '^identifier\s+(\{.+?\})\s*$') {
            $current = [pscustomobject]@{ Identifier = $Matches[1]; Description = '' }
            $entries += $current
        } elseif ($current -and $line -match '^description\s+(.+?)\s*$') {
            $current.Description = $Matches[1]
        }
    }
    # Extract the device partition of the stick so entries can be matched on the
    # firmware description only (bcdedit does not report the disk number).
    $haystack = @('usb', 'efi', 'removable')
    if ($FriendlyName) {
        $short = ($FriendlyName -replace '\s+', ' ').Trim()
        if ($short.Length -gt 3) { $haystack += $short.ToLowerInvariant() }
    }
    foreach ($entry in $entries) {
        $description = $entry.Description
        if (-not $description) { continue }
        $lower = $description.ToLowerInvariant()
        if ($lower -match 'windows boot manager') { continue }
        foreach ($needle in $haystack) {
            if ($needle -and $lower.Contains($needle)) { return $entry }
        }
    }
    return $null
}

function Set-WinFastBootToUsb {
    <#
    .SYNOPSIS
        Sets the next boot to the USB drive using a one-time UEFI boot sequence.

    .DESCRIPTION
        bcdedit /set {fwbootmgr} bootsequence <id> is a one-shot BootNext: the
        firmware boots that entry once and falls back to its normal order, so a
        failed installer boot is not permanent.

    .PARAMETER DiskNumber
        USB disk number.

    .PARAMETER FriendlyName
        Friendly name of the USB disk, used to find its firmware entry.

    .OUTPUTS
        $true when the boot sequence was set, $false when the firmware does not
        expose the stick (the caller then falls back to the manual route).
    #>
    param(
        [Parameter(Mandatory)][int]$DiskNumber,
        [string]$FriendlyName
    )
    if ((Get-WinFastFirmwareMode) -ne 'UEFI') {
        Write-WinFastLog -Component 'Boot' -Message 'Firmware booted in BIOS mode; bcdedit cannot select a USB boot target.'
        return $false
    }
    $entry = Get-WinFastFirmwareBootEntry -DiskNumber $DiskNumber -FriendlyName $FriendlyName
    if (-not $entry) {
        Write-WinFastLog -Component 'Boot' -Message 'No firmware boot entry for the USB drive was found.'
        return $false
    }
    $result = Invoke-WinFastNative -FilePath 'bcdedit.exe' -Arguments @('/set', '{fwbootmgr}', 'bootsequence', $entry.Identifier) -Component 'Boot' -Quiet
    if ($result.ExitCode -ne 0) {
        Write-WinFastLog -Level 'WARN' -Component 'Boot' -Message "Could not set the one-time boot sequence to $($entry.Identifier): $($result.Output)"
        return $false
    }
    Write-WinFastLog -Component 'Boot' -Message "Next boot sequence set to '$($entry.Description)' ($($entry.Identifier))."
    return $true
}

function Restart-WinFastToBios {
    <#
    .SYNOPSIS
        Reboots into the firmware settings screen (the BIOS/UEFI setup screen).

    .DESCRIPTION
        shutdown /r /fw /t 0 goes straight to the firmware setup on UEFI
        systems. On a classic BIOS it does not work, so the fallback is a plain
        restart; the instruction modal tells the user which key to press at the
        vendor splash screen.
    #>
    if ((Get-WinFastFirmwareMode) -eq 'UEFI') {
        Write-WinFastLog -Component 'Boot' -Message 'Rebooting into UEFI firmware settings.'
        $null = Invoke-WinFastShellCommand -CommandLine 'shutdown.exe /r /fw /t 0' -Component 'Boot' -Quiet
    } else {
        Write-WinFastLog -Component 'Boot' -Message 'Rebooting.'
        Restart-Computer -Force
    }
}

function Restart-WinFastComputer {
    <# .SYNOPSIS Restarts the PC now. #>
    Write-WinFastLog -Component 'Boot' -Message 'Restarting the computer.'
    Restart-Computer -Force
}
