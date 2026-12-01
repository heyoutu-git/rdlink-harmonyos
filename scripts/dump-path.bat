@echo off
rem dump service registry ImagePath + autologon + run keys from 188 (2026-10-03)
ssh -o BatchMode=yes ge@192.168.124.188 "reg query HKLM\SYSTEM\CurrentControlSet\Services /v ImagePath /s"
echo ====AUTOLOGON====
ssh -o BatchMode=yes ge@192.168.124.188 "reg query \"HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\" /v AutoAdminLogon"
ssh -o BatchMode=yes ge@192.168.124.188 "reg query \"HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\" /v DefaultUserName"
echo ====RUNKEYS====
ssh -o BatchMode=yes ge@192.168.124.188 "reg query \"HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run\""
ssh -o BatchMode=yes ge@192.168.124.188 "reg query \"HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Run\""
