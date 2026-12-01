# Display topology diagnostics
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class DispDiag { [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index); [DllImport("user32.dll", CharSet=CharSet.Auto)] public static extern bool EnumDisplayDevices(string lpDevice, uint iNum, ref DISPLAY_DEVICE lpdd, uint dwFlags); [DllImport("user32.dll", CharSet=CharSet.Auto)] public static extern bool EnumDisplaySettings(string devName, int mode, ref DEVMODE dm); [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Ansi)] public struct DISPLAY_DEVICE { public int cb; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string DeviceName; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceString; public int StateFlags; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceID; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceKey; } [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Ansi)] public struct DEVMODE { [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmDeviceName; public short dmSpecVersion; public short dmDriverVersion; public short dmSize; public short dmDriverExtra; public int dmFields; public int dmPositionX; public int dmPositionY; public int dmDisplayOrientation; public int dmDisplayFixedOutput; public short dmColor; public short dmDuplex; public short dmYResolution; public short dmTTOption; public short dmCollate; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmFormName; public short dmLogPixels; public int dmBitsPerPel; public int dmPelsWidth; public int dmPelsHeight; public int dmDisplayFlags; public int dmDisplayFrequency; public int dmICMMethod; public int dmICMIntent; public int dmMediaType; public int dmDitherType; public int dmReserved1; public int dmReserved2; public int dmPanningWidth; public int dmPanningHeight; } }'
$cx = [DispDiag]::GetSystemMetrics(0)
$cy = [DispDiag]::GetSystemMetrics(1)
$vx = [DispDiag]::GetSystemMetrics(76)
$vy = [DispDiag]::GetSystemMetrics(77)
$vpx = [DispDiag]::GetSystemMetrics(2)
$vpy = [DispDiag]::GetSystemMetrics(3)
$lines = @()
$lines += ('SCREEN(w,h)=({0},{1}) VIRTUAL(x,y,w,h)=({2},{3},{4},{5})' -f $cx, $cy, $vpx, $vpy, $vx, $vy)
foreach ($s in [System.Windows.Forms.Screen]::AllScreens) {
  $lines += ('  {0} Primary={1} Bounds={2} WA={3} Bpp={4}' -f $s.DeviceName, $s.Primary, $s.Bounds, $s.WorkingArea, $s.BitsPerPixel)
}
$i = 0
while ($true) {
  $dd = New-Object 'DispDiag+DISPLAY_DEVICE'
  $dd.cb = [System.Runtime.InteropServices.Marshal]::SizeOf([type][DispDiag+DISPLAY_DEVICE])
  if (-not [DispDiag]::EnumDisplayDevices($null, $i, [ref]$dd, 0)) { break }
  $dm = New-Object 'DispDiag+DEVMODE'
  $dm.dmSize = [System.Runtime.InteropServices.Marshal]::SizeOf([type][DispDiag+DEVMODE])
  $st = ''
  if ([DispDiag]::EnumDisplaySettings($dd.DeviceName, -1, [ref]$dm)) { $st = ('mode=({0}x{1}@{2}) pos=({3},{4})' -f $dm.dmPelsWidth, $dm.dmPelsHeight, $dm.dmDisplayFrequency, $dm.dmPositionX, $dm.dmPositionY) }
  $lines += ('  Dev{0}: {1} [{2}] flags=0x{3:x} {4}' -f $i, $dd.DeviceName.Trim(), $dd.DeviceString.Trim(), $dd.StateFlags, $st)
  $i++
  if ($i -ge 6) { break }
}
Add-Content -Path 'C:\Users\ge\cursor-probe.txt' -Value ($lines -join [Environment]::NewLine) -Encoding UTF8
Write-Output ($lines -join [Environment]::NewLine)
