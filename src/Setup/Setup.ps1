# Setup Windows: the whole "clean up this PC" path, as one resumable job.
#
# Stages (each recorded in state.json so a reboot can resume):
#   1. scan      - look at startup tasks, services, apps, network, hardware
#   2. debloat   - same definition as the ISO uses (config/debloat.json)
#   3. browser   - install Brave, make it the default, remove Edge
#   4. drivers   - scan hardware, download and install chipset/graphics/other
#                  drivers unattended, register a one-time logon task, reboot
#   5. (reboot)  - the task relaunches WinFast with -Resume
#   6. verify    - confirm the drivers are installed and no device has an error
#   7. apps      - show the app catalog and install what the user picks
#
# "Create a restore point first" is deliberately left to the user; Windows makes
# one on updates and the debloat changes are reversible registry values, so a
# restore point can take 30+ seconds for little benefit here.

function Get-WinFastSetupSteps {
    <# .SYNOPSIS The ordered step list the Setup page displays. #>
    return @(
        @{ Id = 'scan';    Label = 'Scan this PC' }
        @{ Id = 'debloat'; Label = 'Debloat Windows' }
        @{ Id = 'browser'; Label = 'Install Brave and remove Edge' }
        @{ Id = 'drivers'; Label = 'Update drivers' }
        @{ Id = 'verify';  Label = 'Verify drivers' }
        @{ Id = 'apps';    Label = 'Choose apps' }
    )
}

function Start-WinFastSetupFlow {
    <#
    .SYNOPSIS
        Starts (or resumes) Setup Windows on the worker pool.
    #>
    param([switch]$Resume)
    $state = $global:WinFast
    $state.Setup = [hashtable]::Synchronized(@{
        Running   = $true
        Stage     = 'starting'
        Status    = 'Starting'
        Detail    = ''
        Percent   = 0
        Steps     = (Get-WinFastSetupSteps)
        StepState = [hashtable]::Synchronized(@{})
        Scan      = $null
        Error     = $null
        NeedsReboot = $false
        NeedsApps = $false
    })
    $body = {
        param($State, $Resume)
        $setup = $State.Setup
        $setStage = {
            param($Stage, $Status, $Percent, $Detail)
            try {
                $setup.Stage = $Stage
                $setup.Status = $Status
                if ($null -ne $Percent) { $setup.Percent = [int]$Percent }
                if ($null -ne $Detail) { $setup.Detail = [string]$Detail }
                $setup.StepState[$Stage] = 'active'
                Invoke-WinFastUi -Async -ScriptBlock { Sync-WinFastSetupUi }
            } catch { }
        }
        $finishStage = {
            param($Stage, $Detail)
            try {
                $setup.StepState[$Stage] = 'done'
                if ($null -ne $Detail) { $setup.Detail = [string]$Detail }
                Invoke-WinFastUi -Async -ScriptBlock { Sync-WinFastSetupUi }
            } catch { }
        }
        try {
            if ($Resume) {
                # Resumed after the driver reboot: verify, then go to apps.
                & $setStage 'verify' 'Checking the drivers that were installed' 78 'Reading device status...'
                $verify = Get-WinFastDriverReport
                $setup.Verify = $verify
                $ok = @($verify | Where-Object { $_.Ok }).Count
                $total = @($verify).Count
                & $finishStage 'verify' ("Drivers verified: {0} of {1} devices healthy." -f $ok, $total)
                try { Remove-WinFastResumeTask } catch { }
                Clear-WinFastState
                $setup.Running = $false
                $setup.Stage = 'apps'
                $setup.Status = 'Drivers are in place. Pick the apps you want.'
                $setup.Percent = 84
                $setup.NeedsApps = $true
                Invoke-WinFastUi -Async -ScriptBlock { Sync-WinFastSetupUi; Show-WinFastPage 'Apps' }
                return
            }

            # --- 1. Scan ---
            & $setStage 'scan' 'Scanning this PC' 5 'Reading startup tasks, services, apps and hardware...'
            $scan = Get-WinFastSystemScan
            $setup.Scan = $scan
            & $finishStage 'scan' ("Scanned: {0} startup entries, {1} services, {2} apps, {3} network adapters." -f $scan.Startup.Count, $scan.Services.Count, $scan.BloatApps.Count, $scan.Adapters.Count)

            # --- 2. Debloat ---
            & $setStage 'debloat' 'Debloating Windows' 15 'Applying registry, service, app and task changes...'
            $summary = Invoke-WinFastDebloat -OnStatus {
                param($category, $message)
                Write-WinFastLog -Component $category -Message $message
            }
            # Network: Cloudflare DNS and IPv4 preferred (IPv6 stays enabled).
            & $setStage 'debloat' 'Debloating Windows' 30 'Setting Cloudflare DNS and preferring IPv4...'
            $network = Set-WinFastNetworkPreferences
            $setup.Network = $network
            & $finishStage 'debloat' ("Debloat applied: {0} changes, {1} failed. Network: {2}" -f $summary.Applied, $summary.Failed, $network.Summary)

            # --- 3. Browser ---
            & $setStage 'browser' 'Install Brave and remove Edge' 40 'Installing Brave...'
            $browser = Set-WinFastBrowserPreference
            & $finishStage 'browser' $browser.Summary

            # --- 4. Drivers ---
            & $setStage 'drivers' 'Updating drivers' 50 'Scanning hardware...'
            $driverPlan = Get-WinFastDriverPlan
            $setup.DriverPlan = $driverPlan
            $driverResult = Invoke-WinFastDriverInstall -Plan $driverPlan -OnProgress {
                param($percent, $status)
                try { $setup.Percent = [int]$percent; $setup.Detail = [string]$status } catch { }
                Invoke-WinFastUi -Async -ScriptBlock { Sync-WinFastSetupUi }
            }
            $setup.DriverResult = $driverResult
            & $finishStage 'drivers' $driverResult.Summary

            if (-not $driverResult.RebootRequired) {
                # Nothing was installed, so there is nothing to load and no
                # reason to make the user reboot: go straight to the app list.
                & $finishStage 'verify' 'No driver changes to verify.'
                Clear-WinFastState
                $setup.Running = $false
                $setup.Stage = 'apps'
                $setup.Status = 'Everything is up to date. Pick the apps you want.'
                $setup.Percent = 84
                $setup.NeedsApps = $true
                Invoke-WinFastUi -Async -ScriptBlock { Sync-WinFastSetupUi; Show-WinFastPage 'Apps' }
                return
            }

            # --- 5. Hand off to reboot + resume task ---
            New-WinFastResumeTask
            Set-WinFastStateValue -Values @{ resume = 'drivers-verify'; driverResult = $driverResult.Summary } | Out-Null
            $setup.Running = $false
            $setup.NeedsReboot = $true
            $setup.Stage = 'reboot'
            $setup.Status = 'The PC needs to restart so the new drivers can load.'
            $setup.Detail = 'After the restart WinFast continues by itself to check the drivers, then lets you pick apps.'
            $setup.Percent = 74
            Invoke-WinFastUi -Async -ScriptBlock { Sync-WinFastSetupUi }
        } catch {
            $setup = $State.Setup
            $setup.Error = $_.Exception.Message
            $setup.Running = $false
            $setup.Stage = 'error'
            $setup.Status = 'Something went wrong'
            $setup.Detail = $_.Exception.Message
            Write-WinFastLog -Level 'ERROR' -Component 'Setup' -Message $_.Exception.Message
            Invoke-WinFastUi -Async -ScriptBlock { Sync-WinFastSetupUi }
        }
    }
    [void](Start-WinFastWorker -ScriptBlock $body -Parameters @{ State = $state; Resume = [bool]$Resume })
}
