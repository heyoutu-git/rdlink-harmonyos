# inject v3 local calibration (ASCII only) - output to project dir
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class MV3L { [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; } [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public MOUSEINPUT mi; } [DllImport("user32.dll", SetLastError=true)] public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize); }'
Start-Sleep -Seconds 3
$p1 = [System.Windows.Forms.Cursor]::Position
$inp = New-Object 'MV3L+INPUT'
$inp.type = 0
$inp.mi.dx = 32768
$inp.mi.dy = 32768
$inp.mi.dwFlags = 0x8001
$size = [System.Runtime.InteropServices.Marshal]::SizeOf([type][MV3L+INPUT])
$rm = [MV3L]::SendInput(1, @($inp), $size)
Start-Sleep -Milliseconds 600
$p2 = [System.Windows.Forms.Cursor]::Position
$nl1 = [System.Windows.Forms.Control]::IsKeyLocked([System.Windows.Forms.Keys]::NumLock)
$k1 = New-Object 'MV3L+INPUT'
$k1.type = 1
$k1.mi.dx = 0x0090
$k1.mi.dwFlags = 0
$k2 = New-Object 'MV3L+INPUT'
$k2.type = 1
$k2.mi.dx = 0x0090
$k2.mi.dwFlags = 2
$rk = [MV3L]::SendInput(2, @($k1, $k2), $size)
Start-Sleep -Milliseconds 500
$nl2 = [System.Windows.Forms.Control]::IsKeyLocked([System.Windows.Forms.Keys]::NumLock)
$line = '{0} V3LOCAL p1=({1},{2}) Mouse(ret={3}) p2=({4},{5}) NumLock {6}->{7} Keyb(ret={8})' -f (Get-Date -Format 'HH:mm:ss.fff'), $p1.X, $p1.Y, $rm, $p2.X, $p2.Y, $nl1, $nl2, $rk
Add-Content -Path 'D:\WorkBuddy\RemoteConnection\rdlink-harmonyos\local-probe.txt' -Value $line -Encoding UTF8
Write-Output $line
