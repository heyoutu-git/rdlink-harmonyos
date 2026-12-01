@echo off
rem 188 新 dll 换装复核：md5 / 两处大小 / 服务状态
echo ===UP_MD5===
certutil -hashfile C:\Users\ge\agent0440\librustdesk.dll MD5
echo ===DST_RD===
for %%f in ("C:\Program Files\RDLink\librustdesk.dll") do echo RDLink %%~zf
echo ===SRC_RS===
for %%f in ("C:\Program Files\RustDesk\librustdesk.dll") do echo RustDesk %%~zf
echo ===SVC===
sc query RustDesk | findstr /c:"STATE"
echo ===PROC===
tasklist | findstr /i /c:"RDLink.exe" | more +0
echo ===DONE===
