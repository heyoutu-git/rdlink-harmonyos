# 188 干净启动二分 · 只读侦察（2026-10-03）
# 产出：非 Windows 目录的服务清单 + Run 自启项 + 自动登录状态
$ErrorActionPreference = 'SilentlyContinue'
$lines = @()
$lines += '== AUTOLOGON =='
$al = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon')
$lines += 'AutoAdminLogon=' + $al.AutoAdminLogon
$lines += 'DefaultUserName=' + $al.DefaultUserName
$lines += ''
$lines += '== SERVICES (non Windows dir) =='
$svcs = Get-CimInstance Win32_Service | Where-Object { $_.PathName -and ($_.PathName -notmatch '\\Windows\\') }
foreach ($s in $svcs) {
  $reg = Get-ItemProperty ("HKLM:\SYSTEM\CurrentControlSet\Services\" + $s.Name) -ErrorAction SilentlyContinue
  $lines += ($s.Name + '|' + $s.State + '|' + $s.StartMode + '|Start=' + $reg.Start + '|' + $s.PathName)
}
$lines += ''
$lines += '== RUN KEYS =='
foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run','HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run') {
  $p = Get-ItemProperty $k -ErrorAction SilentlyContinue
  if ($p) { $lines += "[$k]"; $p.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS' } | ForEach-Object { $lines += $_.Name + '=' + $_.Value } }
}
$lines += ''
$lines += '== SSHD =='
$lines += (Get-CimInstance Win32_Service -Filter "Name='sshd'").PathName
$lines | Out-File -FilePath 'C:\server\cleanboot-recon.txt' -Encoding utf8
Write-Output 'RECON_DONE'
