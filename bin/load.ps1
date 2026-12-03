param(
    [int]$Seconds = 60,
    [int]$Threads = 16
)

Add-Type -TypeDefinition @'
using System;
using System.Threading;

public static class LoadGen
{
    public static void Run(int seconds, int threads)
    {
        var list = new Thread[threads];
        for (int t = 0; t < threads; t++)
        {
            list[t] = new Thread(() =>
            {
                var sw = System.Diagnostics.Stopwatch.StartNew();
                double x = 0;
                long i = 0;
                while (sw.Elapsed.TotalSeconds < seconds)
                {
                    x += Math.Sqrt(i++ % 1000) + (x % 1.0);
                }
            });
            list[t].IsBackground = true;
            list[t].Start();
        }
        foreach (var th in list) th.Join();
    }
}
'@

[LoadGen]::Run($Seconds, $Threads)
