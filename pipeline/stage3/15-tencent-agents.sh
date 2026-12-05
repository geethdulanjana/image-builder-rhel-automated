#!/usr/bin/env bash
# Stage 3: Tencent Cloud Monitor and Cloud Security (CWP host security) agents.
# Owner decision: bake both into the golden image (option B). golden.sh launches the
# temp CVM with MonitorService and SecurityService enabled.
#  - Cloud Monitor (barad, stargate): Tencent installs it at launch on this image.
#  - Cloud Security (YunJing): Tencent does NOT auto-install it on this image (first run
#    2026-12-05: no install attempt). If missing after a short wait, install it with the
#    CWP console command (CWP > install agent > Linux), using the account install key
#    from SSM (CWP_KEY, prepended by golden.sh; never logged).
# Fails if either agent is not running at the end. Their world-writable files: E-01.
set -uo pipefail
CWP_URL=http://uo.yd.tencentyun.com/ydeyes_linux64.tar.gz   # from the CWP console

mon_ok() { [ -d /usr/local/qcloud/monitor/barad ] && pgrep -f barad_agent >/dev/null; }
sec_ok() { [ -d /usr/local/qcloud/YunJing ] && pgrep -x YDService >/dev/null; }

wait_for() {   # wait_for <check> <seconds>
  local i
  for i in $(seq 1 $(( $2 / 10 ))); do "$1" && return 0; sleep 10; done
  "$1"
}

wait_for mon_ok 600 || true
if ! wait_for sec_ok 120; then
  if [ -n "${CWP_KEY:-}" ]; then
    echo "Cloud Security agent missing: installing from $CWP_URL"
    work=$(mktemp -d /root/cwp.XXXXXX)        # /tmp is noexec (CIS)
    # The download sometimes answers HTTP 400 for a while after launch (seen on the
    # first run; same URL returned 200 later). Retry for up to 15 minutes.
    got=0
    for i in $(seq 1 30); do
      code=$(curl -sS -o "$work/ydeyes_linux64.tar.gz" -w "%{http_code}" -m 120 "$CWP_URL" || echo 000)
      if [ "$code" = 200 ] && tar -tzf "$work/ydeyes_linux64.tar.gz" >/dev/null 2>&1; then got=1; break; fi
      echo "download attempt $i: HTTP $code, retrying in 30s"
      sleep 30
    done
    if [ "$got" = 1 ]; then
      echo "downloaded $(stat -c %s "$work/ydeyes_linux64.tar.gz") bytes"
      ( cd "$work" && tar -zxf ydeyes_linux64.tar.gz \
        && ./self_cloud_install_linux64.sh -k="$CWP_KEY" ) > "$work/install.log" 2>&1
      rc=$?
    else
      echo "download failed after 30 attempts" > "$work/install.log"; rc=1
    fi
    tail -20 "$work/install.log"
    echo "installer exit code: $rc"
    rm -rf "$work"
    wait_for sec_ok 600 || true
  else
    echo "Cloud Security agent missing and no CWP_KEY (SSM secret empty)"
  fi
fi

echo "Cloud Monitor agent (barad): $(mon_ok && echo running || echo MISSING)"
echo "Cloud Security agent (YunJing): $(sec_ok && echo running || echo MISSING)"
ls /usr/local/qcloud/
ps -eo pid,user,comm | grep -Ei 'barad|sgagent|YD' | grep -v grep || true
mon_ok && sec_ok || { echo "Tencent agents not running"; exit 1; }