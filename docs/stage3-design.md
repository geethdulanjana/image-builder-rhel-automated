# Stage 3 to 5: golden image (design, for review)

Status: **draft, waiting for owner decisions** (section 6). Nothing is built yet.

## 1. Goal

Turn the CIS-hardened **base image** (today `rhel10-cvm-cis-l1-v1.0.8`) into a **golden image**
that Prod and Non-Prod instances launch from, with no manual steps:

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
  B->>CVM: RunInstances (base image, az1, no public IP, no monitor/security agents)
  B->>CVM: wait RUNNING + TAT agent online
  B->>T: TAT: 10-disk-grow, 20-agents, 30-users, 40-hardening (as root)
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
| Scan gate | Fail if any CIS L1 rule fails that is not in `pipeline/stage3/allowed-failures-cvm.txt` (today: E-02 journal-upload, E-03 GRUB password) | Exceptions are explicit and reviewed in Git. |
| Scan timing | Scan after all changes, just before cleanup | Cleanup only removes things (temp user, state); it cannot add CIS failures. |
| Tencent monitor/security agents | **Not** baked. Temp CVM launched with them disabled; Tencent installs them at each Prod launch | Agents carry per-instance identity; baking them clones it. Exception E-01 covers their files in Prod. |
| Disk growth | Stage 3 installs `grow-rootvg.service`: on every boot `growpart` the LVM partition and `pvresize`; **space stays free in the volume group** | Instances get any disk size; teams extend `/var` etc. with `lvextend -r` when needed. |
| Failure handling | Temp CVM terminated on any failure; `keep_on_fail=1` keeps it for debugging | No orphaned paid instances. |
| Base image selection | Parameter `base_image`: `latest` (newest NORMAL private image named `rhel10-cvm-cis-l1-*`) or an `img-` ID | Normal use needs no ID; a specific ID allows rebuilds. |
| Golden image name | `rhel10.2-cvm-cis-l1-golden-<base version>-<YYYYMMDDhhmm>` | Sorts by date, shows the base it came from. |
| Golden image tags | `BaseImage`, `CISProfile`, `GitCommit`, `BuildDate`, `Pipeline` | Traceability for SCP allow-list and audits. |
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

## 5. Infra and permission changes

- New TAT command `rhel-img-pipeline-shared-run-golden` (parameters `variant`, `base_image`, `keep_on_fail`).
- Builder CAM role: add `cvm:DescribeInstancesStatus`, `cvm:CreateImage` on instances,
  `tag` permissions needed by `RunInstances` with tags; verify in the first run.
- COS lifecycle: `reports/` kept 365 days (images/ stays 30 days).
- Later (E-04): scope the builder role's `tat:*` to pipeline-tagged instances.

## 6. Decisions needed from the owner

1. **TAT as the way to run steps** on the temp CVM (instead of SSH + sudo)?
2. **Disk growth:** leave new space free in the volume group (proposed), or always give it to `/var`?
3. **Report retention** in COS: 365 days?
4. **Gate:** block the golden image on any L1 failure outside the allowed list?
5. **Naming and tags** as in section 3?
