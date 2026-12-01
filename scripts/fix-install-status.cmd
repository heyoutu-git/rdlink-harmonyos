@echo off
chcp 936 >nul
REM ==========================================================
REM RDLink  fix-install-status.cmd
REM
REM 背景: fork 的 APP_NAME = "RDLink"，但二进制文件名仍是 rustdesk.exe。
REM       is_installed() 判定 = metadata(<InstallLocation>\RDLink.exe).is_ok()
REM       点 GUI「安装」按钮走 install_me()，它用 app_name 派生清理命令
REM       (taskkill /F /IM RDLink.exe, sc delete RDLink)，
REM       实际进程叫 rustdesk.exe / 服务叫 RustDesk -> 杀不掉、删不掉，
REM       随后 copy 自身为 RDLink.exe 失败 => 注册表写了、exe 没落地
REM       => 每次启动都显示「未安装版本」横幅。
REM
REM 本脚本绕过 install_me，直接让 is_installed() 通过：
REM   1) 把源目录整套拷到 C:\Program Files\RDLink
REM   2) 拷一份 rustdesk.exe -> RDLink.exe（关键）
REM   3) 写 HKLM\...\Uninstall\RDLink 的 InstallLocation 等键值
REM
REM 用法: fix-install-status.cmd [源目录，默认 E:\RustDesk]
REM 例  : fix-install-status.cmd "C:\Program Files\RustDesk"
REM ==========================================================
set "SRC=%~1"
if "%SRC%"=="" set "SRC=E:\RustDesk"
set "DST=C:\Program Files\RDLink"
set "KEY=HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\RDLink"
set "VER=1.4.9"

echo SRC=%SRC%
echo DST=%DST%
echo.

if not exist "%SRC%\rustdesk.exe" (
  echo [ERROR] 源目录里找不到 rustdesk.exe
  goto :end
)

if not exist "%DST%" mkdir "%DST%"
if not exist "%DST%" (
  echo [ERROR] 无法创建 %DST%，需要管理员权限
  goto :end
)

REM --- 1) 整目录同步 ---
xcopy /Y /E /H /C /I /K /R "%SRC%\*" "%DST%\" >nul 2>&1
echo [1] xcopy done

REM --- 2) 关键一步：rustdesk.exe -> RDLink.exe ---
if exist "%DST%\rustdesk.exe" (
  copy /Y "%DST%\rustdesk.exe" "%DST%\RDLink.exe" >nul
)
if not exist "%DST%\RDLink.exe" (
  echo [ERROR] RDLink.exe 没生成，安装状态依旧为 false
  goto :end
)
echo [2] RDLink.exe ok

REM --- 3) 注册表 ---
reg add "%KEY%" /f /v InstallLocation  /t REG_SZ /d "%DST%" >nul
reg add "%KEY%" /f /v DisplayName     /t REG_SZ /d "RDLink" >nul
reg add "%KEY%" /f /v DisplayIcon     /t REG_SZ /d "%DST%\RDLink.exe" >nul
reg add "%KEY%" /f /v DisplayVersion  /t REG_SZ /d "%VER%" >nul
reg add "%KEY%" /f /v Version         /t REG_SZ /d "%VER%" >nul
reg add "%KEY%" /f /v Publisher       /t REG_SZ /d "RDLink" >nul
reg add "%KEY%" /f /v BuildDate       /t REG_SZ /d "2026-12-31 00:00" >nul
reg add "%KEY%" /f /v UninstallString /t REG_SZ /d "\"%DST%\RDLink.exe\" --uninstall" >nul
reg add "%KEY%" /f /v WindowsInstaller /t REG_DWORD /d 0 >nul
echo [3] registry done

reg query "%KEY%" /v InstallLocation
reg query "%KEY%" /v DisplayIcon
echo.
echo DONE. 关掉 RDLink 图形窗口重开即可，横幅消失。
echo 服务/配置/ID 全部不动。
timeout /t 3 >nul
:end
