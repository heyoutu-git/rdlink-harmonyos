# inject v3: mouse center + NumLock keyboard probe (ASCII only)
# Mouse: ABS normalized center -> expect logical (1024,576) if injected
# Keyboard: NumLock toggle via SendInput, verify via IsKeyLocked readback
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class MV3 { [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; } [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public MOUSEINPUT mi; } [DllImport("user32.dll", SetLastError=true)] public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize); }'
Start-Sleep -Seconds 3
$p1 = [System.Windows.Forms.Cursor]::Position
$inp = New-Object 'MV3+INPUT'
$inp.type = 0
$inp.mi.dx = 32768
$inp.mi.dy = 32768
$inp.mi.dwFlags = 0x8001
$size = [System.Runtime.InteropServices.Marshal]::SizeOf([type][MV3+INPUT])
$rm = [MV3]::SendInput(1, @($inp), $size)
Start-Sleep -Milliseconds 600
$p2 = [System.Windows.Forms.Cursor]::Position
$nl1 = [System.Windows.Forms.Control]::IsKeyLocked([System.Windows.Forms.Keys]::NumLock)
$k1 = New-Object 'MV3+INPUT'
$k1.type = 1
$k1.mi.dx = 0x0090
$k2 = New-Object 'MV3+INPUT'
$k2.type = 1
$k2.mi.dx = 0x0090
# KEYBDINPUT overlaid on MOUSEINPUT: wVk=dx(low16), wScan=dx(high16), dwFlags=dy.
# KEYEVENTF_KEYUP(2) must go in mi.dy -- mi.dwFlags maps to a different offset.
$k2.mi.dy = 2
$rk = [MV3]::SendInput(2, @($k1, $k2), $size)
Start-Sleep -Milliseconds 500
$nl2 = [System.Windows.Forms.Control]::IsKeyLocked([System.Windows.Forms.Keys]::NumLock)
# restore original NumLock state so the console user is unaffected
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class MV3b { [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, int dx, int dy, uint dwData, System.UIntPtr dwExtraInfo); [DllImport("user32.dll")] public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, System.UIntPtr dwExtraInfo); [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y); }'
# fallback channel: legacy mouse_event + keybd_event (different internal path than SendInput)
$cx = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Width / 2
$cy = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Height / 2
$rmL = [MV3b]::SetCursorPos($cx, $cy)
[MV3b]::mouse_event(0x8001, 0, 0, 0, [System.UIntPtr]::Zero)
Start-Sleep -Milliseconds 600
$p3 = [System.Windows.Forms.Cursor]::Position
$nl1b = [System.Windows.Forms.Control]::IsKeyLocked([System.Windows.Forms.Keys]::NumLock)
[MV3b]::keybd_event(0x90, 0x45, 0, [System.UIntPtr]::Zero)
[MV3b]::keybd_event(0x90, 0x45, 2, [System.UIntPtr]::Zero)
Start-Sleep -Milliseconds 500
$nl2b = [System.Windows.Forms.Control]::IsKeyLocked([System.Windows.Forms.Keys]::NumLock)
if ($nl0 -ne $nl2) {
  $r1 = New-Object 'MV3+INPUT'
  $r1.type = 1
  $r1.mi.dx = 0x0090
  $r2b = New-Object 'MV3+INPUT'
  $r2b.type = 1
  $r2b.mi.dx = 0x0090
  $r2b.mi.dy = 2
  [void][MV3]::SendInput(2, @($r1, $r2b), $size)
}
$line = '{0} V3 p1=({1},{2}) Mouse(ret={3}) p2=({4},{5}) NumLock {6}->{7} Keyb(ret={8})' -f (Get-Date -Format 'HH:mm:ss.fff'), $p1.X, $p1.Y, $rm, $p2.X, $p2.Y, $nl1, $nl2, $rk
$sess = 'sid=' + [System.Diagnostics.Process]::GetCurrentProcess().SessionId + ' sn=' + $env:SESSIONNAME + ' user=' + $env:USERNAME
Add-Content -Path 'C:\Users\ge\cursor-probe.txt' -Value ($line + ' [' + $sess + ']') -Encoding UTF8
$line2 = '{0} V3b legacy SetCursorPos={1} mouse_event p3=({2},{3}) keybd_event NumLock {4}->{5}' -f (Get-Date -Format 'HH:mm:ss.fff'), $rmL, $p3.X, $p3.Y, $nl1b, $nl2b
Add-Content -Path 'C:\Users\ge\cursor-probe.txt' -Value $line2 -Encoding UTF8
# dump non-Windows modules loaded into THIS process = injected DLL evidence
try {
  $mods = [System.Diagnostics.Process]::GetCurrentProcess().Modules | ForEach-Object { $_.FileName }
  $sus = $mods | Where-Object { $_ -and ($_ -notmatch '(?i)^[A-Z]:\\Windows\\') }
  Add-Content -Path 'C:\Users\ge\cursor-probe.txt' -Value ('MODS non-windows: ' + ($sus -join ' ; ')) -Encoding UTF8
  Add-Content -Path 'C:\Users\ge\cursor-probe.txt' -Value ('MODS total: ' + $mods.Count) -Encoding UTF8
} catch {
  Add-Content -Path 'C:\Users\ge\cursor-probe.txt' -Value ('MODS error: ' + $_.Exception.Message) -Encoding UTF8
}
Write-Output $line
