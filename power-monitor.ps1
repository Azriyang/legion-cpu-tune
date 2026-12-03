<#
  整机功耗监测
  - CPU 功耗：ryzenadj 的 PPT VALUE SLOW（SMU 实测）
  - GPU 功耗：nvidia-smi power.draw
  - 电池充/放电功率：ACPI BatteryStatus（放电时=整机功耗，最准）
  - 整机估算：CPU + GPU + 平台基线（屏幕/主板/内存/硬盘/风扇）

  用法：
    .\power-monitor.ps1                    # 每 2 秒采样，Ctrl+C 结束
    .\power-monitor.ps1 -Seconds 60        # 采 60 秒自动结束
    .\power-monitor.ps1 -AdapterWatts 100  # 你的 PD 适配器功率（用于余量计算）
#>
[CmdletBinding()]
param(
    [int]$Seconds = 0,
    [int]$IntervalSec = 2,
    [int]$AdapterWatts = 100,
    [int]$PlatformWatt = 18,
    [switch]$Force
)

$ErrorActionPreference = 'Continue'

$Root    = $PSScriptRoot
$Adj     = Join-Path $Root 'ryzenadj.exe'
$Smi     = 'C:\Windows\System32\nvidia-smi.exe'
$LogFile = Join-Path $Root 'power.log'

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Admin) -and -not $Force) {
    Write-Host ''
    Write-Host '需要管理员权限（读取 SMU 功耗）。请双击 功耗监测.bat。' -ForegroundColor Red
    Write-Host ''
    exit 1
}

function Get-CpuPower {
    $o = & $Adj -i 2>&1 | Out-String
    $slow = $null; $fast = $null
    foreach ($ln in ($o -split "`r?`n")) {
        if ($ln -match '^\|\s*(?<n>[^|]+?)\s*\|\s*(?<v>[-+]?\d+(?:\.\d+)?)\s*\|') {
            $k = $Matches['n'].Trim(); $v = [double]$Matches['v']
            if ($k -eq 'PPT VALUE SLOW') { $slow = $v }
            if ($k -eq 'PPT VALUE FAST') { $fast = $v }
        }
    }
    return @{ Slow = $slow; Fast = $fast }
}

function Get-GpuPower {
    if (-not (Test-Path $Smi)) { return $null }
    $o = & $Smi --query-gpu=power.draw --format=csv,noheader,nounits 2>&1 | Out-String
    $m = [regex]::Match($o, '^\s*([0-9]+(?:\.[0-9]+)?)\s*$', 'Multiline')
    if ($m.Success) { return [double]$m.Groups[1].Value }
    return $null
}

function Get-Battery {
    $b = Get-CimInstance -Namespace root\WMI -ClassName BatteryStatus -ErrorAction SilentlyContinue |
         Select-Object -First 1
    if (-not $b) { return $null }
    $full = Get-CimInstance -Namespace root\WMI -ClassName BatteryFullChargedCapacity -ErrorAction SilentlyContinue |
            Select-Object -First 1
    $pct = -1
    if ($full -and $full.FullChargedCapacity -gt 0) {
        $pct = [Math]::Round(100.0 * $b.RemainingCapacity / $full.FullChargedCapacity, 0)
    }
    $volt = [double]$b.Voltage      # mV
    $charge = [double]$b.ChargeRate
    $discharge = [double]$b.DischargeRate

    # ACPI 的速率单位可能是 mW 也可能是 mA，用数值量级判断
    $unitIsMw = $true
    $raw = [Math]::Max($charge, $discharge)
    if ($raw -gt 0 -and $raw -lt 20000) {
        # 数值较小，大概是 mA（笔记本放电典型 1000-6000 mA）
        $unitIsMw = $false
    }
    if ($unitIsMw) {
        $cW = $charge / 1000.0
        $dW = $discharge / 1000.0
    } else {
        $cW = $charge * $volt / 1e6
        $dW = $discharge * $volt / 1e6
    }

    return @{
        Online    = [bool]$b.PowerOnline
        Charging  = [bool]$b.Charging
        Power     = [Math]::Round([Math]::Max($cW, $dW), 1)
        IsDischarge = [bool]$b.Discharging
        Percent   = $pct
        Unit      = if ($unitIsMw) { 'mW' } else { 'mA' }
        Voltage   = $volt / 1000.0
    }
}

Write-Host ''
Write-Host '==================== 整机功耗监测 ====================' -ForegroundColor Cyan
Write-Host ("  PD 适配器上限: {0}W    平台基线估计: {1}W" -f $AdapterWatts, $PlatformWatt) -ForegroundColor DarkGray
Write-Host '  说明: 电池放电时"实测"列就是真实整机功耗；充电时用 适配器-充电功率 反推。' -ForegroundColor DarkGray
Write-Host ''
Write-Host '  时间   CPU     GPU    电池     整机估算   距适配器上限' -ForegroundColor Gray

$logLines = @()
$logLines += "=== power monitor $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  adapter=${AdapterWatts}W ==="
$peakCpu = 0.0; $peakGpu = 0.0; $peakTotal = 0.0; $peakMeasured = 0.0
$effPlatform = [double]$PlatformWatt
$calSum = 0.0; $calCount = 0; $measured_sample = $null
$start = Get-Date

while ($true) {
    if ($Seconds -gt 0 -and ((Get-Date) - $start).TotalSeconds -ge $Seconds) { break }

    $cpu = Get-CpuPower
    $gpu = Get-GpuPower
    $bat = Get-Battery

    $cpuW = if ($null -ne $cpu.Slow) { $cpu.Slow } else { 0.0 }
    $gpuW = if ($null -ne $gpu) { $gpu } else { 0.0 }

    # 平台基线自校准：只要拿到过实测整机功耗，就用 实测-CPU-GPU 反推基线
    if ($null -ne $measured_sample -and $measured_sample -gt 0) {
        $delta = $measured_sample - $cpuW - $gpuW
        if ($delta -gt 5 -and $delta -lt 45) {
            $calCount++
            $calSum += $delta
            if ($calCount -gt 20) { $calSum = $calSum * 20 / $calCount; $calCount = 20 }
            if ($calCount -ge 3) { $effPlatform = [Math]::Round($calSum / $calCount, 1) }
        }
    }
    $estimate = $cpuW + $gpuW + $effPlatform
    $measured = $null
    $batTxt = 'n/a'
    if ($null -ne $bat) {
        if ($bat.IsDischarge -and $bat.Power -gt 0) {
            $measured = $bat.Power
            $batTxt = ("放电 {0:N1}W {1:N0}%" -f $bat.Power, $bat.Percent)
        } elseif ($bat.Charging -and $bat.Power -gt 0) {
            $measured = $AdapterWatts - $bat.Power
            $batTxt = ("充电 {0:N1}W {1:N0}%" -f $bat.Power, $bat.Percent)
        } else {
            $batTxt = ("待机 {0:N0}%" -f $bat.Percent)
        }
    }

    $measured_sample = $measured
    $totalTxt = if ($null -ne $measured) { ("{0:N1}W (实测)" -f $measured) } else { ("{0:N1}W (估算)" -f $estimate) }
    $headTxt = if ($null -ne $measured) { ("{0:N1}W" -f ($AdapterWatts - $measured)) } else { ("~{0:N1}W" -f ($AdapterWatts - $estimate)) }

    $elapsed = [int]((Get-Date) - $start).TotalSeconds
    $line = '  {0,4}s {1,5:N1}W {2,5:N1}W  {3,-16} {4,-13} {5,8}' -f `
            $elapsed, $cpuW, $gpuW, $batTxt, $totalTxt, $headTxt

    if ($null -ne $measured -and $measured -gt ($AdapterWatts * 0.9)) {
        Write-Host $line -ForegroundColor Red
    } elseif ($cpuW -ge 35) {
        Write-Host $line -ForegroundColor Yellow
    } else {
        Write-Host $line -ForegroundColor Gray
    }

    if ($cpuW -gt $peakCpu) { $peakCpu = $cpuW }
    if ($gpuW -gt $peakGpu) { $peakGpu = $gpuW }
    if ($estimate -gt $peakTotal) { $peakTotal = $estimate }
    if ($null -ne $measured -and $measured -gt $peakMeasured) { $peakMeasured = $measured }
    $logLines += $line

    if ($Seconds -gt 0 -and ((Get-Date) - $start).TotalSeconds -ge $Seconds) { break }
    Start-Sleep -Seconds $IntervalSec
}

Write-Host ''
Write-Host '==================== 峰值 ====================' -ForegroundColor Cyan
Write-Host ("  CPU 峰值功耗 : {0:N1} W" -f $peakCpu)
Write-Host ("  GPU 峰值功耗 : {0:N1} W" -f $peakGpu)
Write-Host ("  整机估算峰值 : {0:N1} W  (CPU + GPU + {1}W 基线)" -f $peakTotal, $effPlatform)
if ($peakMeasured -gt 0) {
    Write-Host ("  整机实测峰值 : {0:N1} W" -f $peakMeasured) -ForegroundColor Green
} else {
    Write-Host  '  整机实测峰值 : 未采到（电池既没充电也没放电时无法反推）' -ForegroundColor DarkGray
}
Write-Host ''

$logLines += ("peak cpu={0:N1}W gpu={1:N1}W estimate={2:N1}W measured={3:N1}W" -f $peakCpu, $peakGpu, $peakTotal, $peakMeasured)
Add-Content -Path $LogFile -Value ($logLines -join "`r`n") -Encoding UTF8
Write-Host ("  记录: {0}" -f $LogFile) -ForegroundColor DarkGray
Write-Host ''
