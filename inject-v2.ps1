# inject v2: absolute-center probe with IL tag (ASCII only)
# Expected landing if SendInput works: physical center (1280,720) = logical (1024,576) for DPI-unaware probe
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class MV2 { [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; } [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public MOUSEINPUT mi; } [DllImport("user32.dll", SetLastError=true)] public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize); }'
Start-Sleep -Seconds 3
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$p1 = [System.Windows.Forms.Cursor]::Position
$inp = New-Object 'MV2+INPUT'
$inp.type = 0
$inp.mi.dx = 32768
$inp.mi.dy = 32768
$inp.mi.dwFlags = 0x8001
$size = [System.Runtime.InteropServices.Marshal]::SizeOf([type][MV2+INPUT])
$r = [MV2]::SendInput(1, @($inp), $size)
Start-Sleep -Milliseconds 800
$p2 = [System.Windows.Forms.Cursor]::Position
[System.Windows.Forms.Cursor]::Position = New-Object System.Drawing.Point(1200, 700)
Start-Sleep -Milliseconds 800
$p3 = [System.Windows.Forms.Cursor]::Position
$line = '{0} V2 admin={1} p1=({2},{3}) SendInput(ret={4}) p2=({5},{6}) SetPos p3=({7},{8})' -f (Get-Date -Format 'HH:mm:ss.fff'), $isAdmin, $p1.X, $p1.Y, $r, $p2.X, $p2.Y, $p3.X, $p3.Y
Add-Content -Path 'C:\Users\ge\cursor-probe.txt' -Value $line -Encoding UTF8
Write-Output $line
