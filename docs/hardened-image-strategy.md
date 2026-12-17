# Hardened RHEL images on Tencent Cloud: current state and proposal

| | |
|---|---|
| Audience | Project management, InfoSec, platform owners |
| Author | Geeth Dulanjana (Cloudops) |
| Date | 2026-12-06 |
| Detail | [PROGRESS.md](PROGRESS.md) (full record), design docs linked per section |

## Summary

We replaced the manual RHEL image process with an automated pipeline that produces
**CIS Level 2 hardened** RHEL 10.2 images for Tencent CVM and proves it with scans.
We have also shown, on a test Red Hat Satellite, that **every server launched from these
images registers itself, is scanned, and reports drift** (any change to a hardened
setting) without manual work.

The proposal: make the hardened image the **only** RHEL image that can run in our
Tencent organization, distribute it through an approval step, and keep every running
server under Satellite monitoring. Six controls work together (section 3); three are
built and tested, three need decisions.

What we need: decisions on distribution and enforcement (section 6), InfoSec sign-off on
six written CIS exceptions, and production Satellite and RHEL licensing.

## 1. Problem

- Images were built and published by hand: inconsistent, slow, little evidence.
- Nothing proved that a running server was still hardened after launch.
- Nothing stopped teams from launching unhardened or unapproved images.

## 2. What is built and proven

```mermaid
flowchart LR
  RH[Red Hat Image Builder<br/>CIS L2 at build] --> BASE[Base image<br/>imported to Tencent]
  BASE --> GOLD[Golden image<br/>org changes, scan gate,<br/>cleanup, CreateImage]
  GOLD --> CVM[Server launched<br/>from golden image]
  CVM -->|first boot: register| SAT[Red Hat Satellite]
  CVM -->|compliance report| SAT
```

| Capability | Status | Evidence |
|---|---|---|
| Base image build + import (Red Hat Image Builder -> Tencent) | **Automated** (one TAT command) | RHEL 10.2, CIS L2 base `v1.0.4`: 418 pass, 5 fail, all written exceptions; clean boot; Tencent import inspection passes |
| Golden image (disk layout, Tencent Cloud Monitor, Satellite client, scan gate, identity cleanup) | **Automated** (one TAT command) | 417 pass / 6 fail / **0 unexpected**; build stops on any unexpected failure; reports kept 365 days |
| Registration at first boot | **Proven** on test Satellite | New server registered, set its automation account, scanned and uploaded within ~1 minute of boot |
| Recurring compliance scans | **Not set up** | Proven on the test Satellite over SSH remote execution; removed for the production Satellite (no SSH user on the image). Only the first scan after registration runs. |
| Drift detection | **Proven** | Changing root-login setting on a test server showed as failed rules in Satellite |
| Image identity | **Proven** | Satellite shows which golden image, base image, CIS profile and pipeline commit each server came from |

CIS status (golden images from the Tencent encryption-capable base): raw CIS L2, no
exceptions. Two rules cannot pass because InfoSec requires rsyslog forwarding to GSOC, and
are recorded as scanner limitations: journald and rsyslog active together (journald is part
of systemd and cannot be turned off) and systemd-journal-upload (applies only when journald
is the logging system) (E-08, E-02). Approved exceptions: passwordless sudo for
cloud-user and the OS team admins (E-09), auditd logs rotate and a full audit disk does not stop the
server (E-05, E-06), and Cloud Monitor agent logs that the agent recreates
as world-writable on running instances (E-01). Separate access note: TAT root access path (E-04).
Each has a reason and compensating controls in the exception register.

## 3. How we restrict usage to the hardened image

No single control is enough; together they make it hard to run an unhardened server and
easy to see one if it happens.

```mermaid
flowchart TB
  C1[1. Build: only the pipeline<br/>produces golden images] --> C2[2. Distribute: approved images<br/>shared from the Central account]
  C2 --> C3[3. Prevent: organization policy<br/>allows only approved images]
  C3 --> C4[4. Register: every server joins<br/>Satellite at first boot]
  C4 --> C5[5. Monitor: scheduled scans,<br/>drift alerts]
  C5 --> C6[6. Reconcile: daily check of<br/>Tencent inventory vs Satellite]
```

| # | Control | What it stops | Status |
|---|---|---|---|
| 1 | **Build**: golden images only from the pipeline; scan gate; evidence stored | Hand-made or unscanned images | Built |
| 2 | **Distribute**: share from the Central account to Non-Prod, then Prod, after an approval | Unreviewed images reaching Prod | Designed ([release-pipeline-design.md](release-pipeline-design.md)) |
| 3 | **Prevent**: organization policy (SCP) allow-list in Prod/Non-Prod accounts | Launching any other image | Needs decision; Tencent condition keys to confirm |
| 4 | **Register**: first-boot Satellite registration; optional quarantine if it fails | Servers outside Satellite | Registration proven; quarantine proposed |
| 5 | **Monitor**: weekly scans in Satellite; optional frequent scans via TAT + Cloud Monitor alarms | Unnoticed drift | Weekly proven; frequent proposed |
| 6 | **Reconcile**: daily comparison of golden-image servers in each account with Satellite hosts | Servers that bypassed 3-5 (disabled agent, removed registration) | Proposed |

Controls 3 and 6 are the strongest: they act outside the server, so a server admin cannot
switch them off.

## 4. Release process (proposed)

New Red Hat security fixes trigger a rebuild automatically:

1. Daily check for new RHEL advisories (plus a monthly build and manual runs).
2. Rebuild base and golden images (Image Builder includes all fixes to that day).
3. Automatic smoke test: launch, Satellite registration, scan, boot health.
4. E-mail with scan and test results and package changes.
5. Named approver approves; image shared to Non-Prod, then Prod; allow-list updated.
6. Old images retired after a grace period.

New RHEL minor versions (about every 6 months, e.g. 10.2 -> 10.3) are a planned change:
update the request, rebuild, review CIS results and exceptions.

## 5. Risks and dependencies

| Risk / dependency | Impact | Mitigation / owner |
|---|---|---|
| RHEL licensing: images built with a Red Hat Developer account; Satellite is a 60-day evaluation | Not valid for production | Production RHEL and Satellite subscriptions (procurement) |
| Production Satellites (Non-Prod, Prod) and network paths from each account | Registration and scans need them | Platform / network teams |
| Satellite unavailable | New servers cannot register | Quarantine instead of stopping boot; local checks on reboot |
| TAT gives root on every server (needed by Tencent and the pipeline) | Privileged access path | Restrict TAT in CAM, MFA, CloudAudit (E-04) |
| Tencent host security (CWP) agent: install key ties servers to the Central account | Wrong account reporting | Not installed for now; InfoSec decision pending |
| SOC agents, Deep Security, OS team users | Not in images yet | Placeholders ready; details from InfoSec / OS team |

## 6. Decisions requested

| # | Decision | Recommendation |
|---|---|---|
| 1 | Approve the six-control approach (section 3) as the target | Yes |
| 2 | Release: rebuild base each release; trigger severity; monthly day | Rebuild base; Critical + Important; first Monday |
| 3 | Approval and e-mail: who approves, e-mail service | Named approver via an audited approval step; company SMTP relay or Tencent SES |
| 4 | Distribution: account list, days in Non-Prod before Prod, images kept | e.g. 7 days in Non-Prod, keep last 3 |
| 5 | Allow-list: how the organization policy is managed | Managed as code with review |
| 6 | Enforcement if registration fails: quarantine or power-off | Quarantine |
| 7 | InfoSec sign-off on exceptions E-01..E-06; CWP decision | - |
| 8 | Production licensing and Satellites | Start procurement now (longest lead time) |

## 7. Next steps (estimates)

| Phase | Work | Rough effort |
|---|---|---|
| A | Release pipeline: trigger, rebuild, smoke test, e-mail, approval, sharing | 1-2 weeks after decisions 2-4 |
| B | Allow-list and daily reconciliation | ~1 week after decision 5 and account access |
| C | Registration enforcement (quarantine) and frequent scans with Cloud Monitor alarms | ~1 week |
| D | Production Satellites, licensing, agents and users | Depends on other teams |
