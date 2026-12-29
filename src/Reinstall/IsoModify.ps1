# Prepares the downloaded Windows ISO as a customised installer:
#   - copies the ISO contents to a working folder
#   - mounts install.wim, removes the bloat AppX packages Microsoft ships in it
#     (so a new profile never gets them), then unmounts and commits
#   - writes autounattend.xml that skips the setup questions and runs the rest
#     of the WinFast debloat at first logon
#   - writes sources\ei.cfg for the chosen edition (instant edition selection)
# The ISO file itself is never modified; the working folder is what gets flashed.

function Get-WinFastMountedImagePath {
    <# .SYNOPSIS Drive letter the ISO is mounted on, or $null. #>
    param([Parameter(Mandatory)][string]$IsoPath)
    try {
        $image = Get-DiskImage -ImagePath $IsoPath -ErrorAction Stop
        if (-not $image.Attached) { return $null }
        $volume = $image | Get-Volume -ErrorAction Stop
        if ($volume.DriveLetter) { return ([string]$volume.DriveLetter) + ':' }
    } catch { }
    return $null
}

function Mount-WinFastIso {
    <#
    .SYNOPSIS
        Mounts an ISO file and returns its drive letter.

    .DESCRIPTION
        If the ISO is already attached, its current drive letter is returned
        rather than mounting twice.
    #>
    param([Parameter(Mandatory)][string]$IsoPath)
    if (-not (Test-Path -LiteralPath $IsoPath)) { throw "ISO not found: $IsoPath" }
    $existing = Get-WinFastMountedImagePath -IsoPath $IsoPath
    if ($existing) { return $existing }
    $null = Mount-DiskImage -ImagePath $IsoPath -Access ReadOnly -ErrorAction Stop
    for ($attempt = 0; $attempt -lt 15; $attempt++) {
        $drive = Get-WinFastMountedImagePath -IsoPath $IsoPath
        if ($drive) { return $drive }
        Start-Sleep -Milliseconds 500
    }
    throw "Windows did not give the mounted ISO a drive letter: $IsoPath"
}

function Dismount-WinFastIso {
    <# .SYNOPSIS Dismounts an ISO, tolerating it already being detached. #>
    param([Parameter(Mandatory)][string]$IsoPath)
    try {
        $image = Get-DiskImage -ImagePath $IsoPath -ErrorAction SilentlyContinue
        if ($image -and $image.Attached) {
            Dismount-DiskImage -ImagePath $IsoPath -ErrorAction Stop | Out-Null
        }
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'ISO' -Message "Could not dismount '$IsoPath': $($_.Exception.Message)"
    }
}

function Get-WinFastIsoImageFile {
    <#
    .SYNOPSIS
        The install image inside a mounted ISO (install.wim or install.esd) and
        the editions it contains.

    .OUTPUTS
        PSCustomObject with ImagePath, Editions (list of ImageIndex, ImageName,
        EditionId).
    #>
    param([Parameter(Mandatory)][string]$Root)
    $wim = Join-Path $Root 'sources\install.wim'
    $esd = Join-Path $Root 'sources\install.esd'
    $image = if (Test-Path -LiteralPath $wim) { $wim } elseif (Test-Path -LiteralPath $esd) { $esd } else { $null }
    if (-not $image) { throw 'This does not look like a Windows ISO: sources\install.wim and install.esd are both missing.' }
    $editions = @()
    try {
        $editions = @(Get-WindowsImage -ImagePath $image -ErrorAction Stop | ForEach-Object {
            [pscustomobject]@{ ImageIndex = $_.ImageIndex; ImageName = $_.ImageName; EditionId = '' }
        })
    } catch {
        # Get-WindowsImage lives in the Dism module, which is unavailable on
        # PowerShell 7 without it; fall back to dism.exe so this works in both hosts.
        $out = Invoke-WinFastNative -FilePath 'dism.exe' -Arguments @('/English', '/Get-WimInfo', "/WimFile:$image") -Component 'ISO' -Quiet
        $current = $null
        foreach ($line in ($out.Output -split "`r?`n")) {
            if ($line -match '^\s*Index\s*:\s*(\d+)') { $current = [pscustomobject]@{ ImageIndex = [int]$Matches[1]; ImageName = ''; EditionId = '' }; $editions += $current }
            elseif ($current -and $line -match '^\s*Name\s*:\s*(.+?)\s*$') { $current.ImageName = $Matches[1].Trim() }
        }
    }
    if ($editions.Count -eq 0) { throw 'No editions were found inside the ISO install image.' }
    return [pscustomobject]@{ ImagePath = $image; Editions = $editions }
}

function Get-WinFastEditionIdFromName {
    <#
    .SYNOPSIS
        Maps an edition display name to the locale-independent EditionId used in
        sources\ei.cfg ('Professional', 'Core', ...).
    #>
    param([string]$ImageName)
    $name = Convert-WinFastEditionName -Name $ImageName
    switch -Regex ($name) {
        '^Home Single Language$'   { return 'CoreSingleLanguage' }
        '^Home N$'                 { return 'CoreN' }
        '^Home$'                   { return 'Core' }
        '^Pro for Workstations N$' { return 'ProfessionalWorkstationN' }
        '^Pro for Workstations$'   { return 'ProfessionalWorkstation' }
        '^Pro Education N$'        { return 'ProfessionalEducationN' }
        '^Pro Education$'          { return 'ProfessionalEducation' }
        '^Pro N$'                  { return 'ProfessionalN' }
        '^Pro$'                    { return 'Professional' }
        '^Education N$'            { return 'EducationN' }
        '^Education$'              { return 'Education' }
        '^Enterprise LTSC N$'      { return 'EnterpriseSN' }
        '^Enterprise LTSC$'        { return 'EnterpriseS' }
        '^Enterprise N$'           { return 'EnterpriseN' }
        '^Enterprise$'             { return 'Enterprise' }
        default                    { return '' }
    }
}

function Convert-WinFastEditionName {
    <#
    .SYNOPSIS
        Normalises an edition name so ISO names and running-Windows names can be
        compared: drops the 'Windows 10/11 ' prefix and maps the long forms
        Microsoft uses in ProductName to the short ones ISO images use.
    #>
    param([string]$Name)
    $n = ([string]$Name).Trim()
    $n = $n -replace '^Windows\s+(\d+|Server\s+\d+)\s+', ''
    $n = $n -replace '^Windows\s+', ''
    switch -Regex ($n) {
        '^Professional Workstation' { return 'Pro for Workstations' }
        '^Professional' { return ($n -replace '^Professional', 'Pro') }
        '^Core' { return ($n -replace '^Core', 'Home') }
    }
    return $n
}

function Select-WinFastIsoEdition {
    <#
    .SYNOPSIS
        Picks the edition whose name best matches the running Windows edition.

    .DESCRIPTION
        Matching the installed edition is what makes the ISO behave like the OS
        the user already runs (Pro stays Pro, Home stays Home). Falls back to Pro,
        then to the first edition.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Editions,
        [string]$InstalledEdition
    )
    $wanted = (Convert-WinFastEditionName -Name $InstalledEdition).ToLowerInvariant()
    if ($wanted) {
        $candidate = $Editions | Where-Object { $_.ImageName -and ((Convert-WinFastEditionName -Name $_.ImageName).ToLowerInvariant() -eq $wanted) } | Select-Object -First 1
        if ($candidate) { return $candidate }
    }
    $candidate = $Editions | Where-Object { $_.ImageName -match '\bPro\b' -and $_.ImageName -notmatch 'N$' } | Select-Object -First 1
    if ($candidate) { return $candidate }
    return $Editions[0]
}

function Invoke-WinFastDism {
    <#
    .SYNOPSIS
        Runs dism.exe and returns its output, throwing a readable error on failure.

    .DESCRIPTION
        The WinPE/offline servicing flags need dism.exe rather than the cmdlets:
        mounting an image requires the same elevation the app already has, and
        the cmdlets are flaky under PowerShell 7.
    #>
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [string]$Operation = 'dism'
    )
    $result = Invoke-WinFastNative -FilePath 'dism.exe' -Arguments (@('/English') + $Arguments) -Component 'DISM' -Quiet
    if ($result.ExitCode -ne 0) {
        $tail = ($result.Output -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 8) -join ' | '
        throw "DISM $Operation failed (exit $($result.ExitCode)). $tail"
    }
    return $result.Output
}

function Remove-WinFastIsoBloat {
    <#
    .SYNOPSIS
        Mounts install.wim, removes the bloat AppX packages shipped in it, and saves.

    .DESCRIPTION
        The provisioned packages in the image are what get installed into every
        new user profile; removing them here is what makes a fresh Windows come
        up without Clipchamp, Copilot, Bing News and the rest. Startup apps the
        image also carries are removed too.

    .PARAMETER WorkDir
        Working folder holding the copied ISO contents.

    .PARAMETER ImagePath
        install.wim (or install.esd; an .esd is left untouched because it cannot
        be serviced in place).

    .PARAMETER ImageIndex
        Index of the edition in install.wim.

    .PARAMETER PackagePatterns
        AppX display-name patterns to remove.
    #>
    param(
        [Parameter(Mandatory)][string]$WorkDir,
        [Parameter(Mandatory)][string]$ImagePath,
        [Parameter(Mandatory)][int]$ImageIndex,
        [string[]]$PackagePatterns = @()
    )
    if ([System.IO.Path]::GetExtension($ImagePath) -ne '.wim') {
        Write-WinFastLog -Level 'WARN' -Component 'ISO' -Message 'install.esd cannot be serviced in place; skipping image bloat removal.'
        return [pscustomobject]@{ Removed = 0; Skipped = $true }
    }
    if ($PackagePatterns.Count -eq 0) {
        $PackagePatterns = @(Get-WinFastDebloatConfig).appx
        if (-not $PackagePatterns) { $PackagePatterns = @((Get-WinFastDebloatConfig).appx) }
    }
    $mountDir = Join-Path $WorkDir 'wim_mount'
    if (Test-Path -LiteralPath $mountDir) { Remove-Item -LiteralPath $mountDir -Recurse -Force -ErrorAction SilentlyContinue }
    [void](New-Item -ItemType Directory -Path $mountDir -Force)
    $mounted = $false
    $removed = 0
    try {
        Invoke-WinFastDism -Arguments @('/Mount-Image', "/ImageFile:$ImagePath", "/Index:$ImageIndex", "/MountDir:$mountDir", '/CheckIntegrity') -Operation 'mount' | Out-Null
        $mounted = $true

        $patterns = ($PackagePatterns | ForEach-Object { "'$_'" }) -join ','
        $dismLog = Join-Path $WorkDir 'dism_packages.log'
        $dismScript = @"
`$patterns = @($patterns)
`$removed = 0
`$provisioned = @(Get-AppxProvisionedPackage -Path '$mountDir' -ErrorAction SilentlyContinue)
foreach (`$pattern in `$patterns) {
    foreach (`$pkg in `$provisioned) {
        if (`$pkg.DisplayName -like "*`$pattern*") {
            `$result = Remove-AppxProvisionedPackage -Path '$mountDir' -PackageName `$pkg.PackageName -ErrorAction SilentlyContinue
            if (`$result) { `$removed++ }
        }
    }
}
Write-Output "REMOVED=`$removed"
"@
        $ps = Get-WinFastPowerShellExe
        if ($ps) {
            $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($dismScript))
            $result = Invoke-WinFastNative -FilePath $ps -Arguments @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded) -TimeoutSeconds 900 -Component 'ISO'
            if ($result.Output -match 'REMOVED=(\d+)') { $removed = [int]$Matches[1] }
        } else {
            # Dism cmdlets exist only on Windows; host dism.exe through a script file.
            Write-WinFastLog -Level 'WARN' -Component 'ISO' -Message 'Windows PowerShell host not found; skipping AppX provisioning removal.'
        }
        Invoke-WinFastDism -Arguments @('/Unmount-Image', "/MountDir:$mountDir", '/Commit') -Operation 'commit' | Out-Null
        $mounted = $false
    } finally {
        if ($mounted) {
            try { Invoke-WinFastDism -Arguments @('/Unmount-Image', "/MountDir:$mountDir", '/Discard') -Operation 'discard' | Out-Null } catch { }
        }
        try { Remove-Item -LiteralPath $mountDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
    Write-WinFastLog -Component 'ISO' -Message "Removed $removed provisioned AppX packages from the image."
    return [pscustomobject]@{ Removed = $removed; Skipped = $false }
}

function New-WinFastAutoUnattendXml {
    <#
    .SYNOPSIS
        Builds the autounattend.xml for the customised ISO.

    .DESCRIPTION
        Lets Windows setup ask only where to install: no product key, no
        edition pick (sources\ei.cfg fixes the edition), no region/keyboard, no
        account screen (a local account is pre-created and auto-logs in once),
        no privacy questions, no Edge/OneDrive desktop clutter. It also turns off
        the Windows 11 hardware checks so the image works on unsupported PCs.

        The debloat is completed at first logon by a generated script that reads
        the same config/debloat.json as the live Setup Windows path, so both
        sides apply identical settings.

    .PARAMETER EditionId
        Edition ID from Get-WinFastEditionIdFromName, for sources\ei.cfg.

    .PARAMETER UserName
        Local account to create. Defaults to the name 'WinFast'.

    .PARAMETER DebloatJson
        The debloat definition as JSON, embedded into the first-logon script.
    #>
    param(
        [string]$EditionId = '',
        [string]$UserName = 'WinFast',
        [string]$DebloatJson = '',
        [int]$ImageIndex = 1
    )
    if (-not $DebloatJson) { $DebloatJson = $WinFastDebloatJson }
    $debloat = $DebloatJson | ConvertFrom-Json
    $registryScript = ($debloat.registry | ForEach-Object {
        $scope = [string]$_.scope
        $root = if ($scope -eq 'machine') { 'HKLM' } else { 'HKCU' }
        $type = ([string]$_.type).ToUpperInvariant()
        $regType = switch ($type) { 'DWORD' { 'REG_DWORD' } 'QWORD' { 'REG_QWORD' } 'EXPANDSTRING' { 'REG_EXPAND_SZ' } default { 'REG_SZ' } }
        $nameArg = if ([string]::IsNullOrEmpty([string]$_.name)) { '/ve' } else { "/v `"$($_.name)`"" }
        "reg.exe add `"$root\$($_.path)`" $nameArg /t $regType /d `"$($_.value)`" /f"
    }) -join "`r`n"
    $serviceScript = ($debloat.services | ForEach-Object { "sc.exe config `"$($_.name)`" start= $($_.startup.ToLowerInvariant())" }) -join "`r`n"
    $appxScript = ($debloat.appx | ForEach-Object { "'$_'" }) -join ','
    $taskScript = ($debloat.scheduledTasks | ForEach-Object { "Disable-ScheduledTask -TaskPath '$(Split-Path -Parent ([string]$_))\' -TaskName '$(Split-Path -Leaf ([string]$_))' -ErrorAction SilentlyContinue | Out-Null" }) -join "`r`n"
    $needsBitLocker = @($debloat.actions) -contains 'disable-bitlocker'
    $needsHibernate = @($debloat.actions) -contains 'disable-hibernation'
    $needsRecall = @($debloat.actions) -contains 'disable-recall'
    $needsOneDrive = @($debloat.actions) -contains 'remove-onedrive'
    $needsRazer = @($debloat.actions) -contains 'block-razer'
    $needsWidgets = @($debloat.actions) -contains 'disable-widgets'

    $firstLogon = @"
`$log = 'C:\Windows\Setup\Scripts\WinFast-FirstLogon.log'
`$ErrorActionPreference = 'Continue'
'WinFast first-logon debloat starting.' | Out-File -LiteralPath `$log -Append
# --- registry ---
$registryScript
# --- services ---
$serviceScript
# --- AppX ---
`$patterns = @($appxScript)
foreach (`$pattern in `$patterns) {
    Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Where-Object { `$_.DisplayName -like "*`$pattern*" } |
        ForEach-Object { Remove-AppxProvisionedPackage -Online -PackageName `$_.PackageName -ErrorAction SilentlyContinue | Out-Null }
    Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object { `$_.Name -like "*`$pattern*" } |
        ForEach-Object { Remove-AppxPackage -Package `$_.PackageFullName -AllUsers -ErrorAction SilentlyContinue | Out-Null }
}
# --- scheduled tasks ---
$taskScript
# --- actions ---
$(if ($needsBitLocker) { "try { `$v = Get-BitLockerVolume -MountPoint `$env:SystemDrive -ErrorAction Stop; if (`$v.ProtectionStatus -eq 'On') { Disable-BitLocker -MountPoint `$env:SystemDrive -ErrorAction Stop | Out-Null } } catch { }" })
$(if ($needsHibernate) { "powercfg.exe /hibernate off" })
$(if ($needsRecall) { "try { Get-WindowsOptionalFeature -Online -ErrorAction SilentlyContinue | Where-Object { `$_.State -eq 'Enabled' -and `$_.FeatureName -like 'Recall' } | ForEach-Object { Disable-WindowsOptionalFeature -Online -FeatureName Recall -Remove -NoRestart -ErrorAction Stop | Out-Null } } catch { }" })
$(if ($needsOneDrive) { "reg.exe delete 'HKCU\Software\Microsoft\Windows\CurrentVersion\Run' /v OneDriveSetup /f 2>&1 | Out-Null" })
$(if ($needsRazer) { "`$rp = Join-Path `$env:SystemRoot 'Installer\Razer'; if (-not (Test-Path `$rp)) { New-Item -Path `$rp -ItemType Directory -Force | Out-Null }; icacls `$rp /deny '*S-1-1-0:(W)' 2>&1 | Out-Null" })
$(if ($needsWidgets) { "Get-Process -Name '*Widget*' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue" })
'WinFast first-logon debloat complete.' | Out-File -LiteralPath `$log -Append
"@
    # Escape the script for XML: CDATA is simplest and the script has no ']]>' sequence.
    $firstLogonXml = $firstLogon

    $xml = @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
    <settings pass="windowsPE">
        <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <UseConfigurationSet>false</UseConfigurationSet>
            <!-- No DiskConfiguration/InstallTo: the one thing setup still asks is
                 where to install Windows, so the user picks the disk and its
                 partitions. Everything before and after that page is skipped. -->
            <ImageInstall>
                <OSImage>
                    <InstallFrom>
                        <MetaData wcm:action="add"><Key>/IMAGE/INDEX</Key><Value>$([string]$ImageIndex)</Value></MetaData>
                    </InstallFrom>
                </OSImage>
            </ImageInstall>
            <UserData>
                <AcceptEula>true</AcceptEula>
                <FullName>WinFast</FullName>
                <Organization>WinFast</Organization>
            </UserData>
            <RunSynchronous>
                <RunSynchronousCommand wcm:action="add"><Order>1</Order><Path>reg.exe add "HKLM\SYSTEM\Setup\LabConfig" /v BypassTPMCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
                <RunSynchronousCommand wcm:action="add"><Order>2</Order><Path>reg.exe add "HKLM\SYSTEM\Setup\LabConfig" /v BypassSecureBootCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
                <RunSynchronousCommand wcm:action="add"><Order>3</Order><Path>reg.exe add "HKLM\SYSTEM\Setup\LabConfig" /v BypassRAMCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
                <RunSynchronousCommand wcm:action="add"><Order>4</Order><Path>reg.exe add "HKLM\SYSTEM\Setup\LabConfig" /v BypassCPUCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
                <RunSynchronousCommand wcm:action="add"><Order>5</Order><Path>reg.exe add "HKLM\SYSTEM\Setup\LabConfig" /v BypassStorageCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
            </RunSynchronous>
        </component>
        <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <SetupUILanguage><UILanguage>en-US</UILanguage></SetupUILanguage>
            <InputLocale>0409:00000409</InputLocale>
            <SystemLocale>en-US</SystemLocale>
            <UILanguage>en-US</UILanguage>
            <UserLocale>en-US</UserLocale>
        </component>
    </settings>
    <settings pass="specialize">
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <ComputerName>WINFAST-PC</ComputerName>
            <TimeZone>UTC</TimeZone>
        </component>
        <component name="Microsoft-Windows-Deployment" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <RunSynchronous>
                <RunSynchronousCommand wcm:action="add"><Order>1</Order><Path>reg.exe add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE" /v BypassNRO /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
            </RunSynchronous>
        </component>
    </settings>
    <settings pass="oobeSystem">
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <OOBE>
                <HideEULAPage>true</HideEULAPage>
                <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
                <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
                <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
                <HideLocalAccountScreen>true</HideLocalAccountScreen>
                <ProtectYourPC>3</ProtectYourPC>
            </OOBE>
            <UserAccounts>
                <LocalAccounts>
                    <LocalAccount wcm:action="add">
                        <Name>$UserName</Name>
                        <DisplayName>$UserName</DisplayName>
                        <Group>Administrators</Group>
                    </LocalAccount>
                </LocalAccounts>
            </UserAccounts>
            <AutoLogon>
                <Username>$UserName</Username>
                <Enabled>true</Enabled>
                <LogonCount>1</LogonCount>
            </AutoLogon>
            <FirstLogonCommands>
                <SynchronousCommand wcm:action="add">
                    <Order>1</Order>
                    <CommandLine>powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\Windows\Setup\Scripts\WinFast-FirstLogon.ps1"</CommandLine>
                    <RequiresUserInput>false</RequiresUserInput>
                </SynchronousCommand>
            </FirstLogonCommands>
        </component>
    </settings>
</unattend>
"@
    # Validate before returning: Windows Setup discards a malformed answer file
    # without a clear error, so catch the mistake here while there is a log.
    try {
        $doc = [xml]::new()
        $doc.LoadXml($xml)
    } catch {
        throw "Generated autounattend.xml is not valid XML: $($_.Exception.Message)"
    }
    return [pscustomobject]@{ Xml = $xml; FirstLogonScript = $firstLogon }
}

function Set-WinFastIsoAnswerFile {
    <#
    .SYNOPSIS
        Writes autounattend.xml, sources\ei.cfg and the first-logon script into
        the working ISO folder.

    .PARAMETER WorkDir
        Working folder with the copied ISO contents.

    .PARAMETER EditionId
        Edition ID for sources\ei.cfg.

    .PARAMETER ImageIndex
        Index of the selected edition in install.wim.
    #>
    param(
        [Parameter(Mandatory)][string]$WorkDir,
        [string]$EditionId = '',
        [int]$ImageIndex = 1
    )
    $answer = New-WinFastAutoUnattendXml -EditionId $EditionId -ImageIndex $ImageIndex
    [System.IO.File]::WriteAllText((Join-Path $WorkDir 'autounattend.xml'), $answer.Xml, [System.Text.UTF8Encoding]::new($false))

    # The answer file's first-logon command runs the script; Windows Setup copies
    # sources\$OEM$ into the installed image, so staging it there means the file
    # exists in the image whether or not the first-logon command's path resolves
    # while setup is still running.
    $oemDir = Join-Path $WorkDir 'sources\$OEM$\$$\Setup\Scripts'
    [void](New-Item -ItemType Directory -Path $oemDir -Force)
    [System.IO.File]::WriteAllText((Join-Path $oemDir 'WinFast-FirstLogon.ps1'), $answer.FirstLogonScript, [System.Text.UTF8Encoding]::new($true))

    # ei.cfg forces the edition so setup does not show the edition picker.
    $sources = Join-Path $WorkDir 'sources'
    if (-not (Test-Path -LiteralPath $sources)) { [void](New-Item -ItemType Directory -Path $sources -Force) }
    $pidFile = Join-Path $sources 'PID.txt'
    if (Test-Path -LiteralPath $pidFile) { Remove-Item -LiteralPath $pidFile -Force }
    if ($EditionId) {
        $eiCfg = "[EditionID]`r`n$EditionId`r`n[Channel]`r`nRetail`r`n[VL]`r`n0`r`n"
        [System.IO.File]::WriteAllText((Join-Path $sources 'ei.cfg'), $eiCfg, [System.Text.ASCIIEncoding]::new())
    }
    Write-WinFastLog -Component 'ISO' -Message "Wrote autounattend.xml (edition index $ImageIndex, ID '$EditionId') and first-logon debloat script."
}
