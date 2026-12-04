# 拯救者 R9000P 2021H — 便携电源下的 CPU 性能释放

> 解决一个具体问题：**不插原厂 300W 砖头、改用 100W PD 便携电源或电池时，CPU 性能被固件锁死。**
> 这个项目绕过那套锁，把 CPU 功率墙和风扇上限真正抬起来，并且随时可还原。

---

## 问题是什么

联想把性能档位锁在 EC/固件层。当 EC 判定电源是"小电源"（PD 供电或电池）时，会同时做三件事：

| 项目 | 插 300W 原厂 | 插 100W PD |
| --- | --- | --- |
| 狂暴模式 | 可用 | **灰掉，不可用** |
| STAPM 持续功率 | 45W+ | **35W** |
| PPT FAST 瞬时 | 80W 级 | **40W** |
| TDC 持续电流 | 60A 级 | **33A**（约 36W，成为隐形瓶颈） |
| 风扇上限 | 4400 RPM | **3800 RPM，且升速迟缓** |

官方没有提供任何开关能改这些值，LLT、电脑管家、Legion Zone 都只是把请求转发给 EC，EC 拒绝就是拒绝。

## 这个项目做了什么

两条独立的路径，都绕开了联想的档位开关：

1. **CPU 功率墙 —— `ryzenadj` 直写 AMD SMU 的 STAPM / PPT / TDC / EDC / Tctl**，不经过 EC 的模式判断，所以"狂暴模式"灰着也能改。
2. **风扇曲线 —— 直写 EC 的风扇表**（ITE 端口 `0x4E/0x4F`，表起始 `0xC551`/`0xC541`）。原厂曲线在 90°C 时只给 3800 RPM，且上方再无数据点；改写后 81°C 给 4000、90°C 给 4400。

配套做了两个模式、一键切换、精确还原。

## 实测数据

**日常模式（40W + 风扇 4400）**，16 线程满载：

| 项目 | 原厂 PD 供电 | 日常模式 |
| --- | --- | --- |
| STAPM | 35W | 40W |
| PPT FAST | 40W | 55W |
| 峰值转速 | 3800 RPM | **4436 RPM** |
| 满载温度 | 89–92°C | 82–89°C |

**重载模式（45W + 风扇 5000+）**，16 线程 45 秒：

| 时间 | 温度 | SLOW 功耗 | 转速 |
| --- | --- | --- | --- |
| 3–9s | 95.0°C | 41–52W | 3157 |
| 21s | 95.1°C | 54.9W | 4321 |
| 28–45s | 94.4–95.2°C | 54.8–55.0W | **4991–5109** |

一个反直觉的发现：**风扇拉满后温度并没有下降，而是被换成了功率**——EC 看到散热余量变大，就允许更高的持续功耗（SLOW 稳定 55W，而 4400 转时后段会掉到 45W）。所以这套散热在 45W 时已经到顶。

## 快速开始

```powershell
git clone https://github.com/Azriyang/legion-cpu-tune.git
cd legion-cpu-tune
```

| 双击 | 作用 |
| --- | --- |
| **`日常模式.bat`** | CPU 40W + 风扇 4400。**平时用这个** |
| **`重载模式.bat`** | CPU 45W + 风扇 5000+。编译/渲染时临时用 |
| `调优-状态.bat` | 只读，查看当前功率墙和风扇表/转速 |
| `调优-还原.bat` | 全部还原成原厂 |
| `测试-满载.bat` | 满载压测，实时显示功耗/温度/转速 |
| `功耗监测.bat` | 实时看 CPU / GPU / 电池功率，估算整机功耗 |

所有脚本都会自己弹 UAC 提权。**改动全部是运行时生效，重启即恢复原厂**，没有做任何开机自启。

细调（PowerShell 里）：

```powershell
.\tune.ps1 -Mode apply -Preset balanced -FanPreset max   # 等价于重载模式
.\tune.ps1 -Mode apply -Preset pd -FanPreset standard    # 等价于日常模式
.\tune.ps1 -Mode apply -SkipFan                          # 只调 CPU
.\tune.ps1 -Mode status
.\tune.ps1 -Mode restore
```

## 整机功耗怎么测

笔记本没有直接暴露"整机输入功率"的接口，所以用了三条读数拼起来：

| 数据 | 来源 | 准确性 |
| --- | --- | --- |
| CPU 功耗 | `ryzenadj` 的 `PPT VALUE SLOW`（SMU 实测） | 准 |
| GPU 功耗 | `nvidia-smi --query-gpu=power.draw` | 准 |
| 电池充/放电功率 | ACPI `BatteryStatus` 的 ChargeRate / DischargeRate | 准 |
| 屏幕/主板/内存/硬盘/风扇 | 平台基线 | 估算 |

`功耗监测.bat` 每 2 秒采样一次，输出：

- **电池放电时**：整机功耗 = 电池放电功率，这是**真实测量值**，最准；
- **电池充电时**：整机功耗 ≈ 适配器功率 − 充电功率（所以它需要知道你的适配器是多少瓦）；
- **满电且插电时**：EC 既不充也不放，只能给估算值（CPU + GPU + 平台基线）。

平台基线是**自校准**的：只要采到过一次实测值，就会用 `实测 − CPU − GPU` 反推基线，之后估算更接近真实。

```powershell
.\power-monitor.ps1                      # 每 2 秒采样，Ctrl+C 结束
.\power-monitor.ps1 -Seconds 60          # 采 60 秒
.\power-monitor.ps1 -AdapterWatts 100    # 你的适配器功率
```

想看满载整机功耗：先开 `功耗监测.bat`，再开一个 `测试-满载.bat`，或直接把电池放到 90% 以下让它进入充电状态。


## 关闭独显（省电）

这台机器是**混合模式**：内屏由 Radeon 核显驱动，RTX 3060 只在需要时参与渲染。
但 dGPU 即使处在 P8 最低功耗态，也仍然耗电——实测 **10.5W**；一旦被程序唤起（远程桌面、模拟器、浏览器硬解），能到 **25W**。

`关闭独显.bat` 在 Windows 层面禁用该 PCIe 设备，使其进入 D3cold：

| 状态 | dGPU 功耗 | 整机估算 |
| --- | --- | --- |
| 开启 | 10.5–25 W | 60–95 W |
| 关闭 | 0 W | ~60 W |

在 100W PD 供电下，这 10–25W 是实打实的余量——开着独显时实测整机曾到 **94.8W**，距上限只剩 5W。

### 前提（脚本会自动检查）

内屏必须由核显驱动（混合模式）。若当前是"独显直连"，禁用会导致**黑屏**；
脚本会先读核显分辨率，不是核显驱动就直接中止，并在禁用后复检，异常会自动回滚。

### 代价

- **外接 HDMI / DisplayPort 失效**（这两个口直连独显）
- CUDA / NVENC 不可用：AI 推理、OBS 硬编、部分远程桌面会回落到 CPU
- 游戏基本不能玩

### ⚠️ 持久化警告

PnP 禁用**会保存在系统里，重启后依然生效**。所以：

- 禁用独显后**不要**再去 BIOS / 电脑管家切"独显直连"，否则开机黑屏；
- 万一黑屏：接外接显示器进系统跑 `恢复独显.bat`，或进安全模式启用设备，再切回混合模式。

恢复用 `恢复独显.bat`，立即生效（驱动可能要重启一次才完全加载）。

## CPU 频率卡在 3.2GHz 怎么办

如果你发现 CPU 频率停在 3.2GHz（5800H 的标称基频）不再上升，**不是功率墙的问题**，
而是 Windows 电源设置里的 **"处理器最大状态"被设成了 99%**。

99% 是经典的"关 Turbo"技巧：系统会认为已经到顶，不再请求 Boost，于是频率正好停在基频。

检查：

```powershell
powercfg /query SCHEME_CURRENT SUB_PROCESSOR bc5038f7-23e0-4960-96da-33abaf5935ec
# 看到 "当前交流电源设置索引: 0x00000063"（=99）就是它
```

`tune.ps1` 现在在应用模式时会自动检查并改回 100%，日志里会打印：

```
[系统] 处理器最大状态 99% -> 100%（解除基频锁，Boost 恢复）
```

手动修：

```powershell
powercfg /setacvalueindex SCHEME_CURRENT SUB_PROCESSOR bc5038f7-23e0-4960-96da-33abaf5935ec 100
powercfg /setdcvalueindex SCHEME_CURRENT SUB_PROCESSOR bc5038f7-23e0-4960-96da-33abaf5935ec 100
powercfg /setactive SCHEME_CURRENT
```

### 修好之后能到多少

| 负载 | 频率 | 说明 |
| --- | --- | --- |
| 16 线程满载（45W） | 3.36–3.49 GHz | 全核受功耗和温度限制，属正常 |
| 单核 / 轻负载 | 3.55–3.87 GHz | 机器已经在 90°C+，Boost 会被温度压住 |

5800H 标称单核最高 4.4GHz，但要冷机 + 瞬时负载才碰得到；这台机器在 95°C 温度墙下稳定在 3.8–3.9GHz。
想让单核更积极，用 `日常模式.bat`（40W / 92°C）反而可能比 45W 更好——温度低，Boost 留得住。


## 悬浮窗（实时状态环）

![overlay](docs/overlay.png)

- 圆圈填充比例 = CPU 负载（绿 <55%、黄 55–85%、红 ≥85%）
- 中间三行：频率、温度、风扇转速；温度按 80/90°C 变色
- 半透明、无边框、置顶、可拖动；右上角 ✕ 或 Esc 关闭
- 位置会被记住（runtime 文件 overlay.pos）

双击 `悬浮窗.bat` 启动，不显示黑窗口，每 2 秒刷新。


## 目录结构

```
legion-cpu-tune\
├─ 日常模式.bat / 重载模式.bat / 调优-状态.bat / 调优-还原.bat
├─ 测试-满载.bat / 功耗监测.bat
├─ tune.ps1              统一入口（apply / restore / status）
├─ cpu-unlock.ps1        CPU 功率墙实现（ryzenadj）
├─ stress-test.ps1       压测 + 实时读数
├─ stock.json            CPU 原始值（还原用）
├─ README.md
├─ ryzenadj.exe          v0.16.0 + libryzenadj.dll / inpoutx64.dll
├─ WinRing0x64.dll/.sys  I/O 驱动（CPU 与风扇都需要）
├─ src\EcFanTool\        风扇 EC 工具的 C# 源码（可自行编译）
└─ bin\
   ├─ EcFanTool.exe      风扇 EC 读写工具（已编译）
   ├─ fanbackup.json     风扇原始曲线（还原用）
   ├─ load.ps1           压测负载进程
   └─ WinRing0x64.dll/.sys
```

日志写在 `tune.log`、`stress.log`、`bin\ecfan.log`，随时可删。

## 模式与参数

**CPU 预设**（必须 STAPM < SLOW < FAST，否则 FAST 没有意义）：

| 预设 | STAPM | SLOW | FAST | TDC | EDC | Tctl |
| --- | --- | --- | --- | --- | --- | --- |
| conservative | 35W | 42W | 48W | 42A | 110A | 90°C |
| **pd（日常）** | **40W** | **48W** | **55W** | **45A** | **110A** | **92°C** |
| **balanced（重载）** | **45W** | **55W** | **65W** | **52A** | **130A** | **95°C** |
| aggressive | 54W | 62W | 76W | 62A | 150A | 97°C |

**风扇预设**（温度断点 48/54/58/62/71/76/81/90°C）：

| 预设 | FAN1 转速 | 说明 |
| --- | --- | --- |
| `standard` | 1900 2000 2100 2400 2700 3200 4000 **4400** | 日常，只在高温段发力 |
| `max` | 2600 2800 3000 3300 3800 4300 4700 **5000** | 重载，实测能到 5109 RPM |

模式切换是**精确设置**：重载 → 日常 会真的把功率降回 40W。

## 原理笔记（踩过的坑）

1. **只抬 STAPM/PPT 没用**：TDC 33A 在 1.1V 下只有约 36W，会先于功率墙撞上。必须同时抬 TDC/EDC。
2. **SLOW 必须高于 STAPM**：SLOW 是 5 秒平均，设成和 STAPM 一样，FAST 就永远用不上。
3. **ryzenadj v0.19.0 在本机写入必崩**（`0xC0000005`，值其实写进去了，但每次写都留一条 WER 记录）；v0.16.0 正常返回 0，所以仓库里放的是 v0.16.0。
4. **官方风扇接口是空壳**：`LENOVO_FAN_METHOD.Fan_Get_Table` 返回空，`Fan_Set_FullSpeed` 无效，`GAMEZONE.IsSupportFanCooling` 返回 0。只能直接操作 EC。
5. **EC 风扇表有回差**：升温/降温用两套阈值，且 ACC/DEC=2 有斜率限制，所以实际转速不会严格等于表值。

## 兼容性

**只在 Legion R9000P 2021H（`82JQ` / BIOS `GKCN65WW` / Ryzen 7 5800H / RTX 3060）上验证过。**

EC 寄存器地址、风扇表结构、SMU 接口都是机型相关的。其他机型**不要直接套用**——先用 `bin\EcFanTool.exe status` 只读确认读数合理，再考虑写入。

判断读数是否可信：整段读出全 `0xFF` 或全 `0x00` 说明映射对不上，必须停手。

## 风险与免责

- **不会蓝屏**：改的是 SMU 功率寄存器和 EC 风扇表，不涉及电压、频率曲线、内核结构。
- **真正的失败模式是硬断电**：超出供电能力时触发 BMS/适配器保护，瞬间断电（无蓝屏、无转储），未保存的工作会丢。按上表参数不会触发：CPU 40–45W + 其余 25W，离 100W 上限还有余量。
- **温度**：重载模式会长时间停在 95°C。适合 10–30 分钟的构建/渲染，不建议通宵跑。
- **保修**：不刷 BIOS、不改 EC 固件，重启即恢复；但后果自负。
- **杀软**：`WinRing0x64.sys` 属易被标记的驱动，被拦时把本目录加入排除项。

## 第三方组件

| 组件 | 来源 | 说明 |
| --- | --- | --- |
| `ryzenadj.exe` 等 | [FlyGoat/RyzenAdj](https://github.com/FlyGoat/RyzenAdj) v0.16.0 | LGPL-3.0 |
| `WinRing0x64.sys/.dll` | Noriyuki MIYATA (OpenLibSys) | 随 RyzenAdj 分发 |
| 风扇 EC 寄存器映射 | 参考 [Z4ndyz/LegionGen5-6FanControl](https://github.com/Z4ndyz/LegionGen5-6FanControl_WinRing_Smokeless_I-OPortsMethod) 与 [rango886/LegionFanEmbeddedController](https://github.com/rango886/LegionFanEmbeddedController) | 本项目重新实现了只读探针与写入逻辑 |

本项目自己的脚本与 C# 源码可自由使用。

## 已知限制

- "狂暴模式"的 UI 档位仍然要原厂 300W 适配器才会亮，本项目只解 CPU 和风扇，不动 GPU 的 TGP。
- Fn+Q 切换性能模式可能导致风扇曲线失效，重新跑一次模式脚本即可。
- 风扇接口在 BIOS 更新后可能变化，升级 BIOS 后请先只读验证。
