param()
$ErrorActionPreference = 'Stop'
$log = 'C:\Users\ge\ntu-probe.txt'

$code = @'
using System;
using System.Runtime.InteropServices;
[StructLayout(LayoutKind.Sequential)]
public struct PIn { public int X; public int Y; }
[StructLayout(LayoutKind.Sequential)]
public struct MI {
  public int dx; public int dy; public uint mouseData;
  public uint dwFlags; public uint time; public IntPtr dwExtraInfo;
}
[StructLayout(LayoutKind.Sequential)]
public struct KI {
  public ushort wVk; public ushort wScan; public uint dwFlags;
  public uint time; public IntPtr dwExtraInfo;
}
[StructLayout(LayoutKind.Explicit)]
public struct IU {
  [FieldOffset(0)] public MI mi;
  [FieldOffset(0)] public KI ki;
}
[StructLayout(LayoutKind.Sequential)]
public struct INP {
  public uint type; public IU u;
}
public static class Ntu {
  [DllImport("win32u.dll", SetLastError = true)]
  public static extern uint NtUserSendInput(uint cInputs, INP[] pInputs, int cbSize);
  [DllImport("user32.dll")]
  public static extern short GetKeyState(int nVirtKey);
  [DllImport("user32.dll")]
  public static extern bool GetCursorPos(out PIn p);
  [DllImport("user32.dll")]
  public static extern bool SetCursorPos(int X, int Y);
}
'@
Add-Type -TypeDefinition $code

function Log($s) { Add-Content -Path $log -Value $s -Encoding UTF8 }

try {
  $nl0 = ([int][Ntu]::GetKeyState(0x90) -band 1)
  Log ("NTU start NumLock=" + $nl0)

  $sz = [System.Runtime.InteropServices.Marshal]::SizeOf([type][INP])
  $inp = New-Object INP
  $inp.type = 1
  $inp.u.ki.wVk = 0x90; $inp.u.ki.dwFlags = 0
  $arr = [System.Array]::CreateInstance([INP], 1)
  $arr[0] = $inp
  $rk = [Ntu]::NtUserSendInput(1, $arr, $sz)
  Start-Sleep -Milliseconds 120
  $inp.u.ki.wVk = 0x90; $inp.u.ki.dwFlags = 2
  $arr[0] = $inp
  $rk = [Ntu]::NtUserSendInput(1, $arr, $sz)
  Start-Sleep -Milliseconds 120
  $nl1 = ([int][Ntu]::GetKeyState(0x90) -band 1)
  Log ("NTU keyb ret=" + $rk + " NumLock " + $nl0 + "->" + $nl1)

  # toggle back
  $inp.u.ki.wVk = 0x90; $inp.u.ki.dwFlags = 0
  $arr[0] = $inp
  [Ntu]::NtUserSendInput(1, $arr, $sz) | Out-Null
  Start-Sleep -Milliseconds 120
  $inp.u.ki.wVk = 0x90; $inp.u.ki.dwFlags = 2
  $arr[0] = $inp
  $rk2 = [Ntu]::NtUserSendInput(1, $arr, $sz)
  Start-Sleep -Milliseconds 120
  $nl2 = ([int][Ntu]::GetKeyState(0x90) -band 1)
  Log ("NTU keyb ret=" + $rk2 + " NumLock back->" + $nl2)

  # --- mouse: ABS move to center via NtUserSendInput ---
  [Ntu]::SetCursorPos(10, 10) | Out-Null
  Start-Sleep -Milliseconds 100
  $p0 = New-Object PIn
  [Ntu]::GetCursorPos([ref]$p0) | Out-Null
  $mi = New-Object INP
  $mi.type = 0
  $mi.u.mi.dx = 32767; $mi.u.mi.dy = 32767
  $mi.u.mi.dwFlags = 0x8001  # MOVE|ABSOLUTE
  $arrM = [System.Array]::CreateInstance([INP], 1)
  $arrM[0] = $mi
  $rm = [Ntu]::NtUserSendInput(1, $arrM, $sz)
  Start-Sleep -Milliseconds 150
  $p1 = New-Object PIn
  [Ntu]::GetCursorPos([ref]$p1) | Out-Null
  Log ("NTU mouse ret=" + $rm + " p=(" + $p0.X + "," + $p0.Y + ")->(" + $p1.X + "," + $p1.Y + ")")
  Log "NTU done"
} catch {
  Log ("NTU EXC " + $_.Exception.Message)
}
