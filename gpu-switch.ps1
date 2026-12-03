<#
  独立显卡开关（NVIDIA dGPU 的 PnP 禁用/启用）

  原理：Windows 层面禁用 dGPU 的 PCIe 设备，使其进入 D3cold，停止供电。
  前提：必须在"混合模式"下（内屏由核显驱动），否则禁用会黑屏——脚本会先检查。

  用法：
    .\gpu-switch.ps1 -Action off      # 关闭独显
    .\gpu-switch.ps1 -Action on       # 恢复独显
    .\gpu-switch.ps1 -Action status   # 查看当前状态
#>
[CmdletBinding()]
param(
    [ValidateSet('off', 'on', 'status')]
    [string]$Action = 'status',
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$LogFile = Join-Path $PSScriptRoot 'gpu.log'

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

if (-not (Test-Admin) -and -not $Force) {
    Write-Host ''
    Write-Host '需要管理员权限才能禁用/启用 PCIe 设备。请双击 关闭独显.bat / 恢复独显.bat。' -ForegroundColor Red
    Write-Host ''
    exit 1
}

function Get-DGpu { Get-PnpDevice -Class Display -ErrorAction SilentlyContinue |
                    Where-Object { $_.InstanceId -like 'PCI\VEN_10DE*' } | Select-Object -First 1 }
function Get-IGpu { Get-PnpDevice -Class Display -ErrorAction SilentlyContinue |
                    Where-Object { $_.InstanceId -like 'PCI\VEN_1002*' } | Select-Object -First 1 }
function Get-IGpuRes {
    $v = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue |
         Where-Object { $_.Name -like '*Radeon*' } | Select-Object -First 1
    if ($v) { return [int]$v.CurrentHorizontalResolution }
    return 0
}
function Get-DGpuWatt {
    $smi = 'C:\Windows\System32\nvidia-smi.exe'
    if (-not (Test-Path $smi)) { return $null }
    $o = & $smi --query-gpu=power.draw --format=csv,noheader,nounits 2>&1 | Out-String
    if ($o -match '^\s*([0-9]+(?:\.[0-9]+)?)\s*$') { return [double]$Matches[1] }
    return $null
}

$d = Get-DGpu
$i = Get-IGpu

if (-not $d) {
    Write-Log '没有找到 NVIDIA 独显（可能已被禁用或本机无独显）' 'Yellow'
    exit 1
}

switch ($Action) {

    'status' {
        Write-Log ("独显: {0}  状态={1}" -f $d.FriendlyName, $d.Status) 'Cyan'
        if ($i) { Write-Log ("核显: {0}  状态={1}" -f $i.FriendlyName, $i.Status) 'Cyan' }
        $res = Get-IGpuRes
        Write-Log ("内屏分辨率（核显驱动）: {0}" -f $(if ($res -gt 0) { "$res px" } else { '未驱动 —— 注意！' })) `
            $(if ($res -gt 0) { 'Green' } else { 'Red' })
        $w = Get-DGpuWatt
        if ($null -ne $w) { Write-Log ("独显当前功耗: {0:N1} W" -f $w) 'DarkGray' }
        else { Write-Log '独显当前功耗: 读不到（已禁用）' 'DarkGray' }
    }

    'off' {
        if ($d.Status -ne 'OK') {
            Write-Log '独显已经是禁用状态，无需操作' 'Yellow'
            break
        }

        # 安全前提：内屏必须由核显驱动，否则禁用后会黑屏
        $res = Get-IGpuRes
        if ($res -le 0) {
            Write-Log '中止：内屏当前不是由核显驱动（可能处于"独显直连"模式）。' 'Red'
            Write-Log '请先开机进 BIOS 或联想电脑管家切到"混合模式"，再来关闭独显。' 'Red'
            exit 2
        }

        Write-Log ("核显正在驱动内屏（{0} px），可以安全禁用独显" -f $res) 'Green'
        Write-Log '注意：外接 HDMI/DP 会失效；CUDA / NVENC（显卡编码）不可用；游戏性能大幅下降。' 'Yellow'

        Write-Log '正在禁用独显 ...' 'Cyan'
        Disable-PnpDevice -InstanceId $d.InstanceId -Confirm:$false -ErrorAction Stop
        Start-Sleep -Seconds 3

        $resAfter = Get-IGpuRes
        $dAfter = Get-DGpu
        if ($resAfter -le 0) {
            Write-Log '!! 禁用后内屏失联，立即自动回滚 ...' 'Red'
            Enable-PnpDevice -InstanceId $d.InstanceId -Confirm:$false -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 3
            Write-Log '已回滚，请检查显示是否正常' 'Yellow'
            exit 3
        }

        Write-Log ("已禁用。独显状态={0}，内屏仍正常（{1} px）" -f $dAfter.Status, $resAfter) 'Green'
        $w = Get-DGpuWatt
        if ($null -ne $w) { Write-Log ("独显功耗读数: {0:N1} W（可能仍在下降中）" -f $w) 'DarkGray' }
        else { Write-Log '独显已不再上报功耗（已断电）' 'Green' }
    }

    'on' {
        if ($d.Status -eq 'OK') {
            Write-Log '独显已经是启用状态' 'Yellow'
            break
        }
        Write-Log '正在启用独显 ...' 'Cyan'
        Enable-PnpDevice -InstanceId $d.InstanceId -Confirm:$false -ErrorAction Stop
        Start-Sleep -Seconds 4
        $dAfter = Get-DGpu
        Write-Log ("已启用。状态={0}" -f $dAfter.Status) 'Green'
        $w = Get-DGpuWatt
        if ($null -ne $w) { Write-Log ("独显功耗读数: {0:N1} W" -f $w) 'DarkGray' }
        else { Write-Log '暂时读不到功耗，稍等或重启后再看' 'Yellow' }
    }
}

Write-Host ''
