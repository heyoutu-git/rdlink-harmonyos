@echo off
rem 复核装机 dll md5（与构建指纹 6bdf0cd0 对比）
certutil -hashfile "C:\Program Files\RDLink\librustdesk.dll" MD5 | findstr /r "^[0-9a-f][0-9a-f]"
