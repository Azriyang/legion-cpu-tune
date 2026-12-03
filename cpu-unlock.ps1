<#
  Legion R9000P 2021H (5800H) CPU 功率墙调节脚本
  底层使用 ryzenadj 直接写 SMU，不走联想 WMI/EC 的模式开关。

  注意：v0.19.0 的 ryzenadj.exe 在本机写参数后会以 0xC0000005 崩溃（值仍然写入），
  已改用 v0.16.0，写入正常返回 0。

  用法（建议用同目录的 .bat 一键启动，会自动提权）：
    .\cpu-unlock.ps1 -Mode probe
    .\cpu-unlock.ps1 -Mode apply -Preset pd
    .\cpu-unlock.ps1 -Mode apply -Once
    .\cpu-unlock.ps1 -Mode restore
#>
[CmdletBinding()]
param(
    [ValidateSet('probe', 'apply', 'restore')]
    [string]$Mode = 'probe',

    [ValidateSet('pd', 'conservative', 'balanced', 'aggressive')]
    [string]$Preset = 'pd',

    # 自定义（功率 mW，电流 mA，温度 C），三项功率都给才会生效
    [int]$Stapm = 0,
    [int]$Slow = 0,
    [int]$Fast = 0,
    [int]$Tdc = 0,
    [int]$Edc = 0,
    [int]$Tctl = 0,

    [int]$IntervalMs = 1500,
    [switch]$Once,
    [switch]$Exact,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

$Root      = $PSScriptRoot
$Adj       = Join-Path $Root 'ryzenadj.exe'
$StockFile = Join-Path $Root 'stock.json'
$LogFile   = Join-Path $Root 'cpu-unlock.log'

# 目标值 = "下限"。EC 给的更高时不动它，只有更低时才往上抬。
# 层级必须 STAPM < SLOW < FAST：SLOW 是 5 秒平均，FAST 只是瞬时余量。
$Presets = @{
    conservative = @{ Stapm = 35000; Slow = 42000; Fast = 48000; Tdc = 42000; Edc = 110000; Tctl = 90 }
    pd           = @{ Stapm = 40000; Slow = 48000; Fast = 55000; Tdc = 45000; Edc = 110000; Tctl = 92 }
    balanced     = @{ Stapm = 45000; Slow = 55000; Fast = 65000; Tdc = 52000; Edc = 130000; Tctl = 95 }
    aggressive   = @{ Stapm = 54000; Slow = 62000; Fast = 76000; Tdc = 62000; Edc = 150000; Tctl = 97 }
}

function Write-Log {
    param([string]$Text, [string]$Color = 'Gray')
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text
    Write-Host $line -ForegroundColor $Color
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-PowerSource {
    $b = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $b) { return 'UNKNOWN' }
    if ($b.BatteryStatus -eq 2) { return 'AC' }
    return 'DC'
}

function Get-ChargePercent {
    $b = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($b) { return [int]$b.EstimatedChargeRemaining }
    return -1
}

function Get-Capabilities {
    $help = & $Adj --help 2>&1 | Out-String
    $ver  = ($help -split "`r?`n" | Where-Object { $_ -match 'Version:' } | Select-Object -First 1)
    $ver  = if ($ver) { ($ver -replace '.*Version:\s*', '').Trim() } else { 'unknown' }
    return @{
        Version    = $ver
        HasMaxPerf = $help -match '--max-performance'
        HasTdc     = $help -match '--vrm-current'
        HasEdc     = $help -match '--vrmmax-current'
        HasTctl    = $help -match '--tctl-temp'
    }
}

function Get-Limits {
    $out = & $Adj -i 2>&1 | Out-String
    if ($out -notmatch 'STAPM LIMIT') { throw "ryzenadj 初始化失败：`n$out" }
    $res = [ordered]@{}
    foreach ($line in ($out -split "`r?`n")) {
        if ($line -match '^\|\s*(?<n>[^|]+?)\s*\|\s*(?<v>[-+]?\d+(?:\.\d+)?)\s*\|') {
            $name = $Matches['n'].Trim()
            $val  = [double]$Matches['v']
            switch ($name) {
                'STAPM LIMIT'    { $res['Stapm'] = [int]($val * 1000) }
                'PPT LIMIT FAST' { $res['Fast']  = [int]($val * 1000) }
                'PPT LIMIT SLOW' { $res['Slow']  = [int]($val * 1000) }
                'TDC LIMIT VDD'  { $res['Tdc']   = [int]($val * 1000) }
                'EDC LIMIT VDD'  { $res['Edc']   = [int]($val * 1000) }
                'Tctl-Temp (C)'  { $res['Tctl']  = [int]$val }
                'THM LIMIT CORE' { $res['Tctl']  = [int]$val }
            }
        }
    }
    if ($res.Count -eq 0) { throw "无法解析 ryzenadj 输出：`n$out" }
    return $res
}

function Invoke-Adjust {
    param(
        [int]$Stapm, [int]$Slow, [int]$Fast,
        [int]$Tdc, [int]$Edc, [int]$Tctl,
        [switch]$OemMaxPerf,
        $Capabilities
    )
    $adjArgs = @("--stapm-limit=$Stapm", "--slow-limit=$Slow", "--fast-limit=$Fast")
    if ($Tdc  -and $Capabilities.HasTdc)  { $adjArgs += "--vrm-current=$Tdc" }
    if ($Edc  -and $Capabilities.HasEdc)  { $adjArgs += "--vrmmax-current=$Edc" }
    if ($Tctl -and $Capabilities.HasTctl) { $adjArgs += "--tctl-temp=$Tctl" }
    if ($OemMaxPerf -and $Capabilities.HasMaxPerf) { $adjArgs += '--max-performance' }
    $out = & $Adj @adjArgs 2>&1 | Out-String
    return @{ Code = $LASTEXITCODE; Out = $out }
}

function Format-Watt { param($mw) if ($mw) { '{0,5:N1} W' -f ($mw / 1000.0) } else { '  n/a' } }
function Format-Amp  { param($ma) if ($ma) { '{0,5:N1} A' -f ($ma / 1000.0) } else { '  n/a' } }

function Show-Limits {
    param($Limits)
    Write-Host ("  STAPM 持续功率 : {0}" -f (Format-Watt $Limits.Stapm)) -ForegroundColor Cyan
    Write-Host ("  PPT SLOW 平均  : {0}" -f (Format-Watt $Limits.Slow))  -ForegroundColor Cyan
    Write-Host ("  PPT FAST 瞬时  : {0}" -f (Format-Watt $Limits.Fast))  -ForegroundColor Cyan
    Write-Host ("  TDC 持续电流   : {0}" -f (Format-Amp  $Limits.Tdc))   -ForegroundColor Cyan
    Write-Host ("  EDC 峰值电流   : {0}" -f (Format-Amp  $Limits.Edc))   -ForegroundColor Cyan
    if ($Limits.Tctl) { Write-Host ("  温度墙         : {0} C" -f $Limits.Tctl) -ForegroundColor DarkGray }
}

function Test-Differs {
    param($Current, $Target)
    if ([Math]::Abs($Current.Stapm - $Target.Stapm) -gt 500) { return $true }
    if ([Math]::Abs($Current.Fast  - $Target.Fast)  -gt 500) { return $true }
    if ([Math]::Abs($Current.Slow  - $Target.Slow)  -gt 500) { return $true }
    if ($Target.Tdc -and [Math]::Abs($Current.Tdc - $Target.Tdc) -gt 500)  { return $true }
    if ($Target.Edc -and [Math]::Abs($Current.Edc - $Target.Edc) -gt 1000) { return $true }
    return $false
}

function Test-NeedRaise {
    param($Current, $Target)
    if ($Current.Stapm -lt $Target.Stapm) { return $true }
    if ($Current.Fast  -lt $Target.Fast)  { return $true }
    if ($Current.Slow  -lt $Target.Slow)  { return $true }
    if ($Target.Tdc -and $Current.Tdc -lt $Target.Tdc) { return $true }
    if ($Target.Edc -and $Current.Edc -lt $Target.Edc) { return $true }
    return $false
}

# ---------------------------------------------------------------- 入口

if (-not (Test-Admin) -and -not $Force) {
    Write-Host ''
    Write-Host '需要管理员权限：ryzenadj 要加载内核驱动才能写 SMU。' -ForegroundColor Red
    Write-Host '请双击同目录下的 1-探测当前限制.bat / 2-解锁CPU-PD100.bat，会自动弹出 UAC。' -ForegroundColor Yellow
    Write-Host ''
    exit 1
}

if (-not (Test-Path $Adj)) {
    Write-Host "找不到 ryzenadj.exe：$Adj" -ForegroundColor Red
    exit 1
}

$caps   = Get-Capabilities
$source = Get-PowerSource
$charge = Get-ChargePercent
Write-Log ("ryzenadj {0}  电源状态: {1}  电量: {2}%" -f $caps.Version, $source, $charge) 'White'

switch ($Mode) {

    'probe' {
        $limits = Get-Limits
        Write-Host ''
        Write-Host '=== 当前 CPU 功率 / 电流墙 ===' -ForegroundColor Green
        Show-Limits $limits

        if (-not (Test-Path $StockFile)) {
            $limits | ConvertTo-Json | Set-Content -Path $StockFile -Encoding UTF8
            Write-Log '已记录原始限制到 stock.json（restore 模式会用它）' 'DarkGray'
        } else {
            Write-Log 'stock.json 已存在，未覆盖' 'DarkGray'
        }
        Write-Host ''
    }

    'restore' {
        if (-not (Test-Path $StockFile)) {
            Write-Log '没有 stock.json，无法精确恢复。重启电脑即可让 EC 重置所有功率墙。' 'Yellow'
            exit 1
        }
        $stock = Get-Content $StockFile -Raw | ConvertFrom-Json
        $r = Invoke-Adjust -Stapm $stock.Stapm -Slow $stock.Slow -Fast $stock.Fast `
                           -Tdc $stock.Tdc -Edc $stock.Edc -Tctl $stock.Tctl -Capabilities $caps
        Write-Log ("恢复原始限制 STAPM={0}mW SLOW={1}mW FAST={2}mW TDC={3}mA EDC={4}mA Tctl={5}C" -f `
            $stock.Stapm, $stock.Slow, $stock.Fast, $stock.Tdc, $stock.Edc, $stock.Tctl) 'Green'
        Start-Sleep -Milliseconds 300
        Show-Limits (Get-Limits)
    }

    'apply' {
        if ($Stapm -and $Slow -and $Fast) {
            $target = @{ Stapm = $Stapm; Slow = $Slow; Fast = $Fast;
                         Tdc = $Tdc; Edc = $Edc; Tctl = $Tctl }
            $label  = 'custom'
        } else {
            $target = $Presets[$Preset]
            $label  = $Preset
        }

        if (-not (Test-Path $StockFile)) {
            (Get-Limits) | ConvertTo-Json | Set-Content -Path $StockFile -Encoding UTF8
            Write-Log '已记录原始限制到 stock.json' 'DarkGray'
        }

        Write-Host ''
        Write-Host ("=== 解锁模式: {0} (STAPM {1}W / SLOW {2}W / FAST {3}W / TDC {4}A) ===" -f `
            $label, ($target.Stapm / 1000), ($target.Slow / 1000), ($target.Fast / 1000), ($target.Tdc / 1000)) `
            -ForegroundColor Green
        Write-Log ("目标下限 STAPM={0}mW SLOW={1}mW FAST={2}mW TDC={3}mA EDC={4}mA Tctl={5}C" -f `
            $target.Stapm, $target.Slow, $target.Fast, $target.Tdc, $target.Edc, $target.Tctl) 'White'

        $lastSource = $source
        $writes     = 0

        while ($true) {
            $src = Get-PowerSource
            if ($src -ne $lastSource) {
                Write-Log ("电源状态变更为 {0}" -f $src) 'Yellow'
                $lastSource = $src
            }

            try {
                $cur = Get-Limits

                $need = if ($Exact) { Test-Differs -Current $cur -Target $target } else { Test-NeedRaise -Current $cur -Target $target }
                if ($need) {
                    $r = Invoke-Adjust -Stapm $target.Stapm -Slow $target.Slow -Fast $target.Fast `
                                       -Tdc $target.Tdc -Edc $target.Edc -Tctl $target.Tctl `
                                       -OemMaxPerf:($src -eq 'DC') -Capabilities $caps
                    if ($r.Code -eq 0) {
                        $writes++
                        if ($writes -le 5 -or ($writes % 20) -eq 0) {
                            Write-Log ("已写入功率下限（第 {0} 次） 原值 STAPM={1}mW SLOW={2}mW FAST={3}mW TDC={4}mA" -f `
                                $writes, $cur.Stapm, $cur.Slow, $cur.Fast, $cur.Tdc) 'DarkGray'
                        }
                    } else {
                        Write-Log ("写入失败 exit=0x{0:X8}: {1}" -f $r.Code, ($r.Out -replace '\s+', ' ').Trim()) 'Red'
                    }
                }
            } catch {
                Write-Log ("读取失败: {0}" -f $_.Exception.Message) 'Red'
            }

            if ($Once) { break }
            Start-Sleep -Milliseconds $IntervalMs
        }

        Write-Host ''
        Show-Limits (Get-Limits)
    }
}
