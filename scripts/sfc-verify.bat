@echo off
rem Local wrapper: sfc verify user32.dll on 188 (2026-10-03)
ssh -o BatchMode=yes ge@192.168.124.188 "sfc /verifyfile=C:\Windows\System32\user32.dll"
ssh -o BatchMode=yes ge@192.168.124.188 "sfc /verifyfile=C:\Windows\System32\win32kbase.sys"
