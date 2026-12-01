# 光标位置探针：记录当前交互桌面光标坐标（带时间戳）
# 用法: powershell -File probe-cursor.ps1 [输出文件]
Add-Type -AssemblyName System.Windows.Forms
$p = [System.Windows.Forms.Cursor]::Position
$line = "{0} X={1} Y={2}" -f (Get-Date -Format 'HH:mm:ss.fff'), $p.X, $p.Y
$out = 'C:\Users\ge\cursor-probe.txt'
Add-Content -Path $out -Value $line -Encoding UTF8
Write-Output $line
