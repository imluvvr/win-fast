# The Liquid Glass look: an acrylic backdrop behind a transparent-root WPF
# window, rounded corners on Windows 11, a dark title bar, and the glass
# control styles that live in assets/WinFast.xaml.

function Set-WinFastGlassBackdrop {
    <#
    .SYNOPSIS
        Attaches the acrylic (Liquid Glass) blur behind the window.

    .DESCRIPTION
        Uses the undocumented SetWindowCompositionAttribute accent policy, which
        is the one approach that works on a WPF window with AllowsTransparency
        (the DWM system-backdrop API by itself only applies to non-layered
        windows, and the window here is layered so the XAML can draw its own
        rounded corners). ACCENT_ENABLE_ACRYLICBLURBEHIND gives the frosted
        look; the gradient colour is the tint, as ARGB in ABGR byte order.

        Falls back to a plain translucent tint when the call fails: the window
        already has a dark translucent root, so it stays readable.
    #>
    param([Parameter(Mandatory)][System.IntPtr]$Handle)

    Initialize-WinFastNative
    $tint = [uint32]0x99141B2B  # A=0x99, B=0x14, G=0x1B, R=0x2B
    try {
        [WinFastNative.User32]::SetAccent($Handle, [WinFastNative.User32]::ACCENT_ENABLE_ACRYLICBLURBEHIND, $tint)
        [WinFastNative.User32]::SetDarkTitle($Handle, $true)
        return $true
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Glass' -Message "Acrylic backdrop unavailable: $($_.Exception.Message)"
        return $false
    }
}

function Register-WinFastWindowDrag {
    <#
    .SYNOPSIS
        Lets the custom title bar drag the window.

    .DESCRIPTION
        The window has WindowStyle=None, so WPF's built-in title-bar drag does not
        apply. Window.DragMove() does the same job and works on every Windows
        version. A left click on the title bar when a child control has not
        already handled the event starts the drag; the handler is attached to the
        title bar Grid, so buttons on it still receive their clicks.
    #>
    param([Parameter(Mandatory)][System.Windows.Window]$Window)

    $titleBar = $Window.FindName('TitleBar')
    if (-not $titleBar) { return }
    # The event handler runs long after this function returns, so it cannot
    # use this function's local $Window: read the window from the shared state.
    $titleBar.Add_MouseLeftButtonDown({
        param($sender, $args)
        if ($args.ChangedButton -ne [System.Windows.Input.MouseButton]::Left) { return }
        try { $global:WinFast.Form.DragMove() } catch { }
    })
}

function Initialize-WinFastWindowChrome {
    <#
    .SYNOPSIS
        Hooks the window's Loaded event to apply the backdrop and window dragging.

    .DESCRIPTION
        The backdrop needs the HWND, which exists only once the window has a
        handle. Applying it in Loaded (before the first paint) keeps the glass
        from flashing as a plain rectangle.
    #>
    param([Parameter(Mandatory)][System.Windows.Window]$Window)
    $Window.Add_Loaded({
        # Runs when the window is shown, after this function has returned.
        try {
            $form = $global:WinFast.Form
            $helper = New-Object System.Windows.Interop.WindowInteropHelper $form
            [void](Set-WinFastGlassBackdrop -Handle $helper.Handle)
            Register-WinFastWindowDrag -Window $form
        } catch {
            Write-WinFastLog -Level 'WARN' -Component 'Glass' -Message "Window dress-up failed: $($_.Exception.Message)"
        }
    })
}

function Enable-WinFastResizeBorder {
    <#
    .SYNOPSIS
        Restores a resizable window border for a WindowChrome window.

    .DESCRIPTION
        A WindowStyle=None window does not receive the system resize border by
        default; WindowChrome in the XAML supplies it. This helper exists so the
        XAML and the code agree on the border thickness and so a future change to
        the chrome (for example caption buttons) has one place to update.
    #>
    param([Parameter(Mandatory)][System.Windows.Window]$Window)
    $chrome = [System.Windows.Shell.WindowChrome]::GetWindowChrome($Window)
    if ($null -eq $chrome) {
        $chrome = [System.Windows.Shell.WindowChrome]::new()
        $chrome.CaptionHeight = 0
        $chrome.ResizeBorderThickness = [System.Windows.Thickness]::new(6)
        $chrome.CornerRadius = [System.Windows.CornerRadius]::new(14)
        [System.Windows.Shell.WindowChrome]::SetWindowChrome($Window, $chrome)
    }
}
