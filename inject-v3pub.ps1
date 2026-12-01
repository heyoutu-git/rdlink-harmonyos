# inject v3 public-output variant (ASCII only) - for fresh user session test
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class MV3P { [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; } [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public MOUSEINPUT mi; } [DllImport("user32.dll", SetLastError=true)] public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize); }'
Start-Sleep -Seconds 3
$p1 = [System.Windows.Forms.Cursor]::Position
$inp = New-Object 'MV3P+INPUT'
$inp.type = 0
$inp.mi.dx = 32768
$inp.mi.dy = 32768
$inp.mi.dwFlags = 0x8001
$size = [System.Runtime.InteropServices.Marshal]::SizeOf([type][MV3P+INPUT])
$rm = [MV3P]::SendInput(1, @($inp), $size)
Start-Sleep -Milliseconds 600
$p2 = [System.Windows.Forms.Cursor]::Position
$nl1 = [System.Windows.Forms.Control]::IsKeyLocked([System.Windows.Forms.Keys]::NumLock)
$k1 = New-Object 'MV3P+INPUT'
$k1.type = 1
$k1.mi.dx = 0x0090
$k1.mi.dwFlags = 0
$k2 = New-Object 'MV3P+INPUT'
$k2.type = 1
$k2.mi.dx = 0x0090
$k2.mi.dwFlags = 2
$rk = [MV3P]::SendInput(2, @($k1, $k2), $size)
Start-Sleep -Milliseconds 500
$nl2 = [System.Windows.Forms.Control]::IsKeyLocked([System.Windows.Forms.Keys]::NumLock)
$who = $env:USERNAME
$line = '{0} V3P user={1} p1=({2},{3}) Mouse(ret={4}) p2=({5},{6}) NumLock {7}->{8} Keyb(ret={9})' -f (Get-Date -Format 'HH:mm:ss.fff'), $who, $p1.X, $p1.Y, $rm, $p2.X, $p2.Y, $nl1, $nl2, $rk
Add-Content -Path 'C:\Users\Public\rdprobe-out.txt' -Value $line -Encoding UTF8
Write-Output $line
