#!/usr/bin/env bash
# Stage 3: Tencent Cloud Monitor and Cloud Security (host security) agents.
# Owner decision: bake both into the golden image (option B). Tencent installs them at
# launch because golden.sh starts the temp CVM with MonitorService and SecurityService
# enabled. This step waits until both are installed and running, and fails otherwise.
#   Cloud Monitor:  /usr/local/qcloud/monitor/barad  (+ /usr/local/qcloud/stargate)
#   Cloud Security: /usr/local/qcloud/YunJing         (processes YDService / YDLive)
# Their world-writable files are covered by exception E-01.
set -uo pipefail
check() {
  mon=0; sec=0
  [ -d /usr/local/qcloud/monitor/barad ] && pgrep -f barad_agent >/dev/null && mon=1
  [ -d /usr/local/qcloud/YunJing ] && pgrep -x YDService >/dev/null && sec=1
}
for i in $(seq 1 90); do
  check
  [ "$mon" = 1 ] && [ "$sec" = 1 ] && break
  sleep 10
done
echo "Cloud Monitor agent (barad): $([ "$mon" = 1 ] && echo running || echo MISSING)"
echo "Cloud Security agent (YunJing): $([ "$sec" = 1 ] && echo running || echo MISSING)"
ls /usr/local/qcloud/
ps -eo pid,user,comm | grep -Ei 'barad|sgagent|YD' | grep -v grep || true
[ "$mon" = 1 ] && [ "$sec" = 1 ] || { echo "Tencent agents not running after 15 min"; exit 1; }