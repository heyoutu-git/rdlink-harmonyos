#!/usr/bin/env bash
set -e
D="$(dirname "$0")"
scp -o ConnectTimeout=8 -o StrictHostKeyChecking=no "$D/fix-install-v2-188.cmd" ge@192.168.124.188:fix-install-v2-188.cmd
ssh -o ConnectTimeout=8 ge@192.168.124.188 "fix-install-v2-188.cmd"
