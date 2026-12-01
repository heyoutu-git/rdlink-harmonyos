@echo off
rem ============================================================
rem 188 SendInput bisection - RESTORE services to original Start
rem Values recorded 2026-10-03 from reg dump (pre-experiment):
rem   MySQL96=2 RDLinkConsole=2 RustDesk=2 RustDeskHbbr=2
rem   RustDeskHbbs=2 SogouWBSvc=3 Tailscale=2
rem Run after the bisection probe, then reboot.
rem ============================================================
reg add "HKLM\SYSTEM\CurrentControlSet\Services\MySQL96" /v Start /t REG_DWORD /d 2 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Services\RDLinkConsole" /v Start /t REG_DWORD /d 2 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Services\RustDesk" /v Start /t REG_DWORD /d 2 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Services\RustDeskHbbr" /v Start /t REG_DWORD /d 2 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Services\RustDeskHbbs" /v Start /t REG_DWORD /d 2 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Services\SogouWBSvc" /v Start /t REG_DWORD /d 3 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Services\Tailscale" /v Start /t REG_DWORD /d 2 /f
echo === restore done, verify: ===
for %%s in (MySQL96 RDLinkConsole RustDesk RustDeskHbbr RustDeskHbbs SogouWBSvc Tailscale) do (
  reg query "HKLM\SYSTEM\CurrentControlSet\Services\%%s" /v Start | findstr Start
)
echo.
echo NOW REBOOT to bring services back.
