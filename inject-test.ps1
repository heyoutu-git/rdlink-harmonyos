# Cursor injection diagnostics: SetCursorPos vs SendInput-absolute vs SendInput-relative
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class MouseInject2 { [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; } [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public MOUSEINPUT mi; } [DllImport("user32.dll", SetLastError=true)] public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize); [DllImport("user32.dll", SetLastError=true)] public static extern bool SetCursorPos(int X, int Y); [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow(); [DllImport("user32.dll")] public static extern IntPtr GetDesktopWindow(); [DllImport("user32.dll")] public static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access); [DllImport("user32.dll")] public static extern bool CloseDesktop(IntPtr h); [DllImport("user32.dll")] public static extern IntPtr GetThreadDesktop(int id); [DllImport("kernel32.dll")] public static extern int GetCurrentThreadId(); }'
$p1 = [System.Windows.Forms.Cursor]::Position
$r1 = [MouseInject2]::SetCursorPos(1400, 1200)
Start-Sleep -Milliseconds 300
$p2 = [System.Windows.Forms.Cursor]::Position
$inp = New-Object 'MouseInject2+INPUT'
$inp.type = 0
$inp.mi.dx = 1500
$inp.mi.dy = 1100
$inp.mi.dwFlags = 0x8001
$size = [System.Runtime.InteropServices.Marshal]::SizeOf([type][MouseInject2+INPUT])
$r2 = [MouseInject2]::SendInput(1, @($inp), $size)
Start-Sleep -Milliseconds 300
$p3 = [System.Windows.Forms.Cursor]::Position
$tid = [MouseInject2]::GetCurrentThreadId()
$dt = [MouseInject2]::GetThreadDesktop($tid)
$inp2 = New-Object 'MouseInject2+INPUT'
$inp2.type = 0
$inp2.mi.dx = 0
$inp2.mi.dy = 0
$inp2.mi.dwFlags = 0x0001
$r3 = [MouseInject2]::SendInput(1, @($inp2), $size)
Start-Sleep -Milliseconds 300
$p4 = [System.Windows.Forms.Cursor]::Position
$line1 = '{0} SetCursorPos(ret={1}) ({2},{3})->({4},{5})' -f (Get-Date -Format 'HH:mm:ss.fff'), $r1, $p1.X, $p1.Y, $p2.X, $p2.Y
$line2 = '    SendInputABS(ret={0}) ->({1},{2})' -f $r2, $p3.X, $p3.Y
$line3 = '    SendInputREL0(ret={0}) ->({1},{2}) ThreadDesktop={3}' -f $r3, $p4.X, $p4.Y, $dt
Add-Content -Path 'C:\Users\ge\cursor-probe.txt' -Value $line1 -Encoding UTF8
Add-Content -Path 'C:\Users\ge\cursor-probe.txt' -Value $line2 -Encoding UTF8
Add-Content -Path 'C:\Users\ge\cursor-probe.txt' -Value $line3 -Encoding UTF8
Write-Output $line1
Write-Output $line2
Write-Output $line3
