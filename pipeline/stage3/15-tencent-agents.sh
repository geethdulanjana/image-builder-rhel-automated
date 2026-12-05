#!/usr/bin/env bash
# Stage 3: Tencent Cloud Monitor agent (baked into the golden image).
# Tencent installs it at launch because golden.sh starts the temp CVM with
# MonitorService enabled. It identifies itself with each instance's own metadata
# (no key), so cloned instances report to their own account.
#   Cloud Monitor: /usr/local/qcloud/monitor/barad (+ /usr/local/qcloud/stargate)
# Its world-writable files are covered by exception E-01.
#
# Cloud Security (CWP host security) is NOT installed (owner decision 2026-12-05):
# its install key ties the agent to the account that owns the key, so a baked agent
# would report every Prod/Non-Prod instance to the Central account. Pending the
# InfoSec decision on CWP multi-account management (docs/PROGRESS.md, open items).
set -uo pipefail
mon_ok() { [ -d /usr/local/qcloud/monitor/barad ] && pgrep -f barad_agent >/dev/null; }
for i in $(seq 1 60); do mon_ok && break; sleep 10; done
echo "Cloud Monitor agent (barad): $(mon_ok && echo running || echo MISSING)"
ls /usr/local/qcloud/
ps -eo pid,user,comm | grep -Ei 'barad|sgagent' | grep -v grep || true
mon_ok || { echo "Cloud Monitor agent not running after 10 min"; exit 1; }