# USB drives: find the removable disks an installer can be flashed to, show the
# user which one is about to be wiped, and write the ISO content to it as a
# bootable FAT32 drive (UEFI firmware reads FAT32 without extra drivers, which
# is why the installer media is FAT32 and a large install.wim is split).

function Get-WinFastUsbDrives {
    <#
    .SYNOPSIS
        Removable USB disks that can be flashed to, sorted by disk number.

    .DESCRIPTION
        A disk qualifies when it is a USB bus disk, is not the disk this script
        is running from (a portable copy of WinFast on the very stick being
        flashed would otherwise yank its own files), and has a size Windows can
        report. Duy-disk information a user needs to recognise the right drive
        is included: friendly name, size, partition style and current volumes.

    .OUTPUTS
        PSCustomObject with Number, FriendlyName, SizeBytes, SizeText,
        PartitionStyle, Volumes, Model, SerialNumber.
    #>
    $drives = @()
    # Do not offer the stick WinFast is itself running from: flashing it would
    # erase the running script. Workers have no $PSCommandPath, so use the
    # stable path kept in the shared state.
    $runningFrom = $null
    try {
        $scriptPath = if ($global:WinFast -and $global:WinFast.ScriptPath) { [string]$global:WinFast.ScriptPath } else { $PSCommandPath }
        if ($scriptPath) { $runningFrom = [System.IO.Path]::GetPathRoot($scriptPath).TrimEnd('\') }
    } catch { }

    foreach ($disk in @(Get-Disk -ErrorAction SilentlyContinue | Where-Object { $_.BusType -eq 'USB' } | Sort-Object Number)) {
        if ($disk.Size -le 0) { continue }
        $systemDisk = $false
        try { $systemDisk = ($disk.IsSystem -or $disk.IsBoot) } catch { }
        if ($systemDisk) { continue }
        $volumes = @()
        try {
            $volumes = @(Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue |
                Where-Object { $_.DriveLetter } | ForEach-Object { "$($_.DriveLetter):" })
        } catch { }
        if ($runningFrom -and ($volumes -contains $runningFrom)) { continue }
        $sizeGB = [math]::Round($disk.Size / 1GB, 1)
        $name = if ($disk.FriendlyName) { [string]$disk.FriendlyName } else { 'USB disk' }
        $drives += [pscustomobject]@{
            Number         = [int]$disk.Number
            FriendlyName   = $name
            SizeBytes      = [int64]$disk.Size
            SizeText       = "$sizeGB GB"
            PartitionStyle = [string]$disk.PartitionStyle
            Volumes        = $volumes
            Model          = [string]$disk.Model
            SerialNumber   = [string]$disk.SerialNumber
            Display        = "Disk $($disk.Number): $name  ($sizeGB GB, $($disk.PartitionStyle))"
        }
    }
    return $drives
}

function Format-WinFastUsbDrive {
    <#
    .SYNOPSIS
        Erases a USB disk and creates one bootable FAT32 partition.

    .DESCRIPTION
        Erasing uses diskpart's clean (the only reliable way to remove every
        partition, including hidden ones a Windows installer leaves behind) and
        then creates a primary partition sized to the disk, capped so the
        format stays comfortably inside FAT32 limits. The partition is formatted
        with Format-Volume, not diskpart's format command, because diskpart
        refuses to format a partition it has just created on a previously
        unpartitioned disk.

    .PARAMETER DiskNumber
        Disk number from Get-WinFastUsbDrives.

    .OUTPUTS
        Drive letter string, e.g. 'E:'.
    #>
    param([Parameter(Mandatory)][int]$DiskNumber)

    $disk = Get-Disk -Number $DiskNumber -ErrorAction Stop
    $sizeText = $disk.Size
    Write-WinFastLog -Component 'USB' -Message "Erasing disk $DiskNumber ($($disk.FriendlyName), $([math]::Round($sizeText / 1GB, 1)) GB)."

    # Clean: removes every partition and the partition table.
    $cleanScript = Join-Path $env:TEMP "winfast_diskpart_$(Get-Random).txt"
    try {
        @("select disk $DiskNumber", 'clean', 'exit') | Set-Content -LiteralPath $cleanScript -Encoding ASCII
        $clean = Invoke-WinFastNative -FilePath 'diskpart.exe' -Arguments @('/s', $cleanScript) -TimeoutSeconds 180 -Component 'USB'
        if ($clean.ExitCode -ne 0 -or $clean.Output -match 'device is not ready') {
            # A stick that was just plugged in can report "not ready" for a moment.
            Start-Sleep -Seconds 5
            Update-Disk -Number $DiskNumber -ErrorAction SilentlyContinue
            $clean2 = Invoke-WinFastNative -FilePath 'diskpart.exe' -Arguments @('/s', $cleanScript) -TimeoutSeconds 180 -Component 'USB'
            if ($clean2.ExitCode -ne 0) { throw "diskpart clean failed: $($clean2.Output)" }
        }
    } finally {
        Remove-Item -LiteralPath $cleanScript -Force -ErrorAction SilentlyContinue
    }

    Start-Sleep -Seconds 2
    Update-Disk -Number $DiskNumber -ErrorAction SilentlyContinue
    $disk = Get-Disk -Number $DiskNumber -ErrorAction Stop
    if ($disk.PartitionStyle -eq 'RAW') {
        Initialize-Disk -Number $DiskNumber -PartitionStyle GPT -ErrorAction SilentlyContinue | Out-Null
    }

    # One primary partition filling the disk (capped at 32 GB so FAT32's practical
    # limit is never hit; a larger stick still installs Windows from the first 32).
    $sizeMB = [int][Math]::Floor($disk.Size / 1MB)
    $maxMB = 32768
    $partitionCommand = if ($sizeMB -gt $maxMB) { "create partition primary size=$maxMB" } else { 'create partition primary' }
    $createScript = Join-Path $env:TEMP "winfast_diskpart_$(Get-Random).txt"
    try {
        @("select disk $DiskNumber", $partitionCommand, 'exit') | Set-Content -LiteralPath $createScript -Encoding ASCII
        $create = Invoke-WinFastNative -FilePath 'diskpart.exe' -Arguments @('/s', $createScript) -TimeoutSeconds 180 -Component 'USB'
        if ($create.ExitCode -ne 0) { throw "diskpart create partition failed: $($create.Output)" }
    } finally {
        Remove-Item -LiteralPath $createScript -Force -ErrorAction SilentlyContinue
    }

    Start-Sleep -Seconds 2
    Update-Disk -Number $DiskNumber -ErrorAction SilentlyContinue
    $partition = Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop | Where-Object { $_.Type -eq 'Basic' } | Select-Object -Last 1
    if (-not $partition) { throw "No usable partition was created on disk $DiskNumber." }
    $label = 'WINFAST'
    Write-WinFastLog -Component 'USB' -Message "Formatting disk $DiskNumber partition $($partition.PartitionNumber) as FAT32."
    Get-Partition -DiskNumber $DiskNumber -PartitionNumber $partition.PartitionNumber |
        Format-Volume -FileSystem FAT32 -NewFileSystemLabel $label -Force -Confirm:$false | Out-Null

    Start-Sleep -Seconds 2
    Update-Disk -Number $DiskNumber -ErrorAction SilentlyContinue
    $partition = Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue |
        Where-Object { $_.Type -eq 'Basic' } | Select-Object -Last 1
    if (-not $partition) { throw "Partition disappeared after formatting disk $DiskNumber." }
    if ($partition.DriveLetter -and $partition.DriveLetter -ne 0) {
        try { Remove-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber $partition.PartitionNumber -AccessPath "$($partition.DriveLetter):" -ErrorAction SilentlyContinue } catch { }
    }
    $letter = Get-WinFastFreeDriveLetter
    if (-not $letter) { throw 'No free drive letter (D-Z) is available for the USB drive.' }
    Set-Partition -DiskNumber $DiskNumber -PartitionNumber $partition.PartitionNumber -NewDriveLetter $letter -ErrorAction Stop
    $drive = "${letter}:"
    $attempts = 0
    while (-not (Test-Path -LiteralPath $drive) -and $attempts -lt 10) { $attempts++; Start-Sleep -Seconds 1 }
    if (-not (Test-Path -LiteralPath $drive)) { throw "Drive $drive did not appear after it was formatted." }
    Write-WinFastLog -Component 'USB' -Message "Disk $DiskNumber is formatted and ready at $drive."
    return $drive
}

function Write-WinFastUsbInstaller {
    <#
    .SYNOPSIS
        Copies ISO contents or a prepared installer folder to a USB drive.

    .DESCRIPTION
        The drive is formatted first, then every file is copied. When
        install.wim is larger than the FAT32 per-file limit (about 4 GB) it is
        split into install.swm parts and the original wim is left off the drive,
        which Windows Setup understands natively.

    .PARAMETER DiskNumber
        Disk to flash. Everything on it is erased.

    .PARAMETER SourcePath
        Folder holding the installer contents (ISO root or working folder).

    .PARAMETER WorkDir
        Scratch folder for the split image parts.

    .PARAMETER OnProgress
        Optional scriptblock receiving (percent, status).

    .OUTPUTS
        PSCustomObject with DriveLetter, Split, FileCount.
    #>
    param(
        [Parameter(Mandatory)][int]$DiskNumber,
        [Parameter(Mandatory)][string]$SourcePath,
        [string]$WorkDir = $env:TEMP,
        [scriptblock]$OnProgress
    )
    if (-not (Test-Path -LiteralPath $SourcePath)) { throw "Installer source folder not found: $SourcePath" }
    $status = { param($p, $s) if ($OnProgress) { try { & $OnProgress $p $s } catch { } } }
    & $status 5 'Formatting the USB drive...'
    $drive = Format-WinFastUsbDrive -DiskNumber $DiskNumber

    # Total bytes copied, for an honest percentage.
    $files = @(Get-ChildItem -LiteralPath $SourcePath -File -Recurse -Force -ErrorAction SilentlyContinue)
    $totalBytes = [int64]0
    foreach ($file in $files) { $totalBytes += $file.Length }
    Write-WinFastLog -Component 'USB' -Message "Copying $($files.Count) files ($(Format-WinFastBytes $totalBytes)) to $drive."
    & $status 20 'Copying the Windows installer to the USB drive...'

    $installWim = Join-Path $SourcePath 'sources\install.wim'
    $split = $false
    if ((Test-Path -LiteralPath $installWim) -and ((Get-Item -LiteralPath $installWim).Length -gt 4GB)) {
        # FAT32 cannot store a file over 4 GB, so the .wim becomes .swm parts.
        $split = $true
        & $status 30 'Splitting the Windows image for FAT32...'
        $swm = Join-Path $drive 'sources\install.swm'
        [void](New-Item -ItemType Directory -Path (Split-Path -Parent $swm) -Force)
        $splitResult = Invoke-WinFastNative -FilePath 'dism.exe' -Arguments @('/English', '/Split-Image', "/ImageFile:$installWim", "/SWMFile:$swm", '/FileSize:3800', '/CheckIntegrity') -TimeoutSeconds 1800 -Component 'USB'
        if ($splitResult.ExitCode -ne 0) { throw "Splitting install.wim failed: $($splitResult.Output)" }
        Write-WinFastLog -Component 'USB' -Message 'install.wim split into install.swm parts.'
    }

    & $status 40 'Copying files...'
    $extra = @()
    if ($split) { $extra = @('/XF', 'install.wim') }
    Invoke-WinFastRobocopy -Source $SourcePath -Destination $drive -Extra (@('/MT:8') + $extra) -Component 'USB' | Out-Null
    & $status 95 'Finalising the USB drive...'
    Write-WinFastLog -Component 'USB' -Message "Installer copied to $drive."
    & $status 100 'USB drive ready.'
    return [pscustomobject]@{ DriveLetter = $drive; Split = $split; FileCount = $files.Count }
}
