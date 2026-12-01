@echo off
rem Local wrapper: run remote cleanboot-restore.cmd on 188 (2026-10-03)
ssh -o BatchMode=yes ge@192.168.124.188 "cmd /c C:\server\cleanboot-restore.cmd"
