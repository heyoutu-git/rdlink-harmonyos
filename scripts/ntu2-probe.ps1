param()
$ErrorActionPreference = 'Stop'
$log = 'C:\Users\ge\ntu-probe.txt'

$code = @'
using System;
using System.Runtime.InteropServices;
[StructLayout(LayoutKind.Sequential)]
public struct PIn2 { public int X; public int Y; }
public static class Ntu2 {
  [DllImport("win32u.dll", SetLastError = true)]
  public static extern uint NtUserKeybdEvent(uint dwFlags, ushort wVk, ushort wScan, UIntPtr dwExtraInfo);
  [DllImport("win32u.dll", SetLastError = true)]
  public static extern uint NtUserMouseEvent(uint dwFlags, uint dx, uint dy, uint dwData, UIntPtr dwExtraInfo);
  [DllImport("user32.dll")]
  public static extern short GetKeyState(int nVirtKey);
  [DllImport("user32.dll")]
  public static extern bool GetCursorPos(out PIn2 p);
  [DllImport("user32.dll")]
  public static extern bool SetCursorPos(int X, int Y);
}
'@
Add-Type -TypeDefinition $code

function Log($s) { Add-Content -Path $log -Value $s -Encoding UTF8 }

function ToggleTest($a, $b, $c, $label) {
  $nl0 = ([int][Ntu2]::GetKeyState(0x90) -band 1)
  [Ntu2]::NtUserKeybdEvent($a, $b, $c, [UIntPtr]::Zero) | Out-Null
  Start-Sleep -Milliseconds 100
  [Ntu2]::NtUserKeybdEvent(2, $b, $c, [UIntPtr]::Zero) | Out-Null
  Start-Sleep -Milliseconds 100
  $nl1 = ([int][Ntu2]::GetKeyState(0x90) -band 1)
  $nl0 = ([int][Ntu2]::GetKeyState(0x90) -band 1)
  [Ntu2]::NtUserKeybdEvent($a, $b, $c, [UIntPtr]::Zero) | Out-Null
  Start-Sleep -Milliseconds 100
  [Ntu2]::NtUserKeybdEvent(2, $b, $c, [UIntPtr]::Zero) | Out-Null
  Start-Sleep -Milliseconds 100
  $nl2 = ([int][Ntu2]::GetKeyState(0x90) -band 1)
  Log ("NTU2 " + $label + " NumLock " + $nl0 + "->" + $nl1 + "->" + $nl2)
}

try {
  # candidate order A: (flags, vk, scan) -> NumLock vk=0x90 scan=0x45
  ToggleTest 0 0x90 0x45 "orderA(flags,vk,scan)"
  # candidate order B: (vk, scan, flags)
  ToggleTest 0x90 0x45 0 "orderB(vk,scan,flags)"

  # mouse direct: ABS center
  [Ntu2]::SetCursorPos(10, 10) | Out-Null
  Start-Sleep -Milliseconds 100
  $p0 = New-Object PIn2
  [Ntu2]::GetCursorPos([ref]$p0) | Out-Null
  $rm = [Ntu2]::NtUserMouseEvent(0x8001, 32767, 32767, 0, [UIntPtr]::Zero)
  Start-Sleep -Milliseconds 150
  $p1 = New-Object PIn2
  [Ntu2]::GetCursorPos([ref]$p1) | Out-Null
  Log ("NTU2 mouse ret=" + $rm + " p=(" + $p0.X + "," + $p0.Y + ")->(" + $p1.X + "," + $p1.Y + ")")
  Log "NTU2 done"
} catch {
  Log ("NTU2 EXC " + $_.Exception.Message)
}
