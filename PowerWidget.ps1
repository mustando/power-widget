# Desktop power widget. Rates and wattage assumptions live in config.json; running totals in usage.json.
$ErrorActionPreference = 'Stop'
# Windows Forms draws with GDI only. WPF loaded the graphics driver even in software mode,
# and that held the NVIDIA GPU and blocked its display mode switch.
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

# Two copies would both write usage.json
$mutex = New-Object Threading.Mutex($false, 'Local\PowerWidget')
if (-not $mutex.WaitOne(0)) { exit }

Add-Type -ReferencedAssemblies System, System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class PwNative {
    public static volatile bool DisplayOn = true;
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
}

public class PwForm : Form {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] static extern IntPtr SetWindowLongPtr(IntPtr h, int index, IntPtr value);
    [DllImport("user32.dll")] static extern IntPtr RegisterPowerSettingNotification(IntPtr h, ref Guid setting, int flags);
    [DllImport("user32.dll")] static extern bool ReleaseCapture();
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, IntPtr l);
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int value, int size);

    public PwForm() {
        FormBorderStyle = FormBorderStyle.None; ShowInTaskbar = false; StartPosition = FormStartPosition.Manual;
        DoubleBuffered = true;
    }
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams { get { var p = base.CreateParams; p.ExStyle |= 0x80; return p; } }   // no Alt+Tab entry

    protected override void OnHandleCreated(EventArgs e) {
        base.OnHandleCreated(e);
        // Owned by the desktop window, so "Show desktop" (Win+D) does not hide the widget
        SetWindowLongPtr(Handle, -8, FindWindow("Progman", null));
        int round = 2; DwmSetWindowAttribute(Handle, 33, ref round, 4);   // Windows 11 rounded corners
        Guid displayState = new Guid("6fe69556-704a-47a0-8f24-c28d936fda47");
        RegisterPowerSettingNotification(Handle, ref displayState, 0);
    }

    protected override void OnMouseDown(MouseEventArgs e) {
        base.OnMouseDown(e);
        if (e.Button == MouseButtons.Left) { ReleaseCapture(); SendMessage(Handle, 0xA1, (IntPtr)2, IntPtr.Zero); }   // drag by any point
    }

    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x218 && m.WParam.ToInt64() == 0x8013) PwNative.DisplayOn = Marshal.ReadInt32(m.LParam, 20) != 0;
        base.WndProc(ref m);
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
            }
            # The whole current month is priced at today's rate, so a new slab in config.json applies to all of it.
            # Earlier months keep the cost they were saved with.
            $monthKwh = 0; $monthRs = 0
            foreach ($d in @($days.Keys)) {
                if ($d.StartsWith($today.Substring(0, 7))) {
                    $days[$d].rs = $days[$d].kwh * $rate
                    $monthKwh += $days[$d].kwh; $monthRs += $days[$d].rs
                }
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
[void][PwNative]::SetProcessDPIAware()
$form = New-Object PwForm
$form.Text = 'Power Widget'
$form.BackColor = [Drawing.ColorTranslator]::FromHtml('#171B24')
$form.Opacity = 0.94
$rupee = [string][char]0x20B9
$model = (Get-CimInstance Win32_ComputerSystem).Model
$k = $form.CreateGraphics().DpiX / 96   # pixels per dp on this screen
$form.Width = [int](290 * $k); $form.Height = [int](200 * $k)

$ink = [Drawing.ColorTranslator]::FromHtml('#E6E9EF'); $soft = [Drawing.ColorTranslator]::FromHtml('#93A0B4')
$gold = [Drawing.ColorTranslator]::FromHtml('#FFC857'); $line = [Drawing.ColorTranslator]::FromHtml('#2E3644')
$f11 = New-Object Drawing.Font('Segoe UI', 8.25); $f12 = New-Object Drawing.Font('Segoe UI', 9)
$f18 = New-Object Drawing.Font('Segoe UI Semibold', 13.5); $f38 = New-Object Drawing.Font('Segoe UI Semibold', 28.5)
$fw = New-Object Drawing.Font('Segoe UI', 13.5)
$one = [Windows.Forms.TextFormatFlags]'NoPadding, SingleLine, EndEllipsis'
$wrap = [Windows.Forms.TextFormatFlags]'NoPadding, WordBreak'

# Draws one text; returns its height. align 'right' puts it against the right edge
function Write-Text($g, $text, $font, $color, $x, $y, $w, $flags = $one) {
    $size = [Windows.Forms.TextRenderer]::MeasureText($g, $text, $font, (New-Object Drawing.Size([int]$w, 2000)), $flags)
    [Windows.Forms.TextRenderer]::DrawText($g, $text, $font, (New-Object Drawing.Rectangle([int]$x, [int]$y, [int]$w, $size.Height)), $color, $flags)
    $size
}

$form.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $left = 16 * $k; $width = $form.ClientSize.Width - 32 * $k; $y = 12 * $k
    $y += (Write-Text $g $model $f11 $soft $left $y $width).Height
    $d = $shared.Data
    $watts = if ($d) { '{0:0}' -f $d.total } else { '--' }
    $state = if ($shared.Error) { 'retrying...' } elseif (-not $d) { 'starting...' } elseif ($d.onBattery) { 'on battery' } else { 'plugged in' }
    $big = Write-Text $g $watts $f38 $gold $left $y $width
    $unit = Write-Text $g ' W' $fw $gold ($left + $big.Width) ($y + $big.Height - 30 * $k) $width
    [void](Write-Text $g $state $f12 $soft ($left + $big.Width + $unit.Width + 10 * $k) ($y + $big.Height - 24 * $k) $width)
    $y += $big.Height + 6 * $k
    if ($d) {
        $half = $width / 2
        foreach ($c in @(@('Today', $d.todayRs, $d.todayKwh, 0), @('This month', $d.monthRs, $d.monthKwh, $half))) {
            $cy = $y
            $cy += (Write-Text $g $c[0] $f12 $soft ($left + $c[3]) $cy $half).Height
            $cy += (Write-Text $g ('{0}{1:0.00}' -f $rupee, $c[1]) $f18 $ink ($left + $c[3]) $cy $half).Height
            $cy += (Write-Text $g ('{0:0.000} units' -f $c[2]) $f12 $soft ($left + $c[3]) $cy $half).Height
        }
        $y = $cy + 8 * $k
        $pen = New-Object Drawing.Pen($line, 1); $g.DrawLine($pen, $left, $y, $left + $width, $y); $pen.Dispose()
        $y += 6 * $k
        $rows = @(@(('CPU  {0:0}%' -f $d.cpuPct), $d.cpuW), @(('Built-in GPU  {0:0}%' -f $d.intelPct), $d.igpuW))
        if ($d.hasNvidia) { $rows += , @(('NVIDIA GPU  {0:0}%' -f $d.nvPct), $d.nvW) }
        if ($d.hasPanel) { $rows += , @('Laptop screen', $d.screenW) }
        $rows += , @('Memory, drives, board', $d.restW)
        foreach ($u in $d.usb) { $rows += , @("USB: $($u.name)", $u.watts) }
        $rows += , @('Charger loss', $d.loss)
        foreach ($m in $d.monitors) { $rows += , @($m.name, $(if ($d.displayOn) { $m.watts } else { $d.asleepW })) }
        foreach ($b in $d.bluetooth) { $rows += , @("Bluetooth: $b", 'own power') }
        foreach ($r in $rows) {
            $value = if ($r[1] -is [string]) { $r[1] } else { '{0:0.0} W' -f $r[1] }
            $vw = [Windows.Forms.TextRenderer]::MeasureText($g, $value, $f12, (New-Object Drawing.Size(2000, 100)), $one).Width
            [void](Write-Text $g $value $f12 $ink ($left + $width - $vw) ($y + 1 * $k) $vw)
            $y += (Write-Text $g $r[0] $f12 $ink $left ($y + 1 * $k) ($width - $vw - 8 * $k)).Height + 2 * $k
        }
        $y += 8 * $k
        $foot = 'Estimate. {0}{1:0.00} per unit, {0}{2:0.00} per hour now' -f $rupee, $d.rate, ($d.total / 1000 * $d.rate)
        $y += (Write-Text $g $foot $f11 $soft $left $y $width $wrap).Height
    }
    if ($shared.Error) { $y += (Write-Text $g "Error: $($shared.Error)" $f11 $soft $left ($y + 8 * $k) $width $wrap).Height + 8 * $k }
    $g.DrawRectangle((New-Object Drawing.Pen($line, 1)), 0, 0, $form.ClientSize.Width - 1, $form.ClientSize.Height - 1)
    # Fit the window to what was drawn; the next paint uses the new height
    $want = [int]($y + 12 * $k)
    if ([Math]::Abs($form.Height - $want) -gt 1) { $form.Height = $want }
})

$menu = New-Object Windows.Forms.ContextMenuStrip
$dash = $menu.Items.Add('Open dashboard'); $dash.Add_Click({ Start-Process "$PSScriptRoot\Dashboard.html" })
$top = $menu.Items.Add('Keep on top of other windows'); $top.CheckOnClick = $true
$top.Add_Click({ $form.TopMost = $top.Checked })
$settings = $menu.Items.Add('Open settings (restart widget to apply)')
$settings.Add_Click({ Start-Process notepad.exe "`"$PSScriptRoot\config.json`"" })
$close = $menu.Items.Add('Close widget'); $close.Add_Click({ $form.Close() })
$form.ContextMenuStrip = $menu

$area = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$form.Left = $area.Right - $form.Width - [int](20 * $k); $form.Top = $area.Top + [int](20 * $k)

$timer = New-Object Windows.Forms.Timer
$timer.Interval = 2000
$timer.Add_Tick({ $form.Invalidate() })
$timer.Start()
[void]$form.ShowDialog()

$shared.Stop = $true
[void]$job.AsyncWaitHandle.WaitOne(10000)
$mutex.ReleaseMutex()
