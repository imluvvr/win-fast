# Native helpers: P/Invoke types loaded once, and the small wrappers the rest of
# WinFast uses for processes, registry, services and file operations. Every
# function here is usable from any runspace.

function Initialize-WinFastNative {
    <#
    .SYNOPSIS
        Registers the Win32 interop types WinFast needs, once per process.

    .DESCRIPTION
        - WinFastNative.User32 : DWM / composition calls for the glass backdrop,
          window dragging and shell notifications.
        - WinFastNative.Registry : RegDeleteKey for UserChoice keys whose owner
          has DENY set-value rights.
    #>
    if ([System.Management.Automation.PSTypeName]'WinFastNative.User32'.Type) { return }
    $user32 = @'
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace WinFastNative {
    public static class User32 {
        [StructLayout(LayoutKind.Sequential)]
        public struct AccentPolicy {
            public int AccentState;
            public int AccentFlags;
            public int GradientColor;
            public int AnimationId;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct WindowCompositionAttributeData {
            public int Attribute;
            public IntPtr Data;
            public int SizeOfData;
        }

        [DllImport("user32.dll")]
        private static extern int SetWindowCompositionAttribute(IntPtr hwnd, ref WindowCompositionAttributeData data);

        [DllImport("user32.dll")]
        private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

        [DllImport("dwmapi.dll")]
        public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);

        [DllImport("user32.dll", CharSet = CharSet.Auto, SetLastError = false)]
        public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, IntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out IntPtr lpdwResult);

        [DllImport("shell32.dll")]
        public static extern void SHChangeNotify(int eventId, int flags, IntPtr item1, IntPtr item2);

        // Accent states understood by SetWindowCompositionAttribute.
        public const int ACCENT_DISABLED = 0;
        public const int ACCENT_ENABLE_GRADIENT = 1;
        public const int ACCENT_ENABLE_TRANSPARENTGRADIENT = 2;
        public const int ACCENT_ENABLE_BLURBEHIND = 3;
        public const int ACCENT_ENABLE_ACRYLICBLURBEHIND = 4;

        // The value the widely used SetWindowCompositionAttribute samples pass; 2
        // is "draw the accent across the whole window".
        private const int ACCENT_FLAGS = 2;

        /// <summary>Applies an accent (blur/acrylic) policy. Returns false when Windows rejects it.</summary>
        public static bool SetAccent(IntPtr hwnd, int state, uint gradientColor) {
            AccentPolicy policy = new AccentPolicy();
            policy.AccentState = state;
            policy.AccentFlags = state == ACCENT_ENABLE_ACRYLICBLURBEHIND ? ACCENT_FLAGS : 0;
            policy.GradientColor = unchecked((int)gradientColor);
            policy.AnimationId = 0;
            int size = Marshal.SizeOf(policy);
            IntPtr ptr = Marshal.AllocHGlobal(size);
            try {
                Marshal.StructureToPtr(policy, ptr, false);
                WindowCompositionAttributeData data = new WindowCompositionAttributeData();
                data.Attribute = 19; // WCA_ACCENT_POLICY
                data.Data = ptr;
                data.SizeOfData = size;
                return SetWindowCompositionAttribute(hwnd, ref data) != 0;
            } finally {
                Marshal.FreeHGlobal(ptr);
            }
        }

        public static void SetDarkTitle(IntPtr hwnd, bool dark) {
            int value = dark ? 1 : 0;
            // 20 = DWMWA_USE_IMMERSIVE_DARK_MODE (Win10 2004+ / Win11), 19 = older builds
            DwmSetWindowAttribute(hwnd, 20, ref value, sizeof(int));
            DwmSetWindowAttribute(hwnd, 19, ref value, sizeof(int));
        }

        public static void SetRoundedCorners(IntPtr hwnd) {
            int value = 2; // DWMWCP_ROUND
            // 33 = DWMWA_WINDOW_CORNER_PREFERENCE (Win11)
            DwmSetWindowAttribute(hwnd, 33, ref value, sizeof(int));
        }
    }

    public static class Registry {
        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern int RegOpenKeyEx(UIntPtr hKey, string subKey, int ulOptions, int samDesired, out UIntPtr hkResult);

        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern uint RegDeleteKey(UIntPtr hKey, string subKey);

        private const uint HKEY_CURRENT_USER = 0x80000001u;
        private const int KEY_READ = 0x20019;

        public static void DeleteCurrentUserKey(string subKey) {
            UIntPtr hk = UIntPtr.Zero;
            if (RegOpenKeyEx((UIntPtr)HKEY_CURRENT_USER, subKey, 0, KEY_READ, out hk) == 0) {
                RegDeleteKey((UIntPtr)HKEY_CURRENT_USER, subKey);
            }
        }
    }

    public static class Assoc {
        // AssocQueryString with ASSOCSTR_PROGID (20) asks the shell which ProgId
        // Windows will actually use for a protocol or extension. That is the
        // honest check: reading UserChoice alone misses Windows 11 26H2's
        // UserChoiceLatest key, and a ProgId can be written yet not resolve.
        [DllImport("shlwapi.dll", CharSet = CharSet.Unicode)]
        private static extern int AssocQueryString(int flags, int str, string assoc, string extra,
            StringBuilder outBuf, ref uint outLen);

        public static string QueryProgId(string assoc) {
            const int ASSOCSTR_PROGID = 20;
            uint len = 1024;
            var buffer = new StringBuilder(1024);
            int hr = AssocQueryString(0, ASSOCSTR_PROGID, assoc, null, buffer, ref len);
            if (hr != 0) { return null; }
            string value = buffer.ToString();
            return string.IsNullOrEmpty(value) ? null : value;
        }
    }
}
'@
    Add-Type -TypeDefinition $user32 -Language CSharp -ErrorAction Stop
}

function Invoke-WinFastNative {
    <#
    .SYNOPSIS
        Runs an external program and returns its exit code and combined output.

    .DESCRIPTION
        Wraps Start-Process so every call records its exit code and full output
        in the log, without the caller losing output or depending on the
        process's console encoding. Arguments are passed as an array to avoid
        quoting mistakes.
    #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutSeconds = 0,
        [switch]$Hidden,
        [string]$Component = 'Process',
        [switch]$Quiet
    )

    $display = '"{0}" {1}' -f $FilePath, ($Arguments -join ' ')
    if (-not $Quiet) { Write-WinFastLog -Component $Component -Message "Run: $display" }
    $outFile = [System.IO.Path]::GetTempFileName()
    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $params = @{
            FilePath = $FilePath
            ArgumentList = $Arguments
            NoNewWindow = $true
            PassThru = $true
            RedirectStandardOutput = $outFile
            RedirectStandardError = $errFile
            ErrorAction = 'Stop'
        }
        if ($Hidden) { $params.WindowStyle = 'Hidden' }
        $process = Start-Process @params
        # Windows PowerShell 5.1 throws away Process.ExitCode after a timed
        # WaitForExit unless the handle has been read: the process object
        # loses the exit code once the process has been released. Reading
        # Handle forces the handle to be kept open, so ExitCode stays valid.
        $null = $process.Handle
        $exited = $process.WaitForExit($(if ($TimeoutSeconds -gt 0) { $TimeoutSeconds * 1000 } else { 1800000 }))
        if (-not $exited) {
            try { $process.Kill() } catch { }
            Write-WinFastLog -Level 'WARN' -Component $Component -Message "Timed out after $TimeoutSeconds s: $display"
        }
        $output = ''
        try { if (Test-Path -LiteralPath $outFile) { $output += [System.IO.File]::ReadAllText($outFile) } } catch { }
        try { if (Test-Path -LiteralPath $errFile) { $output += [System.IO.File]::ReadAllText($errFile) } } catch { }
        $exitCode = if ($exited) { $process.ExitCode } else { -1 }
        if (-not $Quiet) {
            $trimmed = $output.Trim()
            if ($trimmed) {
                $firstLines = ($trimmed -split "`r?`n" | Select-Object -First 20) -join "`n"
                Write-WinFastLog -Component $Component -Message ("Exit {0}. Output: {1}" -f $exitCode, $firstLines)
            } else {
                Write-WinFastLog -Component $Component -Message "Exit $exitCode."
            }
        }
        return [pscustomobject]@{ ExitCode = $exitCode; Output = $output; TimedOut = (-not $exited) }
    } finally {
        Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-WinFastShellCommand {
    <#
    .SYNOPSIS
        Runs cmd.exe /c with one command line, for built-ins that need it (bcdedit, shutdown).
    #>
    param(
        [Parameter(Mandatory)][string]$CommandLine,
        [string]$Component = 'Shell',
        [switch]$Quiet
    )
    $result = Invoke-WinFastNative -FilePath $env:ComSpec -Arguments @('/c', $CommandLine) -Component $Component -Quiet:$Quiet
    return $result
}

function Set-WinFastRegistryValue {
    <#
    .SYNOPSIS
        Writes one registry value, creating the key if needed.

    .DESCRIPTION
        Scope is Machine (HKLM), User (HKCU of the current user), Users (HKU
        live hive) or a hive root name. Type accepts DWord, QWord, String,
        ExpandString, MultiString, Binary. A missing name in a missing key is not
        an error; the failure is returned rather than thrown so a parallel
        worker's single bad key cannot abort the others.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('Machine', 'User', 'Users', 'ClassesRoot')][string]$Scope,
        [Parameter(Mandatory)][string]$KeyPath,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Name,
        [AllowNull()][AllowEmptyString()][string]$Value,
        [ValidateSet('DWord', 'QWord', 'String', 'ExpandString', 'MultiString', 'Binary')][string]$Type = 'DWord'
    )
    $root = switch ($Scope) {
        'Machine' { 'HKLM:' }
        'User' { 'HKCU:' }
        'Users' { 'HKU:' }
        'ClassesRoot' { 'HKCR:' }
    }
    $key = "$root\$KeyPath"
    try {
        if (-not (Test-Path -LiteralPath $key)) { [void](New-Item -Path $key -Force -ErrorAction Stop) }
        $kind = switch ($Type) {
            'DWord' { 'DWord' }
            'QWord' { 'QWord' }
            'String' { 'String' }
            'ExpandString' { 'ExpandString' }
            'MultiString' { 'MultiString' }
            'Binary' { 'Binary' }
        }
        $converted = switch ($Type) {
            'DWord' { [int]$Value }
            'QWord' { [long]$Value }
            'Binary' { [byte[]]($Value -split ',' | ForEach-Object { [byte]$_ }) }
            default { [string]$Value }
        }
        # Windows PowerShell 5.1 refuses an empty -Name; the (Default) value is
        # addressed as '(default)' there and as '' on PowerShell 7.
        $valueName = if ([string]::IsNullOrEmpty($Name)) { '(default)' } else { $Name }
        # Writing a value that is already correct is not just wasted work: some
        # policy values (HKLM\SOFTWARE\Policies\Microsoft\Dsh\
        # AllowNewsAndInterests) are protected by the UCPD driver, which answers
        # ACCESS_DENIED to any write, even when the data already matches. Reading
        # first makes "already set" a success instead of a failure.
        try {
            $existing = (Get-ItemProperty -LiteralPath $key -Name $valueName -ErrorAction Stop).$valueName
            if ($null -ne $existing -and ([string]$existing -eq [string]$converted)) { return $true }
        } catch { }
        [void](New-ItemProperty -LiteralPath $key -Name $valueName -Value $converted -PropertyType $kind -Force -ErrorAction Stop)
        return $true
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Registry' -Message "Could not set $Scope\$KeyPath\$Name = $Value : $($_.Exception.Message)"
        return $false
    }
}

function Get-WinFastRegistryValue {
    <# .SYNOPSIS Reads one registry value, or $null when the key or name is absent. #>
    param(
        [Parameter(Mandatory)][ValidateSet('Machine', 'User', 'Users', 'ClassesRoot')][string]$Scope,
        [Parameter(Mandatory)][string]$KeyPath,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Name
    )
    $root = switch ($Scope) { 'Machine' { 'HKLM:' } 'User' { 'HKCU:' } 'Users' { 'HKU:' } 'ClassesRoot' { 'HKCR:' } }
    $key = "$root\$KeyPath"
    try {
        if (-not (Test-Path -LiteralPath $key)) { return $null }
        $item = Get-ItemProperty -LiteralPath $key -Name $Name -ErrorAction Stop
        return $item.$Name
    } catch {
        return $null
    }
}

function Remove-WinFastRegistryValue {
    <# .SYNOPSIS Deletes one value; a missing key or name is not an error. #>
    param(
        [Parameter(Mandatory)][ValidateSet('Machine', 'User', 'Users', 'ClassesRoot')][string]$Scope,
        [Parameter(Mandatory)][string]$KeyPath,
        [Parameter(Mandatory)][string]$Name
    )
    $root = switch ($Scope) { 'Machine' { 'HKLM:' } 'User' { 'HKCU:' } 'Users' { 'HKU:' } 'ClassesRoot' { 'HKCR:' } }
    $key = "$root\$KeyPath"
    try {
        if (-not (Test-Path -LiteralPath $key)) { return $true }
        Remove-ItemProperty -LiteralPath $key -Name $Name -Force -ErrorAction Stop
        return $true
    } catch {
        return $false
    }
}

function Add-WinFastHkuDrive {
    <# .SYNOPSIS Makes HKU: reachable in the current runspace. #>
    if (-not (Test-Path 'HKU:\')) { [void](New-PSDrive -PSProvider Registry -Name HKU -Root HKEY_USERS -ErrorAction SilentlyContinue) }
}

function Set-WinFastServiceStartup {
    <#
    .SYNOPSIS
        Sets a service's startup type and stops it when disabled.

    .DESCRIPTION
        Uses the service registry key, which also works for protected services
        (WaaSMedicSvc, UsoSvc) that refuse Set-Service. Missing services are
        reported once and skipped: the same debloat list runs on Windows 10 and 11
        where a few services exist on only one.
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('Disabled', 'Manual', 'Automatic', 'AutomaticDelayedStart')][string]$StartupType
    )
    $startValue = switch ($StartupType) { 'Disabled' { 4 } 'Manual' { 3 } 'Automatic' { 2 } 'AutomaticDelayedStart' { 2 } }
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$Name"
    if (-not (Test-Path -LiteralPath $key)) { return $false }
    try {
        Set-ItemProperty -LiteralPath $key -Name 'Start' -Value $startValue -Type DWord -ErrorAction Stop
        if ($StartupType -eq 'AutomaticDelayedStart') {
            [void](New-ItemProperty -LiteralPath $key -Name 'DelayedAutostart' -Value 1 -PropertyType DWord -Force -ErrorAction Stop)
        }
        $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($StartupType -eq 'Disabled' -and $service -and $service.Status -ne 'Stopped') {
            try { Stop-Service -Name $Name -Force -ErrorAction Stop } catch { }
        }
        return $true
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Service' -Message "Could not set service $Name to $StartupType : $($_.Exception.Message)"
        return $false
    }
}

function Get-WinFastServiceStartup {
    <# .SYNOPSIS Current startup type of a service, or $null when it is not installed. #>
    param([Parameter(Mandatory)][string]$Name)
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$Name"
    if (-not (Test-Path -LiteralPath $key)) { return $null }
    $start = (Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue).Start
    $result = switch ([int]$start) { 4 { 'Disabled' } 3 { 'Manual' } 2 { 'Automatic' } default { 'Unknown' } }
    return $result
}

function Invoke-WinFastRobocopy {
    <#
    .SYNOPSIS
        Copies a directory tree with robocopy and returns its summary status.

    .DESCRIPTION
        Robocopy exit codes below 8 mean success (0-7 are informational).
        Output is written to the log on failure only, to keep the log readable.
    #>
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [string[]]$Extra = @(),
        [string]$Component = 'Copy'
    )
    $arguments = @($Source, $Destination, '/E', '/R:2', '/W:2', '/NFL', '/NDL', '/NJH', '/NJS', '/NP') + $Extra
    $result = Invoke-WinFastNative -FilePath 'robocopy.exe' -Arguments $arguments -Component $Component -Quiet
    if ($result.ExitCode -ge 8) {
        throw "robocopy failed with exit code $($result.ExitCode): $($result.Output)"
    }
    return $result
}
