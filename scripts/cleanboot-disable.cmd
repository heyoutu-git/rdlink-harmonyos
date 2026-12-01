@echo off
rem ============================================================
rem 188 SendInput bisection - ROUND 1: clean boot (services only)
rem Disable all 7 non-Microsoft services. Requires reboot after.
rem Original Start values recorded below (2026-10-03 reg dump):
rem   MySQL96=2  RDLinkConsole=2  RustDesk=2  RustDeskHbbr=2
rem   RustDeskHbbs=2  SogouWBSvc=3  Tailscale=2
rem Restore = cleanboot-restore.cmd
rem Run as: schtasks one-shot (admin) or elevated cmd
rem ============================================================
reg add "HKLM\SYSTEM\CurrentControlSet\Services\MySQL96" /v Start /t REG_DWORD /d 4 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Services\RDLinkConsole" /v Start /t REG_DWORD /d 4 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Services\RustDesk" /v Start /t REG_DWORD /d 4 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Services\RustDeskHbbr" /v Start /t REG_DWORD /d 4 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Services\RustDeskHbbs" /v Start /t REG_DWORD /d 4 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Services\SogouWBSvc" /v Start /t REG_DWORD /d 4 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Services\Tailscale" /v Start /t REG_DWORD /d 4 /f
echo === disable done, verify: ===
for %%s in (MySQL96 RDLinkConsole RustDesk RustDeskHbbr RustDeskHbbs SogouWBSvc Tailscale) do (
  reg query "HKLM\SYSTEM\CurrentControlSet\Services\%%s" /v Start | findstr Start
)
echo.
echo NOW REBOOT, log in at console, then run inject-v3 probe.
