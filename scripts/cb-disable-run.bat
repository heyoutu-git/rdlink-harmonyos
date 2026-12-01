@echo off
rem Local wrapper: run remote cleanboot-disable.cmd on 188 (2026-10-03)
ssh -o BatchMode=yes ge@192.168.124.188 "cmd /c C:\server\cleanboot-disable.cmd"
