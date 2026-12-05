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
  B->>CVM: RunInstances (base image, az1, no public IP, Cloud Monitor + Cloud Security ON)
  B->>CVM: wait RUNNING + TAT agent online
  B->>T: TAT: 10-disk, 15-tencent-agents (wait), 20-agents, 30-users, 40-hardening (as root)
  B->>T: TAT: 80-scan (OpenSCAP L1, gate on allowed exceptions)
  B->>T: SSH as tmpadmin: copy scan reports
  B->>COS: upload reports/<image-name>/
  B->>T: TAT: 90-cleanup (remove tmpadmin, cloud-init clean, host keys, machine-id, logs)
  B->>CVM: StopInstances, CreateImage, wait NORMAL
  B->>CVM: TerminateInstances (also on failure)
  B-->>Op: golden image ID
```

## 3. Design choices (proposed)

| Topic | Proposal | Why |
|---|---|---|
| How steps run on the temp CVM | **TAT `RunCommand` as root** (TAT agent is active since v1.0.7) | No password needed (`tmpadmin` sudo needs a password we only hold as a hash). Keeps working after cleanup removes `tmpadmin` and SSH host keys. Same tool as the pipeline. |
| Step scripts | `pipeline/stage3/NN-name.sh`, run in order, each idempotent, sent base64 via TAT | Small, readable, testable one by one. |
| Scan reports | Copied with `scp` as `tmpadmin` **before** cleanup, stored in COS `reports/<image-name>/` | TAT output is capped at 24 KB; the temp CVM has no COS credentials. |
| Scan gate | Fail if any rule of the variant's profile fails that is not in `pipeline/stage3/allowed-failures-<variant>.txt`. `cvm-l2`: E-02, E-03, E-05 (2 rules), E-06. `cvm`: E-02, E-03. | Exceptions are explicit and reviewed in Git. |
| Scan timing | Scan after all changes, just before cleanup | Cleanup only removes things (temp user, state); it cannot add CIS failures. |
| Tencent Cloud Monitor and Cloud Security agents | **Baked into the golden image** (owner decision, option B). The temp CVM is launched with MonitorService and SecurityService enabled. Tencent installs **Cloud Monitor** at launch; it does **not** auto-install **Cloud Security (CWP)** on this image (first run: no attempt). `15-tencent-agents.sh` then runs the CWP console install command with the account install key from SSM (`rhel-img-pipeline-shared-cwp-install-key`, v1) and fails if either agent is not running. The base image stays without them. | Agents present from first boot however an instance is launched. Their world-writable files fail one CIS rule: exception E-01, in the allowed list. They register with the instance id from metadata; `/etc/uuid` is removed in cleanup. |
| Disk layout | Golden image on a **50 GB** disk. `10-disk.sh` grows the LVM partition and PV, then extends `/` to 12 GiB, `/var` to 14 GiB, `/var/log` to 8 GiB (others unchanged; ~0.8 GiB free in the VG). It also installs `grow-rootvg.service`: instances launched with a **larger** disk grow the PV at boot and the extra space stays free in the VG (`lvextend -r` as needed). | Owner decision: use the full 50 GB for the partitions that need it. |
| Failure handling | Temp CVM terminated on any failure; `keep_on_fail=1` keeps it for debugging | No orphaned paid instances. |
| Base image selection | Parameter `base_image`: `latest` (newest NORMAL private image named `rhel10-cvm-cis-l1-*`) or an `img-` ID | Normal use needs no ID; a specific ID allows rebuilds. |
| Golden image name | `rhel10.2-cvm-cis-l2-golden-<base version>-<YYYYMMDDhhmm>` (`-l1-` for `cvm`) | Sorts by date, shows the base it came from. |
| Golden image tags | Organisation tags (`dialog:*`, `ManagedBy`) plus `BaseImage`, `CISProfile`, `GitCommit`, `BuildDate`, `Pipeline` | Traceability for SCP allow-list and audits. |
| Placeholders | `20-agents.sh` (SOC agents, Deep Security), `30-users.sh` (OS team users) log "not configured" and exit 0 | Pipeline works end to end now; fill in when InfoSec/OS team provide details. |

## 4. Cleanup list (90-cleanup.sh)

- Remove `tmpadmin` and its home (`userdel -r`).
- `cloud-init clean --logs --seed` so each new instance runs first-boot again.
- Remove `/etc/ssh/ssh_host_*` (regenerated at first boot).
- Empty `/etc/machine-id` (regenerated at first boot).
- Remove Tencent per-instance files that first boot recreates (`/etc/uuid`).
- Clear journal, audit and other logs, shell history, `/tmp`, `/var/tmp`.
- Build the AIDE database last (`aide --init`), so it matches the golden image.
- Deep Security / SOC agent identity reset: added with those agents.

## 4a. Known risks

- The CWP install key is part of the TAT invocation content for step `15-tencent-agents`, so it is visible in TAT invocation history to CAM users who can read TAT. Restrict TAT read access (E-04).
- The CWP agent package is downloaded over HTTP (`uo.yd.tencentyun.com`, Tencent internal domain, the URL the CWP console gives) without a published checksum.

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
| 6 | Tencent Cloud Monitor / Cloud Security agents | Baked into the golden image (option B); base image unchanged |

## 7. How to run

TAT console, command `rhel-img-pipeline-shared-run-golden` on the builder:
`variant=cvm-l2`, `base_image=latest` (or an `img-` id), `keep_on_fail=0` (`1` keeps the
temp CVM after a failure for debugging). The last output line is the golden image id.
Reports: `cos://rhel-img-pipeline-1452370164/reports/<golden name>/` (summary, HTML report,
XCCDF results, step logs, `build.json`) and `/opt/image-pipeline/reports/` on the builder.