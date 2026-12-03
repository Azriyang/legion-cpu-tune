<#
  CPU 满载测试：压测的同时实时显示功耗 / 温度 / 风扇转速
  用途：验证 调优-应用.bat 是否真的生效

  用法：
    .\stress-test.ps1                 # 默认 60 秒，16 线程
    .\stress-test.ps1 -Seconds 120
    .\stress-test.ps1 -Threads 8
#>
[CmdletBinding()]
param(
    [int]$Seconds = 60,
    [int]$Threads = 16,
    [switch]$Force
)

$ErrorActionPreference = 'Continue'

$Root    = $PSScriptRoot
$Adj     = Join-Path $Root 'ryzenadj.exe'
$Fan     = Join-Path $Root 'bin\EcFanTool.exe'
$FanDir  = Join-Path $Root 'bin'
$LoadPs1 = Join-Path $Root 'bin\load.ps1'
$LogFile = Join-Path $Root 'stress.log'

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Admin) -and -not $Force) {
    Write-Host ''
    Write-Host '需要管理员权限（要读 SMU 功耗和 EC 转速）。' -ForegroundColor Red
    Write-Host '请双击同目录下的 测试-满载.bat。' -ForegroundColor Yellow
    Write-Host ''
    exit 1
}

function Get-CpuMetrics {
    $o = & $Adj -i 2>&1 | Out-String
    $res = @{ StapmVal = $null; SlowVal = $null; FastVal = $null; Temp = $null
              StapmLimit = $null; SlowLimit = $null; FastLimit = $null }
    foreach ($ln in ($o -split "`r?`n")) {
        if ($ln -match '^\|\s*(?<n>[^|]+?)\s*\|\s*(?<v>[-+]?\d+(?:\.\d+)?)\s*\|') {
            $k = $Matches['n'].Trim()
            $v = [double]$Matches['v']
            switch ($k) {
                'STAPM VALUE'    { $res.StapmVal   = $v }
                'PPT VALUE SLOW' { $res.SlowVal    = $v }
                'PPT VALUE FAST' { $res.FastVal    = $v }
                'THM VALUE CORE' { $res.Temp       = $v }
                'STAPM LIMIT'    { $res.StapmLimit = $v }
                'PPT LIMIT SLOW' { $res.SlowLimit  = $v }
                'PPT LIMIT FAST' { $res.FastLimit  = $v }
            }
        }
    }
    return $res
}

function Get-FanRpm {
    if (-not (Test-Path $Fan)) { return @{ F1 = $null; F2 = $null } }
    Push-Location $FanDir
    try { $o = & $Fan status 2>&1 | Out-String } finally { Pop-Location }
    $mm = [regex]::Match($o, '实时转速:\s*FAN1=(\d+)\s*RPM\s*FAN2=(\d+)')
    if ($mm.Success) { return @{ F1 = [int]$mm.Groups[1].Value; F2 = [int]$mm.Groups[2].Value } }
    return @{ F1 = $null; F2 = $null }
}

# ---------------------------------------------------------------- 开始

Write-Host ''
Write-Host '==================== 当前限制 ====================' -ForegroundColor Cyan
$m = Get-CpuMetrics
if ($null -ne $m.StapmLimit) {
    Write-Host ("  CPU : STAPM {0:N0}W   SLOW {1:N0}W   FAST {2:N0}W" -f $m.StapmLimit, $m.SlowLimit, $m.FastLimit) -ForegroundColor Cyan
} else {
    Write-Host '  CPU : 读不到（ryzenadj 未初始化，可能没提权）' -ForegroundColor Red
}
$f0 = Get-FanRpm
if ($null -ne $f0.F1) {
    Write-Host ("  风扇: 当前 {0} / {1} RPM" -f $f0.F1, $f0.F2) -ForegroundColor Cyan
}

Write-Host ''
Write-Host ("==================== 压测 {0} 秒 / {1} 线程 ====================" -f $Seconds, $Threads) -ForegroundColor Yellow
Write-Host '  时间   温度     SLOW/FAST 功耗     转速 1 / 2' -ForegroundColor DarkGray

$logLines = @()
$logLines += "=== stress $Seconds s, $Threads threads, $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ==="
$peakTemp = 0.0
$peakRpm = 0
$peakSlow = 0.0
$hitCount = 0
$sampleCount = 0

$burner = $null
try {
    $burner = Start-Process -FilePath 'powershell.exe' `
        -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $LoadPs1, `
                      '-Seconds', ([string]($Seconds + 10)), '-Threads', ([string]$Threads) `
        -PassThru -WindowStyle Hidden
} catch {
    Write-Host ('无法启动负载进程: ' + $_.Exception.Message) -ForegroundColor Red
    exit 1
}

$start = Get-Date
while ((((Get-Date) - $start).TotalSeconds) -lt $Seconds) {
    Start-Sleep -Seconds 2
    $c = Get-CpuMetrics
    $f = Get-FanRpm

    $t    = if ($null -ne $c.Temp)      { [double]$c.Temp }    else { 0.0 }
    $slow = if ($null -ne $c.SlowVal)   { [double]$c.SlowVal } else { 0.0 }
    $fast = if ($null -ne $c.FastVal)   { [double]$c.FastVal } else { 0.0 }
    $rpm  = if ($null -ne $f.F1)        { [Math]::Max($f.F1, $f.F2) } else { 0 }

    if ($t -gt $peakTemp)   { $peakTemp = $t }
    if ($rpm -gt $peakRpm)  { $peakRpm = $rpm }
    if ($slow -gt $peakSlow){ $peakSlow = $slow }
    $sampleCount++
    if (($null -ne $c.SlowLimit) -and ($slow -ge ($c.SlowLimit * 0.97))) { $hitCount++ }

    $elapsed = [int]((Get-Date) - $start).TotalSeconds
    $line = '  {0,3}s  {1,5:N1}C   {2,5:N1}W / {3,5:N1}W   {4,4} / {5,4}' -f `
            $elapsed, $t, $slow, $fast, $f.F1, $f.F2

    if ($t -ge 90)        { Write-Host $line -ForegroundColor Red }
    elseif ($rpm -ge 4000){ Write-Host $line -ForegroundColor Green }
    else                  { Write-Host $line -ForegroundColor Gray }

    $logLines += $line
}

if ($burner) {
    Stop-Process -Id $burner.Id -Force -ErrorAction SilentlyContinue
    Get-Process -Id $burner.Id -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host '==================== 结果 ====================' -ForegroundColor Cyan
Write-Host ("  峰值温度      : {0:N1} C" -f $peakTemp)
Write-Host ("  峰值转速      : {0} RPM" -f $peakRpm)
Write-Host ("  峰值 SLOW 功耗: {0:N1} W" -f $peakSlow)
if ($sampleCount -gt 0) {
    Write-Host ("  顶到 SLOW 上限: {0}/{1} 个样本" -f $hitCount, $sampleCount)
}

if ($null -ne $m.SlowLimit) {
    Write-Host ''
    Write-Host '  判断标准：' -ForegroundColor Yellow
    Write-Host ("    CPU  → SLOW 功耗应接近 {0:N0}W；若一直只有 40W 左右，说明功率墙没生效" -f $m.SlowLimit)
    Write-Host  '    风扇 → 转速应能上到 4000 以上；若封顶 3800，说明风扇曲线没生效'
}
Write-Host ''

$logLines += ("peak temp={0:N1}C peak rpm={1} peak slow={2:N1}W hits={3}/{4}" -f $peakTemp, $peakRpm, $peakSlow, $hitCount, $sampleCount)
Add-Content -Path $LogFile -Value ($logLines -join "`r`n") -Encoding UTF8
Write-Host ("  详细记录: {0}" -f $LogFile) -ForegroundColor DarkGray
Write-Host ''
