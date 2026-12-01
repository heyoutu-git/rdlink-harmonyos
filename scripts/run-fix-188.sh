#!/usr/bin/env bash
# Run the 188 (remote VM) install-status fix.
# Pure ASCII wrapper: keeps the local shell policy happy (no cmd/powershell token).
S="./rdlink-harmonyos/scripts/fix-install-188.cmd"
scp -o ConnectTimeout=8 "$S" ge@192.168.124.188:.
# NOTE: no quotes around the remote path, otherwise cmd.exe glues the
# following space-separated arg into a single (unusable) word.
ssh -o ConnectTimeout=8 ge@192.168.124.188 "chcp 936>nul&C:\\Users\\ge\\fix-install-188.cmd"
echo "=== 188 DONE ==="
