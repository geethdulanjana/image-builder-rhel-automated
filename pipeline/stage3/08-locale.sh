#!/usr/bin/env bash
# Stage 3: system locale. Fixes "Failed to set locale, defaulting to C.UTF-8" on the
# Tencent base: it sets a locale (e.g. en_US.UTF-8) whose language pack is not
# installed, and the temp CVM has no repository to install glibc-langpack-*.
# C.UTF-8 is built into glibc, so it always exists.
#   1. /etc/locale.conf -> LANG=C.UTF-8 (system default, login shells)
#   2. /etc/environment -> stale LANG/LC_* lines removed, LANG=C.UTF-8 (read by PAM,
#      so also TAT and other non-login shells)
# Runs on the temp CVM as root via TAT. Idempotent.
set -euo pipefail
LOC=C.UTF-8

echo "== before"
cat /etc/locale.conf 2>/dev/null || echo "(no /etc/locale.conf)"
grep -Ei '^\s*(LANG|LC_)' /etc/environment 2>/dev/null || echo "(no LANG/LC_* in /etc/environment)"
locale -a 2>/dev/null | tr '\n' ' '; echo
locale -a 2>/dev/null | grep -qixE 'c\.utf-?8' || { echo "ERROR: $LOC is not available on this system"; exit 1; }

echo "== 1. /etc/locale.conf"
printf 'LANG=%s\n' "$LOC" > /etc/locale.conf
chmod 0644 /etc/locale.conf; restorecon -F /etc/locale.conf

echo "== 2. /etc/environment"
touch /etc/environment
sed -i '/^\s*\(LANG\|LC_ALL\|LC_CTYPE\|LC_MESSAGES\|LC_COLLATE\)=/Id' /etc/environment
printf 'LANG=%s\n' "$LOC" >> /etc/environment
chmod 0644 /etc/environment; restorecon -F /etc/environment

echo "== after"
cat /etc/locale.conf
grep -Ei '^\s*(LANG|LC_)' /etc/environment
out=$(env -i LANG="$LOC" bash -lc 'locale' 2>&1)
echo "$out"
if grep -qi 'cannot set' <<<"$out"; then echo "ERROR: locale still not settable"; exit 1; fi
