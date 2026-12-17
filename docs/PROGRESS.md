# Hardened RHEL Image Pipeline for Tencent Cloud: Progress

| | |
|---|---|
| Owner | Geeth Dulanjana (Cloudops) |
| Last updated | 2026-12-05 |
| Current focus | RHEL 10.2 regular CVM image (TKE image paused) |
| Status | Stages 1-5 automated and verified. Base: L2 `rhel10-cvm-cis-l2-v1.0.4` (L1 v1.0.8 fallback). Golden L2 image with Satellite client verified: first-boot registration, first scan 417/0, Satellite SSH job scan 417/0, weekly job. Test Satellite 6.19 (evaluation). Pending: InfoSec sign-off E-01..E-06, real Non-Prod/Prod Satellites, agents/users placeholders, Stage 6 (distribution). |

This document is the running record of the project: what is built, why it was
built that way, what was tested, and what is still open. Update it at the end
of each work step (see [Changelog](#9-changelog)).

---

## 1. Goal

Replace the manual process for producing CIS-hardened RHEL images on Tencent
Cloud with an automated, repeatable pipeline.

| Variant | OS | Used for | Status |
|---|---|---|---|
| CVM | RHEL 10.2 | Regular Tencent CVM virtual machines | **In progress**: L1 base v1.0.8 done; L2 base started |
| TKE | RHEL 9.8 | TKE worker nodes | Paused (base build works) |

Every image must be CIS hardened and must carry the InfoSec-mandated Trend Micro
Deep Security agent (installed, activated per instance).

## 2. The process: before and after

### Manual process (today)

```mermaid
flowchart LR
  A[Image Builder console<br/>pick packages + CIS] --> B[Download qcow2<br/>to laptop]
  B --> C[Upload to COS<br/>by hand]
  C --> D[Import image<br/>in console]
  D --> E[Launch temp server<br/>install agents, users, extra hardening]
  E --> F[Snapshot = golden image]
  F --> G[SCP allow-list +<br/>share to Prod / Non-Prod]
```

### Target pipeline

```mermaid
flowchart LR
  S1[1. Build base image<br/>Red Hat Image Builder API] --> S2[2. Upload to COS<br/>+ ImportImage]
  S2 --> S3[3. Temp CVM<br/>agents, users, hardening]
  S3 --> S4[4. OpenSCAP scan gate<br/>+ cleanup]
  S4 --> S5[5. CreateImage<br/>golden image]
  S5 --> S6[6. Share, approve,<br/>SCP allow-list]

  classDef done fill:#c8e6c9,stroke:#2e7d32;
  classDef todo fill:#eeeeee,stroke:#9e9e9e;
  class S1,S2 done;
  class S3,S4,S5,S6 todo;
```

| # | Stage | Status |
|---|---|---|
| 1 | Build the base qcow2 with Red Hat Image Builder | **Done, automated** |
| 2 | Upload to COS, import as a Tencent custom image | **Done, automated** |
| 3 | Temp CVM: SOC agents, OS team users, extra hardening | **Done, verified** (second golden image) ([stage3-design.md](stage3-design.md)); disk layout done, agents/users/hardening placeholders |
| 4 | OpenSCAP scan gate, cleanup before snapshot | **Done, verified** (second golden image) (`stage3/80-scan.sh`, `90-cleanup.sh`) |
| 5 | Stop temp CVM, `CreateImage`, terminate temp CVM | **Done, verified** (second golden image) (`golden.sh`) |
| 6 | Share to Non-Prod, test, approve, share to Prod, SCP | **Design in review**: [release-pipeline-design.md](release-pipeline-design.md) (trigger on new RHSA, rebuild base + golden, smoke test, e-mail, approval, distribution) |

## 3. What is built

### 3.0 Repository layout

```
image-builder-rhel-automated/
├── README.md
├── docs/PROGRESS.md          this document
├── infra/                    Terraform: VPC, builder, COS, CAM, SSM, TAT, test CVM
│   └── scripts/builder-bootstrap.sh
├── modules/                  Terraform modules used by infra/ (vpc, route-tables, security-group, cvm, cam, cos, ssh-keypair)
└── pipeline/                 code the builder pulls and runs
    ├── run-pipeline.sh, build-image.sh, import-to-tencent.sh, tat-invoke.sh, build-image.ps1
    ├── request-rhel10-cvm.json, request-rhel9-tke.json
    ├── ansible/site.yml
    └── files/ds-activate.*   kept for Stage 3
```
### 3.1 Infrastructure (Terraform, `infra/`)

```mermaid
flowchart TB
  subgraph TC[Tencent Cloud ap-singapore, Central account]
    subgraph VPC[VPC 172.30.78.0/25, no NAT, no public IPs]
      subgraph AZ1[Subnet az1 172.30.78.0/26, ap-singapore-1]
        B[Builder CVM<br/>RHEL 10.2, img-96b3wkl3<br/>Ansible, tccli, coscli, oscap]
        T[Test CVM<br/>optional, from imported image]
      end
      subgraph AZ2[Subnet az2 172.30.78.64/26, ap-singapore-2]
        X[spare]
      end
    end
    COS[(COS bucket<br/>rhel-img-pipeline-1452370164<br/>images/ expire after 30 days)]
    SSM[(SSM secrets<br/>Red Hat offline token<br/>SSH private key)]
    TAT[TAT command<br/>run-pipeline]
    CAM[CAM role on builder<br/>CVM image, COS bucket, SSM read, TAT]
    IMG[Custom images]
  end
  GH[GitHub repo<br/>image-builder-rhel-automated] -->|git pull each run| B
  TAT -->|runs as root| B
  B -->|role creds| CAM
  B --> COS
  B --> SSM
  COS -->|pre-signed URL| IMG
  B -.->|SSH tmpadmin| T
```

| Resource | Purpose |
|---|---|
| VPC + 2 private subnets (AZ 1 and 2) | Isolated build network from the IPAM range. AZ 2 is spare. |
| Security group | SSH only from inside the VPC. All outbound allowed. |
| Builder CVM | Runs the pipeline. Private IP only. Bootstrap installs the tools. |
| CAM role | Gives the builder temporary credentials. No static keys on the box. |
| COS bucket | Staging for qcow2 files before import. Private. |
| SSM secret: Red Hat token | Created by Terraform. **Value added by hand**, so it never enters Terraform state. |
| SSM secret: SSH key | Generated by Terraform. Used to log in as `tmpadmin` on test instances. |
| SSM secret: tmpadmin password hash | Created by Terraform, **value (SHA-512 hash from `openssl passwd -6`) added by hand**. Gives `tmpadmin` a password so `sudo` works on test images. |
| TAT command | Runs the pipeline on the builder with parameters. |
| Test CVM (optional) | `terraform apply -var test_image_id=img-...` to test an imported image. |

### 3.2 Pipeline (`pipeline/`)

```mermaid
sequenceDiagram
  participant Op as Operator (TAT console)
  participant B as Builder CVM
  participant GH as GitHub
  participant SSM
  participant RH as Red Hat Image Builder
  participant COS
  participant CVM as Tencent CVM API

  Op->>B: Run TAT command (variant, dry_run)
  B->>GH: git fetch + checkout
  B->>SSM: Get Red Hat token (CAM role)
  B->>CVM: DescribeImportImageOs (check OS name/version)
  B->>RH: POST compose, poll every 30 s
  RH-->>B: qcow2 + sha256
  B->>COS: Upload qcow2 (coscli, CAM role)
  B->>COS: Create pre-signed URL (6 h)
  B->>CVM: ImportImage (Redhat 10, pre-signed URL)
  B->>CVM: DescribeImages until NORMAL
  B-->>Op: Image ID
```

| File | Role |
|---|---|
| `run-pipeline.sh` | TAT entry point. Reads the token from SSM, runs the playbook, logs to `/var/log/image-pipeline/`. |
| `ansible/site.yml` | Orchestrates the steps above. Variants `cvm` and `tke`. |
| `build-image.sh` | Red Hat Image Builder API client (build, status, render, schema). |
| `import-to-tencent.sh` | `check-os`, `upload`, `import`, `wait`, `run`. |
| `request-rhel10-cvm.json` | Base image definition for RHEL 10.2 (packages, CIS L1, partitions, services). |
| `tat-invoke.sh` | Optional: start the TAT command from a shell and wait for the result. |

### 3.3 How to run

1. Change code, `git push` to `main`.
2. TAT console, command `rhel-img-pipeline-shared-run-pipeline`, run on the builder:
   - `variant=cvm`, `dry_run=1`: checks, build, upload, ImportImage dry run.
   - `variant=cvm`, `dry_run=0`: real import, waits for the image.
3. Test: `terraform apply -var test_image_id=<img-id>`, then `terraform output test_cvm_ssh`
   and run the printed commands on the builder.
4. Remove the test CVM: `terraform apply -var test_image_id=""`.

## 4. Key decisions and reasoning

| Decision | Reasoning |
|---|---|
| Hosted Red Hat Image Builder API for the base image | Same tool as the manual process, CIS remediation applied at build time, no local build host needed. |
| One builder CVM, driven by TAT | TAT runs as root, keeps output, needs no inbound SSH or bastion. A long build survives a dropped session. |
| Ansible playbook calling small bash scripts | Scripts can be run and tested on their own. The playbook gives ordering, checks and readable output. |
| Pipeline code pulled from Git on every run | No more copying zip files to the builder. Every run logs the exact commit it used. |
| CAM role for all Tencent access (`tccli --use-cvm-role`, coscli `CvmRole` mode) | No long-lived keys on disk or in the repo. |
| Red Hat token in SSM, value set by hand | Token stays out of Git, logs and Terraform state. |
| No NAT gateway | Requested by the owner. Note: the builder still needs a path to Red Hat, GitHub and package repos. |
| Pre-signed COS URL for ImportImage | The bucket is private. ImportImage rejected the plain object URL. |
| `tmpadmin` user with the Terraform SSH key, test images only | CIS blocks root SSH. Needed to test the image. Removed in Stage 3 before the golden image. |
| File contents sent base64-encoded in the Image Builder request | Red Hat's Akamai filter blocks plain script/config text. The API's `data_encoding: base64` avoids this. |

## 5. Verification results: RHEL 10.2 base image

First tested on v1.0.0 (`img-cxewgwlm`), re-checked on **v1.0.3** (current base image),
both imported by the pipeline and tested on a 50 GB CVM.

| Check | Result |
|---|---|
| OS / kernel | RHEL 10.2 (Coughlan), `6.12.0-211.74.1.el10_2` |
| Login | `tmpadmin` with the SSH key from SSM: **works**. `sudo` with the password from SSM: **works** (v1.0.2+) |
| cloud-init | Done, no errors. v1.0.3: `DataSourceConfigDrive [local]` from `/etc/cloud/cloud.cfg` (`datasource_list: [ConfigDrive, None]`, `disable_root: true`, `ssh_pwauth: false`). "degraded" only means deprecation warnings from Tencent's metadata. |
| Kernel arguments | `audit=1 audit_backlog_limit=8192` present (CIS audit requirements) |
| SELinux | Enforcing |
| Services | sshd, chronyd, auditd, rsyslog, crond, firewalld all active (up to v1.0.4; from v1.0.5 rsyslog is masked, journald only) |
| Time | UTC, synchronised |
| Partitions | 7 LVs as requested: `/` 10G, `/home` 2G, `/tmp` 2G, `/var` 8G, `/var/log` 4G, `/var/log/audit` 2G, `/var/tmp` 2G |
| Mount options | `/tmp`, `/var/tmp`, `/var/log`, `/var/log/audit`: `nodev,nosuid,noexec`. `/home`, `/var`: `nodev,nosuid`. Matches CIS L1. |
| Disk growth | **Gap:** disk is 50 GB but the LVM partition stays 30 GB. 20 GB unused. |
| OpenSCAP scan | Not run yet (needs root; planned for Stage 4) |

### Tencent image inspection (console)

| Item | Result | Decision |
|---|---|---|
| CloudinitConfig | **Passes in v1.0.3.** Earlier: `datasource_list` has no ConfigDrive | **Fixed (v1.0.3):** the check reads only `/etc/cloud/cloud.cfg` (a `cloud.cfg.d/` file worked for cloud-init in v1.0.2 but not for the check). The build now installs `pipeline/files/cloud.cfg`: RHEL 10 default + `datasource_list: [ ConfigDrive, None ]` + `scripts-user` spelled with a hyphen. Tencent sample values `disable_root: 0` / `ssh_pwauth: 1` not used (fail CIS). |
| Selinux | Enabled | **Keep enabled.** CIS requires it; the image boots fine. Accepted exception, do not use auto-repair. |
| SupportBareMachine | Unsupported | Ignore. Only for bare-metal instances. |
| Grub, Virtio, Fstab, OnlineResizeFS, CloudInit, Network, TimeSync | Normal | None |

### CIS scan: Level 1 vs Level 2 (v1.0.3, OpenSCAP on the test CVM)

The image is built with **CIS Level 1 Server** (`cis_server_l1`). The same image was
scanned against Level 2 Server (`cis`) to see what moving to L2 would mean.

| Profile | Pass | Fail |
|---|---|---|
| CIS L1 Server (built with) | 300 | 8 |
| CIS L2 Server | 328 | 93 |

L2 failures, grouped:

| Group | Rules | Effect if applied | Proposed |
|---|---|---|---|
| Audit rules (file, syscall, privileged-command, time, module, login events) | ~75 | Much more audit data; small CPU cost; `-e 2` makes rules immutable until reboot | Adopt. Main security value of L2. Size `/var/log/audit` up (now 2 GB). |
| auditd disk actions (`space_left`, `admin_space_left`, `disk_full`, `disk_error`, `max_log_file_action`) | 5 | Can halt the server or drop to single user when the audit disk fills | Needs decision. Prefer alert + `keep_logs` with a bigger partition, or accept halt. |
| SSH: no forwarding, no GSSAPI, `AllowUsers/AllowGroups` | 3 | Breaks SSH tunnels; wrong allow-list locks users out | Adopt forwarding/GSSAPI. Allow-list with the OS team user design. |
| Kernel modules / sysctl: overlayfs, squashfs, udf, IPv4 forwarding | 4 | Overlayfs and forwarding off break containers (TKE, Docker) | Adopt for regular CVM only. Exception for TKE. |
| GRUB boot loader password | 1 | Console recovery needs the password | Needs decision (password in SSM, or documented exception). |
| Logging: journald and rsyslog not both active, `systemd-journal-remote` | 2 | Pick one log path | Decide with SOC (which agent reads logs). |
| Packages / accounts: postfix, sequoia-sq, DNF weak deps, root lockout, password ages, init-file modes, world-writable files, sudo NOPASSWD | ~10 | Mostly low impact | Most fixable in build or Stage 3. Several overlap with the 8 L1 failures. |

The 8 **L1** failures (these matter whatever level is chosen):

| Rule | Cause | Fix | Status |
|---|---|---|---|
| Install sequoia-sq package | Package not in the request | Added to `packages` | v1.0.4 |
| Set existing passwords maximum age | `root` gets a password from **Tencent at launch** (last change = launch day) with max age 99999 | `cis-instance.service` runs `chage --maxdays 365 root` on every boot after cloud-init | v1.0.5 failed (SELinux, see section 6). **Verified v1.0.6** (`cis-instance.service` succeeds on first boot) |
| User initialization files mode 0740 or less | `/etc/skel` dotfiles were 0644 and are copied into every new home (e.g. `cloud-user` at launch) | `/etc/skel/.bash_logout`, `.bash_profile`, `.bashrc` installed with mode 0640 | **Verified v1.0.5** (files 0640; `tmpadmin`'s own files may still be 0644; it is removed in Stage 3) |
| Boot loader password in grub2 | The Image Builder `grub.cfg` does not load `/boot/grub2/user.cfg` (no `01_users` section), so a password file alone is not enforced. Fixing it means regenerating `grub.cfg` with `grub2-mkconfig` on every instance. | **Exception E-03** (owner decision: avoid changing the boot configuration) | Exception |
| journald and rsyslog not active together | Request enabled rsyslog | **Follow CIS:** rsyslog removed from packages and **masked**; journald is the log path | **Verified v1.0.5** (rsyslog inactive). SOC review pending. |
| Install systemd-journal-remote | Same | Added to `packages` (forwarding to a log server configured later with SOC) | v1.0.5 |
| No world-writable files | `/etc/uuid` and files under `/usr/local/qcloud/` created by **Tencent monitor/security agents installed at launch**. With agents off, only `/etc/uuid` (0666, written by Tencent first-boot setup, no package owner) | `/etc/uuid`: `cis-instance.service` runs `chmod o-w`. Agent files: **exception E-01** | **Verified v1.0.6** / Exception |
| Limit users' SSH access | No `AllowGroups` in sshd | `/etc/ssh/sshd_config.d/10-cis-allowgroups.conf`: `AllowGroups wheel sshusers`; group `sshusers` created; `cloud-user` joins it via `cloud.cfg` | **Verified v1.0.5** (`sshd -T`: allowgroups wheel, sshusers; cloud-user in sshusers) |

### CIS L1 design notes

**Approach.** Fix every CIS Level 1 failure first. Anything that cannot be fixed is a
written exception in the register below. Level 2 comes after L1 is clean.

**Where fixes live.** As much as possible in the base image build (Stage 1): files are
sent base64-encoded in the Image Builder request (`"data": "@file:<path>"` refers to
`pipeline/files/<path>`). Settings that only exist on a running instance (the root
password Tencent sets at launch) are applied by `cis-instance.service`, a oneshot unit
baked into the image that runs after cloud-init on every boot.

**GRUB boot loader password: not used (exception E-03).**
- Tried in v1.0.5/v1.0.6: PBKDF2 hash from SSM, staged in `/etc/default/grub-cis-user.cfg`
  (Image Builder may not write under `/boot`) and installed as `/boot/grub2/user.cfg` by
  `cis-instance.service`. The file installed correctly, but the scan still failed:
  the `grub.cfg` that Image Builder generates has no section that loads `user.cfg`, so
  GRUB never asks for the password.
- The only fix is regenerating `grub.cfg` with `grub2-mkconfig` on each instance. That
  changes the boot configuration Image Builder and Tencent rely on, so the owner chose an
  exception instead.
- Kept for later: the SSM secret `rhel-img-pipeline-shared-grub-pw-hash` and the
  `__GRUB2_USER_CFG__` render support. To re-enable: add the file entry back to the
  request, the install step back to `cis-instance.service`, and regenerate `grub.cfg`.
**SSH access limit.** Only members of `wheel` or `sshusers` can log in over SSH.
`cloud-user` (Tencent key injection) is in `sshusers`; `tmpadmin` is in `wheel`.
OS team users must be added to `sshusers` (or `wheel` for admins). A user outside these
groups is refused even with a valid key.

**Logging.** CIS L1 for RHEL 10 wants one log path: journald, with `systemd-journal-remote`
available for forwarding. rsyslog is masked. **SOC review pending:** if the SOC agent or
Deep Security log inspection needs rsyslog files (`/var/log/messages`, `/var/log/secure`),
rsyslog comes back and the two rules become a written exception.

### CIS exception register

| ID | Rule | Scope | Reason | Compensating control | Approved by | Review |
|---|---|---|---|---|---|---|
| E-01 **reopened 2026-12** (owner decision: no periodic re-fix) | No world-writable files (`file_permissions_unauthorized_world_writable`) | Running instances from golden images; **only** Tencent Cloud Monitor logs under `/usr/local/qcloud/monitor/` (e.g. `barad/log/dispatcher.log`, `executor.log`). Not in the build gate: the image itself passes. | The Cloud Monitor agent (barad), required in Prod, recreates its log files as 0666 while it runs. `cis-golden-boot.service` removes world write at every boot, but files recreated later stay 0666 until the next boot. The owner chose not to re-fix on a timer. Lasting fix needs Tencent (agent creating logs without world write). | Files are agent logs owned by root, not executables or configuration; any other world-writable file still fails the build gate, and `cis-golden-boot` fixes Tencent files at each boot. Ask Tencent support to fix the agent's file mode. | Owner (Geeth Dulanjana), InfoSec to confirm | Each Cloud Monitor agent update |
| E-02 **scanner limitation** for golden images (owner decision 2026-12: keep rsyslog) | Enable systemd-journal-upload service (`service_systemd-journal-upload_enabled`, CIS 6.2.2.1.3) | Golden images with GSOC forwarding (earlier: all base images, until a log server existed) | The rule belongs to the CIS journald subsection (6.2.2.x), which applies only when journald is the chosen logging system. The golden image uses rsyslog (InfoSec requirement, see E-08), but the SSG profile contains both subsections, so this rule is evaluated anyway. GSOC receives syslog over TCP 514, not the HTTPS `systemd-journal-remote` protocol, so there is no URL for `systemd-journal-upload`; enabling it without one makes it fail at every boot (seen on base v1.0.6). History (base images): from v1.0.8 `cis-instance.service` disables it when no `URL=` is set and enables it once one exists. | Logs leave the host through rsyslog to GSOC (E-08 controls); journald and auditd keep local copies. | Owner (Geeth Dulanjana), InfoSec to confirm | If GSOC provides a journal-remote receiver (then switch to journald-only and close E-02 and E-08) |
| E-03 | Set boot loader password in grub2 | All CVM images | Image Builder's `grub.cfg` does not load `user.cfg`; enforcing a GRUB password needs `grub2-mkconfig` on every instance, changing the boot configuration. | GRUB is only reachable from the Tencent console (VNC), which needs a CAM login and is recorded in CloudAudit. Single-user and emergency targets still ask for the root password (`sulogin`). In the cloud, Tencent rescue mode can mount the disk anyway, so a GRUB password adds little. | Owner (Geeth Dulanjana), InfoSec to confirm | Each RHEL minor release or Image Builder change |
| E-04 (proposed) | Root SSH login disabled / SSH `AllowGroups` (the controls pass, but do not cover this path) | All CVMs with the TAT agent | OrcaTerm **passwordless login (TAT)** opens a root shell through the TAT agent, **not through sshd**, so `PermitRootLogin no` and `AllowGroups` do not apply. Verified on v1.0.7: root session from `orcaterm` in `last`, no sshd log entry. TAT is required in Prod. TAT `InvokeCommand` is root command execution by design. | Treat TAT as privileged access: grant TAT and OrcaTerm passwordless login only to admin CAM users/roles, require MFA, keep CloudAudit on. Sessions are recorded in `wtmp` (host `orcaterm`). Scope the builder role's `tat:*` permissions to pipeline instances (now `*`). | Pending InfoSec | Each CAM policy review |
| E-05 **approved exception, reinstated 2026-12** | Configure auditd `admin_space_left_action` and `disk_full_action` (CIS L2: `single` / `halt`; rules `auditd_data_retention_admin_space_left_action`, `auditd_data_disk_full_action`) | Golden images, CIS L2 (`cvm-l2`); not in CIS L1 | Owner decision: a full `/var/log/audit` must not stop a production server (single-user or halt). Set by `42-auditd.sh`: `admin_space_left_action = syslog`, `disk_full_action = syslog`, `disk_error_action = syslog`. | `space_left_action = email` (warns at 75 MB free), syslog messages forwarded to GSOC, rotation (E-06) keeps audit logs to ~40 MB. **Required:** Cloud Monitor disk alarm on `/var/log/audit`. Gap: if the partition still fills (not from audit logs), new audit records are lost until space is freed. | Owner (Geeth Dulanjana), InfoSec to confirm | Each audit/SOC design change |
| E-06 **approved exception, reinstated 2026-12** | Configure auditd `max_log_file_action` (CIS L2: `keep_logs`; rule `auditd_data_retention_max_log_file_action`) | Golden images, CIS L2 (`cvm-l2`); not in CIS L1 | `keep_logs` never deletes audit logs, so the disk fills. Owner decision: rotate. `42-auditd.sh`: `max_log_file_action = rotate`, `max_log_file = 8` MB, `num_logs = 5` (~40 MB locally, oldest deleted first). | Every audit record also goes to GSOC through rsyslog, so records deleted locally are kept centrally. Cloud Monitor alarm on `/var/log/audit`. Note: ~40 MB is a short local history on a busy server; raise `num_logs` if InfoSec wants more on the host. | Owner (Geeth Dulanjana), InfoSec to confirm | When GSOC retention changes |
| ~~E-07~~ **withdrawn 2026-12-06** (owner: keep the CIS score; `satrex` uses sudo with a password) | Ensure users re-authenticate for privilege escalation (`sudo_remove_nopasswd`) | Golden images (Satellite SSH remote execution) | Owner decision: Satellite runs jobs over SSH as user `satrex` with **passwordless sudo**. A sudo password would be one shared secret on every host that CIS expires after 365 days and locks after failed attempts (seen in testing). | `satrex` has **no password** (locked, key login only, Satellite's key); member of `sshusers` only; SSH 22 allowed only from the Satellite/Capsule IP; all sudo use logged (`/var/log/sudo.log`, auditd). Whoever controls Satellite can already run root jobs either way. | Owner (Geeth Dulanjana), InfoSec to confirm | Each Satellite access review |
| E-08 **scanner limitation** (owner decision 2026-12: keep rsyslog) | Ensure journald and rsyslog are not active together (`ensure_journald_and_rsyslog_not_active_together`, CIS 6.2.1.4) | Golden images with GSOC forwarding | InfoSec requires rsyslog to forward to GSOC (172.29.31.11:514/TCP). The scanner counts active services in `systemctl is-active rsyslog systemd-journald` and passes only if exactly one is active. `systemd-journald` is a core part of systemd on RHEL 10 (static unit, cannot be disabled; masking it breaks logging, including the rsyslog input `imjournal`), so the check cannot pass while rsyslog runs. The SSG rule has no remediation and calls the choice "an architectural decision". The CIS benchmark asks to choose one logging system and apply only that subsection; rsyslog is the chosen system (CIS 6.2.3.x rsyslog rules pass). | rsyslog is the logging system of record: reads journald through `imjournal`, forwards to GSOC over TCP with a disk-assisted queue (`/var/lib/rsyslog`, 1 GB, retries forever); journald keeps a local copy. The scan gate allows only this rule and E-02; any other failure stops the build. | Owner (Geeth Dulanjana), InfoSec to confirm | If InfoSec changes the logging path (e.g. GSOC accepts systemd-journal-upload) or a new SSG release changes the rule |
| E-09 **approved exception** (owner decision 2026-12) | Ensure users re-authenticate for privilege escalation (`sudo_remove_nopasswd`) | Golden images from the Tencent base | `cloud-user` keeps the Tencent/RHEL cloud-init default `ALL=(ALL) NOPASSWD:ALL` (`/etc/sudoers.d/90-cloud-init-users`, recreated on every instance), and the OS team users (`mihidinu_09875`, `vajira_04101`, created by `30-users.sh` with key-only SSH) are full admins with passwordless sudo for now (`/etc/sudoers.d/91-key-admins`). Supersedes the 2026-12-05 decision that `cloud-user` has no sudo, for golden images from the Tencent base. | Only named accounts: `45-cis-fixups.sh` fails the build if any other account, any group (`%...`) or a `Defaults` line has `NOPASSWD` / `!authenticate` (allowed: `cloud-user` + `/etc/golden-admin-users`). `cloud-user` login is key-only (`lock_passwd`, the launch key pair); SSH root login off; all sudo use logged (`/var/log/sudo.log`, auditd) and forwarded to GSOC. | Owner (Geeth Dulanjana), InfoSec to confirm | When the OS team access model (30-users.sh) is defined |
Next: InfoSec to choose L1, L2, or L2 with written exceptions.

Tailoring: the hosted Image Builder `openscap.profile_id` applies a profile **without** tailoring.
Tailored builds need a Red Hat Insights Compliance policy (`openscap.policy_id`) for RHEL 10,
or exceptions applied in Stage 3 and recorded in a tailoring file for the scan gate.

### CIS Level 2 base image (variant `cvm-l2`), in progress

Decision (owner): build a **CIS Level 2 Server** base image for regular CVMs. The L1 image
(`cvm`, v1.0.8) stays as the fallback. TKE stays on L1.

Request `pipeline/request-rhel10-cvm-l2.json` = the v1.0.8 request with:
- `openscap.profile_id` = `xccdf_org.ssgproject.content_profile_cis` (Level 2 Server)
- `/var/log/audit` 8 GiB (was 2 GiB) for the larger L2 audit rule set. Partitions total 36 GiB.

Assumption: regular CVMs do **not** run containers (L2 blocks overlayfs and IPv4 forwarding).

| Step | What | Status |
|---|---|---|
| 1. Baseline | Build `rhel10-cvm-cis-l2-v1.0.0` with no other changes; first boot, reboot, L2 scan | **Done**: L2 416 pass / 6 fail |
| 2. Boot health | Fix anything that breaks boot, login, TAT or Tencent agents | **Done**: first boot and reboot `running`, 0 failed units; sudo, TAT, sshd, auditd OK; `/var/log/audit` 8 GiB, 3% used |
| 3. Scan failures | Fix or record each remaining L2 failure | **Done** in v1.0.3: L2 421 pass / 2 fail (E-02, E-03), first boot and reboot |
| 4. auditd disk-full actions and retention | Decide halt/single-user vs alert-only, and keep vs rotate logs | **Decided:** alert only (E-05) and rotate (E-06), owner wants the newest audit records kept. **Verified v1.0.4** (first boot): `cis-auditd-exceptions.service` applied `rotate`, `num_logs = 800`, both actions `syslog`; L2 418 pass / 5 fail, all exceptions (E-02, E-03, E-05 x2, E-06) |
| 5. Stage 3 | Golden image on the L2 base, L2 scan gate | After 1-4 |

L2 v1.0.0 failures:

| Rule | Cause | Fix | Status |
|---|---|---|---|
| Set boot loader password in grub2 | See L1 | E-03 | Exception |
| Enable systemd-journal-upload service | See L1 | E-02 | Exception |
| Set existing passwords minimum age | Root (password set by Tencent) has min age 0 | `cis-instance.service`: `chage --mindays 1 --maxdays 365 root` | Verified live (417/5); in v1.0.1 |
| The Postfix package is installed | L2 auditd warns by e-mail on low disk, needs an MTA; build-time remediation cannot install packages | `postfix` added to L2 packages (remediation sets it local-only) | **Verified v1.0.1** |
| Ensure users re-authenticate for privilege escalation (sudo NOPASSWD) | RHEL default `cloud-user` gets `NOPASSWD:ALL` from `cloud.cfg` at launch (confirmed: `/etc/sudoers.d/90-cloud-init-users`) | **Owner decision: no sudo for `cloud-user`.** `sudo` line removed from `default_user` in `cloud.cfg` (shared: L1 gets it on its next build). Key-pair login has no root; admin work via TAT (E-04) or OS team users. | **Verified v1.0.1** |
| Audit use of privileged commands | **No** setuid/setgid program had a rule: the remediation searches mounted filesystems, which finds nothing inside the image build | Static `/etc/audit/rules.d/50-privileged.rules`: 19 programs in v1.0.1, still failing because postfix adds setgid `postdrop`, `postlog`, `postqueue`; these added in v1.0.2 (22 programs). Also fixed: the `chage` rule had been joined onto a comment line in v1.0.1 (so it never loaded). The check reads the rule files (Red Hat's fix made it pass without reboot). v1.0.2 still failed: all programs were covered, but the check needs **two rules per program** (`-F arch=b32` and `-F arch=b64`, `key=privileged`), as the SCAP remediation writes them. v1.0.3 uses that format (22 programs, 44 rules). | **Verified v1.0.3** (54 `privileged` rules loaded) |
## 6. Problems hit and how they were solved

| Problem | Cause | Fix |
|---|---|---|
| Red Hat API returned "Access Denied" (edgesuite), twice | Akamai content filter blocks script/config text in the request body (first an inline shell script, then the full `cloud.cfg`) | File bodies are now sent base64-encoded with `data_encoding: base64` (API field made for this). Script files can be included again. |
| `invalid_grant` from Red Hat SSO | Revoked or badly pasted token | New token, stored in SSM |
| `pip install coscli` failed | PyPI `coscli` is an unrelated old package | Install the Go binary from GitHub; asset name includes the version |
| Ansible "no hosts matched" | World-writable dir made Ansible ignore `ansible.cfg` | Play targets `localhost`, run with `-i localhost,` |
| `run-pipeline.sh: Permission denied` | Committed from Windows without the exec bit | `git update-index --chmod=+x` |
| `jq: Cannot iterate over null` | Script expected a `files` section | Script handles requests without `files` |
| coscli "config file need end with .yaml" | coscli rule | Temp config named `*.yaml` in `/dev/shm` |
| COS `SignatureDoesNotMatch` | coscli treats config keys as encrypted | coscli `CvmRole` mode (no keys in the file) |
| `InvalidImageOsType.Unsupported` for `RedHat` | Tencent's name is `Redhat` | Exact name/version check against `DescribeImportImageOs`, before the build |
| ImportImage "无法识别url" (URL not recognised) | Private bucket, plain URL | Pre-signed URL (6 h), signature never logged |
| Line-ending step failed: `sed: couldn't edit files/skel` | `sed files/*` hit the new `files/skel/` directory | `find files -type f` |
| Image Builder 500: "custom files are not allowed: /boot/grub2/user.cfg" | Image Builder file policy blocks `/boot` | Stage the file in `/etc/default/`, install it from `cis-instance.service` |
| osbuild copy: "cannot create regular file /etc/cis/grub-user.cfg" | `ensure_parents` did not create the new `/etc/cis` directory | Use an existing directory: `/etc/default/grub-cis-user.cfg` |
| `cis-instance.service` 203/EXEC "Permission denied" on `/usr/bin/chage` | SELinux: systemd (`init_t`) may not execute `passwd_exec_t` files directly (AVC denied execute) | Run commands via `/usr/bin/sh -c` (service runs as `unconfined_service_t`). SELinux stays enforcing, no policy change. |
| CIS `grub2_password` still failing with `/boot/grub2/user.cfg` in place | Image Builder `grub.cfg` has no `user.cfg`/`superusers` section | Exception E-03 (no boot-config regeneration) |
| v1.0.6/v1.0.7 boot "degraded": `systemd-journal-upload` failed | CIS remediation enables (and unmasks) it; no server URL | v1.0.7 mask was undone by the remediation. v1.0.8: `cis-instance.service` disables it when no URL is set, enables it when one is (E-02). **Verified v1.0.8 first boot: `running`.** |
| v1.0.6 boot "degraded": `tat_install.service` failed | Tencent TAT installer needs `unzip`; `dnf install` fails (no repos) | `unzip` added to packages (v1.0.7) |
| v1.0.6 boot "degraded": `systemd-sysctl` cannot open `/etc/sysctl.d/99-sysctl.conf` (Permission denied) | Tencent first-boot setup rewrites `/etc/sysctl.conf` (adds `kernel.sysrq = 1`, `kernel.printk = 5`) with SELinux label `root_t`; `systemd_sysctl_t` may not read it (AVC denied read) | `cis-instance.service`: `restorecon -F /etc/sysctl.conf`, then restart `systemd-sysctl`. **Verified v1.0.7 after reboot** (`systemd-sysctl` not failed, `kernel.sysrq = 1`) |
| v1.0.7 build: "Invalid section header '[Install]WantedBy=...'" | Editing mistake joined two lines in `cis-instance.service` | Fixed; playbook now runs `systemd-analyze verify` on `files/*.service` before the build |
| Golden run 1: step `15-tencent-agents` timed out, Cloud Security (YunJing) missing | Tencent does not auto-install the CWP agent on this image (no attempt in logs); Cloud Monitor is installed | Step runs the CWP console install command with the install key from SSM |
| Golden `img-j5623eoy` still contains `tmpadmin` (pipeline key + sudo password) | Likely: `userdel` refused because the SSH report copy (as `tmpadmin`) left its systemd session running; cleanup hid the error | Cleanup ends the session, force-deletes, and **fails the run** if `tmpadmin` remains. `img-j5623eoy`: **do not use, delete** |
| Golden image: `cloud-user` (with the temp CVM's home) and root's `authorized_keys` baked in | Cleanup did not remove per-instance login state | Cleanup deletes `cloud-user` (cloud-init recreates it per instance) and `/root/.ssh/authorized_keys`; fails if any `authorized_keys` remains |
| Launch key pair cannot log in | Tencent writes the key pair into **root's** `authorized_keys`; `cloud-user`'s stays empty; CIS blocks root SSH | **Owner decision:** keep `cloud-user` (created by cloud-init on each instance, no sudo, **no keys**); no key-pair login. Admin via TAT / OrcaTerm; OS team or later tooling may add keys to `cloud-user` or their own users |
| Satellite apply: `cvm:RunInstances` denied for `SA5.2XLARGE32` | Account CAM deny policy allows only listed instance types | `MA5.LARGE32` (4 vCPU / 32 GB) |
| Satellite apply: Private DNS `IllegalDomainTld` | Tencent Private DNS does not accept `.internal` | Owner decision: no DNS in Terraform; A record `satellite-imgpipe.dialog.lk` added by hand in the existing Private DNS zone `dialog.lk` |
| Satellite install: "No satellite-6.x-for-rhel-9 repo", `repos --list` shows 0 repos | Not `manage_repos` (it was 1). "No repositories available through subscriptions": org 20911485 has no active content subscription (Satellite evaluation not active there, or in another org/account) | Check subscriptions in console.redhat.com for this org; activate the evaluation there (or create key + manifest in the org that has it) |
| `make-tailoring.sh`: "openscap-utils filtered out by exclude filtering" | Satellite's package lock (foreman protector) blocks non-Satellite packages | Script writes the XCCDF tailoring XML itself (no autotailor), checks rule ids against the datastream |
| Satellite REX exit 126 | Job script copied to `/var/tmp` (CIS `noexec`) | Smart proxy remote working dir `/var/lib/satrex-rex` (`/var` allows exec) |
| Satellite REX "Failed to change to effective user" | `satrex` had no password (`passwd -S` = L): `passwd` rejected it (pwquality minlen 14, minclass 4); faillock after retries | Passwordless sudo for `satrex` (E-07), key login only |
| GitHub push "hash algorithm" error | Empty GitHub repo advertised SHA-256 | Repo re-initialised as SHA-256 after first commit on GitHub |

## 7. Open items

| Item | Needed from | Notes |
|---|---|---|
| Disk growth on LVM | Pipeline (Stage 3) | First boot: `growpart /dev/vda 4 && pvresize /dev/vda4`; leave the space in the VG or extend `/var` |
| Default cloud-init user `cloud-user` sudo | Owner | **Decided:** no sudo for `cloud-user` (from L2 v1.0.1). OS team users must provide admin access with a password. |
| SOC agents: list, installers, install and reset steps | InfoSec / SOC | Blocks Stage 3 |
| Logging: does SOC / Deep Security need rsyslog? | SOC | v1.0.5 follows CIS (journald only). If rsyslog is needed, it returns as an exception. |
| Exception E-01 (Tencent agents, world-writable files) | InfoSec | Confirm the exception |
| Cloud Security (CWP) agent in images: install key ties agents to the key owner's account, so a baked agent would report Prod/Non-Prod instances to Central | InfoSec | Not installed for now. Decide: CWP multi-account management (bake with Central key) or first-boot install with each account's own key. Details: [stage3-design.md, 4b](stage3-design.md) |
| Compliance tracking after distribution + Satellite registration (Non-Prod / Prod) | Owner / Satellite admins / network | **Built and verified on the test Satellite** (2026-12-06); design [compliance-tracking-design.md](compliance-tracking-design.md). **Test Satellite** (evaluation) first: [satellite-test.md](satellite-test.md). Real Satellites later: URLs, network path, activation keys |
| GSOC rsyslog forwarding + Tencent encryption-capable base image | InfoSec / Tencent | Built (`35-gsoc-rsyslog.sh`, cleanup step 7). Open: selector line confirmation, rsyslog in the Tencent base, CIS impact (E-08, E-02), collector reachability, temp CVM encryption. [gsoc-logging.md](gsoc-logging.md) |
| E-05/E-06: audit disk monitoring and log shipping | Platform / SOC | Cloud Monitor alarm on `/var/log/audit` usage; ship audit logs to SIEM (rotation deletes the oldest files locally) |
| E-04: TAT/OrcaTerm passwordless root access bypasses sshd | InfoSec / Platform | Decide CAM restrictions (who may use TAT sessions), MFA; scope builder role `tat:*` permissions |
| Deep Security: RPM source, RHEL 10 support, activation method | InfoSec | Blocks Stage 3 |
| OS team users, keys, sudo rules | OS team | Blocks Stage 3 |
| CIS level per variant and minimum OpenSCAP score | InfoSec | L1 vs L2 scan data in section 5. Blocks Stage 4 gate. |
| Production RHEL licensing (Developer subscription today) | Red Hat / procurement | Must be resolved before Prod use |
| CI/CD tool, approval flow, SCP management | Platform team | Stage 6 |
| TKE variant: CIS exceptions for kubelet/containerd, node join test | TKE owners | Paused |

## 8. Next steps

1. ~~Base image CIS L1 clean~~ Done in **v1.0.8**: L1 307/2 (E-02, E-03), first boot `running`. Pending: v1.0.8 reboot check; InfoSec sign-off of E-01..E-04.
2. Design Stage 3: temp CVM launched from the base image, root-level steps via cloud-init or TAT,
   disk growth, placeholders for agents and users.
3. Stage 4: OpenSCAP scan with a pass threshold, report to COS, cleanup before snapshot.

## 9. Changelog

| Date | Change |
|---|---|
| 2026-12-05 | Infra built (VPC, 2 subnets, builder, COS, CAM, SSM, TAT). Stages 1 and 2 automated through TAT. RHEL 10.2 image `img-cxewgwlm` imported and verified. Tencent inspection reviewed. v1.0.1 request adds ConfigDrive datasource. |
| 2026-12-05 | Repo cleanup: removed old `image-builder/` and `windows/` copies, stale `.toml` blueprints, unused Ansible inventory/config and unused Terraform modules (clb, NAT, routes, ssm-secret). |
| 2026-12-05 | `tmpadmin` password hash from SSM (sudo on test images). Image version raised to v1.0.2. |
| 2026-12-05 | v1.0.2 verified: `05_tencent.cfg` present, merged `datasource_list` = ConfigDrive, `sudo` works. Tencent check still flagged it (reads `cloud.cfg` only). v1.0.3 installs a full `cloud.cfg`. |
| 2026-12-05 | v1.0.3 build blocked by Akamai (full `cloud.cfg` in plain text). Render now base64-encodes all file bodies. |
| 2026-12-05 | v1.0.3 verified: Tencent CloudinitConfig passes, `cloud.cfg` installed as designed, cloud-init uses ConfigDrive in local mode, SSH key login and `sudo` work. |
| 2026-12-05 | OpenSCAP on v1.0.3: L1 300 pass / 8 fail, L2 328 pass / 93 fail. L2 gap grouped in section 5. |
| 2026-12-05 | L1 fixes started: v1.0.4 adds `sequoia-sq`. World-writable files traced to Tencent agents installed at launch; test CVM now disables them. Root password max age identified. |
| 2026-12-05 | v1.0.5: CIS L1 fixes in the build (skel 0640, GRUB password from SSM, journald only with rsyslog masked, systemd-journal-remote, AllowGroups wheel sshusers, root max age via cis-instance.service). Exception register started (E-01 Tencent agents). |
| 2026-12-05 | v1.0.5 verified: skel 0640, AllowGroups, sshusers, rsyslog inactive, sudo. `cis-instance.service` blocked by SELinux (init_t -> passwd_exec_t). v1.0.6 runs its commands via `sh`. |
| 2026-12-05 | CIS L1 scan on v1.0.5: 305 pass / 4 fail (root max age, GRUB password: cis-instance fix pending; journal-upload: proposed exception E-02; world-writable: check whether Tencent agents were on the test CVM). |
| 2026-12-05 | `cis-instance.service` via `sh` verified live (root max age 365, GRUB `user.cfg` installed, SELinux enforcing). `/etc/uuid` (Tencent, 0666) fixed by `chmod o-w` in the same service. Expected v1.0.6 L1: only journal-upload (E-02). |
| 2026-12-05 | v1.0.5 + live fixes scan: 307 pass / 2 fail. GRUB password not enforceable without regenerating `grub.cfg`: exception E-03, GRUB step removed from v1.0.6 (secret kept). |
| 2026-12-05 | **v1.0.6 verified: CIS L1 307 pass / 2 fail**, both exceptions (E-02 journal-upload, E-03 GRUB). `cis-instance.service` succeeds on first boot. All other L1 rules pass. |
| 2026-12-05 | v1.0.6 reboot test: system "degraded" (journal-upload, tat_install, systemd-sysctl). v1.0.7: mask journal-upload (E-02), add `unzip` for the TAT installer; sysctl under investigation. |
| 2026-12-05 | v1.0.7: `cis-instance.service` restores the SELinux label of Tencent-written `/etc/sysctl.conf` and re-applies sysctl. TAT agent was inactive because its installer lacked `unzip` (fixed). |
| 2026-12-05 | v1.0.7 first boot: TAT agent active (unzip fix works), CIS L1 307/2 unchanged, only `systemd-journal-upload` failed (mask undone by CIS remediation). v1.0.8: handled in `cis-instance.service`. |
| 2026-12-05 | v1.0.7 reboot: `systemd-sysctl` fix confirmed. Remediation-unmasked journal-upload confirmed (enabled, no mask link). v1.0.8 journal-upload step tested live: `disabled`, system `running`. |
| 2026-12-05 | v1.0.7 after 2nd reboot: `running`, journal-upload `disabled`, L1 307/2. Found: OrcaTerm passwordless login (TAT) gives a root shell without sshd; proposed E-04 (CAM-controlled access). |
| 2026-12-05 | **v1.0.8 verified on first boot**: `running`, 0 failed units, CIS L1 307 pass / 2 fail (E-02, E-03). v1.0.8 is the current base image. |
| 2026-12-05 | Stage 3 to 5 design drafted (`docs/stage3-design.md`): TAT-driven temp CVM, scan gate with allowed exceptions, cleanup, CreateImage. |
| 2026-12-05 | CIS Level 2 started: variant `cvm-l2` (`request-rhel10-cvm-l2.json`, profile `cis`, `/var/log/audit` 8 GiB). Stage 3 design on hold until the L2 base is ready. |
| 2026-12-05 | L2 v1.0.0: boot clean, L2 scan 416 pass / 6 fail. v1.0.1: root min age 1 day, postfix added. sudo NOPASSWD decision and privileged-command audit rule pending. |
| 2026-12-05 | L2: privileged-command audit rules missing for all 19 setuid/setgid programs (remediation does not work in the build); static rules file added to v1.0.1. `cloud-user` NOPASSWD confirmed from cloud-init. |
| 2026-12-05 | Owner decision: no sudo for `cloud-user` (cloud.cfg). Privileged-command rules loaded live (29 `privileged` rules) but the check still fails; comparing with Red Hat's generated fix. |
| 2026-12-05 | L2 v1.0.1: 420 pass / 3 fail (sudo NOPASSWD and postfix fixed). Privileged-command rule: postfix setgid programs missing; with Red Hat's fix 421 / 2 (only E-02, E-03). v1.0.2 adds the 3 programs to the static rules. |
| 2026-12-05 | L2 v1.0.2: 420/3. Privileged-command check needs b32 and b64 rules per program (found by diffing the SCAP fix). v1.0.3 rewrites the static rules in that format. |
| 2026-12-05 | **L2 v1.0.3 verified**: first boot and reboot `running`, CIS L2 421 pass / 2 fail (E-02, E-03), 54 privileged audit rules. L2 base image steps 1-3 done. |
| 2026-12-05 | auditd disk-full decision: alert only (exception E-05). L2 v1.0.4 adds `cis-auditd-alert-only.service` (admin_space_left_action and disk_full_action = syslog). |
| 2026-12-05 | Owner decision: rotate audit logs (exception E-06, `num_logs = 800`, ~6.4 GiB cap). Unit renamed `cis-auditd-exceptions.service` (E-05 + E-06). Expected L2 v1.0.4: 418 pass / 5 fail. |
| 2026-12-05 | **L2 v1.0.4 verified** (first boot): auditd exceptions applied, CIS L2 418 pass / 5 fail, all written exceptions. L2 base image steps 1-4 done. |
| 2026-12-05 | Stages 3-5 built: `pipeline/golden.sh`, `pipeline/stage3/` (disk 50 GB split, placeholders, scan gate, cleanup), TAT command `run-golden`, COS `reports/` 365 days, CAM tag permissions. |
| 2026-12-05 | Owner decision: bake Tencent Cloud Monitor and Cloud Security agents into the golden image (option B). Temp CVM launches with both enabled; new step `15-tencent-agents.sh`; E-01 added to the allowed lists. Allowed rule ids for E-02/E-03/E-05/E-06 confirmed from the scan. |
| 2026-12-05 | Golden run 1: launch, TAT, cloud-init and disk step OK; Cloud Security agent not auto-installed. `15-tencent-agents.sh` now installs CWP with the console command; install key in new SSM secret `cwp-install-key`. |
| 2026-12-05 | CWP package download: HTTP 400 at first, 200 later from the same temp CVM (internal endpoint 169.254.0.170; HTTPS and public domains time out without NAT). Step retries the download for up to 15 min. Tencent auto-installs YunJing on its public images (builder), not on the imported image. |
| 2026-12-05 | CWP install tested OK on the image, but **not used**: the install key ties agents to the key owner's account (Central). Owner decision: no CWP in golden images for now; Cloud Monitor stays baked. Concern and options in `stage3-design.md` 4b, open item for InfoSec. |
| 2026-12-05 | **First golden image created** by `run-golden` (cvm-l2, no errors). Next: verify on a test CVM. `test-cvm.tf` gets `test_cloud_monitor` to test golden images with Cloud Monitor enabled as in Prod. |
| 2026-12-05 | First golden image: **`img-j5623eoy`** (`rhel10.2-cvm-cis-l2-golden-v1.0.4-202612051931`) from base `img-c8axomzw` (L2 v1.0.4), commit `6634d11`. Scan gate: 417 pass / 6 fail / 0 unexpected (E-01, E-02, E-03, E-05 x2, E-06). World-writable rule id confirmed. |
| 2026-12-05 | Golden `img-j5623eoy` test: partitions, VG free 820 MiB, units, Cloud Monitor agent, new machine-id/host keys, scan 417/6 OK. **Defect: `tmpadmin` not removed** (image must not be used). `cloud-user` SSH login refused (investigating). Cleanup fixed to remove `tmpadmin` reliably or fail. |
| 2026-12-05 | Golden test: cleanup log confirms hidden `userdel` failure; `tmpadmin` usable with the pipeline key. `cloud-user` baked from the temp CVM; Tencent puts the launch key in root's `authorized_keys` only. Cleanup now removes `cloud-user` and root's keys. Key-pair login design pending. |
| 2026-12-05 | Reverted "no default user". Owner decision: `cloud-user` exists on each instance with no sudo and no keys; launch key pair not used for login. Admin via TAT / OrcaTerm. |
| 2026-12-05 | **Second golden image verified**: no `tmpadmin`, fresh `cloud-user` (no keys, no sudo), `running` with 0 failed units, partitions 12/14/8/8 GiB, Cloud Monitor agent running, CIS L2 417 pass / 6 fail (E-01, E-02, E-03, E-05 x2, E-06). First image `img-j5623eoy` to be deleted. |
| 2026-12-05 | Golden L2 image reboot test OK. New requirement: track compliance of every CVM from the golden image (drift vs baseline) and register all servers to Non-Prod/Prod Satellite. Design drafted: `docs/compliance-tracking-design.md`. |
| 2026-12-05 | Test Satellite (owner decision: evaluation, Private DNS `imgpipe.internal`, registration + compliance only, 8 vCPU / 32 GB): `infra/satellite.tf` (off by default), `satellite/install-satellite.sh`, runbook `docs/satellite-test.md`. |
| 2026-12-06 | Satellite: DNS removed from Terraform; FQDN `satellite-imgpipe.dialog.lk` (record by hand in existing private zone `dialog.lk`). Instance type `MA5.LARGE32`. |
| 2026-12-06 | Satellite evaluation now active in org 20911485 (Satellite 6.19 offered). CDN returned 403 path by path while the subscription propagated (Satellite, AppStream OK first; Maintenance, BaseOS later). Install script waits up to 30 min for all repos. |
| 2026-12-06 | **Test Satellite 6.19 installed and running** (`satellite-imgpipe.dialog.lk`, all services OK). Public UI for testing: `infra/satellite-clb.tf` (public CLB TCP 443 pass-through, admin IP allow-list, off by default); `modules/clb` restored. |
| 2026-12-06 | Satellite UI reachable via the CLB domain (laptop hosts file locked by policy). SSG 0.1.82 on both, but the RHEL 9 package lacks `ssg-rhel10-ds.xml`: golden pipeline now stores the exact datastream and SSG version with the reports in COS. |
| 2026-12-06 | Satellite: SCAP content SSG RHEL 10 0.1.82 created (datastream from the RHEL 10 package). `satellite/make-tailoring.sh` builds the drift baseline tailoring file from the allowed-exceptions list in Git. |
| 2026-12-06 | Satellite: tailoring file `golden-cvm-l2` created (profile `xccdf_org.imgpipe_profile_golden_cvm_l2` = CIS L2 minus E-01/02/03/05/06). `make-tailoring.sh` rule check fixed (attribute order). |
| 2026-12-06 | **Compliance tracking proven on the test Satellite**: golden-image CVM registered (activation key), local `oscap` scan with the golden tailoring = 417 pass / 0 fail, ARF uploaded to Satellite (HTTP 200, report visible). No SSH / remote execution needed. Policy `golden-cvm-l2` (manual deployment). |
| 2026-12-06 | **Satellite SSH remote execution works** (job as `satrex` -> `uid=0` via sudo). Findings: REX script dir must allow exec (`/tmp`, `/var/tmp` are noexec): `/var/lib/satrex-rex`; `satrex` password was never set (CIS pwquality minlen 14, minclass 4). Owner decision: passwordless sudo for `satrex` (exception E-07), later withdrawn. |
| 2026-12-06 | Owner decision: **E-07 withdrawn**, `satrex` uses sudo with a CIS-compliant password (pwmake; stored hidden in Satellite) to keep the CIS score. Open: rotation before the 365-day expiry, delivery of the password to hosts. Scan also showed unowned-file and sshd-config-owner failures. |
| 2026-12-06 | Satellite SSH remote execution with `satrex` + **sudo password** works (job `uid=0`). Extra scan failures were test leftovers (`/etc/ssh/sshd_config.d` owned by UID 600; stale NOPASSWD scan); fixed: test CVM back to **CIS L2 417 pass / 6 fail** (written exceptions only). |
| 2026-12-06 | Compliance tracking built into the golden image: `stage3/25-satellite-client.sh` (image identity, `satrex`, first-boot `satellite-register.service` from user data, `golden-compliance-scan`), per-build tailoring file, cleanup of subscription state, Satellite job template `satellite/golden-compliance-scan.erb`, runbook section 6 (user data snippet). |
| 2026-12-06 | `test-cvm.tf`: `test_user_data_file` (local cloud-config, `*.userdata.yaml` git-ignored; example `infra/satellite.userdata.yaml.example`). |
| 2026-12-06 | **Compliance tracking verified end to end** on golden `rhel10.2-cvm-cis-l2-golden-v1.0.4-202612061626` (commit `a226a0c`): user data -> `satellite-register` registered the host, set `satrex` password, first scan 417 pass / 0 fail uploaded; Satellite SSH job "Golden compliance scan" 417/0 uploaded; `golden_*` host facts in Satellite; weekly recurring job (Sun 03:00, `facts.golden_variant = cvm-l2`). |
| 2026-12-06 | Release and distribution design drafted (`docs/release-pipeline-design.md`). Note: the base image freezes packages at build time, so security fixes need a base rebuild (Image Builder) or patching from Satellite content. |
| 2026-12-06 | Management overview `docs/hardened-image-strategy.md`: current state with evidence, six controls to restrict usage to the hardened image, release process, risks, decisions. |
| 2026-12-06 | CVM module: optional disk encryption (`system_disk_encrypt`, `system_disk_kms_key_id`, `data_disks[].encrypt/kms_key_id`; default off, changing it replaces an instance). Test CVM encrypted by default (`test_disk_encrypt`, `test_disk_kms_key_id`). |
| 2026-12 | New requirement: golden images from the Tencent-provided encryption-capable base, with InfoSec GSOC rsyslog forwarding (172.29.31.11:514/TCP). Stage 3 `35-gsoc-rsyslog.sh`, cleanup of rsyslog queue/cursor, `run-golden` accepts an explicit base image id of any name. Reverses the journald-only choice (CIS impact to confirm by scan). |
| 2026-12 | Tencent base scan: 414 pass / 9 fail. Tencent image has GRUB password (E-03 gone), own auditd.conf, no cis-instance units. Owner decision: **raw CIS, no exceptions**. New `45-cis-fixups.sh` (auditd CIS values, password inactivity 30 days, /tmp installer leftovers, unowned files, world-writable files) + `cis-golden-boot.service` (every launch). E-01, E-03, E-05, E-06 removed from the gate. Only E-08 + E-02 remain (cannot pass while InfoSec requires rsyslog; decision pending). Tencent image appears to include the CWP agent installer (`/tmp/ydeye_install.log`): account binding to check. |
| 2026-12 | Tencent base is a separate Image Builder build, not ours. Golden pipeline made base-independent: new `05-build-access.sh` (tmpadmin with pipeline key for report copy, `sshusers`, base facts, requires openscap packages), `10-disk.sh` skips non-LVM mounts, `25` warns on AllowGroups. TAT `run-golden` exports `TMPADMIN_PUBKEY`. |
| 2026-12 | Golden pipeline no longer uses `tmpadmin`. Scan reports are uploaded by the temp CVM with `curl` to pre-signed COS PUT URLs (`import-to-tencent.sh presign-put`, COS signature v5, 1 h, one object each); new step `81-upload-reports`. `05-build-access.sh` replaced by `05-base-check.sh` (facts, requires openscap-scanner, scap-security-guide, curl). TAT `run-golden` no longer exports `TMPADMIN_PUBKEY`, `SSH_KEY_SECRET`, `SSH_KEY_VERSION`. Cleanup still removes `tmpadmin` when the base image has it (our Stage 1 base). |
| 2026-12 | Owner decision: the Tencent base is 80 GiB with its own layout, so no growpart / LV resize, and no Satellite for now. `golden.sh` `SKIP_STEPS` (default `10-disk 25-satellite-client`; `SKIP_STEPS=""` runs all) and temp CVM disk default 80 GB (must be >= base image size). Tailoring file not built while the Satellite step is skipped; cleanup checks `satellite-register.service` only if installed. Golden images built this way have no `/etc/golden-image-release`, `satrex` or `grow-rootvg.service`. |
| 2026-12 | Owner decision: keep rsyslog (InfoSec GSOC requirement). E-08 and E-02 recorded as **scanner limitations**, not CIS deviations: journald cannot be disabled on RHEL 10, and the journald subsection does not apply when rsyslog is the chosen logging system. Gate unchanged (allows only these two); every other CIS L2 rule must pass raw. |
| 2026-12 | Golden scan on the Tencent base: 420 pass / 3 fail, unexpected `sudo_remove_nopasswd` (`cloud-user` `NOPASSWD:ALL` from Tencent's `cloud.cfg`). Owner decision: keep it; recorded as **E-09** (cloud-user, mihidinu_09875, vajira_04101). Gate allows the rule; `45-cis-fixups.sh` fails the build on passwordless sudo for any other account. |
| 2026-12 | `30-users.sh`: OS team admins `mihidinu_09875`, `vajira_04101` created if missing, public keys baked in, key-only SSH (`sshd_config.d/60-key-only-admins.conf`), passwordless sudo (`sudoers.d/91-key-admins`, E-09), no password aging on these key-only accounts, added to `sshusers` if sshd `AllowGroups` requires it. Names in `/etc/golden-admin-users` (read by the 45 NOPASSWD guard and the 90 `authorized_keys` check). |
| 2026-12 | New golden step `08-locale.sh`: "Failed to set locale, defaulting to C.UTF-8" on the Tencent base (locale set without its language pack; no repo on the temp CVM). Sets `LANG=C.UTF-8` in `/etc/locale.conf` and `/etc/environment` (stale `LANG`/`LC_*` lines removed). |
| 2026-12 | Scan of an instance launched from the golden image: 6 fail = E-08, E-02, E-09 + 3 that appear after launch: `cloud-user` dot files 0644 (cloud-init, from `/etc/skel`), barad logs recreated 0666 by the running agent, `/tmp/Software-Install-Scripts` (uid 501) unpacked again at launch. Fix in `45-cis-fixups.sh`: `/etc/skel` dot files 0640; `cis-golden-boot` now also fixes interactive users' dot files, world-writable files under `/usr/local/qcloud` and `/var/log`, unowned files in `/tmp`/`/var/tmp` (chown root); new `cis-golden-boot.timer` repeats it every 15 min. |
| 2026-12 | Owner decision: no `cis-golden-boot.timer`; the per-boot fix stays. Cloud Monitor logs recreated as 0666 after boot recorded as **E-01 (reopened)**, scoped to `/usr/local/qcloud/monitor/` on running instances. Not added to the build gate (the image passes at build time). |
| 2026-12 | Satellite registration is automatic for other teams. `25-satellite-client` is no longer skipped (`SKIP_STEPS` default `10-disk`). Satellite FQDN (`rhel-setallite-server.dc.dialog.lk`), organization and activation key are baked into the image from `pipeline/stage3/satellite-defaults.conf` (`/etc/golden-satellite-defaults.conf`, 0600); user data is an optional override. Registration uses `subscription-manager` + activation key, not the global-registration curl (its bearer token is a user credential and expires). `golden.sh` refuses to build while the file holds `CHANGE_ME`. Logging: `/var/log/satellite-register.log` and journal (`satellite-register`, forwarded by rsyslog to GSOC), `/var/log/golden-compliance-scan.log`, `/var/log/rhsm/rhsm.log`; failures logged at `daemon.err`; the service retries 3 times. Prerequisites confirmed by owner: private DNS zone associated with team VPCs, CCN route, Satellite security group. |
| 2026-12 | Owner decision: new production Satellite, no SSH remote execution. `satrex` removed from the golden image (user, `sudoers.d/50-satrex`, `/var/lib/satrex-rex`, password hash and SSH key fetch at first boot, `SATREX_PASSWORD_HASH` in user data). Registration and the first compliance scan stay; no weekly scan is scheduled any more (Satellite could only trigger it over SSH). Earlier `satrex` / SSH remote execution entries in this file and in the Satellite test docs describe the test Satellite and are historical. |
| 2026-12 | Owner decision: Satellite is registration only. Removed the first-boot compliance scan (`golden-compliance-scan`), the tailoring file built per golden build (`make-tailoring.sh` call in `golden.sh`), and `SATELLITE_POLICY_ID` / `SATELLITE_TAILORING`. Scan reports and the datastream are still stored in COS as build evidence. First test of the new image registered to the old test Satellite because the test CVM was launched with the old `satellite.userdata.yaml` (user data overrides the baked-in defaults); the example user data now describes an optional override only. |
| 2026-12 | Production Satellite allows only TCP 443 and 9090 (first test timed out on port 80). Registration is now HTTPS only: the Satellite CA certificate is baked into the image (`pipeline/stage3/satellite-ca.crt` -> `/etc/golden-satellite-ca.pem`, public certificate), reachability check and `katello-ca-consumer` download use `https://` with `--cacert`. A TLS mismatch fails at once with a clear log line. `golden.sh` refuses to build without a valid certificate or when it expires within 30 days. |
| 2026-12 | Satellite CA certificate comes from SSM, not Git: new secret `rhel-img-pipeline-shared-satellite-ca-cert` (Terraform creates the container, value added by hand as the full PEM). `run-golden` has a new parameter `satellite_ca_version` (default `v1`); `golden.sh` reads that version, checks it is a PEM certificate valid for more than 30 days, logs subject, expiry and SHA-256 fingerprint, and bakes it in as `/etc/golden-satellite-ca.pem`. Rotation: add a new SSM version and pass it as `satellite_ca_version`. |
| 2026-12 | Owner decision: auditd must not halt production servers. New step `42-auditd.sh` installs the owner's full `auditd.conf` (rotate, 8 MB x 5 logs, disk-space actions `syslog`, `space_left_action = email`), checks sendmail, reloads auditd and restores the previous file if auditd rejects it. Removed the CIS auditd values from `45-cis-fixups.sh`. E-05 and E-06 reinstated and added to the `cvm-l2` gate. |
| 2026-12 | New golden variant `tke` (RHEL 9.8, CIS L2 base for TKE worker nodes): datastream `ssg-rhel9-ds.xml`, profile `cis`, names `rhel9-tke-cis-l2-*` -> `rhel9.8-tke-cis-l2-golden-*`. Same stage 3 steps as `cvm-l2`; `allowed-failures-tke.txt` starts with the `cvm-l2` exceptions, to be reviewed after the first build. Open: Kubernetes-specific CIS conflicts (ip_forward, br_netfilter/overlay, firewall), Satellite and OS team users on nodes, TKE support for custom RHEL 9 images. |
| 2026-12 | Two golden pipelines, one code base: new TAT command `rhel-img-pipeline-shared-run-golden-tke` (variant fixed to `tke`; params base_image, keep_on_fail, satellite_ca_version) next to `run-golden` (CVM). Temp CVM system disk now follows the base image size (`ImageSize`; 86 GB for the TKE base, 80 GB for the RHEL 10 base); `DISK_GB` can only raise it. |
