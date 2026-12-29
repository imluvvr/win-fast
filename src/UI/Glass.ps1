# The Liquid Glass look: an acrylic backdrop behind a transparent-root WPF
# window, rounded corners on Windows 11, a dark title bar, and the glass
# control styles that live in assets/WinFast.xaml.

function Get-WinFastGlassTint {
    <#
    .SYNOPSIS
        The acrylic tint colour as an unsigned 32-bit ABGR value.

    .DESCRIPTION
        A=0x4D, B=0x14, G=0x1B, R=0x2B (a translucent dark blue). The literal is
        positive Int32 (its top bit is clear); a tint darker than 0x7F... would
        be negative as Int32 and need a decimal literal instead, because
        [uint32] on a negative Int32 throws "either too large or too small".
    #>
    [uint32]$tint = 0x4D141B2B
    return $tint
}

function Set-WinFastGlassFallback {
    <#
    .SYNOPSIS
        A readable dark background for when the acrylic backdrop is unavailable.

    .DESCRIPTION
        The root border is only 40% opaque so the acrylic blur shows through it.
        Without the blur that alone would be a very see-through window, so the
        backdrop is swapped for this near-opaque dark brush instead.
    #>
    param([Parameter(Mandatory)][System.Windows.Window]$Window)
    try {
        $root = $Window.FindName('RootBorder')
        if ($null -eq $root) { return }
        $brush = [System.Windows.Media.LinearGradientBrush]::new()
        $brush.StartPoint = [System.Windows.Point]::new(0, 0)
        $brush.EndPoint = [System.Windows.Point]::new(1, 1)
        $stops = @(
            @{ Color = [System.Windows.Media.Color]::FromArgb(0xE6, 0x14, 0x1B, 0x2B); Offset = 0 },
            @{ Color = [System.Windows.Media.Color]::FromArgb(0xE6, 0x0C, 0x12, 0x20); Offset = 0.55 },
            @{ Color = [System.Windows.Media.Color]::FromArgb(0xE6, 0x14, 0x10, 0x24); Offset = 1 }
        )
        foreach ($stop in $stops) {
            $brush.GradientStops.Add([System.Windows.Media.GradientStop]::new($stop.Color, [double]$stop.Offset))
        }
        $root.Background = $brush
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Glass' -Message "Fallback background could not be applied: $($_.Exception.Message)"
    }
}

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
    $tint = Get-WinFastGlassTint
    try {
        # Acrylic first (Windows 10 1803+ / 11), then the older blur-behind
        # accent. Both are applied with the accent policy; whichever one the
        # OS accepts is kept.
        $applied = [WinFastNative.User32]::SetAccent($Handle, [WinFastNative.User32]::ACCENT_ENABLE_ACRYLICBLURBEHIND, $tint)
        if (-not $applied) {
            $applied = [WinFastNative.User32]::SetAccent($Handle, [WinFastNative.User32]::ACCENT_ENABLE_BLURBEHIND, $tint)
        }
        [WinFastNative.User32]::SetDarkTitle($Handle, $true)
        [WinFastNative.User32]::SetRoundedCorners($Handle)
        if (-not $applied) {
            Write-WinFastLog -Level 'WARN' -Component 'Glass' -Message 'Windows rejected every accent policy; using the opaque background.'
            return $false
        }
        Write-WinFastLog -Component 'Glass' -Message 'Glass backdrop applied.'
        return $true
    } catch {
        Write-WinFastLog -Level 'WARN' -Component 'Glass' -Message "Glass backdrop unavailable: $($_.Exception.Message)"
        return $false
    }
}

function Register-WinFastWindowDrag {
    <#
    .SYNOPSIS
        Lets the user drag the window from its empty areas and its title bar.

    .DESCRIPTION
        The window has WindowStyle=None and WindowChrome CaptionHeight=0, so WPF's
        built-in title-bar drag does not happen. Window.DragMove() does the same
        job on every Windows version. The handler sits on the root Border, and a
        WPF routed event that a control has already handled (a Button click, a
        TextBox click) does not reach it, so only empty background drags the
        window.
    #>
    param([Parameter(Mandatory)][System.Windows.Window]$Window)

    $target = $Window.FindName('RootBorder')
    if ($null -eq $target) { $target = $Window.FindName('TitleBar') }
    if ($null -eq $target) { return }
    # The handler runs long after this function returns, so it must not capture
    # this function's local $Window: read the window from the shared state.
    $target.Add_MouseLeftButtonDown({
        param($sender, $eventArgs)
        if ($eventArgs.ChangedButton -ne [System.Windows.Input.MouseButton]::Left) { return }
        if ($eventArgs.ClickCount -gt 1) { return }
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
        $form = $global:WinFast.Form
        # Each step is independent: a failure in one must not skip the others
        # (a failed backdrop used to skip drag registration).
        $backdropOk = $false
        try {
            $helper = New-Object System.Windows.Interop.WindowInteropHelper $form
            $backdropOk = [bool](Set-WinFastGlassBackdrop -Handle $helper.Handle)
        } catch {
            Write-WinFastLog -Level 'WARN' -Component 'Glass' -Message "Acrylic backdrop failed: $($_.Exception.Message)"
        }
        if (-not $backdropOk) { Set-WinFastGlassFallback -Window $form }
        try {
            Register-WinFastWindowDrag -Window $form
        } catch {
            Write-WinFastLog -Level 'WARN' -Component 'Glass' -Message "Window drag could not be attached: $($_.Exception.Message)"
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
