# The one debloat definition, applied both to the running system (Setup Windows)
# and injected into the Windows ISO answer file (Re-install Windows). It reads
# config/debloat.json, which is embedded at compile time into $WinFastDebloatJson
# and parsed into $global:WinFast.Debloat.
#
# Guarantee: everything here is reversible and leaves Windows fully usable. The
# rule of thumb applied when choosing entries: a disabled service is one that
# Windows can start on demand (Manual) or one an ordinary user never needs; an
# app removed is one the user can get back from the Store.

function Get-WinFastDebloatConfig {
    <#
    .SYNOPSIS
        The parsed debloat definition (registry, services, appx, tasks, actions).
    #>
    $state = $global:WinFast
    if ($null -ne $state -and $null -ne $state.Debloat) { return $state.Debloat }
    $config = $WinFastDebloatJson | ConvertFrom-Json
    if ($null -ne $state) { $state.Debloat = $config }
    return $config
}

function Get-WinFastAppCatalog {
    <# .SYNOPSIS The parsed app catalog keyed by lower-case app id. #>
    $state = $global:WinFast
    if ($null -ne $state -and $null -ne $state.Config) { return $state.Config }
    $catalog = $WinFastAppsJson | ConvertFrom-Json
    if ($null -ne $state) { $state.Config = $catalog }
    return $catalog
}

function Invoke-WinFastDebloat {
    <#
    .SYNOPSIS
        Applies the full debloat to the running system.

    .DESCRIPTION
        Runs the categories concurrently on the worker pool (registry, services,
        AppX, scheduled tasks, action commands), waits for them, and returns a
        summary. Each category reports its own failures in the result instead of
        throwing, so one protected registry key cannot cancel the rest.

    .PARAMETER OnStatus
        Optional scriptblock receiving (category, message) for the UI.

    .OUTPUTS
        PSCustomObject with Applied (count), Failed (count), ByCategory (hashtable).
    #>
    param([scriptblock]$OnStatus)

    $jobs = @(
        @{ Name = 'Registry'; Parameters = @{}; ScriptBlock = { param($JobName) (Invoke-WinFastDebloatRegistry) } }
        @{ Name = 'Services'; Parameters = @{}; ScriptBlock = { param($JobName) (Invoke-WinFastDebloatServices) } }
        @{ Name = 'Apps';     Parameters = @{}; ScriptBlock = { param($JobName) (Invoke-WinFastDebloatAppx) } }
        @{ Name = 'Tasks';    Parameters = @{}; ScriptBlock = { param($JobName) (Invoke-WinFastDebloatTasks) } }
        @{ Name = 'Actions';  Parameters = @{}; ScriptBlock = { param($JobName) (Invoke-WinFastDebloatActions) } }
    )

    $results = Invoke-WinFastParallel -Jobs $jobs
    $byCategory = @{}
    $applied = 0
    $failed = 0
    foreach ($result in $results) {
        if ($null -ne $result.Result) {
            $byCategory[$result.Name] = $result.Result
            $applied += [int]$result.Result.Applied
            $failed += [int]$result.Result.Failed
            if ($OnStatus) { try { & $OnStatus $result.Name $result.Result.Summary } catch { } }
        } elseif ($result.Error) {
            $failed++
            $byCategory[$result.Name] = [pscustomobject]@{ Applied = 0; Failed = 1; Summary = "Failed: $($result.Error)" }
            if ($OnStatus) { try { & $OnStatus $result.Name "Failed: $($result.Error)" } catch { } }
        }
    }
    return [pscustomobject]@{ Applied = $applied; Failed = $failed; ByCategory = $byCategory }
}

function New-WinFastDebloatResult {
    <# .SYNOPSIS Small result record the debloat workers return. #>
    param([int]$Applied, [int]$Failed, [string]$Summary)
    return [pscustomobject]@{ Applied = $Applied; Failed = $Failed; Summary = $Summary }
}

function Invoke-WinFastDebloatRegistry {
    <#
    .SYNOPSIS
        Writes every registry entry in config/debloat.json for the current user
        and for the machine.
    #>
    $config = Get-WinFastDebloatConfig
    Add-WinFastHkuDrive
    $applied = 0
    $failed = 0
    foreach ($entry in $config.registry) {
        $scope = switch ([string]$entry.scope) { 'machine' { 'Machine' } 'user' { 'User' } 'users' { 'Users' } default { 'Machine' } }
        $ok = Set-WinFastRegistryValue -Scope $scope -KeyPath ([string]$entry.path) -Name ([string]$entry.name) `
            -Value ([string]$entry.value) -Type ([string]$entry.type)
        if ($ok) { $applied++ } else { $failed++ }
    }

    # Mirror the per-user entries into the default-user hive so a brand-new
    # profile created on this machine inherits them (the ISO path does this in
    # its first-logon script instead).
    $defaultHive = 'WinFastDefault'
    $ntUserDat = Join-Path $env:SystemDrive 'Users\Default\NTUSER.DAT'
    if (Test-Path -LiteralPath $ntUserDat) {
        $load = Invoke-WinFastShellCommand -CommandLine ("reg.exe load `"HKU\$defaultHive`" `"$ntUserDat`"") -Component 'Registry' -Quiet
        if ($load.ExitCode -eq 0) {
            try {
                foreach ($entry in $config.registry) {
                    if ([string]$entry.scope -ne 'user') { continue }
                    $type = ([string]$entry.type).ToUpperInvariant()
                    $regType = switch ($type) { 'DWORD' { 'REG_DWORD' } 'QWORD' { 'REG_QWORD' } 'EXPANDSTRING' { 'REG_EXPAND_SZ' } default { 'REG_SZ' } }
                    $nameArg = if ([string]::IsNullOrEmpty([string]$entry.name)) { '/ve' } else { "/v `"$($entry.name)`"" }
                    $value = [string]$entry.value
                    # 0xFFFFFFFF as a literal is Int32 -1, so mask with the long
                    # form; and cast after masking, since [uint32] on a value such
                    # as -1 throws "either too large or too small".
                    if ($type -eq 'DWORD') { $value = [string]([uint32](([int64]$value) -band 4294967295)) }
                    $path = "HKU\$defaultHive\$($entry.path)"
                    $cmd = "reg.exe add `"$path`" $nameArg /t $regType /d `"$value`" /f"
                    $null = Invoke-WinFastShellCommand -CommandLine $cmd -Component 'Registry' -Quiet
                }
            } finally {
                $null = Invoke-WinFastShellCommand -CommandLine "reg.exe unload `"HKU\$defaultHive`"" -Component 'Registry' -Quiet
            }
        }
    }

    $summary = "$applied registry values applied" + $(if ($failed -gt 0) { ", $failed failed" } else { '' })
    Write-WinFastWorkerStatus -Name 'Registry' -Status $summary
    return (New-WinFastDebloatResult -Applied $applied -Failed $failed -Summary $summary)
}

function Invoke-WinFastDebloatServices {
    <# .SYNOPSIS Applies the service startup table from config/debloat.json. #>
    $config = Get-WinFastDebloatConfig
    $applied = 0
    $failed = 0
    $missing = 0
    foreach ($entry in $config.services) {
        $name = [string]$entry.name
        if ($null -eq (Get-WinFastServiceStartup -Name $name)) { $missing++; continue }
        if (Set-WinFastServiceStartup -Name $name -StartupType ([string]$entry.startup)) { $applied++ } else { $failed++ }
    }
    $summary = "$applied services set" +
        $(if ($missing -gt 0) { ", $missing not present" } else { '' }) +
        $(if ($failed -gt 0) { ", $failed failed" } else { '' })
    Write-WinFastWorkerStatus -Name 'Services' -Status $summary
    return (New-WinFastDebloatResult -Applied $applied -Failed $failed -Summary $summary)
}

function Invoke-WinFastDebloatAppx {
    <#
    .SYNOPSIS
        Removes the provisioned and installed bloat AppX packages.

    .DESCRIPTION
        Uses Windows PowerShell 5.1 for the removal, which PowerShell 7's Dism
        cmdlets handle unreliably. Installed packages are removed for all users,
        and provisioned packages are removed from the image so a new profile does
        not get them back. One child process does every package, rather than one
        per package, because process startup dominates otherwise.
    #>
    $config = Get-WinFastDebloatConfig
    $list = @($config.appx)
    if ($list.Count -eq 0) { return (New-WinFastDebloatResult -Applied 0 -Failed 0 -Summary 'No AppX entries configured') }

    $ps = Get-WinFastPowerShellExe
    if (-not $ps) {
        # Off Windows there is no AppX to remove; report it rather than fail.
        return (New-WinFastDebloatResult -Applied 0 -Failed 0 -Summary 'AppX removal skipped (not on Windows)')
    }

    $patterns = ($list | ForEach-Object { "'$_'" }) -join ','
    $inner = @"
`$patterns = @($patterns)
`$applied = 0
`$failed = 0
foreach (`$pattern in `$patterns) {
    `$installed = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object { `$_.Name -like "*`$pattern*" } | Sort-Object PackageFullName -Unique)
    foreach (`$pkg in `$installed) {
        try { Remove-AppxPackage -Package `$pkg.PackageFullName -AllUsers -ErrorAction Stop; `$applied++ }
        catch { `$failed++; [Console]::Error.WriteLine("remove `$(`$pkg.PackageFullName): `$(`$_.Exception.Message)") }
    }
    `$provs = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Where-Object { `$_.DisplayName -like "*`$pattern*" })
    foreach (`$prov in `$provs) {
        try { Remove-AppxProvisionedPackage -Online -PackageName `$prov.PackageName -ErrorAction Stop | Out-Null; `$applied++ }
        catch { `$failed++; [Console]::Error.WriteLine("unprovision `$(`$prov.PackageName): `$(`$_.Exception.Message)") }
    }
}
Write-Output "APPLIED=`$applied FAILED=`$failed"
"@
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($inner))
    $result = Invoke-WinFastNative -FilePath $ps -Arguments @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded) -TimeoutSeconds 600 -Component 'Apps'
    $applied = 0
    $failed = 0
    if ($result.Output -match 'APPLIED=(\d+) FAILED=(\d+)') {
        $applied = [int]$Matches[1]
        $failed = [int]$Matches[2]
    } elseif ($result.ExitCode -ne 0) {
        $failed = $list.Count
    }
    $summary = "$applied AppX packages removed" + $(if ($failed -gt 0) { ", $failed failed" } else { '' })
    Write-WinFastWorkerStatus -Name 'Apps' -Status $summary
    return (New-WinFastDebloatResult -Applied $applied -Failed $failed -Summary $summary)
}

function Invoke-WinFastDebloatTasks {
    <# .SYNOPSIS Disables the telemetry and feedback scheduled tasks from the config. #>
    $config = Get-WinFastDebloatConfig
    $applied = 0
    $failed = 0
    $missing = 0
    foreach ($taskPath in $config.scheduledTasks) {
        $path = [string]$taskPath
        $folder = (Split-Path -Parent $path).TrimEnd('\') + '\'
        $leaf = Split-Path -Leaf $path
        try {
            $task = Get-ScheduledTask -TaskPath $folder -TaskName $leaf -ErrorAction SilentlyContinue
            if (-not $task) { $missing++; continue }
            if ($task.State -eq 'Disabled') { $applied++; continue }
            Disable-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName -ErrorAction Stop | Out-Null
            $applied++
        } catch {
            $failed++
        }
    }
    $summary = "$applied scheduled tasks disabled" +
        $(if ($missing -gt 0) { ", $missing not present" } else { '' }) +
        $(if ($failed -gt 0) { ", $failed failed" } else { '' })
    Write-WinFastWorkerStatus -Name 'Tasks' -Status $summary
    return (New-WinFastDebloatResult -Applied $applied -Failed $failed -Summary $summary)
}

function Invoke-WinFastDebloatActions {
    <#
    .SYNOPSIS
        Runs the action commands listed in the debloat config.

    .DESCRIPTION
        Each action id in config/debloat.json maps to a function named
        Invoke-WinFastDebloatAction_<id>. An unknown id is logged and skipped,
        not failed, so adding an entry to the JSON without code for it does not
        break a run.
    #>
    $config = Get-WinFastDebloatConfig
    $applied = 0
    $failed = 0
    $notes = @()
    foreach ($action in $config.actions) {
        $id = [string]$action
        $command = Get-Command "Invoke-WinFastDebloatAction_$id" -ErrorAction SilentlyContinue
        if (-not $command) {
            Write-WinFastLog -Level 'WARN' -Component 'Actions' -Message "Unknown debloat action '$id' skipped."
            continue
        }
        try {
            $note = & $command
            if ($null -ne $note -and [string]$note) { $notes += [string]$note }
            $applied++
        } catch {
            $failed++
            Write-WinFastLog -Level 'WARN' -Component 'Actions' -Message "Action '$id' failed: $($_.Exception.Message)"
        }
    }
    $summary = "$applied actions run" + $(if ($failed -gt 0) { ", $failed failed" } else { '' })
    if ($notes.Count -gt 0) { $summary += ' (' + ($notes -join '; ') + ')' }
    Write-WinFastWorkerStatus -Name 'Actions' -Status $summary
    return (New-WinFastDebloatResult -Applied $applied -Failed $failed -Summary $summary)
}

# --- Individual actions. Each takes no parameters and returns an optional note. ---

function Invoke-WinFastDebloatAction_disable-bitlocker {
    <# .SYNOPSIS Turns BitLocker off on the system drive when it is on. #>
    try {
        $volume = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
        if ($volume.VolumeStatus -eq 'FullyDecrypted' -or $volume.ProtectionStatus -eq 'Off') { return 'BitLocker already off' }
        Disable-BitLocker -MountPoint $env:SystemDrive -ErrorAction Stop | Out-Null
        return 'BitLocker turned off (decryption runs in the background)'
    } catch {
        # On Home editions without device encryption there is no BitLocker volume.
        Write-WinFastLog -Level 'WARN' -Component 'BitLocker' -Message "BitLocker disable skipped: $($_.Exception.Message)"
        return 'BitLocker not present'
    }
}

function Invoke-WinFastDebloatAction_disable-hibernation {
    <# .SYNOPSIS Deletes hiberfil.sys and turns hibernation off. #>
    $result = Invoke-WinFastNative -FilePath 'powercfg.exe' -Arguments @('/hibernate', 'off') -Component 'Hibernation' -Quiet
    if ($result.ExitCode -ne 0) { throw "powercfg /hibernate off exited $($result.ExitCode)" }
    return 'Hibernation off'
}

function Invoke-WinFastDebloatAction_disable-recall {
    <# .SYNOPSIS Disables the Recall optional feature when this build has it. #>
    $feature = Get-WindowsOptionalFeature -Online -ErrorAction SilentlyContinue | Where-Object { $_.State -eq 'Enabled' -and $_.FeatureName -like 'Recall' }
    if (-not $feature) { return 'Recall not present' }
    Disable-WindowsOptionalFeature -Online -FeatureName 'Recall' -Remove -NoRestart -ErrorAction Stop | Out-Null
    return 'Recall disabled'
}

function Invoke-WinFastDebloatAction_remove-onedrive {
    <# .SYNOPSIS Uninstalls OneDrive and stops it being reinstalled. #>
    $setup = Join-Path $env:SystemRoot 'System32\OneDriveSetup.exe'
    $setup32 = Join-Path $env:SystemRoot 'SysWOW64\OneDriveSetup.exe'
    $ran = $false
    foreach ($exe in @($setup32, $setup)) {
        if (Test-Path -LiteralPath $exe) {
            $null = Invoke-WinFastNative -FilePath $exe -Arguments @('/uninstall') -Component 'OneDrive' -Quiet
            $ran = $true
        }
    }
    # Remove the per-user setup entry so a fresh profile does not reinstall it.
    $null = Remove-WinFastRegistryValue -Scope User -KeyPath 'Software\Microsoft\Windows\CurrentVersion\Run' -Name 'OneDriveSetup'
    if (-not $ran) {
        Get-Process -Name OneDrive -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        return 'OneDrive uninstaller not found'
    }
    return 'OneDrive removed'
}

function Invoke-WinFastDebloatAction_disable-defender-sample-submission {
    <# .SYNOPSIS Stops Defender uploading sample files to Microsoft. #>
    try {
        Set-MpPreference -SubmitSamplesConsent 2 -ErrorAction Stop
        return 'Defender sample submission off'
    } catch {
        # Defender can be absent (third-party AV or Server Core); not worth failing.
        Write-WinFastLog -Level 'WARN' -Component 'Defender' -Message "Sample submission preference not changed: $($_.Exception.Message)"
        return 'Defender not configurable'
    }
}

function Invoke-WinFastDebloatAction_block-razer {
    <#
    .SYNOPSIS
        Blocks Razer Synapse's silent auto-install from the driver store.

    .DESCRIPTION
        Denying write access to the Razer installer folder is what survives
        Razer's installers; the registry keys that stop the automatic driver
        download are already in the registry list (DriverSearching,
        DisableCoInstallers).
    #>
    $razerPath = Join-Path $env:SystemRoot 'Installer\Razer'
    if (-not (Test-Path -LiteralPath $razerPath)) { [void](New-Item -Path $razerPath -ItemType Directory -Force) }
    $null = Invoke-WinFastNative -FilePath 'icacls.exe' -Arguments @($razerPath, '/deny', '*S-1-1-0:(W)') -Component 'Razer' -Quiet
    return 'Razer auto-install blocked'
}

function Invoke-WinFastDebloatAction_disable-widgets {
    <# .SYNOPSIS Removes the Widgets board and its platform runtime. #>
    Get-Process -Name '*Widget*' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    $patterns = @('Microsoft.WidgetsPlatformRuntime', 'MicrosoftWindows.Client.WebExperience')
    $removed = 0
    foreach ($pattern in $patterns) {
        foreach ($pkg in @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "*$pattern*" })) {
            try { Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop; $removed++ } catch { }
        }
    }
    if ($removed -gt 0) {
        # Explorer caches the widget taskbar slot; a restart clears it.
        $shell = Get-Process explorer -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($shell) { try { $shell | Stop-Process -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 600 } catch { } }
    }
    return "Widgets removed ($removed packages)"
}
