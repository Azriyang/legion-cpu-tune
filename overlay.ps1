<#
  CPU 环形悬浮窗：圆圈占比 = 负载，中间显示 频率 / 温度 / 转速
  - 半透明、无边框、置顶、可拖动
  - 右上角 ✕ 关闭，或按 Esc
  - 位置自动记忆（overlay.pos）
  - 需要管理员权限（读 SMU 温度 / EC 转速）
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue

$apiDef = @'
[DllImport("user32.dll")] public static extern int GetSystemMetrics(int nIndex);
[DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
[DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
'@
Add-Type -Namespace W32 -Name Api -MemberDefinition $apiDef

$Root    = $PSScriptRoot
$Adj     = Join-Path $Root 'ryzenadj.exe'
$Fan     = Join-Path $Root 'bin\EcFanTool.exe'
$FanDir  = Join-Path $Root 'bin'
$PosFile = Join-Path $Root 'overlay.pos'
$LogFile = Join-Path $Root 'overlay.log'

function Log([string]$m) {
    try { Add-Content -Path $LogFile -Value ((Get-Date -Format 'HH:mm:ss') + '  ' + $m) -Encoding UTF8 } catch { }
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Admin)) {
    [System.Windows.MessageBox]::Show('需要管理员权限才能读取温度和风扇转速。请双击 悬浮窗.bat。', 'CPU 悬浮窗') | Out-Null
    exit 1
}

Log "start pid=$PID"

function Get-CpuStat {
    $p = Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -ErrorAction SilentlyContinue |
         Where-Object { $_.Name -eq '_Total' } | Select-Object -First 1
    if ($p) {
        return @{
            Load = [int]$p.PercentProcessorTime
            Mhz  = [int]($p.PercentProcessorPerformance * 3200 / 100)
        }
    }
    return @{ Load = 0; Mhz = 0 }
}

function Get-CpuTemp {
    if (-not (Test-Path $Adj)) { return $null }
    $o = & $Adj -i 2>&1 | Out-String
    $m = [regex]::Match($o, 'THM VALUE CORE\s*\|\s*([\d.]+)')
    if ($m.Success) { return [double]$m.Groups[1].Value }
    return $null
}

function Get-FanRpm {
    if (-not (Test-Path $Fan)) { return $null }
    Push-Location $FanDir
    try { $o = & $Fan status 2>&1 | Out-String } finally { Pop-Location }
    $m = [regex]::Match($o, '实时转速:\s*FAN1=(\d+)\s*RPM\s*FAN2=(\d+)')
    if ($m.Success) { return [int]([Math]::Max([int]$m.Groups[1].Value, [int]$m.Groups[2].Value)) }
    return $null
}

$size = 100
$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="False" ResizeMode="NoResize"
        Width="$size" Height="$size" FontFamily="Microsoft YaHei UI, Segoe UI">
  <Grid>
    <Canvas>
      <!-- 底色圆盘 -->
      <Ellipse Canvas.Left="4" Canvas.Top="4" Width="92" Height="92" Fill="#B3131519"/>

      <!-- 轨道 -->
      <Ellipse Canvas.Left="9" Canvas.Top="9" Width="82" Height="82"
               Stroke="#26FFFFFF" StrokeThickness="5"/>

      <!-- 负载弧 -->
      <Path x:Name="LoadRing" Stroke="#7BD88F" StrokeThickness="5"
            StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>

      <!-- 中间文字 -->
      <StackPanel Canvas.Left="4" Canvas.Top="4" Width="92" Height="92" VerticalAlignment="Center">
        <TextBlock x:Name="FreqText" Text="--" FontSize="12" FontWeight="SemiBold"
                   Foreground="#F2F5F8" HorizontalAlignment="Center" Margin="0,30,0,0"/>
        <TextBlock x:Name="TempText" Text="--" FontSize="10" FontWeight="SemiBold"
                   Foreground="#7BD88F" HorizontalAlignment="Center" Margin="0,3,0,0"/>
        <TextBlock x:Name="FanText" Text="--" FontSize="9"
                   Foreground="#9AA4B2" HorizontalAlignment="Center" Margin="0,3,0,0"/>
      </StackPanel>

      <!-- 关闭 -->
      <TextBlock x:Name="CloseBtn" Text="✕" FontSize="8" Foreground="#4A525E"
                 Canvas.Left="82" Canvas.Top="4" Cursor="Hand"/>
    </Canvas>
  </Grid>
</Window>
"@

$reader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
$win = [Windows.Markup.XamlReader]::Load($reader)

$freqText  = $win.FindName('FreqText')
$tempText  = $win.FindName('TempText')
$fanText   = $win.FindName('FanText')
$loadRing  = $win.FindName('LoadRing')
$closeBtn  = $win.FindName('CloseBtn')

$cNormal  = [Windows.Media.BrushConverter]::new().ConvertFromString('#7BD88F')
$cAmber   = [Windows.Media.BrushConverter]::new().ConvertFromString('#FFC857')
$cRed     = [Windows.Media.BrushConverter]::new().ConvertFromString('#FF6B6B')
$cGrey    = [Windows.Media.BrushConverter]::new().ConvertFromString('#8A93A3')

$inv = [System.Globalization.CultureInfo]::InvariantCulture
$cx = 50.0; $cy = 50.0; $r = 41.0

function Set-LoadRing([double]$pct) {
    $pct = [Math]::Max(0.0, [Math]::Min(1.0, $pct))
    if ($pct -le 0.002) { $loadRing.Data = $null; return }

    if ($pct -ge 0.998) {
        $geo = New-Object Windows.Media.EllipseGeometry
        $geo.Center = New-Object Windows.Point($cx, $cy)
        $geo.RadiusX = $r
        $geo.RadiusY = $r
        $loadRing.Data = $geo
        return
    }

    $a0 = -90.0
    $a1 = -90.0 + 360.0 * $pct
    $r0 = $a0 * [Math]::PI / 180.0
    $r1 = $a1 * [Math]::PI / 180.0
    $x1 = $cx + $r * [Math]::Cos($r0); $y1 = $cy + $r * [Math]::Sin($r0)
    $x2 = $cx + $r * [Math]::Cos($r1); $y2 = $cy + $r * [Math]::Sin($r1)
    $large = if ($pct -gt 0.5) { 1 } else { 0 }
    $d = [string]::Format($inv, 'M {0:F2},{1:F2} A {2:F2},{2:F2} 0 {3} 1 {4:F2},{5:F2}', $x1, $y1, $r, $large, $x2, $y2)
    $loadRing.Data = [Windows.Media.Geometry]::Parse($d)
}

function Update-Overlay {
    $stat = Get-CpuStat
    Set-LoadRing ($stat.Load / 100.0)

    if ($stat.Load -ge 85)      { $loadRing.Stroke = $cRed }
    elseif ($stat.Load -ge 55)  { $loadRing.Stroke = $cAmber }
    else                        { $loadRing.Stroke = $cNormal }

    $freqText.Text = ('{0:N2} GHz' -f ($stat.Mhz / 1000.0))

    $temp = Get-CpuTemp
    if ($null -ne $temp) {
        $tempText.Text = ('{0:N0}°C' -f $temp)
        if ($temp -ge 90)     { $tempText.Foreground = $cRed }
        elseif ($temp -ge 80) { $tempText.Foreground = $cAmber }
        else                  { $tempText.Foreground = $cNormal }
    } else { $tempText.Text = '--' ; $tempText.Foreground = $cGrey }

    $rpm = Get-FanRpm
    if ($null -ne $rpm) {
        $fanText.Text = ('{0} RPM' -f $rpm)
        $fanText.Foreground = if ($rpm -ge 4500) { $cAmber } else { $cGrey }
    } else { $fanText.Text = '--' }
}

# 位置
$script:placed = $false
$script:savedLeft = 0
$script:savedTop = 0
if (Test-Path $PosFile) {
    try {
        $parts = ((Get-Content $PosFile -Raw) -split ',')
        if ($parts.Count -eq 2) {
            $script:savedLeft = [double]$parts[0]
            $script:savedTop  = [double]$parts[1]
            $script:placed = $true
        }
    } catch { }
}

function Position-Overlay {
    $hwnd = [System.Windows.Interop.WindowInteropHelper]::new($win).Handle
    $rc = New-Object W32.Api+RECT
    [void][W32.Api]::GetWindowRect($hwnd, [ref]$rc)
    $wpx = $rc.Right - $rc.Left
    $hpx = $rc.Bottom - $rc.Top
    $sw = [W32.Api]::GetSystemMetrics(0)
    $sh = [W32.Api]::GetSystemMetrics(1)

    if ($script:placed) { $x = [int]$script:savedLeft; $y = [int]$script:savedTop }
    else { $x = $sw - $wpx - 40; $y = 96 }

    if ($x -lt 8) { $x = 8 }
    if ($y -lt 8) { $y = 8 }
    if (($x + $wpx) -gt ($sw - 8)) { $x = $sw - $wpx - 8 }
    if (($y + $hpx) -gt ($sh - 8)) { $y = $sh - $hpx - 8 }

    [void][W32.Api]::SetWindowPos($hwnd, [IntPtr]::Zero, $x, $y, 0, 0, 0x0001 -bor 0x0004 -bor 0x0010)
    Log ("positioned px screen={0}x{1} win={2}x{3} pos={4},{5}" -f $sw, $sh, $wpx, $hpx, $x, $y)
}

$win.Add_Loaded({ Update-Overlay })
$win.Add_ContentRendered({ Position-Overlay })

$win.Add_MouseLeftButtonDown({ try { $win.DragMove() } catch { } })
$closeBtn.Add_MouseLeftButtonUp({ $win.Close() })
$win.Add_KeyDown({ if ($_.Key -eq 'Escape') { $win.Close() } })

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(2)
$timer.Add_Tick({ Update-Overlay })
$timer.Start()

$win.Add_Closed({
    $timer.Stop()
    try {
        $h = [System.Windows.Interop.WindowInteropHelper]::new($win).Handle
        $r2 = New-Object W32.Api+RECT
        [void][W32.Api]::GetWindowRect($h, [ref]$r2)
        Set-Content -Path $PosFile -Value ("{0},{1}" -f $r2.Left, $r2.Top) -Encoding ASCII
    } catch { }
    Log 'closed'
})

[void]$win.ShowDialog()
