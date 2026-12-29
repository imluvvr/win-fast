# Runspace plumbing. The script is one file, so worker runspaces get every
# WinFast function and the shared $global:WinFast hashtable through an
# InitialSessionState built once and reused for every runspace.

function New-WinFastSessionState {
    <#
    .SYNOPSIS
        The InitialSessionState every worker runspace starts from.

    .DESCRIPTION
        Carries the shared state hashtable, the loaded config objects and every
        function defined by this script, so job bodies can call any helper
        directly. Built once and cached in the shared state; building it needs
        the calling runspace to already see the script's functions (that is the
        main runspace, where Start-WinFast runs).
    #>
    $state = $global:WinFast
    if ($null -eq $state) { throw 'WinFast shared state is not initialised.' }
    if ($null -ne $state.SessionState) { return $state.SessionState }

    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $variables = @(
        @{ Name = 'WinFast'; Value = $state },
        @{ Name = 'WinFastDebloat'; Value = $state.Debloat },
        @{ Name = 'WinFastConfig'; Value = $state.Config },
        @{ Name = 'WinFastXaml'; Value = $state.Xaml },
        @{ Name = 'WinFastDebloatJson'; Value = $WinFastDebloatJson },
        @{ Name = 'WinFastAppsJson'; Value = $WinFastAppsJson },
        @{ Name = 'WinFastIconJson'; Value = $WinFastIconJson },
        @{ Name = 'WinFastVersion'; Value = $WinFastVersion },
        @{ Name = 'WinFastSourceUrl'; Value = $WinFastSourceUrl }
    )
    foreach ($variable in $variables) {
        $iss.Variables.Add(
            (New-Object System.Management.Automation.Runspaces.SessionStateVariableEntry -ArgumentList $variable.Name, $variable.Value, $null))
    }

    $builtIn = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]@($iss.Commands |
            Where-Object { $_ -is [System.Management.Automation.Runspaces.SessionStateFunctionEntry] } |
            ForEach-Object { $_.Name }),
        [System.StringComparer]::OrdinalIgnoreCase)

    foreach ($fn in (Get-ChildItem function:)) {
        if ($builtIn.Contains($fn.Name)) { continue }
        # Only functions this script defines; test/pester helpers are not loaded
        # in the script's own runspace, so this is exactly WinFast's API.
        $iss.Commands.Add(
            (New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry -ArgumentList $fn.Name, $fn.Definition))
    }

    $state.SessionState = $iss
    return $iss
}

function Initialize-WinFastPool {
    <#
    .SYNOPSIS
        Opens the shared runspace pool all background work runs on.
    #>
    $state = $global:WinFast
    if ($null -eq $state) { throw 'WinFast shared state is not initialised.' }
    if ($null -ne $state.Pool) {
        $poolState = $state.Pool.RunspacePoolStateInfo.State
        if ($poolState -eq 'Opened' -or $poolState -eq 'Opening') { return $state.Pool }
    }
    [System.Threading.Monitor]::Enter($state.SyncRoot)
    try {
        if ($null -ne $state.Pool -and $state.Pool.RunspacePoolStateInfo.State -eq 'Opened') {
            return $state.Pool
        }
        $max = [Math]::Max([int]$env:NUMBER_OF_PROCESSORS, 4)
        $pool = [runspacefactory]::CreateRunspacePool(1, $max, (New-WinFastSessionState), $Host)
        $pool.ApartmentState = 'MTA'
        $pool.Open()
        $state.Pool = $pool
        return $pool
    } finally {
        [System.Threading.Monitor]::Exit($state.SyncRoot)
    }
}

function Close-WinFastPool {
    <# .SYNOPSIS Closes the shared runspace pool on exit. #>
    $state = $global:WinFast
    if ($null -eq $state -or $null -eq $state.Pool) { return }
    try {
        if ($state.Pool.GetAvailableRunspaces() -eq $state.Pool.GetMaxRunspaces() -and
            $state.Pool.RunspacePoolStateInfo.State -eq 'Opened') {
            $state.Pool.Close()
            $state.Pool.Dispose()
        }
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Pool' -Message "Closing the pool failed: $($_.Exception.Message)"
    }
}

function Start-WinFastWorker {
    <#
    .SYNOPSIS
        Runs a scriptblock on the shared pool within the given runspace and returns its handle.

    .PARAMETER ScriptBlock
        Body to run. Receives Parameters by name.

    .PARAMETER Parameters
        Named arguments for the body.

    .OUTPUTS
        PSCustomObject with fields Shell, Handle, Id so the caller can collect it.
    #>
    param(
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [hashtable]$Parameters = @{}
    )
    $pool = Initialize-WinFastPool
    $shell = [powershell]::Create()
    $shell.RunspacePool = $pool
    # The body travels as text, not as a scriptblock: a scriptblock keeps the
    # session state it was written in, and would run against the caller's
    # definitions and variables rather than the worker's own.
    [void]$shell.AddScript($ScriptBlock.ToString())
    foreach ($key in $Parameters.Keys) {
        [void]$shell.AddParameter($key, $Parameters[$key])
    }
    $handle = $shell.BeginInvoke()
    return [pscustomobject]@{ Shell = $shell; Handle = $handle; Id = [guid]::NewGuid().ToString() }
}

function Complete-WinFastWorker {
    <#
    .SYNOPSIS
        Waits for one worker and returns what it produced; rethrows its failure.
    #>
    param([Parameter(Mandatory)][object]$Worker)
    try {
        $output = $Worker.Shell.EndInvoke($Worker.Handle)
        return $output
    } catch {
        $message = $_.Exception.Message
        if ($_.Exception.InnerException) { $message = $_.Exception.InnerException.Message }
        throw $message
    } finally {
        try { $Worker.Shell.Dispose() } catch { }
    }
}

function Invoke-WinFastParallel {
    <#
    .SYNOPSIS
        Runs independent jobs concurrently and returns each job's result in input order.

    .DESCRIPTION
        Used by worker bodies (Setup debloat, driver scan) that fan out to several
        targets at once. Each job is a hashtable with a ScriptBlock and optional
        Parameters, Name and a scriptblock Log that receives (Name, Status).
        A failed job yields a result object with Ok = $false instead of stopping
        the others, so one failing service or adapter never cancels the rest.

    .PARAMETER Jobs
        Jobs to run. Each needs ScriptBlock; Name and Parameters are optional.
    #>
    param([Parameter(Mandatory)][object[]]$Jobs)
    $workers = [System.Collections.Generic.List[object]]::new()
    foreach ($job in $Jobs) {
        $parameters = @{}
        if ($job.Parameters) { foreach ($key in $job.Parameters.Keys) { $parameters[$key] = $job.Parameters[$key] } }
        $parameters['JobName'] = [string]$job.Name
        $body = $job.ScriptBlock
        try {
            $workers.Add([pscustomobject]@{ Name = [string]$job.Name; Worker = (Start-WinFastWorker -ScriptBlock $body -Parameters $parameters) })
        } catch {
            $workers.Add([pscustomobject]@{ Name = [string]$job.Name; Error = $_.Exception.Message; Worker = $null })
        }
    }
    $results = @()
    foreach ($item in $workers) {
        if ($null -eq $item.Worker) {
            $results += [pscustomobject]@{ Name = $item.Name; Ok = $false; Result = $null; Error = $item.Error }
            continue
        }
        try {
            $value = Complete-WinFastWorker -Worker $item.Worker
            $results += [pscustomobject]@{ Name = $item.Name; Ok = $true; Result = ($value | Select-Object -Last 1); Error = $null }
            if ($item.Name) { Write-WinFastWorkerStatus -Name $item.Name -Status 'Done' }
        } catch {
            $results += [pscustomobject]@{ Name = $item.Name; Ok = $false; Result = $null; Error = "$_" }
            if ($item.Name) { Write-WinFastWorkerStatus -Name $item.Name -Status "Failed: $_" -Level 'WARN' }
        }
    }
    return $results
}

function Write-WinFastWorkerStatus {
    <#
    .SYNOPSIS
        Writes a one-line worker status to the log and the UI status panel.

    .DESCRIPTION
        UI updates are posted asynchronously so a slow window never stalls the
        worker. The status list lives in the shared state; the UI thread drains it
        on its dispatcher.
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Status,
        [string]$Level = 'INFO'
    )
    Write-WinFastLog -Component $Name -Level $Level -Message $Status
    $state = $global:WinFast
    if ($null -eq $state) { return }
    try {
        $state.Status = "$Name - $Status"
        $state.StatusChanged = $true
    } catch { }
}

function Invoke-WinFastUi {
    <#
    .SYNOPSIS
        Runs a scriptblock on the WPF window thread and waits for it.

    .DESCRIPTION
        Scriptblocks are passed as text, not captured scriptblocks: a captured
        block keeps the runspace it was created in and is much slower across
        threads. Values travel through Parameters, so bodies must declare a param
        block for anything they use. A no-op once the window has closed.

    .PARAMETER ScriptBlock
        Body to run on the interface thread.

    .PARAMETER Parameters
        Values passed by name to the body.

    .PARAMETER Async
        Post and return without waiting; UI state updates must not stall a worker.

    .PARAMETER PassThru
        Return what the body produced. Ignored with Async.
    #>
    param(
        [Parameter(Mandatory, Position = 0)][scriptblock]$ScriptBlock,
        [hashtable]$Parameters = @{},
        [switch]$Async,
        [switch]$PassThru
    )
    $state = $global:WinFast
    if ($null -eq $state) { return }
    $dispatcher = $state.UiDispatcher
    if ($null -eq $dispatcher -or $dispatcher.HasShutdownStarted) { return }
    $work = @{ Body = $ScriptBlock.ToString(); Parameters = $Parameters; Propagate = (-not $Async) }
    $executor = $state.UiDispatch
    if ($null -eq $executor) {
        # Worker started before the window (or a headless run): marshal directly.
        if ($Async) { return }
        return $dispatcher.Invoke([System.Func[object]]{ & $ScriptBlock @Parameters })
    }
    try {
        if ($Async) {
            [void]$dispatcher.BeginInvoke([System.Windows.Threading.DispatcherPriority]::Background, $executor, $work)
            return
        }
        return $dispatcher.Invoke($executor, @($work))
    } catch {
        if (-not $Async) { throw }
        try { Write-WinFastLog -Level 'WARN' -Component 'UI' -Message "Background UI update failed: $($_.Exception.Message)" } catch { }
    }
}

function Get-WinFastDispatcherExecutor {
    <#
    .SYNOPSIS
        Builds the delegate the window thread uses to execute posted UI work.

    .DESCRIPTION
        Built on the interface thread so the body runs with its session state,
        rather than as a slow cross-runspace nested pipeline.
    #>
    return [System.Func[object, object]]{
        param($Work)
        try {
            $body = [scriptblock]::Create($Work.Body)
            if ($Work.Parameters -and $Work.Parameters.Count -gt 0) { & $body @($Work.Parameters) } else { & $body }
        } catch {
            if ($Work.Propagate) { throw }
            try { Write-WinFastLog -Level 'WARN' -Component 'UI' -Message "UI update failed: $($_.Exception.Message)" } catch { }
        }
    }
}
