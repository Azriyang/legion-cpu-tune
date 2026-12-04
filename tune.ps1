<#
  一键调优入口：CPU 功率墙 + 风扇曲线

  用法（建议直接双击同名 .bat，会自动提权）：
    .\tune.ps1 -Mode apply                 # 应用 CPU（pd 预设）+ 风扇曲线
    .\tune.ps1 -Mode apply -Preset balanced
    .\tune.ps1 -Mode apply -SkipFan        # 只调 CPU
    .\tune.ps1 -Mode apply -SkipCpu        # 只调风扇
    .\tune.ps1 -Mode restore               # 两者都还原
    .\tune.ps1 -Mode status                # 只看当前状态

  说明：
  - CPU 部分调用同目录的 cpu-unlock.ps1（预设 pd / conservative / balanced / aggressive）
  - 风扇部分调用 bin\EcFanTool.exe，写入的曲线为：
      FAN1: 1900 2000 2100 2400 2700 3200 4000 4400
      FAN2: 1700 1900 2200 2300 2600 3100 4000 4400
    （原厂上限只有 3800 RPM，这里是把它抬到 4400）
  - 全部改动都在运行时内存里，重启即恢复原厂；未做任何开机自启
#>
[CmdletBinding()]
param(
    [ValidateSet('apply', 'restore', 'status')]
    [string]$Mode = 'apply',

    [ValidateSet('pd', 'conservative', 'balanced', 'aggressive')]
    [string]$Preset = 'pd',

    [ValidateSet('standard', 'max')]
    [string]$FanPreset = 'standard',

    [switch]$SkipCpu,
    [switch]$SkipFan,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

$Root     = $PSScriptRoot
$CpuTool  = Join-Path $Root 'cpu-unlock.ps1'
$FanTool  = Join-Path $Root 'bin\EcFanTool.exe'
$FanDir   = Join-Path $Root 'bin'
$FanBak   = Join-Path $FanDir 'fanbackup.json'
$LogFile  = Join-Path $Root 'tune.log'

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

function Invoke-Cpu {
    param([string]$CpuMode, [string]$CpuPreset)
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $CpuTool, '-Mode', $CpuMode, '-Force')
    if ($CpuMode -eq 'apply') { $a += @('-Preset', $CpuPreset, '-Once', '-Exact') }
    return (& powershell.exe @a 2>&1 | Out-String)
}

function Invoke-Fan {
    param([string]$FanMode, [string]$FanPresetName = 'standard')
    Push-Location $FanDir
    try { return (& $FanTool $FanMode $FanPresetName 2>&1 | Out-String) }
    finally { Pop-Location }
}


function Ensure-MaxCpuState {
    # Windows 把"处理器最大状态"设成 99% 会关掉 Boost，CPU 死卡基频（3.2GHz）。
    $guid = 'bc5038f7-23e0-4960-96da-33abaf5935ec'
    $q = powercfg /query SCHEME_CURRENT SUB_PROCESSOR $guid 2>&1 | Out-String
    if ($q -match '0x00000064') { return 'ok' }
    powercfg /setacvalueindex SCHEME_CURRENT SUB_PROCESSOR $guid 100 2>&1 | Out-Null
    powercfg /setdcvalueindex SCHEME_CURRENT SUB_PROCESSOR $guid 100 2>&1 | Out-Null
    powercfg /setactive SCHEME_CURRENT 2>&1 | Out-Null
    return 'fixed'
}
# ---------------------------------------------------------------- 入口

if (-not (Test-Admin) -and -not $Force) {
    Write-Host ''
    Write-Host '需要管理员权限（要写 SMU 和 EC）。' -ForegroundColor Red
    Write-Host '请双击同目录下的 调优-应用.bat / 调优-还原.bat / 调优-状态.bat。' -ForegroundColor Yellow
    Write-Host ''
    exit 1
}

Write-Log ("===== tune.ps1  Mode={0}  Preset={1}  FanPreset={2}  SkipCpu={3}  SkipFan={4} =====" -f `
    $Mode, $Preset, $FanPreset, $SkipCpu, $SkipFan) 'White'

switch ($Mode) {

    'apply' {
        $state = Ensure-MaxCpuState
        if ($state -eq 'fixed') { Write-Log '[系统] 处理器最大状态 99% -> 100%（解除基频锁，Boost 恢复）' 'Yellow' }
        if (-not $SkipCpu) {
            Write-Log '[CPU] 应用功率墙 ...' 'Cyan'
            $cpuOut = Invoke-Cpu -CpuMode 'apply' -CpuPreset $Preset
            Write-Host $cpuOut
            if ($cpuOut -match 'STAPM\s+持续功率\s*:\s*([\d.]+)\s*W') {
                Write-Log ("[CPU] 完成，STAPM = {0} W" -f $Matches[1]) 'Green'
            } elseif ($cpuOut -match '写入失败|读取失败|初始化失败') {
                Write-Log '[CPU] 失败，详见上面的输出' 'Red'
            } else {
                Write-Log '[CPU] 已执行，请核对上面的数值' 'Yellow'
            }
        } else { Write-Log '[CPU] 已跳过' 'DarkGray' }

        if (-not $SkipFan) {
            if (-not (Test-Path $FanTool)) {
                Write-Log ("[风扇] 找不到 $FanTool，跳过") 'Red'
            } else {
                if (-not (Test-Path $FanBak)) {
                    Write-Log '[风扇] 首次运行，先备份原始曲线 ...' 'Cyan'
                    Write-Host (Invoke-Fan -FanMode 'backup')
                }
                Write-Log '[风扇] 写入曲线 ...' 'Cyan'
                $fanOut = Invoke-Fan -FanMode 'apply' -FanPresetName $FanPreset
                Write-Host $fanOut
                if ($fanOut -match '写入成功且曲线为升序') {
                    Write-Log ("[风扇] 完成，预设 {0}（standard=4400 / max=5000）" -f $FanPreset) 'Green'
                } elseif ($fanOut -match '已回滚') {
                    Write-Log '[风扇] 写入校验失败，已自动回滚' 'Red'
                } else {
                    Write-Log '[风扇] 已执行，请核对上面的输出' 'Yellow'
                }
            }
        } else { Write-Log '[风扇] 已跳过' 'DarkGray' }
    }

    'restore' {
        Write-Log '[CPU] 还原原始功率墙 ...' 'Cyan'
        Write-Host (Invoke-Cpu -CpuMode 'restore' -CpuPreset $Preset)

        if (Test-Path $FanTool) {
            if (Test-Path $FanBak) {
                Write-Log '[风扇] 还原原始曲线 ...' 'Cyan'
                Write-Host (Invoke-Fan -FanMode 'restore')
            } else {
                Write-Log '[风扇] 没有 fanbackup.json，重启电脑即可恢复原厂曲线' 'Yellow'
            }
        }
    }

    'status' {
        Write-Log '[CPU] 当前状态 ...' 'Cyan'
        Write-Host (Invoke-Cpu -CpuMode 'probe' -CpuPreset $Preset)

        if (Test-Path $FanTool) {
            Write-Log '[风扇] 当前状态 ...' 'Cyan'
            Write-Host (Invoke-Fan -FanMode 'status')
        }
    }
}

Write-Host ''
Write-Log '===== 结束（改动均为运行时生效，重启恢复原厂）=====' 'White'
