# GSOC log forwarding (rsyslog) and the Tencent encryption-capable base image

Status: **built, not yet run** (2026-12). Owner of the configuration: InfoSec.

## 1. Requirements (InfoSec)

- Forward logs with rsyslog to the GSOC collector **172.29.31.11, TCP 514**.
- Configuration as a drop-in `/etc/rsyslog.d/60-gsoc-forward.conf`; `/etc/rsyslog.conf`
  unchanged (reference copy `/etc/rsyslog.conf.orig`).
- Selector: everything at `info` and above, plus all severities of `auth`, `authpriv`,
  `cron`; `mail` excluded. TCP only. Disk-assisted queue (`q_gsoc`, 1 GB, saved on
  shutdown), retry forever.
- Validate with `rsyslogd -N1` before restart (mandatory).
- Before sealing: stop rsyslog, remove `/var/lib/rsyslog/q_gsoc*` and
  `/var/lib/rsyslog/imjournal.state`.
- Each clone has a unique hostname and machine-id; clocks synchronised.

## 2. Implementation

| Requirement | Where |
|---|---|
| Steps 1-6 | `pipeline/stage3/35-gsoc-rsyslog.sh` (fails the build if rsyslog is missing or `rsyslogd -N1` reports errors) |
| Step 7 | `pipeline/stage3/90-cleanup.sh` (fails if state files remain) |
| Unique machine-id | cleanup empties `/etc/machine-id` (regenerated at first boot) |
| Unique hostname | cloud-init sets it per instance from Tencent metadata (e.g. `VM-78-5-redhat`) |
| Clock | chronyd with `time1/time2.tencentyun.com` (base image) |
| Tencent base image | A **separate** Red Hat Image Builder build (not our base): no `tmpadmin`, `cis-instance`, our `auditd.conf` or `cloud.cfg`. `run-golden` with `base_image=<img-id>` (any name). `05-base-check.sh` prints the image facts and checks the scanner is present (no build user: steps run as root via TAT, reports go to COS with pre-signed URLs); `10-disk.sh` skips non-LVM mounts; `25-satellite-client.sh` warns if sshd `AllowGroups` excludes `sshusers`; the scan gate decides |

## 3. Open points (answers needed before the first run)

1. **Selector line**: the text received was `.info;authpriv.;auth.;cron.;mail.none`
   (asterisks lost to formatting). Implemented as
   `*.info;authpriv.*;auth.*;cron.*;mail.none`. **InfoSec to confirm.**
2. **rsyslog in the Tencent base image**: our CIS base removed the `rsyslog` package and
   masked the service (CIS "journald and rsyslog not active together"). The temp CVM has
   no package repository, so `dnf install rsyslog` cannot run there. Check
   `rpm -q rsyslog` on the Tencent image. If missing: rebuild our base with rsyslog, or
   install the RPMs from the builder during Stage 3.
3. **CIS impact (confirmed)**: the rule *Ensure journald and rsyslog are not active together*
   passes only when exactly one logging service is active; journald is always active, so it
   cannot pass with rsyslog (no SSG remediation). Raw-CIS alternative: forward with
   systemd-journal-upload to a journal-remote receiver at GSOC and drop rsyslog. Earlier note: rsyslog-specific CIS rules may fail because the build-time
   remediation did not configure rsyslog. Expected: new exception E-08, E-02 reworded
   (GSOC uses rsyslog, not `systemd-journal-upload`). The scan gate will list them.
4. **Network**: can Prod / Non-Prod VPCs reach 172.29.31.11:514 (TCP)? The build VPC does
   not need to; messages queued during the build are removed in cleanup.
5. **Disk encryption**: must the golden pipeline's temp CVM use an encrypted system disk?
   Images created from encrypted disks are encrypted; sharing encrypted images to other
   accounts has KMS restrictions (to check with Tencent).
6. **What else did Tencent change** in the base image (kernel, dracut, cloud-init, agents)?
   Needed for the change record; the golden scan will show CIS effects.

## 4. Validation on a test clone (not the image)

```bash
systemctl is-active rsyslog
ss -tnp | grep 172.29.31.11
logger -p authpriv.notice "GSOC test $(hostname -f)"
journalctl -u rsyslog -n 20 --no-pager
ls -lh /var/lib/rsyslog/
hostnamectl
chronyc tracking
```
Expect: an established TCP session to 172.29.31.11:514, no rsyslog errors, no growing
`q_gsoc*` files (growing = delivery failing), unique hostname and machine-id, clock
synchronised. GSOC confirms the test message arrived under the clone's hostname.
