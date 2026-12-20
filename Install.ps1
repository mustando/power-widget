# Installs or updates Power Widget for the current user. Needs no administrator rights.
$ErrorActionPreference = 'Stop'
$dest = "$env:USERPROFILE\Power Widget"
$startup = [Environment]::GetFolderPath('Startup')

if (Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*\PowerWidget.ps1*' }) {
    Write-Host 'Power Widget is running. Right-click it, choose "Close widget", then run this again.'
    exit 1
}

New-Item -ItemType Directory -Force $dest | Out-Null
foreach ($f in 'PowerWidget.ps1', 'Dashboard.html') {
    Copy-Item "$PSScriptRoot\$f" $dest -Force
    Unblock-File "$dest\$f"
}

# An update keeps the settings already on this PC
if (-not (Test-Path "$dest\config.json")) {
    $config = Get-Content "$PSScriptRoot\config.json" -Raw | ConvertFrom-Json
    $w = $config.watts
    if (-not (Get-CimInstance Win32_Battery)) {
        # Desktop PC: bigger processor, fans and board
        $w.restOfLaptop = 25; $w.cpuIdle = 10; $w.cpuMax = 65
    }
    $smi = "$env:windir\System32\nvidia-smi.exe", "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe" |
        Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($smi) {
        $limit = 0.0
        $text = & $smi --query-gpu=power.limit --format=csv,noheader,nounits | Select-Object -First 1
        $style = [Globalization.NumberStyles]::Float
        if ([double]::TryParse($text, $style, [Globalization.CultureInfo]::InvariantCulture, [ref]$limit) -and $limit -gt 0) {
            $w.nvidiaMax = $limit
            $w.nvidiaActive = [Math]::Max(3, [Math]::Round($limit * 0.1))
        }
    }
    [IO.File]::WriteAllText("$dest\config.json", ($config | ConvertTo-Json -Depth 5))
}

$shell = New-Object -ComObject WScript.Shell
foreach ($path in "$dest\Start Power Widget.lnk", "$startup\Power Widget.lnk") {
    $s = $shell.CreateShortcut($path)
    $s.TargetPath = "$env:windir\System32\conhost.exe"
    $s.Arguments = "powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$dest\PowerWidget.ps1`""
    $s.WorkingDirectory = $dest
    $s.WindowStyle = 7
    $s.IconLocation = "$env:windir\System32\powercpl.dll,0"
    $s.Save()
}
Start-Process "$dest\Start Power Widget.lnk"
Write-Host "Installed in $dest. The widget appears at the top right of the desktop within a minute, and starts at every sign-in."
