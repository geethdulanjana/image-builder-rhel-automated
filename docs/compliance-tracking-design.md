# Compliance tracking and Satellite registration (design, for review)

Status: **draft**. A **test Satellite** (evaluation, registration + compliance only) is being built first to prove the design: [satellite-test.md](satellite-test.md). Inputs for the real Non-Prod / Prod Satellites (section 7) still needed later.

## 1. Goal

The golden image leaves the pipeline with a known CIS result (L2: 417 pass, 6 fail, all
written exceptions). After distribution we must be able to see, for every CVM that runs
the image:

1. **Which image** it was built from (golden name, base image, CIS profile, pipeline commit).
2. **Whether it still matches the hardened baseline**: any rule that passed in the golden
   image and fails later is **drift** (someone changed or "tailored" a hardened setting).
3. That it is **registered to the right Red Hat Satellite** (Non-Prod or Prod) for content,
   subscriptions, inventory and compliance.

## 2. Proposed approach

```mermaid
flowchart LR
  subgraph Pipeline[Image pipeline, Central account]
    G[Golden image<br/>+ /etc/golden-image-release<br/>+ Satellite CA certs<br/>+ first-boot register unit]
    T[Tailoring file<br/>= baseline minus written exceptions]
  end
  subgraph Acct[Non-Prod / Prod account]
    V[CVM from golden image]
  end
  subgraph Sat[Red Hat Satellite, Non-Prod / Prod]
    P[OpenSCAP compliance policy<br/>CIS L2 + tailoring file<br/>scheduled scans]
    R[Reports, dashboard, alerts]
  end
  G -->|launch, user data: satellite env| V
  V -->|first boot: register with activation key| Sat
  T -->|uploaded per golden version| P
  P -->|scan via remote execution| V
  V -->|ARF report| R
```

| Part | Proposal | Why |
|---|---|---|
| Image identity | Stage 3 writes `/etc/golden-image-release` (golden name, base image, CIS profile, commit, build date). Registration reports it to Satellite as a host fact/parameter. | Filter hosts by image version in Satellite; spot hosts not built from a golden image. |
| Baseline | The pipeline generates an **XCCDF tailoring file** from `stage3/allowed-failures-<variant>.txt` (the written exceptions are unselected) and stores it with the golden reports. | A host that matches the golden image scores **100%**. Any failure is drift, no manual comparison. |
| Recurring scans | **Satellite OpenSCAP compliance policy** per environment: CIS L2 profile + tailoring file, schedule e.g. weekly, assigned to golden-image hosts. | All hosts are registered to Satellite anyway; central reports, history, ARF export for audits. |
| Registration | Golden image carries a **first-boot unit** `satellite-register.service` and the Satellite CA certificates (public). The launch passes the environment in **user data** (`/etc/sysconfig/satellite`: Satellite URL, org, activation key). The unit installs the CA, registers with the activation key, sets the image facts, then removes the key file. | The image stays **account-neutral** (same lesson as CWP): each account registers to its own Satellite. No keys in the image. |
| Build-time | The temp CVM does **not** register. Cleanup also runs `subscription-manager clean` and removes consumer certs as a safety net. | No duplicate consumer identity in clones. |
| Deregistration | Satellite stale-host cleanup (hosts not checked in for N days), plus optional unregister on shutdown. | Terminated CVMs do not leave ghost hosts. |

## 2a. Proven on the test Satellite (2026-12-06)

Golden-image CVM registered by hand (activation key `golden-cvm-test`), then scanned **itself**
and uploaded the result, with no SSH, no remote execution and no extra packages:
- `oscap xccdf eval --tailoring-file <golden tailoring> --profile xccdf_org.imgpipe_profile_golden_cvm_l2 --results-arf arf.xml ssg-rhel10-ds.xml`
  -> **417 pass, 0 fail**.
- ARF compressed with bzip2 (python3), `POST https://<satellite>:9090/compliance/arf/<policy id>`
  with the host's registration certificate (`/etc/pki/consumer/{cert,key}.pem`, CA
  `/etc/rhsm/ca/katello-server-ca.pem`), headers `Content-Type: text/xml`,
  `Content-Encoding: x-bzip2` -> **HTTP 200**, report in Satellite.

This is the chosen scan method (section 3 alternative): a weekly systemd timer on each host.

## 2b. SSH remote execution proven (2026-12-06, owner choice: SSH instead of pull)

| Piece | Setting |
|---|---|
| Satellite | REX script mode `ssh` (`satellite-installer --foreman-proxy-plugin-remote-execution-script-mode=ssh`); settings `remote_execution_ssh_user = satrex`, `remote_execution_effective_user = root`, `remote_execution_effective_user_method = sudo`, `remote_execution_connect_by_ip = true`; smart proxy remote working dir `/var/lib/satrex-rex` |
| Host | user `satrex` (group `sshusers`), `authorized_keys` = Satellite key (`https://<satellite>:9090/ssh/pubkey`), `/etc/sudoers.d/50-satrex`: `satrex ALL=(ALL) ALL` (**sudo with password**, CIS kept; password from `pwmake`, stored hidden in Satellite as `remote_execution_effective_user_password`), dir `/var/lib/satrex-rex` (0700, satrex). NOPASSWD (E-07) was tested and withdrawn. |
| Network | SSH 22 to hosts **from the Satellite/Capsule IP only** |
| Result | job "Run Command" ran as root (`uid=0`), exit 0 |

Sudo password requirements under CIS: pwquality (min 14 chars, 4 classes, no long repeats/sequences; first attempt failed because `passwd` rejected the password and left the account locked), 365-day maximum age (rotation needed on all hosts and in Satellite before expiry), faillock (a wrong password in Satellite locks `satrex`).

## 3. Remote execution: an important constraint

Satellite runs scans through **remote execution**. The default (SSH push as root) does not
work with our image: CIS disables root SSH and SSH allows only `wheel`/`sshusers`; a
dedicated user with passwordless sudo would fail CIS (`sudo NOPASSWD`).

Proposal: **pull-based remote execution** (`rhc` / yggdrasil over MQTT): the host connects
out to Satellite/Capsule, no inbound SSH. Alternative if Satellite cannot use pull mode: a
local `systemd` timer runs `oscap` with the same tailoring and uploads the ARF report to
Satellite (`foreman_scap_client`).

## 4. Drift alerting

- Satellite compliance dashboard and per-host report; e-mail notification for failed rules.
- Optional: forward compliance results to the SIEM with the SOC.

## 5. Network

Instances in the Non-Prod/Prod VPCs need a path to their Satellite or a Capsule (HTTPS 443,
plus the pull-mode port, typically MQTT 1883). The build VPC has no NAT; the instance
accounts' network design decides this.

## 6. Pipeline changes (when inputs are known)

1. Stage 3: write `/etc/golden-image-release`; install Satellite CA certs and
   `satellite-register.service` (+ `subscription-manager`, `rhc` packages in the base image).
2. Stage 3/4: generate the tailoring file (`autotailor`), store it in COS reports and Git.
3. Cleanup: `subscription-manager clean`, remove `/etc/pki/consumer`, `/etc/rhsm/facts/*`.
4. Satellite side (per environment): compliance policy, tailoring upload, schedule, host
   group, stale-host cleanup. Done by the Satellite admins or via Ansible/API.

## 7. Inputs needed

1. Satellite **version**, **URLs** of Non-Prod and Prod Satellite (or Capsules), and their
   **organization/location** names.
2. **Network**: can CVMs in the Non-Prod/Prod VPCs reach Satellite/Capsule (443, MQTT)?
   Through CCN, VPN or peering?
3. **Activation keys** per environment (who owns them, content view, lifecycle environment).
4. Is the **OpenSCAP (compliance) plugin** enabled in Satellite? Is **pull-mode remote
   execution** available?
5. How should an instance know its environment: **user data** at launch (proposed), or a
   fixed mapping from Tencent account to Satellite?
6. Scan **frequency** and who receives drift alerts.
7. Are other RHEL servers already registered to these Satellites (existing conventions:
   host groups, naming, facts)?
