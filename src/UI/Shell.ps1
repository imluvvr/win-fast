# The interface: loads the XAML, wires the controls, and keeps the window in
# step with the shared state. All control access happens on the interface
# thread; workers ask for changes through Invoke-WinFastUi.

function Initialize-WinFastControls {
    <#
    .SYNOPSIS
        Finds every named control in the loaded window and stores it in the
        shared state under its XAML name, then wires the fixed buttons.
    #>
    param([Parameter(Mandatory)][System.Windows.Window]$Window)
    $state = $global:WinFast
    # Controls are named with x:Name in the XAML (the WPF convention that the
    # XamlReader registers in the window's name scope), so read the x-namespace
    # Name attribute and fall back to a plain Name attribute.
    foreach ($node in $state.XamlDocument.SelectNodes('//*')) {
        $name = $node.GetAttribute('Name')
        if ([string]::IsNullOrWhiteSpace($name)) {
            $name = $node.GetAttribute('Name', 'http://schemas.microsoft.com/winfx/2006/xaml')
        }
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        $control = $Window.FindName($name)
        if ($null -ne $control -and -not $state.ContainsKey($name)) { $state[$name] = $control }
    }

    # Title bar and small controls.
    $state.CloseButton.Add_Click({ Close-WinFastWindow })
    $state.MinimizeButton.Add_Click({ $global:WinFast.Form.WindowState = 'Minimized' })
    $state.BackButton.Add_Click({ Show-WinFastPage 'Home' })
    $state.FooterLogButton.Add_Click({ Open-WinFastLogFolder })

    # Home choices.
    $state.HomeReinstallButton.Add_Click({ Enter-WinFastReinstall })
    $state.HomeSetupButton.Add_Click({ Enter-WinFastSetup })

    # Re-install page.
    $state.ReinstallUsbConfirm.Add_Click({ Confirm-WinFastUsbSelection })
    $state.ReinstallUsbRefresh.Add_Click({ Refresh-WinFastUsbList })
    $state.ReinstallRebootButton.Add_Click({ Confirm-WinFastReboot })
    $state.ReinstallManualRebootButton.Add_Click({ Show-WinFastBiosModal })
    $state.ReinstallBiosUnderstand.Add_Click({ Confirm-WinFastBiosReboot })

    # Setup page.
    $state.SetupRebootButton.Add_Click({ Restart-WinFastComputer })

    # Apps page.
    $state.AppsCategoryBox.Add_SelectionChanged({ Update-WinFastAppList })
    # Rebuilding ~240 rows on every keystroke would stall the UI thread, so the
    # search box debounces: the list refreshes once typing pauses.
    $state.SearchDebounce = New-Object System.Windows.Threading.DispatcherTimer
    $state.SearchDebounce.Interval = [TimeSpan]::FromMilliseconds(180)
    $state.SearchDebounce.Add_Tick({
        $s = $global:WinFast
        $s.SearchDebounce.Stop()
        Update-WinFastAppList
    })
    $state.AppsSearchBox.Add_TextChanged({
        $s = $global:WinFast
        if ($null -ne $s.SearchDebounce) {
            $s.SearchDebounce.Stop()
            $s.SearchDebounce.Start()
        }
    })
    $state.AppsInstallButton.Add_Click({ Start-WinFastAppInstall })
}

function Show-WinFastPage {
    <#
    .SYNOPSIS
        Switches to one of the four pages: Home, Reinstall, Setup, Apps.
    #>
    param([Parameter(Mandatory)][string]$Page)
    $state = $global:WinFast
    if ($null -eq $state -or $null -eq $state.Form) { return }
    foreach ($name in @('PageHome', 'PageReinstall', 'PageSetup', 'PageApps')) {
        $control = $state[$name]
        if ($control) { $control.Visibility = if ($name -eq "Page$Page") { 'Visible' } else { 'Collapsed' } }
    }
    if ($state.BackButton) {
        $state.BackButton.Visibility = if ($Page -eq 'Home' -or $Page -eq 'Apps') { 'Collapsed' } else { 'Visible' }
    }
    $state.CurrentPage = $Page
    if ($Page -eq 'Apps') { Initialize-WinFastAppsPage }
    Update-WinFastFooterStatus
}

function Update-WinFastFooterStatus {
    <# .SYNOPSIS Sets the footer to the most relevant status for the page shown. #>
    $state = $global:WinFast
    $label = $state.FooterStatus
    if ($null -eq $label) { return }
    $state = $global:WinFast
    $text = 'Ready.'
    if ($state.CurrentPage -eq 'Reinstall' -and $state.Reinstall) {
        $detail = [string]$state.Reinstall.Detail
        if ($detail) { $text = $detail } else { $text = [string]$state.Reinstall.Status }
    } elseif ($state.CurrentPage -eq 'Setup' -and $state.Setup) {
        $detail = [string]$state.Setup.Detail
        if ($detail) { $text = $detail } else { $text = [string]$state.Setup.Status }
    } elseif ($state.CurrentPage -eq 'Apps') {
        $text = 'Pick any apps and install them.' 
    }
    $label.Text = $text
}

function Enter-WinFastReinstall {
    <# .SYNOPSIS Opens the Re-install page and starts the ISO/USB work. #>
    $state = $global:WinFast
    Show-WinFastPage 'Reinstall'
    if ($state.Reinstall -and [string]$state.Reinstall.Stage -ne 'error' -and $state.Reinstall.Stage -ne 'usb-pick' -and $state.Reinstall.Stage -ne 'flash-done') { return }
    Start-WinFastReinstallFlow
    Sync-WinFastReinstallUi
}

function Enter-WinFastSetup {
    <#
    .SYNOPSIS
        Opens the Setup page and starts the Setup flow (or resumes a pending one).
    #>
    $state = $global:WinFast
    Show-WinFastPage 'Setup'
    if ($state.Setup -and [bool]$state.Setup.Running) { Sync-WinFastSetupUi; return }
    if (Test-WinFastResumePending) { return }
    Start-WinFastSetupFlow
    Sync-WinFastSetupUi
}

# --- Re-install UI sync ---

function Sync-WinFastReinstallUi {
    <#
    .SYNOPSIS
        Applies the shared Reinstall state to the page's controls.
    #>
    $state = $global:WinFast
    $reinstall = $state.Reinstall
    if ($null -eq $reinstall -or $null -eq $state.ReinstallStatus) { return }
    $state.ReinstallStatus.Text = [string]$reinstall.Status
    $state.ReinstallDetail.Text = [string]$reinstall.Detail
    $state.ReinstallProgress.Value = [Math]::Min([Math]::Max([int]$reinstall.Percent, 0), 100)

    $stage = [string]$reinstall.Stage
    $waiting = ($stage -eq 'usb-wait' -and @($reinstall.UsbDrives).Count -eq 0)
    $state.ReinstallUsbModal.Visibility = if ($waiting) { 'Visible' } else { 'Collapsed' }
    if ($waiting) {
        $state.ReinstallUsbModalHint.Text = 'Waiting for a drive...'
    }

    $pick = ($stage -eq 'usb-pick' -or ($stage -eq 'usb-wait' -and @($reinstall.UsbDrives).Count -gt 0))
    $state.ReinstallUsbPanel.Visibility = if ($pick) { 'Visible' } else { 'Collapsed' }
    if ($pick) {
        $current = @()
        foreach ($item in $state.ReinstallUsbList.Items) { $current += [string]$item }
        $wanted = @($reinstall.UsbDrives | ForEach-Object { $_.Display })
        if (($current -join '|') -ne ($wanted -join '|')) {
            $state.ReinstallUsbList.Items.Clear()
            foreach ($line in $wanted) { [void]$state.ReinstallUsbList.Items.Add($line) }
            if ($wanted.Count -gt 0) { $state.ReinstallUsbList.SelectedIndex = 0 }
        }
        # "Erase" only makes sense when a drive is selected.
        $state.ReinstallUsbConfirm.IsEnabled = ($state.ReinstallUsbList.SelectedIndex -ge 0 -and $stage -ne 'flashing')
    }

    $flashing = ($stage -eq 'flashing')
    $ready = ($stage -eq 'flash-done' -or [bool]$reinstall.Ready)
    $state.ReinstallRebootPanel.Visibility = if ($ready) { 'Visible' } else { 'Collapsed' }
    if ($ready) {
        $usb = $reinstall.SelectedUsb
        $usbName = if ($usb) { [string]$usb.FriendlyName } else { 'the USB drive' }
        if ($reinstall.CanBootUsb) {
            $state.ReinstallRebootTitle.Text = 'Your installer drive is ready.'
            $state.ReinstallRebootText.Text = "WinFast wrote the installer to $usbName. The firmware is set to boot from it once, so restarting goes straight into Windows Setup."
            $state.ReinstallRebootButton.Content = 'Restart into the installer'
            $state.ReinstallManualRebootButton.Visibility = 'Visible'
        } else {
            $state.ReinstallRebootTitle.Text = 'Your installer drive is ready.'
            $state.ReinstallRebootText.Text = "WinFast wrote the installer to $usbName, but this firmware cannot be told to boot from it directly. Restarting will take you to the firmware screen; pick the USB drive there."
            $state.ReinstallRebootButton.Content = 'Restart to firmware settings'
            $state.ReinstallManualRebootButton.Visibility = 'Collapsed'
        }
    }
    Update-WinFastFooterStatus
}

function Refresh-WinFastUsbList {
    <# .SYNOPSIS Rescans for USB drives from the Re-install page. #>
    $state = $global:WinFast
    $drives = @(Get-WinFastUsbDrives)
    if ($state.Reinstall) { $state.Reinstall.UsbDrives = $drives }
    Sync-WinFastReinstallUi
}

function Confirm-WinFastUsbSelection {
    <#
    .SYNOPSIS
        Confirms the chosen USB drive with an explicit erase warning, then
        starts the flash.
    #>
    $state = $global:WinFast
    $reinstall = $state.Reinstall
    if ($null -eq $reinstall) { return }
    $index = $state.ReinstallUsbList.SelectedIndex
    $drives = @($reinstall.UsbDrives)
    if ($index -lt 0 -or $index -ge $drives.Count) { return }
    $disk = $drives[$index]
    $answer = Show-WinFastConfirm -Message ("Everything on Disk $($disk.Number) ($($disk.FriendlyName), $($disk.SizeText)) will be PERMANENTLY ERASED.`n`nMake sure this is the right drive before you continue.") -Title 'Erase this USB drive?' -YesText 'Erase and flash' -NoText 'Cancel'
    if ($answer -ne 'Yes') { return }
    $reinstall.Stage = 'flashing'
    $reinstall.Status = 'Flashing the USB drive'
    $reinstall.Percent = 72
    $reinstall.Detail = "Writing the installer to $($disk.FriendlyName)..."
    Sync-WinFastReinstallUi
    Start-WinFastFlashUsb -Disk $disk
}

function Show-WinFastBiosModal {
    <# .SYNOPSIS Shows the BIOS boot instructions modal. #>
    $state = $global:WinFast
    if ($null -eq $state.ReinstallBiosModal) { return }
    $key = Get-WinFastBootMenuKey
    $usb = $state.Reinstall.SelectedUsb
    $driveText = if ($usb) { "the drive called '$($usb.FriendlyName)'" } else { 'the USB drive' }
    $state.ReinstallBiosText.Text = "This PC cannot be told to boot from a USB drive automatically.`n`n1. When the PC restarts, tap $($key.Key) repeatedly to open the boot menu (on $($key.Name)).`n2. Choose $driveText from the list.`n3. Windows Setup starts by itself - pick the drive to install Windows on and continue."
    $state.ReinstallBiosModal.Visibility = 'Visible'
}

function Confirm-WinFastReboot {
    <#
    .SYNOPSIS
        Restarts the PC to run the installer: straight into the USB boot entry
        when the firmware was set up for it, otherwise through the BIOS
        instruction modal first.
    #>
    $state = $global:WinFast
    $reinstall = $state.Reinstall
    if ($null -eq $reinstall) { return }
    if ($reinstall.CanBootUsb) {
        $answer = Show-WinFastConfirm -Message 'The PC will restart into the Windows installer now.' -Title 'Restart into the installer?' -YesText 'Restart now' -NoText 'Later'
        if ($answer -ne 'Yes') { return }
        # Leave a marker so the interface explains itself if it comes back up.
        Set-WinFastStateValue -Values @{ reinstall = 'booting-usb'; selectedUsb = $reinstall.SelectedUsb.FriendlyName } | Out-Null
        Restart-WinFastComputer
    } else {
        Show-WinFastBiosModal
    }
}

function Confirm-WinFastBiosReboot {
    <# .SYNOPSIS Dismisses the BIOS modal and restarts into firmware settings. #>
    $state = $global:WinFast
    $state.ReinstallBiosModal.Visibility = 'Collapsed'
    Set-WinFastStateValue -Values @{ reinstall = 'booting-bios' } | Out-Null
    Restart-WinFastToBios
}

# --- Setup UI sync ---

function Sync-WinFastSetupUi {
    <#
    .SYNOPSIS
        Applies the shared Setup state to the Setup page's controls.
    #>
    $state = $global:WinFast
    $setup = $state.Setup
    if ($null -eq $setup -or $null -eq $state.SetupStatus) { return }
    $state.SetupStatus.Text = [string]$setup.Status
    if ($state.SetupDetail) { $state.SetupDetail.Text = [string]$setup.Detail }
    $state.SetupProgress.Value = [Math]::Min([Math]::Max([int]$setup.Percent, 0), 100)
    if ($state.SetupRebootPanel) {
        $state.SetupRebootPanel.Visibility = if ($setup.NeedsReboot) { 'Visible' } else { 'Collapsed' }
    }
    $panel = $state.SetupStepsPanel
    if ($null -eq $panel) { return }
    $panel.Children.Clear()
    foreach ($step in @($setup.Steps)) {
        $stepState = [string]$setup.StepState[[string]$step.Id]
        $marker = switch ($stepState) {
            'done' { [char]0x2713 }
            'active' { [char]0x2022 }
            default { [char]0x25CB }
        }
        $color = switch ($stepState) {
            'done' { [Windows.Media.Brushes]::LightGreen }
            'active' { [Windows.Media.Brushes]::White }
            default { [Windows.Media.Brushes]::Gray }
        }
        $row = New-Object System.Windows.Controls.TextBlock
        $row.Text = "$marker  $($step.Label)"
        $row.Foreground = $color
        $row.FontSize = 14
        $row.Margin = New-Object System.Windows.Thickness 0, 5, 0, 5
        [void]$panel.Children.Add($row)
    }
    Update-WinFastFooterStatus
}

# --- Apps UI ---

function Initialize-WinFastAppsPage {
    <# .SYNOPSIS Fills the category dropdown and renders the initial app list. #>
    $state = $global:WinFast
    if ($null -eq $state.AppsCategoryBox) { return }
    if ($state.AppsInitialized) { return }
    $state.AppsInitialized = $true
    $state.AppsCategoryBox.Items.Clear()
    foreach ($category in (Get-WinFastAppCategories)) { [void]$state.AppsCategoryBox.Items.Add($category) }
    $state.AppsCategoryBox.SelectedIndex = 0
    if ($null -ne $state.AppsSearchBox) { $state.AppsSearchBox.Text = '' }
    Update-WinFastAppList
}

function Update-WinFastAppList {
    <#
    .SYNOPSIS
        Rebuilds the app list for the selected category and search text.
    #>
    $state = $global:WinFast
    if ($null -eq $state.AppsPanel -or $null -eq $state.AppsCategoryBox) { return }
    $category = 'All apps'
    if ($null -ne $state.AppsCategoryBox.SelectedItem) { $category = [string]$state.AppsCategoryBox.SelectedItem.Name }
    $search = ''
    if ($null -ne $state.AppsSearchBox) { $search = [string]$state.AppsSearchBox.Text }
    if (-not $state.SelectedApps) { $state.SelectedApps = [hashtable]::Synchronized(@{}) }
    $apps = Get-WinFastFilteredApps -Category $category -Search $search
    $panel = $state.AppsPanel
    $panel.Children.Clear()
    if ($apps.Count -eq 0) {
        $empty = New-Object System.Windows.Controls.TextBlock
        $empty.Text = 'No apps match that search.'
        $empty.Foreground = [Windows.Media.Brushes]::Silver
        $empty.Margin = New-Object System.Windows.Thickness 8
        [void]$panel.Children.Add($empty)
        Update-WinFastAppsSelectedLabel
        return
    }
    foreach ($app in $apps) {
        $row = New-Object System.Windows.Controls.Border
        $row.BorderThickness = New-Object System.Windows.Thickness 0, 0, 0, 1
        $row.BorderBrush = New-Object System.Windows.Media.SolidColorBrush ([Windows.Media.Color]::FromArgb(26, 255, 255, 255))
        $row.Padding = New-Object System.Windows.Thickness 4, 6, 4, 6

        $grid = New-Object System.Windows.Controls.Grid
        # New-Object reads the control's own parameters as New-Object's:
        # -Width on ColumnDefinition throws on Windows PowerShell 5.1.
        # GridLength.Parse is .NET Core only, so build from the unit instead.
        foreach ($unit in [System.Windows.GridUnitType]::Auto, [System.Windows.GridUnitType]::Auto, [System.Windows.GridUnitType]::Star) {
            $col = [System.Windows.Controls.ColumnDefinition]::new()
            $col.Width = [System.Windows.GridLength]::new(1, $unit)
            $grid.ColumnDefinitions.Add($col)
        }

        $check = New-Object System.Windows.Controls.CheckBox
        $check.Style = $global:WinFast.Form.FindResource('GlassCheck')
        $check.VerticalAlignment = 'Center'
        $check.Margin = New-Object System.Windows.Thickness 2, 0, 10, 0
        $check.Tag = $app.Id
        if ($state.SelectedApps.ContainsKey($app.Id)) { $check.IsChecked = $true }
        $check.Add_Click({
            param($sender, $eventArgs)
            $s = $global:WinFast
            $id = [string]$sender.Tag
            if ($sender.IsChecked -eq $true) { $s.SelectedApps[$id] = $true } else { $s.SelectedApps.Remove($id) }
            Update-WinFastAppsSelectedLabel
        })
        [System.Windows.Controls.Grid]::SetColumn($check, 0)
        [void]$grid.Children.Add($check)

        # The 48x48 catalog icon, loaded from the bytes embedded in the script.
        $iconBytes = Get-WinFastAppIconBytes -AppId $app.Id
        if ($iconBytes) {
            try {
                $icon = New-Object System.Windows.Controls.Image
                $stream = New-Object System.IO.MemoryStream(,$iconBytes)
                $bitmap = New-Object System.Windows.Media.Imaging.BitmapImage
                $bitmap.BeginInit()
                $bitmap.StreamSource = $stream
                $bitmap.CacheOption = 'OnLoad'
                $bitmap.DecodePixelWidth = 36
                $bitmap.EndInit()
                $bitmap.Freeze()
                $icon.Source = $bitmap
                $icon.Width = 24
                $icon.Height = 24
                $icon.VerticalAlignment = 'Center'
                $icon.Margin = New-Object System.Windows.Thickness 0, 0, 10, 0
                [System.Windows.Controls.Grid]::SetColumn($icon, 1)
                [void]$grid.Children.Add($icon)
            } catch { }
        }

        $text = New-Object System.Windows.Controls.StackPanel
        [System.Windows.Controls.Grid]::SetColumn($text, 2)
        $title = New-Object System.Windows.Controls.TextBlock
        $title.Text = $app.Name
        $title.Foreground = [Windows.Media.Brushes]::White
        $title.FontSize = 13
        $title.FontWeight = [Windows.FontWeights]::SemiBold
        [void]$text.Children.Add($title)
        $desc = New-Object System.Windows.Controls.TextBlock
        $desc.Text = $app.Description
        $desc.Foreground = [Windows.Media.Brushes]::Silver
        $desc.FontSize = 11
        $desc.TextWrapping = 'Wrap'
        $desc.MaxHeight = 32
        [void]$text.Children.Add($desc)
        [void]$grid.Children.Add($text)

        $row.Child = $grid
        [void]$panel.Children.Add($row)
    }
    Update-WinFastAppsSelectedLabel
}

function Update-WinFastAppsSelectedLabel {
    <# .SYNOPSIS Updates the "N selected" label on the Apps page. #>
    $state = $global:WinFast
    if ($null -eq $state.AppsSelectedLabel) { return }
    $count = if ($state.SelectedApps) { $state.SelectedApps.Count } else { 0 }
    $state.AppsSelectedLabel.Text = "$count selected"
    if ($state.AppsInstallButton) { $state.AppsInstallButton.IsEnabled = ($count -gt 0) }
}

function Start-WinFastAppInstall {
    <#
    .SYNOPSIS
        Installs the ticked apps on the worker pool and reports progress.
    #>
    $state = $global:WinFast
    $ids = @()
    if ($state.SelectedApps) { $ids = @($state.SelectedApps.Keys) }
    if ($ids.Count -eq 0) { return }
    $state.AppsStatusLabel.Text = 'Installing...'
    $state.AppsInstallButton.IsEnabled = $false
    $body = {
        param($State, $AppIds)
        try {
            $result = Install-WinFastApps -AppIds $AppIds -OnProgress {
                param($percent, $message)
                Invoke-WinFastUi -Parameters @{ Message = $message; Percent = $percent } -ScriptBlock {
                    param($Message, $Percent)
                    $state = $global:WinFast
                    if ($state.AppsStatusLabel) { $state.AppsStatusLabel.Text = $Message }
                    if ($state.FooterStatus) { $state.FooterStatus.Text = $Message }
                }
            }
            $reboot = Test-WinFastRebootPending
            Invoke-WinFastUi -Parameters @{ Result = $result; Reboot = $reboot } -ScriptBlock {
                param($Result, $Reboot)
                $state = $global:WinFast
                if ($state.AppsStatusLabel) {
                    $text = "Installed $($Result.Installed) app(s)"
                    if ($Result.Failed -gt 0) { $text += ", $($Result.Failed) failed (see the log)" }
                    if ($Reboot) { $text += '. A restart is pending to finish some installs.' }
                    $state.AppsStatusLabel.Text = $text
                }
                if ($state.AppsInstallButton) { $state.AppsInstallButton.IsEnabled = ($state.SelectedApps.Count -gt 0) }
                if ($Reboot -and $state.Setup) {
                    # Offer the last restart the brief asks for, only when Windows
                    # actually says one is pending.
                    $state.Setup.NeedsReboot = $true
                    $state.Setup.Status = 'A restart is pending to finish the app installs.'
                    $state.Setup.Detail = 'Restart when convenient - nothing else is left to do.'
                }
            }
        } catch {
            Invoke-WinFastUi -Parameters @{ Message = $_.Exception.Message } -ScriptBlock {
                param($Message)
                $state = $global:WinFast
                if ($state.AppsStatusLabel) { $state.AppsStatusLabel.Text = "Install failed: $Message" }
                if ($state.AppsInstallButton) { $state.AppsInstallButton.IsEnabled = ($state.SelectedApps.Count -gt 0) }
            }
        }
    }
    [void](Start-WinFastWorker -ScriptBlock $body -Parameters @{ State = $state; AppIds = $ids })
}

# --- Small dialogs ---

function Show-WinFastConfirm {
    <#
    .SYNOPSIS
        A yes/no dialog in the app's own glass style, so it matches the window.

    .OUTPUTS
        'Yes' or 'No'.
    #>
    param(
        [Parameter(Mandatory)][string]$Message,
        [string]$Title = 'WinFast',
        [string]$YesText = 'Yes',
        [string]$NoText = 'No'
    )
    $state = $global:WinFast
    if ($null -eq $state.Form) {
        # No window (headless): the scripted answer is yes, so a test can drive the flow.
        return 'Yes'
    }
    $state.Form.Dispatcher.Invoke([System.Func[object]]{
        $s = $global:WinFast
        $dialog = New-Object System.Windows.Window
        $dialog.Owner = $s.Form
        $dialog.WindowStyle = 'None'
        $dialog.AllowsTransparency = $true
        $dialog.Background = [System.Windows.Media.Brushes]::Transparent
        $dialog.SizeToContent = 'WidthAndHeight'
        $dialog.WindowStartupLocation = 'CenterOwner'
        $dialog.Width = 440

        $border = New-Object System.Windows.Controls.Border
        $border.CornerRadius = New-Object System.Windows.CornerRadius 16
        $border.Background = New-Object System.Windows.Media.SolidColorBrush ([Windows.Media.Color]::FromArgb(245, 24, 30, 44))
        $border.BorderBrush = New-Object System.Windows.Media.SolidColorBrush ([Windows.Media.Color]::FromArgb(60, 255, 255, 255))
        $border.BorderThickness = New-Object System.Windows.Thickness 1
        $border.Padding = New-Object System.Windows.Thickness 26

        $stack = New-Object System.Windows.Controls.StackPanel
        $heading = New-Object System.Windows.Controls.TextBlock
        $heading.Text = $Title
        $heading.Foreground = [Windows.Media.Brushes]::White
        $heading.FontSize = 18
        $heading.FontWeight = [Windows.FontWeights]::SemiBold
        [void]$stack.Children.Add($heading)
        $body = New-Object System.Windows.Controls.TextBlock
        $body.Text = $Message
        $body.Foreground = [Windows.Media.Brushes]::Silver
        $body.TextWrapping = 'Wrap'
        $body.Margin = New-Object System.Windows.Thickness 0, 10, 0, 0
        [void]$stack.Children.Add($body)

        $buttons = New-Object System.Windows.Controls.StackPanel
        $buttons.Orientation = 'Horizontal'
        $buttons.HorizontalAlignment = 'Right'
        $buttons.Margin = New-Object System.Windows.Thickness 0, 22, 0, 0
        $no = New-Object System.Windows.Controls.Button
        $no.Content = $NoText
        $no.Style = $s.Form.FindResource('GlassButton')
        $no.MinWidth = 96
        $no.Margin = New-Object System.Windows.Thickness 0, 0, 10, 0
        $no.Add_Click({ $dialog.DialogResult = $false })
        $yes = New-Object System.Windows.Controls.Button
        $yes.Content = $YesText
        $yes.Style = $s.Form.FindResource('AccentButton')
        $yes.MinWidth = 110
        $yes.Add_Click({ $dialog.DialogResult = $true })
        [void]$buttons.Children.Add($no)
        [void]$buttons.Children.Add($yes)
        [void]$stack.Children.Add($buttons)

        $border.Child = $stack
        $dialog.Content = $border
        $result = $dialog.ShowDialog()
        if ($result -eq $true) { return 'Yes' } else { return 'No' }
    })
}

function Close-WinFastWindow {
    <# .SYNOPSIS Closes the window, asking first if a job is running. #>
    $state = $global:WinFast
    try {
        $busy = ($state.Reinstall -and [string]$state.Reinstall.Stage -in @('iso', 'prepare', 'usb-wait', 'usb-pick', 'flashing')) -or
                ($state.Setup -and [bool]$state.Setup.Running)
        if ($busy) {
            $answer = Show-WinFastConfirm -Message 'WinFast is still working. Close anyway? The current step stops.' -Title 'Close WinFast?' -YesText 'Close' -NoText 'Keep waiting'
            if ($answer -ne 'Yes') { return }
        }
        $state.ForceClose = $true
        $state.Form.Close()
    } catch {
        try { $state.Form.Close() } catch { }
    }
}

function Open-WinFastLogFolder {
    <# .SYNOPSIS Opens the folder holding the session log. #>
    $path = Split-Path -Parent ([string]$global:WinFast.LogPath)
    try { Start-Process -FilePath 'explorer.exe' -ArgumentList @("`"$path`"") } catch { }
}

function Start-WinFastUi {
    <#
    .SYNOPSIS
        The interface thread's entry point: builds the window, shows the page
        the state asks for, and runs the message loop until the window closes.

    .DESCRIPTION
        Runs on a dedicated STA runspace (see Main.ps1). The window thread does
        nothing but paint and dispatch: every long operation is on the worker
        pool and comes back through Invoke-WinFastUi.
    #>
    [void][System.Reflection.Assembly]::LoadWithPartialName('PresentationFramework')
    [void][System.Reflection.Assembly]::LoadWithPartialName('PresentationCore')
    [void][System.Reflection.Assembly]::LoadWithPartialName('WindowsBase')

    $state = $global:WinFast
    Initialize-WinFastNative
    $document = New-Object System.Xml.XmlDocument
    $document.LoadXml($WinFastXaml)
    $state.XamlDocument = $document
    $reader = New-Object System.Xml.XmlNodeReader $document
    try {
        $state.Form = [Windows.Markup.XamlReader]::Load($reader)
    } catch {
        Write-WinFastLog -Level 'ERROR' -Component 'UI' -Message "Could not load the interface: $($_.Exception.Message)"
        throw
    }
    $state.UiDispatcher = $state.Form.Dispatcher
    # The executor that runs posted UI work on this thread, with this runspace's
    # session state (so bodies can call WinFast functions).
    $state.UiDispatch = [System.Func[object, object]]{
        param($Work)
        try {
            $body = [scriptblock]::Create($Work.Body)
            if ($Work.Parameters -and $Work.Parameters.Count -gt 0) { & $body @($Work.Parameters) } else { & $body }
        } catch {
            if ($Work.Propagate) { throw }
            try { Write-WinFastLog -Level 'WARN' -Component 'UI' -Message "$($_.Exception.Message)" } catch { }
        }
    }

    # Controls are only in the shared state after Initialize-WinFastControls, so
    # it runs before anything below touches a named control.
    $state.CurrentPage = 'Home'
    $state.SelectedApps = [hashtable]::Synchronized(@{})
    Initialize-WinFastWindowChrome -Window $state.Form
    Initialize-WinFastControls -Window $state.Form

    $state.Form.Title = "WinFast $WinFastVersion"
    $state.TitleSubtitle.Text = "Windows, faster.  v$WinFastVersion"
    $appCount = @((Get-WinFastAppCatalog).PSObject.Properties).Count
    $state.HomeVersionLabel.Text = "WinFast $WinFastVersion  -  Windows 10 and 11  -  $appCount apps ready to install"

    # Closing while a job runs asks first. The prompt is posted rather than
    # shown inside the Closing handler: a nested modal loop there re-enters
    # Closing when the dialog closes.
    $state.Form.Add_Closing({
        param($sender, $eventArgs)
        $s = $global:WinFast
        if ($s.ForceClose) { return }
        $busy = ($s.Reinstall -and [string]$s.Reinstall.Stage -in @('iso', 'prepare', 'usb-wait', 'usb-pick', 'flashing')) -or
                ($s.Setup -and [bool]$s.Setup.Running)
        if ($busy) {
            $eventArgs.Cancel = $true
            [void]$s.Form.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [System.Action]{
                Close-WinFastWindow
            })
        }
    })

    # The log boxes show the tail of the session log; a timer refreshes them so the
    # user can follow what the workers are doing without opening the file.
    $logTimer = New-Object System.Windows.Threading.DispatcherTimer
    $logTimer.Interval = [TimeSpan]::FromMilliseconds(700)
    $logTimer.Add_Tick({
        $s = $global:WinFast
        foreach ($box in @($s.ReinstallLog, $s.SetupLog)) {
            if ($null -eq $box) { continue }
            $tail = Get-WinFastLogTail -Lines 40
            if ($box.Text -ne $tail) {
                $box.Text = $tail
                $box.ScrollToEnd()
            }
        }
    })
    $logTimer.Start()
    $state.LogTimer = $logTimer

    if ($state.Resume) {
        # Launched by the post-reboot task: show Setup and continue at verify.
        Show-WinFastPage 'Setup'
        Start-WinFastSetupFlow -Resume
        Sync-WinFastSetupUi
    }

    $state.Form.ShowDialog() | Out-Null
    $state.FormClosed = $true
}
