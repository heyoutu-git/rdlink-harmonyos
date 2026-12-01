#!/usr/bin/env bash
# 0.4.40 deploy: swap librustdesk.dll on 188 (service -> kill user procs -> copy -> restart)
set -x
HOST=ge@192.168.124.188
NEW=D:/WorkBuddy/RemoteConnection/agent-backup-0440/librustdesk.dll.new

scp -o BatchMode=yes "$NEW" "$HOST:C:/server/librustdesk.dll.new" || exit 1
ssh -o BatchMode=yes "$HOST" "net stop RustDesk" 2>&1 | tail -1
ssh -o BatchMode=yes "$HOST" "taskkill /f /im rustdesk.exe" 2>&1 | tail -1
sleep 2
ssh -o BatchMode=yes "$HOST" "copy /y C:\server\librustdesk.dll.new \"C:\Program Files\RustDesk\librustdesk.dll\"" 2>&1 | tail -1
ssh -o BatchMode=yes "$HOST" "net start RustDesk" 2>&1 | tail -1
sleep 3
ssh -o BatchMode=yes "$HOST" "sc query RustDesk" 2>&1 | grep -a STATE
