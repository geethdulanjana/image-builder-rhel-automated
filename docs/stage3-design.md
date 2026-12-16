# Stage 3 to 5: golden image (design, for review)

Status: **built, not yet run** (2026-12-05). Owner decisions in section 6. Code: `pipeline/golden.sh`, `pipeline/stage3/`, TAT command `rhel-img-pipeline-shared-run-golden`.

## 1. Goal

Turn the CIS-hardened **base image** (today `rhel10-cvm-cis-l1-v1.0.8`) into a **golden image**
that Prod and Non-Prod instances launch from, with no manual steps. Default variant: `cvm-l2` (CIS L2 base `rhel10-cvm-cis-l2-*`); `cvm` (L1) also supported:

1. Launch a temporary CVM from the base image.
2. Apply organisation changes that do not belong in the base image (disk growth unit,
   agents, OS team users, extra hardening).
3. Scan with OpenSCAP and stop if anything fails that is not a written exception.
4. Clean instance identity (temp user, cloud-init state, SSH host keys, machine-id, logs).
5. Stop the CVM, `CreateImage`, wait until the image is usable, terminate the CVM.

The base image stays "CIS + Tencent compatibility". The golden image adds "our organisation".

## 2. Flow

```mermaid
sequenceDiagram
  participant Op as Operator (TAT console)
  participant B as Builder CVM
  participant CVM as Tencent CVM API
  participant T as Temp CVM
  participant COS

  Op->>B: TAT run-golden (variant, base_image)
  B->>CVM: RunInstances (base image, az1, no public IP, Cloud Monitor ON, Cloud Security OFF)
  B->>CVM: wait RUNNING + TAT agent online
  B->>T: TAT: 05-base-check (base facts, scanner present), 08-locale (LANG=C.UTF-8), 10-disk (skipped by default), 15-tencent-agents (Cloud Monitor wait), 20-agents, 25-satellite-client, 30-users, 35-gsoc-rsyslog, 40-hardening, 45-cis-fixups (as root)
  B->>T: TAT: 80-scan (OpenSCAP L1, gate on allowed exceptions)
  B->>T: TAT: 81-upload-reports (curl PUT to COS with pre-signed URLs)
  B->>COS: upload reports/<image-name>/
  B->>T: TAT: 90-cleanup (remove tmpadmin if the base has it, cloud-init clean, host keys, machine-id, logs)
  B->>CVM: StopInstances, CreateImage, wait NORMAL
  B->>CVM: TerminateInstances (also on failure)
  B-->>Op: golden image ID
```

## 3. Design choices (proposed)

| Topic | Proposal | Why |
|---|---|---|
| How steps run on the temp CVM | **TAT `RunCommand` as root** (TAT agent is active since v1.0.7) | No password needed (`tmpadmin` sudo needs a password we only hold as a hash). Keeps working after cleanup removes `tmpadmin` and SSH host keys. Same tool as the pipeline. |
| Step scripts | `pipeline/stage3/NN-name.sh`, run in order, each idempotent, sent base64 via TAT | Small, readable, testable one by one. |
| Scan reports | The temp CVM uploads them **before** cleanup with `curl` to pre-signed COS PUT URLs (one per file, valid 1 h, signed by the builder), stored in COS `reports/<image-name>/`; the builder downloads them for the tailoring step | TAT output is capped at 24 KB. No build user, SSH access or credentials on the temp CVM. The URLs sit in the TAT invocation history until they expire. |
| Scan gate | Fail if any rule of the variant's profile fails that is not in `pipeline/stage3/allowed-failures-<variant>.txt`. `cvm-l2`: E-08 and E-02 (scanner limitations with rsyslog for GSOC) and E-09 (passwordless sudo for named admin accounts); everything else raw CIS. `cvm`: E-02, E-03. | Exceptions are explicit and reviewed in Git. |
| Scan timing | Scan after all changes, just before cleanup | Cleanup only removes things (temp user, state); it cannot add CIS failures. |
| Tencent agents | **Cloud Monitor: baked in.** The temp CVM is launched with MonitorService enabled; Tencent installs it; `15-tencent-agents.sh` waits until it runs. It uses each instance's own metadata (no key), so clones report to their own account. **Cloud Security (CWP): not installed** (see section 4b). | Cloud Monitor needed for OS metrics and the `/var/log/audit` alarm (E-05/E-06). Its world-writable files: E-01. |
| Disk layout | Golden image on a **50 GB** disk. `10-disk.sh` grows the LVM partition and PV, then extends `/` to 12 GiB, `/var` to 14 GiB, `/var/log` to 8 GiB (others unchanged; ~0.8 GiB free in the VG). It also installs `grow-rootvg.service`: instances launched with a **larger** disk grow the PV at boot and the extra space stays free in the VG (`lvextend -r` as needed). | Owner decision: use the full 50 GB for the partitions that need it. |
| Login users | `cloud-user` is created by cloud-init on each instance (no sudo, no keys; cleanup removes the temp CVM's copy). The Tencent launch key pair lands in root's `authorized_keys` and cannot be used (CIS blocks root SSH). Admin via TAT / OrcaTerm passwordless login; OS team keys added later (`30-users.sh`). | Owner decision 2026-12-05 (option 2). |
| Satellite client | `25-satellite-client.sh`: `/etc/golden-image-release`, first-boot `satellite-register.service` (Satellite name, organization and activation key baked in from `stage3/satellite-defaults.conf`, optional user data override; logs in `/var/log/satellite-register.log` and the journal), `/usr/local/sbin/golden-compliance-scan` (first scan after registration if a policy ID is set). No SSH user or remote execution. Cleanup removes subscription identity. | Owner decisions 2026-12: automatic registration when a server is provisioned; no SSH remote execution (new production Satellite). Earlier test design: [compliance-tracking-design.md](compliance-tracking-design.md), [satellite-test.md](satellite-test.md). |
| GSOC log forwarding | `35-gsoc-rsyslog.sh`: rsyslog drop-in to 172.29.31.11:514/TCP with disk queue, validated with `rsyslogd -N1`; cleanup removes queue and journal cursor. | InfoSec requirement. Details and open points: [gsoc-logging.md](gsoc-logging.md). |
| Failure handling | Temp CVM terminated on any failure; `keep_on_fail=1` keeps it for debugging | No orphaned paid instances. |
| Base image selection | Parameter `base_image`: `latest` (newest NORMAL private image named `rhel10-cvm-cis-l1-*`) or an `img-` ID | Normal use needs no ID; a specific ID allows rebuilds. |
| Golden image name | `rhel10.2-cvm-cis-l2-golden-<base version>-<YYYYMMDDhhmm>` (`-l1-` for `cvm`) | Sorts by date, shows the base it came from. |
| Golden image tags | Organisation tags (`dialog:*`, `ManagedBy`) plus `BaseImage`, `CISProfile`, `GitCommit`, `BuildDate`, `Pipeline` | Traceability for SCP allow-list and audits. |
| Placeholders | `20-agents.sh` (SOC agents, Deep Security), `30-users.sh` (OS team users) log "not configured" and exit 0 | Pipeline works end to end now; fill in when InfoSec/OS team provide details. |

## 4. Cleanup list (90-cleanup.sh)

- Remove `tmpadmin` and its home if the base image has it (our Stage 1 base does; end its session first, force; fail if it remains).
- Remove `cloud-user` (created on the temp CVM) and `/root/.ssh/authorized_keys`; fail if any `authorized_keys` remains.
- Satellite: unregister/clean, remove consumer certs, facts, `/etc/sysconfig/satellite`, `/etc/golden-satellite.conf`, the register marker (keeps `/etc/golden-satellite-defaults.conf`); fail if `satellite-register.service` is not enabled.
- `cloud-init clean --logs --seed` so each new instance runs first-boot again.
- Remove `/etc/ssh/ssh_host_*` (regenerated at first boot).
- Empty `/etc/machine-id` (regenerated at first boot).
- Remove Tencent per-instance files that first boot recreates (`/etc/uuid`).
- Clear journal, audit and other logs, shell history, `/tmp`, `/var/tmp`.
- Build the AIDE database last (`aide --init`), so it matches the golden image.
- Deep Security / SOC agent identity reset: added with those agents.

## 4a. Known risks

- Cloud Monitor's `stargate` runs `ip`, which inherits stargate's pid/lock files; SELinux
  denies `ip` writing them (`ifconfig_t` -> `usr_t`/`var_run_t`). Harmless (nothing breaks),
  but adds audit-log noise. If frequent: a `dontaudit`-only SELinux module.

## 4b. Cloud Security (CWP) agent: why it is not in the golden image

- Tencent auto-installs CWP (YunJing) on its own public images (the builder has it), but
  **not** on our imported image: no install attempt was seen on the temp CVM.
- The CWP console's Linux install command works on the image (tested 2026-12-05:
  version 5.4.4.226, SELinux enforcing, system `running`), but it needs the account's
  **install key** (`-k=`). The installer saves it as the agent's token.
- That token ties the agent to the **account that owns the key**. A golden image built in
  the Central account with the Central key would make every Prod and Non-Prod instance
  report to the **Central account's** CWP: their own security teams would not see them,
  licences and alerts would land in Central. (Likely behaviour; not yet tested.)
- Cloud Monitor has no such key: it reports to the instance's own account.

**Decision (owner, 2026-12-05):** do not install CWP in the golden image for now.
**Open, for InfoSec:** does the organisation use **CWP multi-account management** (one
central account seeing all accounts)?
- Yes: baking CWP with the Central key may be acceptable; the install code exists
  (git history, commit `ce83d69`, `15-tencent-agents.sh`).
- No: install CWP at **first boot with the launching account's own key**, passed in user
  data (same pattern as Deep Security activation). Golden image carries only a small
  first-boot unit, no key.

The SSM secret `rhel-img-pipeline-shared-cwp-install-key` is kept but not used.
## 5. Infra and permission changes

- New TAT command `rhel-img-pipeline-shared-run-golden` (parameters `variant`, `base_image`, `keep_on_fail`).
- Builder CAM role: add `cvm:DescribeInstancesStatus`, `cvm:CreateImage` on instances,
  `tag` permissions needed by `RunInstances` with tags; verify in the first run.
- COS lifecycle: `reports/` kept 365 days (images/ stays 30 days).
- Later (E-04): scope the builder role's `tat:*` to pipeline-tagged instances.

## 6. Owner decisions (2026-12-05)

| # | Question | Decision |
|---|---|---|
| 1 | Run steps through TAT as root | Yes |
| 2 | Disk | 50 GB, extra space to the partitions that need it (split in section 3) |
| 3 | Report retention in COS | 365 days (`reports/` lifecycle rule) |
| 4 | Gate blocks on any failure outside the allowed list | Yes |
| 5 | Naming and tags | Yes |
| 6 | Tencent agents | Cloud Monitor baked in. Cloud Security (CWP) **not installed for now**, pending InfoSec answer on CWP multi-account management (section 4b). |

## 7. How to run

TAT console, command `rhel-img-pipeline-shared-run-golden` on the builder:
`variant=cvm-l2`, `base_image=latest` (or an `img-` id), `keep_on_fail=0` (`1` keeps the
temp CVM after a failure for debugging). The last output line is the golden image id.
Reports: `cos://rhel-img-pipeline-1452370164/reports/<golden name>/` (summary, HTML report,
XCCDF results, step logs, `build.json`) and `/opt/image-pipeline/reports/` on the builder.