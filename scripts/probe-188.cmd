@echo off
chcp 936 >nul
set "PF=C:\Program Files"
set "SVC=C:\Program Files\RustDesk"
set "DST=C:\Program Files\RDLink"

echo === A: PF listing ===
dir /b "C:\Program Files"
echo === end A ===
echo.

echo === B: SVC existence ===
if exist "%SVC%" (echo SVC_EXISTS) else (echo SVC_MISSING)
echo.

echo === C: SVC top-level files ===
dir /b /a-d "C:\Program Files\RustDesk"
echo === end C ===
echo.

echo === D: SVC dotfiles/dirs ===
dir /b /ad "C:\Program Files\RustDesk"
echo === end D ===
echo.

echo === E: DST existence ===
if exist "%DST%" (echo DST_EXISTS) else (echo DST_MISSING)
echo.

echo === F: DST top-level files ===
dir /b /a-d "C:\Program Files\RDLink"
echo === end F ===
echo.

echo === G: exe probe ===
if exist "C:\Program Files\RustDesk\rustdesk.exe" (echo SVC_EXE_YES) else (echo SVC_EXE_NO)
if exist "C:\Program Files\RustDesk\RustDesk.exe" (echo SVC_EXE_CAPS_YES) else (echo SVC_EXE_CAPS_NO)
if exist "C:\Program Files\RustDesk\librustdesk.dll" (echo SVC_DLL_YES) else (echo SVC_DLL_NO)
if exist "C:\Program Files\RDLink\RDLink.exe" (echo DST_RDLINK_YES) else (echo DST_RDLINK_NO)
if exist "C:\Program Files\RDLink\librustdesk.dll" (echo DST_DLL_YES) else (echo DST_DLL_NO)
echo.

echo === H: rdlink-pkg probe ===
if exist "C:\Users\ge\rdlink-pkg\rustdesk.exe" (echo PKG_RUSTDESK_EXE_YES) else (echo PKG_RUSTDESK_EXE_NO)
if exist "C:\Users\ge\agent0440\librustdesk.dll" (echo NEW_DLL_YES) else (echo NEW_DLL_NO)
if exist "C:\Users\ge\agent0440" (echo NEWDIR_YES) else (echo NEWDIR_NO)
echo.

echo === I: service state ===
sc query RustDesk | findstr /i "STATE"
echo.

echo PROBE_DONE
