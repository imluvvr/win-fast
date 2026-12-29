# The Re-install Windows flow, run as one background job:
#   1. download the newest matching Windows ISO
#   2. mount it, copy the contents, strip bloat from install.wim, write the
#      answer file for an unattended install
#   3. wait for a USB drive (or use the one the user picked), flash it
#   4. reboot into the drive, or explain the BIOS step first
# The interface thread stays responsive throughout; this side reports progress
# through the shared state and asks the interface for anything it needs.

function Start-WinFastReinstallFlow {
    <#
    .SYNOPSIS
        Kicks off the Re-install Windows preparation on the worker pool.

    .DESCRIPTION
        Returns immediately; the interface follows the work through the shared
        state's Reinstall object and the status callbacks scheduled back onto
        the interface thread.
    #>
    $state = $global:WinFast
    $state.Reinstall = [hashtable]::Synchronized(@{
        Stage      = 'starting'
        Status     = 'Starting'
        Detail     = ''
        Percent    = 0
        Iso        = $null
        WorkDir    = $null
        UsbDrives  = @()
        SelectedUsb = $null
        CanBootUsb = $false
        Ready      = $false
        Error      = $null
    })

    $body = {
        param($State)
        $reinstall = $State.Reinstall
        try {
            $update = {
                param($Stage, $Status, $Percent, $Detail)
                try {
                    $reinstall.Stage = $Stage
                    $reinstall.Status = $Status
                    if ($null -ne $Percent) { $reinstall.Percent = [int]$Percent }
                    if ($null -ne $Detail) { $reinstall.Detail = [string]$Detail }
                } catch { }
                Invoke-WinFastUi -Async -ScriptBlock { Sync-WinFastReinstallUi }
            }

            # --- Step 1: ISO ---
            & $update 'iso' 'Preparing the Windows ISO' 2 'Checking for a previously downloaded ISO...'
            $iso = Save-WinFastWindowsIso -OnStatus { param($m) & $update 'iso' 'Preparing the Windows ISO' $null $m } -OnProgress {
                param($written, $total)
                if ($total -gt 0) {
                    $pct = [int]([math]::Floor($written * 100 / $total))
                    & $update 'iso' 'Downloading the Windows ISO' $pct ("{0} of {1}" -f (Format-WinFastBytes $written), (Format-WinFastBytes $total))
                }
            }
            $reinstall.Iso = $iso
            Write-WinFastLog -Component 'Reinstall' -Message "ISO ready: $($iso.Path)"

            # --- Step 2: prepare the installer media ---
            & $update 'prepare' 'Building the clean installer' 25 'Copying the ISO contents...'
            $workRoot = Join-Path (Get-WinFastCacheDir) 'work'
            $workDir = Join-Path $workRoot ("installer_{0}" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
            if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
            [void](New-Item -ItemType Directory -Path $workDir -Force)
            $reinstall.WorkDir = $workDir

            $contents = Join-Path $workDir 'iso'
            [void](New-Item -ItemType Directory -Path $contents -Force)
            $mountedDrive = Mount-WinFastIso -IsoPath $iso.Path
            try {
                Invoke-WinFastRobocopy -Source $mountedDrive -Destination $contents -Extra @('/MT:8') -Component 'ISO' | Out-Null
            } finally {
                Dismount-WinFastIso -IsoPath $iso.Path
            }
            & $update 'prepare' 'Building the clean installer' 40 'Stripping bloat from the Windows image...'

            $image = Get-WinFastIsoImageFile -Root $contents
            $os = Get-WinFastOsInfo
            $edition = Select-WinFastIsoEdition -Editions $image.Editions -InstalledEdition $(if ($os) { $os.ProductName } else { '' })
            $editionId = Get-WinFastEditionIdFromName -ImageName $edition.ImageName
            Write-WinFastLog -Component 'ISO' -Message "Selected edition $($edition.ImageName) (index $($edition.ImageIndex), id '$editionId')."

            $strip = Remove-WinFastIsoBloat -WorkDir $workDir -ImagePath $image.ImagePath -ImageIndex $edition.ImageIndex
            & $update 'prepare' 'Building the clean installer' 55 'Writing the unattended answer file...'
            Set-WinFastIsoAnswerFile -WorkDir $contents -EditionId $editionId -ImageIndex $edition.ImageIndex
            & $update 'usb-wait' 'Choose a USB drive' 60 'Looking for USB drives...'

            # --- Step 3: USB drive ---
            $reinstall.CanBootUsb = $false
            $drives = @(Get-WinFastUsbDrives)
            $reinstall.UsbDrives = $drives
            if ($drives.Count -eq 0) {
                # Ask the interface for the "plug in a USB drive" modal, then poll.
                $reinstall.Stage = 'usb-wait'
                Invoke-WinFastUi -ScriptBlock { Sync-WinFastReinstallUi }
                $deadline = (Get-Date).AddMinutes(30)
                while ($drives.Count -eq 0 -and (Get-Date) -lt $deadline) {
                    Start-Sleep -Seconds 2
                    $drives = @(Get-WinFastUsbDrives)
                    $reinstall.UsbDrives = $drives
                }
                if ($drives.Count -eq 0) { throw 'No USB drive was plugged in.' }
                Invoke-WinFastUi -ScriptBlock { Sync-WinFastReinstallUi }
            }
            & $update 'usb-pick' 'Choose a USB drive' 70 ("{0} USB drive(s) found. Pick the drive to erase and flash." -f $drives.Count)
            Write-WinFastLog -Component 'Reinstall' -Message "Found $($drives.Count) USB drive(s): $(($drives | ForEach-Object { $_.Display }) -join '; ')"
            $reinstall.Stage = 'usb-pick'
            Invoke-WinFastUi -ScriptBlock { Sync-WinFastReinstallUi }

        } catch {
            $reinstall = $State.Reinstall
            $reinstall.Error = $_.Exception.Message
            $reinstall.Stage = 'error'
            $reinstall.Status = 'Something went wrong'
            $reinstall.Detail = $_.Exception.Message
            Write-WinFastLog -Level 'ERROR' -Component 'Reinstall' -Message $_.Exception.Message
            Invoke-WinFastUi -Async -ScriptBlock { Sync-WinFastReinstallUi }
        }
    }
    [void](Start-WinFastWorker -ScriptBlock $body -Parameters @{ State = $state })
}

function Start-WinFastFlashUsb {
    <#
    .SYNOPSIS
        Flashes the prepared installer folder to the chosen USB disk.

    .DESCRIPTION
        Called after the user confirms the drive. Formats the disk, copies the
        files (splitting install.wim when FAT32 needs it) and then reports
        whether the firmware can boot straight to the stick.

    .PARAMETER Disk
        The USB drive object the user selected.
    #>
    param([Parameter(Mandatory)][object]$Disk)
    $state = $global:WinFast
    $reinstall = $state.Reinstall
    $workDir = [string]$reinstall.WorkDir
    $body = {
        param($State, $Disk, $WorkDir)
        $reinstall = $State.Reinstall
        try {
            $contents = Join-Path $WorkDir 'iso'
            $result = Write-WinFastUsbInstaller -DiskNumber $Disk.Number -SourcePath $contents -OnProgress {
                param($percent, $status)
                try { $reinstall.Percent = [int]$percent; $reinstall.Detail = [string]$status } catch { }
                Invoke-WinFastUi -Async -ScriptBlock { Sync-WinFastReinstallUi }
            }
            Write-WinFastLog -Component 'Reinstall' -Message "Flashed disk $($Disk.Number) to $($result.DriveLetter) (split: $($result.Split))."
            $canBoot = $false
            try { $canBoot = Set-WinFastBootToUsb -DiskNumber $Disk.Number -FriendlyName ([string]$Disk.FriendlyName) } catch {
                Write-WinFastLog -Level 'WARN' -Component 'Boot' -Message "Firmware boot target not set: $($_.Exception.Message)"
            }
            $reinstall.SelectedUsb = $Disk
            $reinstall.CanBootUsb = [bool]$canBoot
            $reinstall.Ready = $true
            $reinstall.Stage = 'flash-done'
            $reinstall.Status = 'Installer drive is ready'
            $reinstall.Detail = "Windows installer written to $($result.DriveLetter)."
            Invoke-WinFastUi -ScriptBlock { Sync-WinFastReinstallUi }
        } catch {
            $reinstall = $State.Reinstall
            $reinstall.Error = $_.Exception.Message
            $reinstall.Stage = 'error'
            $reinstall.Status = 'Flashing failed'
            $reinstall.Detail = $_.Exception.Message
            Write-WinFastLog -Level 'ERROR' -Component 'Reinstall' -Message $_.Exception.Message
            Invoke-WinFastUi -Async -ScriptBlock { Sync-WinFastReinstallUi }
        }
    }
    [void](Start-WinFastWorker -ScriptBlock $body -Parameters @{ State = $state; Disk = $Disk; WorkDir = $workDir })
}
