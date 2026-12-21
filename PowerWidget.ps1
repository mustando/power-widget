# Desktop power widget. Rates and wattage assumptions live in config.json; running totals in usage.json.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms
# Draw without the graphics card, so the widget never holds the NVIDIA GPU (it blocked display mode switches)
[System.Windows.Media.RenderOptions]::ProcessRenderMode = [System.Windows.Interop.RenderMode]::SoftwareOnly

# Two copies would both write usage.json
$mutex = New-Object Threading.Mutex($false, 'Local\PowerWidget')
if (-not $mutex.WaitOne(0)) { exit }

Add-Type -ReferencedAssemblies System, PresentationCore, WindowsBase -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows.Interop;

public static class PwNative {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] static extern IntPtr SetWindowLongPtr(IntPtr h, int index, IntPtr value);
    [DllImport("user32.dll")] static extern IntPtr RegisterPowerSettingNotification(IntPtr h, ref Guid setting, int flags);

    public static volatile bool DisplayOn = true;

    // Owned by the desktop window, so "Show desktop" (Win+D) does not hide the widget
    public static void Attach(IntPtr hwnd) {
        SetWindowLongPtr(hwnd, -8, FindWindow("Progman", null));
        HwndSource.FromHwnd(hwnd).AddHook(Hook);
        Guid displayState = new Guid("6fe69556-704a-47a0-8f24-c28d936fda47");
        RegisterPowerSettingNotification(hwnd, ref displayState, 0);
    }

    static IntPtr Hook(IntPtr h, int msg, IntPtr w, IntPtr l, ref bool handled) {
        if (msg == 0x218 && w.ToInt64() == 0x8013) DisplayOn = Marshal.ReadInt32(l, 20) != 0;
        return IntPtr.Zero;
    }
}

// Same method as Task Manager: the busiest engine of each adapter
public class PwGpu {
    readonly PerformanceCounterCategory cat = new PerformanceCounterCategory("GPU Engine");
    Dictionary<string, CounterSample> prev = new Dictionary<string, CounterSample>();

    public Dictionary<string, double> Read() {
        var now = new Dictionary<string, CounterSample>();
        var engines = new Dictionary<string, double>();
        foreach (InstanceData d in cat.ReadCategory()["Utilization Percentage"].Values) {
            now[d.InstanceName] = d.Sample;
            CounterSample old;
            if (!prev.TryGetValue(d.InstanceName, out old)) continue;
            int start = d.InstanceName.IndexOf("luid_"), end = d.InstanceName.IndexOf("_engtype");
            if (start < 0 || end < 0) continue;
            string key = d.InstanceName.Substring(start, end - start);
            double sum; engines.TryGetValue(key, out sum);
            engines[key] = sum + CounterSample.Calculate(old, d.Sample);
        }
        prev = now;
        var adapters = new Dictionary<string, double>();
        foreach (var e in engines) {
            string luid = e.Key.Substring(5, 21).ToLowerInvariant();
            double max; adapters.TryGetValue(luid, out max);
            adapters[luid] = Math.Min(100, Math.Max(max, e.Value));
        }
        return adapters;
    }
}
'@

$shared = [hashtable]::Synchronized(@{ Dir = $PSScriptRoot; Stop = $false; Data = $null; Error = $null })

# ---- Sampler: runs off the UI thread because the device queries can take a second ----
$sampler = {
    param($shared)
    $ErrorActionPreference = 'Stop'
    # Runs for as long as Windows does, so a passing fault (a device unplugged mid-scan) restarts it
    while (-not $shared.Stop) { try {
        $cfg = Get-Content "$($shared.Dir)\config.json" -Raw | ConvertFrom-Json
        $w = $cfg.watts
        $usageFile = "$($shared.Dir)\usage.json"

        $days = @{}
        $rest = [double]$w.restOfLaptop
        if (Test-Path $usageFile) {
            $saved = Get-Content $usageFile -Raw | ConvertFrom-Json
            $rest = [double]$saved.restOfLaptop
            foreach ($p in $saved.days.PSObject.Properties) {
                $days[$p.Name] = @{ kwh = [double]$p.Value.kwh; rs = [double]$p.Value.rs }
            }
        }
        function Save-Usage {
            $json = @{ restOfLaptop = $rest; days = $days } | ConvertTo-Json -Depth 4
            # OneDrive can hold the file briefly; the next save catches up
            try { [IO.File]::WriteAllText($usageFile, $json) } catch [IO.IOException] {}
            # Dashboard.html reads this copy
            $js = 'window.POWER_USAGE = ' + (@{ saved = (Get-Date -Format 'd MMM, h:mm tt'); rate = $rate; days = $days } | ConvertTo-Json -Depth 4)
            try { [IO.File]::WriteAllText("$($shared.Dir)\usage.js", $js) } catch [IO.IOException] {}
        }
        function Get-Named($map, $name, $default) {
            $p = $map.PSObject.Properties[$name]
            if ($p) { [double]$p.Value } else { [double]$default }
        }

        $slab = $cfg.tariff.slabs | Where-Object { $cfg.tariff.householdUnitsPerMonth -le $_.upTo } | Select-Object -First 1
        $rate = ($slab.energy + $slab.fuel + $cfg.tariff.wheelingPerUnit) * (1 + $cfg.tariff.dutyPercent / 100)

        $nvidia = ''
        foreach ($k in Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\DirectX') {
            $p = Get-ItemProperty $k.PSPath
            if ($p.Description -like '*NVIDIA*' -and $p.AdapterLuid) {
                $nvidia = '0x{0:x8}_0x{1:x8}' -f ([long]$p.AdapterLuid -shr 32), ([long]$p.AdapterLuid -band 0xffffffffL)
            }
        }

        $cpuUse = New-Object Diagnostics.PerformanceCounter('Processor Information', '% Processor Utility', '_Total')
        [void]$cpuUse.NextValue()
        # The processor's own energy counters, reported in milliwatts. Not every PC has them.
        $meters = @{}
        foreach ($n in 'PKG', 'PP1', 'DRAM') {
            try {
                $c = New-Object Diagnostics.PerformanceCounter('Energy Meter', 'Power', "RAPL_Package0_$n")
                [void]$c.NextValue()
                $meters[$n] = $c
            } catch {}
        }
        function Read-Meter($name) { if ($meters[$name]) { $meters[$name].NextValue() / 1000 } else { 0 } }
        $gpu = New-Object PwGpu
        [void]$gpu.Read()

        $clock = [Diagnostics.Stopwatch]::StartNew()
        $lastScan = -999; $lastSave = -999; $last = 0
        while (-not $shared.Stop) {
            Start-Sleep -Milliseconds 2000

            if ($clock.Elapsed.TotalSeconds - $lastScan -ge 30) {
                $lastScan = $clock.Elapsed.TotalSeconds
                $names = @{}
                Get-CimInstance -Namespace root/wmi WmiMonitorID -ErrorAction SilentlyContinue | ForEach-Object {
                    $names[$_.InstanceName] = -join ($_.UserFriendlyName | Where-Object { $_ } | ForEach-Object { [char]$_ })
                }
                $panel = $false; $monitors = @(); $usb = @(); $bluetooth = @()
                foreach ($m in Get-CimInstance -Namespace root/wmi WmiMonitorConnectionParams -ErrorAction SilentlyContinue | Where-Object Active) {
                    if ($m.VideoOutputTechnology -in 2147483648, 11, 6) { $panel = $true; continue }
                    $name = $names[$m.InstanceName]; if (-not $name) { $name = 'External monitor' }
                    $monitors += @{ name = $name; watts = Get-Named $w.monitors $name $w.otherMonitor }
                }
                foreach ($d in Get-CimInstance Win32_PnPEntity -Filter "PNPDeviceID LIKE 'USB\\VID%' OR PNPDeviceID LIKE 'BTHENUM\\DEV%'") {
                    if ($d.PNPDeviceID -like 'BTHENUM*') {
                        # Paired devices are always listed; this property says whether one is connected now
                        $on = (Get-PnpDeviceProperty -InstanceId $d.PNPDeviceID -KeyName '{83DA6326-97A6-4088-9453-A1923F573B29} 15').Data
                        if ($on -eq $true) { $bluetooth += $d.Name }
                        continue
                    }
                    # MI_ entries are parts of a device already listed; the Bluetooth radio is part of the laptop
                    if ($d.PNPDeviceID -match '&MI_' -or $d.PNPClass -eq 'Bluetooth') { continue }
                    $name = (Get-PnpDeviceProperty -InstanceId $d.PNPDeviceID -KeyName DEVPKEY_Device_BusReportedDeviceDesc).Data
                    if (-not $name) { $name = $d.Name }
                    $default = if ($d.Service -in 'USBSTOR', 'UASPStor') { $w.usbStorage } else { $w.otherUsb }
                    $usb += @{ name = $name; watts = Get-Named $w.usb $name $default }
                }
                $brightness = 100
                if ($panel) {
                    try { $brightness = (Get-CimInstance -Namespace root/wmi WmiMonitorBrightness | Select-Object -First 1).CurrentBrightness } catch {}
                }
            }

            $displayOn = [PwNative]::DisplayOn
            $cpuPct = [Math]::Min(100, $cpuUse.NextValue())
            $igpuW = Read-Meter 'PP1'
            $dramW = Read-Meter 'DRAM'
            $pkgW = Read-Meter 'PKG'
            $cpuW = if ($pkgW -gt 0) { [Math]::Max(0, $pkgW - $igpuW) } else { $w.cpuIdle + ($w.cpuMax - $w.cpuIdle) * $cpuPct / 100 }
            $gpuPct = $gpu.Read()
            $nvPct = 0.0; $intelPct = 0.0
            foreach ($a in $gpuPct.GetEnumerator()) {
                if ($a.Key -eq $nvidia) { $nvPct = $a.Value } else { $intelPct = [Math]::Max($intelPct, $a.Value) }
            }
            # Scaled with load: asking the GPU for its power would wake it, and some have no sensor
            $nvW = if ($nvPct -ge 0.5) { $w.nvidiaActive + ($w.nvidiaMax - $w.nvidiaActive) * $nvPct / 100 } else { 0 }
            $screenW = if ($panel -and $displayOn) { $w.screenMin + ($w.screenMax - $w.screenMin) * $brightness / 100 } else { 0 }
            $usbW = 0; foreach ($u in $usb) { $usbW += $u.watts }
            $monW = 0; foreach ($m in $monitors) { $monW += $(if ($displayOn) { $m.watts } else { $w.monitorAsleep }) }

            $known = $cpuW + $igpuW + $dramW + $nvW + $screenW + $usbW
            $onBattery = [Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus -eq 'Offline'
            if ($onBattery) {
                # The battery measures the laptop's real total, so use it to correct the one part we can only guess
                $real = (Get-CimInstance -Namespace root/wmi BatteryStatus | Select-Object -First 1).DischargeRate / 1000
                if ($real -gt 0) { $rest = 0.95 * $rest + 0.05 * [Math]::Min(12, [Math]::Max(1, $real - $known)) }
            }
            $laptop = $known + $rest
            # Battery use is charged to the moment it is used, so recharging is not added again later
            $loss = $laptop / $w.chargerEfficiency - $laptop
            $total = $laptop + $loss + $monW

            $now = $clock.Elapsed.TotalSeconds
            $dt = $now - $last; $last = $now
            $today = Get-Date -Format 'yyyy-MM-dd'
            if (-not $days.ContainsKey($today)) { $days[$today] = @{ kwh = 0.0; rs = 0.0 } }
            # A long gap means the laptop was asleep
            if ($dt -lt 30) {
                $kwh = $total * $dt / 3600000
                $days[$today].kwh += $kwh
                $days[$today].rs += $kwh * $rate
            }
            $monthKwh = 0; $monthRs = 0
            foreach ($d in $days.Keys) {
                if ($d.StartsWith($today.Substring(0, 7))) { $monthKwh += $days[$d].kwh; $monthRs += $days[$d].rs }
            }

            $shared.Error = $null
            $shared.Data = @{
                total = $total; onBattery = $onBattery; rate = $rate
                todayKwh = $days[$today].kwh; todayRs = $days[$today].rs; monthKwh = $monthKwh; monthRs = $monthRs
                cpuPct = $cpuPct; cpuW = $cpuW; intelPct = $intelPct; igpuW = $igpuW; nvPct = $nvPct; nvW = $nvW
                hasNvidia = [bool]$nvidia; hasPanel = $panel; screenW = $screenW; restW = $rest + $dramW; loss = $loss
                monitors = $monitors; usb = $usb; bluetooth = $bluetooth; displayOn = $displayOn; asleepW = $w.monitorAsleep
            }
            if ($now - $lastSave -ge 120) { $lastSave = $now; Save-Usage }
        }
        Save-Usage
    } catch {
        $shared.Error = "$_ (line $($_.InvocationInfo.ScriptLineNumber))"
        if ($days -and $days.Count) { Save-Usage }
        Start-Sleep -Seconds 5
    } }
}
$worker = [PowerShell]::Create()
[void]$worker.AddScript($sampler).AddArgument($shared)
$job = $worker.BeginInvoke()

# ---- Window ----
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Power Widget" Width="290" SizeToContent="Height" WindowStyle="None" ResizeMode="NoResize"
        AllowsTransparency="True" Background="Transparent" ShowInTaskbar="False" ShowActivated="False"
        FontFamily="Segoe UI" FontSize="12" Foreground="#E6E9EF">
  <Border CornerRadius="14" Background="#F0171B24" BorderBrush="#2E3644" BorderThickness="1" Padding="16,12">
    <StackPanel>
      <TextBlock x:Name="Model" Foreground="#93A0B4" FontSize="11" TextTrimming="CharacterEllipsis"/>
      <StackPanel Orientation="Horizontal">
        <TextBlock x:Name="Watts" Text="--" FontSize="38" FontWeight="SemiBold" Foreground="#FFC857"/>
        <TextBlock Text=" W" FontSize="18" VerticalAlignment="Bottom" Margin="0,0,0,7" Foreground="#FFC857"/>
        <TextBlock x:Name="State" VerticalAlignment="Bottom" Margin="10,0,0,9" Foreground="#93A0B4" Text="starting..."/>
      </StackPanel>
      <Grid Margin="0,6,0,8">
        <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
        <StackPanel>
          <TextBlock Text="Today" Foreground="#93A0B4"/>
          <TextBlock x:Name="TodayRs" FontSize="18" FontWeight="SemiBold"/>
          <TextBlock x:Name="TodayUnits" Foreground="#93A0B4"/>
        </StackPanel>
        <StackPanel Grid.Column="1">
          <TextBlock Text="This month" Foreground="#93A0B4"/>
          <TextBlock x:Name="MonthRs" FontSize="18" FontWeight="SemiBold"/>
          <TextBlock x:Name="MonthUnits" Foreground="#93A0B4"/>
        </StackPanel>
      </Grid>
      <Border Height="1" Background="#2E3644" Margin="0,0,0,6"/>
      <StackPanel x:Name="Rows"/>
      <TextBlock x:Name="Footer" Foreground="#93A0B4" FontSize="11" Margin="0,8,0,0" TextWrapping="Wrap"/>
    </StackPanel>
  </Border>
</Window>
'@
$window = [Windows.Markup.XamlReader]::Load((New-Object Xml.XmlNodeReader $xaml))
$ui = @{}
foreach ($n in 'Model', 'Watts', 'State', 'TodayRs', 'TodayUnits', 'MonthRs', 'MonthUnits', 'Rows', 'Footer') { $ui[$n] = $window.FindName($n) }
$rupee = [string][char]0x20B9
$ui.Model.Text = (Get-CimInstance Win32_ComputerSystem).Model

function Add-Row($label, $watts) {
    $row = New-Object Windows.Controls.DockPanel
    $value = New-Object Windows.Controls.TextBlock
    $value.Text = if ($watts -is [string]) { $watts } else { '{0:0.0} W' -f $watts }
    [Windows.Controls.DockPanel]::SetDock($value, 'Right')
    $text = New-Object Windows.Controls.TextBlock
    $text.Text = $label; $text.TextTrimming = 'CharacterEllipsis'; $text.Margin = '0,1,8,1'
    [void]$row.Children.Add($value); [void]$row.Children.Add($text)
    [void]$ui.Rows.Children.Add($row)
}

function Update-Widget {
    if ($shared.Error) { $ui.State.Text = 'retrying...'; $ui.Footer.Text = "Error: $($shared.Error)"; return }
    $d = $shared.Data
    if (-not $d) { return }
    $ui.Watts.Text = '{0:0}' -f $d.total
    $ui.State.Text = if ($d.onBattery) { 'on battery' } else { 'plugged in' }
    $ui.TodayRs.Text = '{0}{1:0.00}' -f $rupee, $d.todayRs
    $ui.TodayUnits.Text = '{0:0.000} units' -f $d.todayKwh
    $ui.MonthRs.Text = '{0}{1:0.00}' -f $rupee, $d.monthRs
    $ui.MonthUnits.Text = '{0:0.000} units' -f $d.monthKwh
    $ui.Rows.Children.Clear()
    Add-Row ('CPU  {0:0}%' -f $d.cpuPct) $d.cpuW
    Add-Row ('Built-in GPU  {0:0}%' -f $d.intelPct) $d.igpuW
    if ($d.hasNvidia) { Add-Row ('NVIDIA GPU  {0:0}%' -f $d.nvPct) $d.nvW }
    if ($d.hasPanel) { Add-Row 'Laptop screen' $d.screenW }
    Add-Row 'Memory, drives, board' $d.restW
    foreach ($u in $d.usb) { Add-Row "USB: $($u.name)" $u.watts }
    Add-Row 'Charger loss' $d.loss
    foreach ($m in $d.monitors) { Add-Row $m.name $(if ($d.displayOn) { $m.watts } else { $d.asleepW }) }
    foreach ($b in $d.bluetooth) { Add-Row "Bluetooth: $b" 'own power' }
    $ui.Footer.Text = 'Estimate. {0}{1:0.00} per unit, {0}{2:0.00} per hour now' -f $rupee, $d.rate, ($d.total / 1000 * $d.rate)
}

$menu = New-Object Windows.Controls.ContextMenu
$top = New-Object Windows.Controls.MenuItem; $top.Header = 'Keep on top of other windows'; $top.IsCheckable = $true
$top.Add_Click({ $window.Topmost = $top.IsChecked })
$settings = New-Object Windows.Controls.MenuItem; $settings.Header = 'Open settings (restart widget to apply)'
$settings.Add_Click({ Start-Process notepad.exe "`"$PSScriptRoot\config.json`"" })
$dash = New-Object Windows.Controls.MenuItem; $dash.Header = 'Open dashboard'
$dash.Add_Click({ Start-Process "$PSScriptRoot\Dashboard.html" })
$close = New-Object Windows.Controls.MenuItem; $close.Header = 'Close widget'
$close.Add_Click({ $window.Close() })
foreach ($i in $dash, $top, $settings, $close) { [void]$menu.Items.Add($i) }
$window.ContextMenu = $menu

$area = [Windows.SystemParameters]::WorkArea
$window.Left = $area.Right - 310; $window.Top = $area.Top + 20
# DragMove throws if a quick click is already released, which would close the widget
$window.Add_MouseLeftButtonDown({ try { $window.DragMove() } catch [InvalidOperationException] {} })
$window.Add_SourceInitialized({ [PwNative]::Attach((New-Object Windows.Interop.WindowInteropHelper $window).Handle) })

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(2)
$timer.Add_Tick({ Update-Widget })
$timer.Start()
[void]$window.ShowDialog()

$shared.Stop = $true
[void]$job.AsyncWaitHandle.WaitOne(10000)
$mutex.ReleaseMutex()
