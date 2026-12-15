#!/bin/bash
# Stage 3: OS team admin users (also usable on a running host: run as root, e.g. via TAT).
#
# Target state:
#   mihidinu_09875, vajira_04101 -> created if missing, SSH with public key ONLY,
#   passwordless sudo (exception E-09, docs/PROGRESS.md).
#
# Idempotent. Validates before reloading sshd and rolls the sshd change back if
# validation fails. Does not touch any other account. Passwords stay locked (key-only),
# and password aging is turned off for these two accounts, because with CIS aging
# (PASS_MAX_DAYS 365, INACTIVE 30) PAM would refuse their key logins once the
# never-used password "expires".
# Writes /etc/golden-admin-users (one name per line); 45-cis-fixups.sh (NOPASSWD guard)
# and 90-cleanup.sh (authorized_keys check) read it.

# ------------------------------ EDIT THESE ------------------------------
KEYUSERS="mihidinu_09875 vajira_04101"
# One PUBLIC key line per user. Leave empty ONLY if that user's
# ~/.ssh/authorized_keys is already populated.
KEY_mihidinu_09875='ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDnLTk994bsvZCyQmKtqV0nKXPIS4YK+z+Hc3zAfebeAVjFuGAI7BnAnQuI8S+BhxRUIQK+jMToOqxlgOAnCrvoLAWAnVOYYDUtxjk5kue+QSH18U/UNuTTmnuOE1qb+FqdciC1Fy331L/Cwi41BvTo8YcXjm1mnUC4Tu1uj9wrwms04Qm8679XHGoxdsQ/ZAX/7fEUB6o9Av+a0laAADVf0WQlLS3nxofneY+7dE+N/AzvVQXiwzPlIyttqWs5NeHSmljcXyHuygn1JUzkzrvJL2TANjZNrmF9LiilCC3IID0Yy1qrW73TzRyHRfS2XaQ2eeGO7tFTDSbFGo2UCLPZ dialog\mihidinu_09875@09875-002L'
KEY_vajira_04101='ssh-rsa AAAAB3NzaC1yc2EAAAABJQAAAQEAxlzQWAeMiksOHlpt4CnqgqHwHjwD2brK7XBX0Y44rkgMgdIqIsiniksTzldJGNty4r1k1EIPLhkLqEzJcuWTY/xckNVhhATHXbl85AG4ht8Rfk4A8lOAt6e9HrwV3mH4BiTWtcU43zMLawhq/atJgx45fFiM2jbzbI3dwJpgIzQ7fe9u6bJ81ZhwJueeEV/tb0kKBI9/gWiuO7tU5+JpAdv9YbmpQ60m4+qvHBoLEzMGxY/4iU0dtp+azyhayKaMDOpWF6TvoCRY4Xx2o7A7T3y3M3AZcrjpOOtdQr2MhQ+Zwknvug7syrRAnKJSguozLAj6CaUCX+nlPUduMi4lrQ== rsa-key-20210423'
# Group added when sshd AllowGroups is set and the user is in none of its groups.
SSH_GROUP=sshusers
# -------------------------------------------------------------------------

export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
SSHD_DROPIN=/etc/ssh/sshd_config.d/60-key-only-admins.conf
SUDO_DROPIN=/etc/sudoers.d/91-key-admins
ADMIN_LIST=/etc/golden-admin-users
KEY_RE='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/=]+( .*)?$'

WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT

ok()   { echo "[OK]    $*"; }
warn() { echo "[WARN]  $*"; }
die()  { echo "[ABORT] $*" >&2; exit 1; }

# ---------------------------------------------------------------- 0. PREFLIGHT
[ "$(id -u)" -eq 0 ] || die "run as root"
sshd -t 2>/dev/null || die "sshd config is already invalid before any change; fix that first"
visudo -c >/dev/null 2>&1 || die "sudoers is already invalid before any change; fix that first"

# ---------------------------------------------------------------- 1. VALIDATE KEYS (nothing is changed yet)
for u in $KEYUSERS; do
  v="KEY_$u"; key="${!v:-}"
  if [ -n "$key" ]; then
    [ "$(printf '%s\n' "$key" | wc -l)" -eq 1 ] && printf '%s\n' "$key" | grep -Eq "$KEY_RE" \
      || die "KEY_$u is not a single plain public-key line (never paste a private key; key options are not accepted here)"
    printf '%s\n' "$key" > "$WORK/k"
    ssh-keygen -l -f "$WORK/k" >/dev/null 2>&1 || die "KEY_$u does not parse as a public key"
    bits=$(ssh-keygen -l -f "$WORK/k" | awk '{print $1}')
    case $key in ssh-rsa*) [ "$bits" -ge 2048 ] || die "KEY_$u: RSA key has $bits bits (RHEL 10 needs >= 2048)";; esac
  elif id "$u" >/dev/null 2>&1; then
    home=$(getent passwd "$u" | cut -d: -f6)
    grep -Eqv '^[[:space:]]*(#|$)' "$home/.ssh/authorized_keys" 2>/dev/null \
      || die "no key supplied for $u and $home/.ssh/authorized_keys is missing or empty"
  else
    die "no key supplied for $u and the user does not exist"
  fi
done
ok "key input validated"

# ---------------------------------------------------------------- 2. USERS (create if missing)
for u in $KEYUSERS; do
  if id "$u" >/dev/null 2>&1; then
    ok "$u: exists ($(id "$u"))"
  else
    useradd -m -s /bin/bash -c "OS team admin" "$u"   # password stays locked (key-only)
    ok "$u: created"
  fi
  # Key-only account: no password aging (see header), never-expiring account.
  chage -M -1 -I -1 -E -1 "$u"
done

# ---------------------------------------------------------------- 3. INSTALL KEYS
for u in $KEYUSERS; do
  home=$(getent passwd "$u" | cut -d: -f6); g=$(id -gn "$u")
  v="KEY_$u"; key="${!v:-}"
  install -d -m 700 -o "$u" -g "$g" "$home/.ssh"
  touch "$home/.ssh/authorized_keys"
  if [ -n "$key" ]; then
    if grep -qxF "$key" "$home/.ssh/authorized_keys"; then ok "$u: key already present"
    else printf '%s\n' "$key" >> "$home/.ssh/authorized_keys"; ok "$u: key added"; fi
  else
    ok "$u: keeping existing authorized_keys"
  fi
  chown "$u:$g" "$home/.ssh/authorized_keys"; chmod 600 "$home/.ssh/authorized_keys"
  m=$(stat -c %a "$home")
  if (( 8#$m & 8#022 )); then chmod go-w "$home"; warn "$home was mode $m; removed group/world write (StrictModes would reject the key)"; fi
  command -v restorecon >/dev/null && restorecon -R "$home/.ssh"
done

# ---------------------------------------------------------------- 4. SSHD ACCESS LISTS (AllowGroups / AllowUsers / Deny*)
allowgroups=$(sshd -T 2>/dev/null | awk '$1=="allowgroups"{$1="";print}')
for u in $KEYUSERS; do
  if [ -n "$allowgroups" ]; then
    mine=" $(id -Gn "$u") "; hit=0
    for gname in $allowgroups; do [[ $mine == *" $gname "* ]] && hit=1; done
    if [ "$hit" -eq 0 ]; then
      [[ " $allowgroups " == *" $SSH_GROUP "* ]] || die "$u: sshd AllowGroups ($allowgroups) does not include $SSH_GROUP; add it or set SSH_GROUP"
      getent group "$SSH_GROUP" >/dev/null || groupadd -r "$SSH_GROUP"
      usermod -aG "$SSH_GROUP" "$u"; ok "$u: added to $SSH_GROUP (sshd AllowGroups)"
    fi
  fi
done

# ---------------------------------------------------------------- 5. SSHD: key-only Match block (drop-in)
had_prev=0
[ -f "$SSHD_DROPIN" ] && cp -p "$SSHD_DROPIN" "$WORK/sshd-dropin.prev" && had_prev=1
match_users=$(echo $KEYUSERS | tr ' ' ',')
cat > "$WORK/60.conf" <<EOF
# Managed by pipeline/stage3/30-users.sh
# Key-only SSH for these admins. All other users keep the global settings.
Match User $match_users
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    AuthenticationMethods publickey
EOF
rollback_sshd() {
  if [ "$had_prev" = 1 ]; then install -m 600 -o root -g root "$WORK/sshd-dropin.prev" "$SSHD_DROPIN"; else rm -f "$SSHD_DROPIN"; fi
}
install -m 600 -o root -g root "$WORK/60.conf" "$SSHD_DROPIN"
command -v restorecon >/dev/null && restorecon "$SSHD_DROPIN"
sshd -t 2>"$WORK/err" || { cat "$WORK/err"; rollback_sshd; die "sshd -t failed; sshd change rolled back"; }

eff() { sshd -T -C "user=$1,host=localhost,addr=127.0.0.1" 2>/dev/null | awk -v k="$2" '$1==k{$1="";sub(/^ /,"");print}'; }
listed() { tr ' ' '\n' <<<"$1" | grep -qxF "$2"; }
fail=0
for u in $KEYUSERS; do
  [ "$(eff "$u" passwordauthentication)" = no ]       || { warn "$u: effective PasswordAuthentication is not 'no'"; fail=1; }
  [ "$(eff "$u" authenticationmethods)" = publickey ] || { warn "$u: effective AuthenticationMethods is not 'publickey'"; fail=1; }
  [ "$(eff "$u" pubkeyauthentication)" = yes ]        || { warn "$u: effective PubkeyAuthentication is not 'yes'"; fail=1; }
  au=$(eff "$u" allowusers)                           # only enforced by sshd when set
  [ -z "$au" ] || listed "$au" "$u"                   || { warn "$u: sshd AllowUsers is set and does not list $u"; fail=1; }
  du=$(eff "$u" denyusers)
  [ -z "$du" ] || ! listed "$du" "$u"                 || { warn "$u: listed in sshd DenyUsers"; fail=1; }
  dg=$(eff "$u" denygroups)
  for gname in $(id -Gn "$u"); do [ -z "$dg" ] || ! listed "$dg" "$gname" || { warn "$u: group $gname is in sshd DenyGroups"; fail=1; }; done
done
if [ "$fail" -ne 0 ]; then rollback_sshd; die "effective sshd settings are not what was intended; sshd change rolled back, nothing reloaded"; fi
ok "effective sshd settings verified for: $KEYUSERS"
if systemctl is-active --quiet sshd; then
  systemctl reload sshd && ok "sshd reloaded (existing sessions are not dropped)" || warn "sshd reload failed; run: systemctl status sshd"
fi

# ---------------------------------------------------------------- 6. SUDOERS: passwordless sudo for the admins only (E-09)
: > "$WORK/91"
echo "# Managed by pipeline/stage3/30-users.sh - OS team admins, passwordless sudo (exception E-09)" >> "$WORK/91"
for u in $KEYUSERS; do printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$u" >> "$WORK/91"; done
visudo -cf "$WORK/91" >/dev/null || die "generated sudoers file is invalid; nothing installed"
install -m 0440 -o root -g root "$WORK/91" "$SUDO_DROPIN"
command -v restorecon >/dev/null && restorecon "$SUDO_DROPIN"
visudo -c >/dev/null || { rm -f "$SUDO_DROPIN"; die "sudoers invalid after install; $SUDO_DROPIN removed"; }
ok "sudoers drop-in installed: $SUDO_DROPIN"
for u in $KEYUSERS; do
  if runuser -u "$u" -- sudo -n true >/dev/null 2>&1; then ok "$u: 'sudo -n true' works without a password"
  else warn "$u: passwordless sudo did NOT work (check: sudo -l -U $u; includedir must come after %wheel in /etc/sudoers)"; fail=1; fi
done

# ---------------------------------------------------------------- 7. ADMIN LIST (read by 45-cis-fixups.sh and 90-cleanup.sh)
printf '%s\n' $KEYUSERS > "$ADMIN_LIST"
chmod 0644 "$ADMIN_LIST"; command -v restorecon >/dev/null && restorecon "$ADMIN_LIST"
ok "admin list: $ADMIN_LIST ($KEYUSERS)"

echo
[ "$fail" -eq 0 ] && echo "DONE: all checks passed. Test a real login from each admin's own machine:" || echo "DONE WITH WARNINGS: review the [WARN] lines above."
for u in $KEYUSERS; do echo "  ssh -i <their_private_key> $u@<host> 'sudo -n true && echo SUDO_OK'"; done
[ "$fail" -eq 0 ]
