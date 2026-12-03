using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Runtime.InteropServices;

internal static class WinRing
{
    [DllImport("WinRing0x64.dll", SetLastError = true)] public static extern uint InitializeOls();
    [DllImport("WinRing0x64.dll", SetLastError = true)] public static extern void DeinitializeOls();
    [DllImport("WinRing0x64.dll", SetLastError = true)] public static extern uint GetDllStatus();
    [DllImport("WinRing0x64.dll", SetLastError = true)] public static extern byte ReadIoPortByte(uint port);
    [DllImport("WinRing0x64.dll", SetLastError = true)] public static extern void WriteIoPortByte(uint port, byte value);
}

internal sealed class Backup
{
    public byte[] Fan1 { get; set; }
    public byte[] Fan2 { get; set; }
    public byte[] Acc { get; set; }
    public byte[] Dec { get; set; }
    public byte Counter { get; set; }
    public byte CounterSec { get; set; }
}

internal static class Program
{
    private const byte EC_ADDR_PORT = 0x4E;
    private const byte EC_DATA_PORT = 0x4F;

    private const ushort FAN1_RPM_ST_ADDR = 0xC551;
    private const ushort FAN2_RPM_ST_ADDR = 0xC541;
    private const ushort ACC_ADDR = 0xC560;
    private const ushort DEC_ADDR = 0xC570;
    private const ushort LIVE_RPM1_ADDR = 0xC5E0;
    private const ushort LIVE_RPM2_ADDR = 0xC5E2;
    private const ushort FAN_TABLE_CHG_COUNTER = 0xC5FE;

    private const int Points = 10;

    // 温度断点(48/54/58/62/71/76/81/90)下对应的转速，单位 100 RPM
    // standard: 原厂 3800 上限抬到 4400
    // max     : 整个区间更激进，顶部 5000（风扇能转多快就多快）
    private static readonly Dictionary<string, byte[][]> FanPresets = new Dictionary<string, byte[][]>
    {
        ["standard"] = new[]
        {
            new byte[] { 19, 20, 21, 24, 27, 32, 40, 44, 0, 0 },   // FAN1: 1900 2000 2100 2400 2700 3200 4000 4400
            new byte[] { 17, 19, 22, 23, 26, 31, 40, 44, 0, 0 },   // FAN2: 1700 1900 2200 2300 2600 3100 4000 4400
        },
        ["max"] = new[]
        {
            new byte[] { 26, 28, 30, 33, 38, 43, 47, 50, 0, 0 },   // FAN1: 2600 2800 3000 3300 3800 4300 4700 5000
            new byte[] { 25, 27, 29, 32, 37, 42, 46, 50, 0, 0 },   // FAN2: 2500 2700 2900 3200 3700 4200 4600 5000
        },
    };

    private static readonly StringBuilder Log = new StringBuilder();
    private static string Dir => AppContext.BaseDirectory;

    private static void Out(string s = "")
    {
        Console.WriteLine(s);
        Log.AppendLine(s);
    }

    private static void Flush()
    {
        File.WriteAllText(Path.Combine(Dir, "ecfan.log"), Log.ToString(), Encoding.UTF8);
    }

    private static byte ReadEc(ushort addr)
    {
        WinRing.WriteIoPortByte(EC_ADDR_PORT, 0x2E);
        WinRing.WriteIoPortByte(EC_DATA_PORT, 0x11);
        WinRing.WriteIoPortByte(EC_ADDR_PORT, 0x2F);
        WinRing.WriteIoPortByte(EC_DATA_PORT, (byte)((addr >> 8) & 0xFF));

        WinRing.WriteIoPortByte(EC_ADDR_PORT, 0x2E);
        WinRing.WriteIoPortByte(EC_DATA_PORT, 0x10);
        WinRing.WriteIoPortByte(EC_ADDR_PORT, 0x2F);
        WinRing.WriteIoPortByte(EC_DATA_PORT, (byte)(addr & 0xFF));

        WinRing.WriteIoPortByte(EC_ADDR_PORT, 0x2E);
        WinRing.WriteIoPortByte(EC_DATA_PORT, 0x12);
        WinRing.WriteIoPortByte(EC_ADDR_PORT, 0x2F);
        return WinRing.ReadIoPortByte(EC_DATA_PORT);
    }

    private static void WriteEc(ushort addr, byte data)
    {
        WinRing.WriteIoPortByte(EC_ADDR_PORT, 0x2E);
        WinRing.WriteIoPortByte(EC_DATA_PORT, 0x11);
        WinRing.WriteIoPortByte(EC_ADDR_PORT, 0x2F);
        WinRing.WriteIoPortByte(EC_DATA_PORT, (byte)((addr >> 8) & 0xFF));

        WinRing.WriteIoPortByte(EC_ADDR_PORT, 0x2E);
        WinRing.WriteIoPortByte(EC_DATA_PORT, 0x10);
        WinRing.WriteIoPortByte(EC_ADDR_PORT, 0x2F);
        WinRing.WriteIoPortByte(EC_DATA_PORT, (byte)(addr & 0xFF));

        WinRing.WriteIoPortByte(EC_ADDR_PORT, 0x2E);
        WinRing.WriteIoPortByte(EC_DATA_PORT, 0x12);
        WinRing.WriteIoPortByte(EC_ADDR_PORT, 0x2F);
        WinRing.WriteIoPortByte(EC_DATA_PORT, data);
    }

    private static byte[] ReadArray(ushort addr, int n)
    {
        var b = new byte[n];
        for (var i = 0; i < n; i++) b[i] = ReadEc((ushort)(addr + i));
        return b;
    }

    private static void WriteArray(ushort addr, byte[] data)
    {
        for (var i = 0; i < data.Length; i++) WriteEc((ushort)(addr + i), data[i]);
    }

    private static ushort ReadU16(ushort addr)
    {
        var lo = ReadEc(addr);
        var hi = ReadEc((ushort)(addr + 1));
        return (ushort)(lo | (hi << 8));
    }

    private static string RpmJoin(byte[] b)
    {
        var sb = new StringBuilder();
        foreach (var v in b) sb.Append($"{v * 100,5}");
        return sb.ToString();
    }

    private static string ByteJoin(byte[] b)
    {
        var sb = new StringBuilder();
        foreach (var v in b) sb.Append($"{v,4}");
        return sb.ToString();
    }

    private static void ShowStatus()
    {
        var f1 = ReadArray(FAN1_RPM_ST_ADDR, Points);
        var f2 = ReadArray(FAN2_RPM_ST_ADDR, Points);
        Out($"  FAN1 表: {ByteJoin(f1)}   -> {RpmJoin(f1)}");
        Out($"  FAN2 表: {ByteJoin(f2)}   -> {RpmJoin(f2)}");
        Out($"  实时转速: FAN1={ReadU16(LIVE_RPM1_ADDR)} RPM  FAN2={ReadU16(LIVE_RPM2_ADDR)} RPM");
        Out($"  计数器: 0x{ReadEc(FAN_TABLE_CHG_COUNTER):X2} / 0x{ReadEc((ushort)(FAN_TABLE_CHG_COUNTER + 1)):X2}");
    }

    private static bool Ascending(byte[] b, int used)
    {
        for (var i = 1; i < used; i++) if (b[i] < b[i - 1]) return false;
        return true;
    }

    private static int Main(string[] args)
    {
        var mode = args.Length > 0 ? args[0].ToLowerInvariant() : "status";
        var presetName = args.Length > 1 ? args[1].ToLowerInvariant() : "standard";
        var backupPath = Path.Combine(Dir, "fanbackup.json");

        Out("==================================================");
        Out($" EC 风扇工具  mode={mode}  preset={presetName}  {DateTime.Now:yyyy-MM-dd HH:mm:ss}");
        Out("==================================================");

        if (WinRing.InitializeOls() != 1 || WinRing.GetDllStatus() != 0)
        {
            Out("WinRing0 初始化失败（需要管理员权限，且 WinRing0x64.sys 要放在 exe 同级）。");
            Flush();
            return 2;
        }

        try
        {
            switch (mode)
            {
                case "status":
                    ShowStatus();
                    break;

                case "presets":
                    foreach (var k in FanPresets.Keys)
                    {
                        Out($"  {k,-9} FAN1={RpmJoin(FanPresets[k][0])}");
                        Out($"  {k,-9} FAN2={RpmJoin(FanPresets[k][1])}");
                    }
                    break;

                case "backup":
                {
                    var b = new Backup
                    {
                        Fan1 = ReadArray(FAN1_RPM_ST_ADDR, Points),
                        Fan2 = ReadArray(FAN2_RPM_ST_ADDR, Points),
                        Acc = ReadArray(ACC_ADDR, 10),
                        Dec = ReadArray(DEC_ADDR, 10),
                        Counter = ReadEc(FAN_TABLE_CHG_COUNTER),
                        CounterSec = ReadEc((ushort)(FAN_TABLE_CHG_COUNTER + 1)),
                    };
                    File.WriteAllText(backupPath, JsonSerializer.Serialize(b, new JsonSerializerOptions { WriteIndented = true }), Encoding.UTF8);
                    Out("已备份原始表 -> fanbackup.json");
                    ShowStatus();
                    break;
                }

                case "apply":
                {
                    if (!FanPresets.ContainsKey(presetName))
                    {
                        Out($"未知预设: {presetName}（可用: {string.Join(", ", FanPresets.Keys)}）");
                        return 5;
                    }
                    if (!File.Exists(backupPath)) { Out("没有 fanbackup.json，先跑 backup。"); return 3; }

                    var target1 = FanPresets[presetName][0];
                    var target2 = FanPresets[presetName][1];

                    Out("---- 写入前 ----");
                    ShowStatus();

                    WriteArray(FAN1_RPM_ST_ADDR, target1);
                    WriteArray(FAN2_RPM_ST_ADDR, target2);

                    Out("---- 写入后立即读回 ----");
                    var v1 = ReadArray(FAN1_RPM_ST_ADDR, Points);
                    var v2 = ReadArray(FAN2_RPM_ST_ADDR, Points);
                    Out($"  FAN1 读回: {ByteJoin(v1)} -> {RpmJoin(v1)}");
                    Out($"  FAN2 读回: {ByteJoin(v2)} -> {RpmJoin(v2)}");
                    ShowStatus();

                    var ok = true;
                    for (var i = 0; i < Points; i++)
                    {
                        if (v1[i] != target1[i] || v2[i] != target2[i]) ok = false;
                    }
                    if (!Ascending(v1, 8) || !Ascending(v2, 8)) { Out("!! 读回不是升序，立即回滚。"); ok = false; }

                    if (!ok)
                    {
                        var b = JsonSerializer.Deserialize<Backup>(File.ReadAllText(backupPath));
                        WriteArray(FAN1_RPM_ST_ADDR, b.Fan1);
                        WriteArray(FAN2_RPM_ST_ADDR, b.Fan2);
                        Out("已回滚到备份值。");
                        ShowStatus();
                        Flush();
                        return 4;
                    }
                    Out($">> 写入成功且曲线为升序（预设 {presetName}）。");
                    break;
                }

                case "restore":
                {
                    if (!File.Exists(backupPath)) { Out("没有 fanbackup.json，无法回滚。重启可恢复默认。"); return 3; }
                    var b = JsonSerializer.Deserialize<Backup>(File.ReadAllText(backupPath));
                    WriteArray(FAN1_RPM_ST_ADDR, b.Fan1);
                    WriteArray(FAN2_RPM_ST_ADDR, b.Fan2);
                    Out("---- 回滚后 ----");
                    ShowStatus();
                    break;
                }

                default:
                    Out($"未知模式: {mode}");
                    return 5;
            }
        }
        finally
        {
            WinRing.DeinitializeOls();
            Flush();
        }

        return 0;
    }
}
