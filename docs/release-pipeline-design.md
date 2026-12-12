# Golden image release and distribution (design, for review)

Status: **draft, waiting for owner decisions** (section 6). Nothing is built yet.

## 1. Goal

When Red Hat releases security fixes, produce the next golden image automatically, scan
and test it, e-mail the result, and after approval distribute it to the Non-Prod and Prod
accounts (and update the SCP allow-list).

## 2. Flow

```mermaid
flowchart LR
  T[Trigger<br/>new RHSA, monthly, or manual] --> B[Base pipeline<br/>Image Builder: latest fixes<br/>+ ImportImage]
  B --> G[Golden pipeline<br/>stage 3, scan gate, CreateImage]
  G --> S[Smoke test<br/>test CVM with user data:<br/>boot, Satellite registration, scan]
  S --> M[E-mail: summary,<br/>scan + test results, links]
  M --> A{Approval}
  A -->|approve| N[Share to Non-Prod]
  N --> P[Share to Prod<br/>+ SCP allow-list]
  P --> R[Notify; retire old images]
  A -->|reject| X[Mark rejected; notify]
```

| Step | Proposal |
|---|---|
| Trigger | Daily check of the **Red Hat Security Data API** (public) for new advisories (RHSA) for RHEL 10 since the last golden build, at or above a severity threshold. Plus a **monthly** scheduled build and a **manual** TAT run. Runs on the builder (systemd timer). |
| Base | Rebuild the base image each release (Image Builder includes all fixes up to that day). The minor version (`rhel-10.2`) is changed only on purpose. |
| Golden | Existing `run-golden` flow. The scan gate stops the release on any unexpected failure. |
| Smoke test | Launch a test CVM from the new golden image with Satellite user data; check `systemctl is-system-running`, `satellite-register` result, first scan 0 unexpected failures, Cloud Monitor agent; terminate. |
| E-mail | Golden name and ID, base image, packages/advisories since the previous golden image, scan summary, smoke-test result, links to reports (pre-signed COS URLs, 7 days), approval instructions. Also sent on failure. |
| Approval | An approver runs an "approve" step with the image ID (decision 4). Who and when is recorded (image tags + CloudAudit). |
| Distribution | `ModifyImageSharePermission` to the Non-Prod accounts first, then Prod (optionally after N days in Non-Prod). Tags `ReleaseStatus=approved|nonprod|prod|retired`. |
| SCP allow-list | Update with the new image ID (decision 6). |
| Retention | Keep the last N golden images shared; older ones are unshared after a grace period and deleted later. Base images kept while a shared golden image uses them. |
| Notifications | Start, failure (any step), ready for approval, distributed. |

## 3. Packages and advisories in the e-mail

The golden pipeline records `rpm -qa` per build (stored with the reports). The release
e-mail shows the package differences to the previous golden image and the RHSA ids that
triggered the build.

## 4. Where it runs

On the builder CVM (systemd timers + TAT commands), like the existing pipelines, unless a
CI tool is chosen (decision 4). All actions use the builder's CAM role.

## 5. Permissions

Builder role additionally needs `cvm:ModifyImageSharePermission` (already present),
`cvm:DescribeImageSharePermission`, image tagging, and (decision 6) the rights to update the
SCP. Cross-region distribution would also need `cvm:SyncImages`.

## 6. Decisions needed

1. **Patches:** rebuild the base image each release (A, recommended) or patch from Satellite (B)?
2. **Trigger:** daily RHSA check with which **severity** threshold (Critical only, or Critical + Important)? Plus monthly build: which day?
3. **E-mail:** Tencent **SES** (verified sender domain) or the company **SMTP relay** (host, port, auth)? Recipients?
4. **Approval:** run a TAT command `approve-golden <img-id>` (simple, audited), or a CI tool with a manual approval step (GitLab / GitHub Actions, which also needs a runner that can reach Tencent)?
5. **Accounts:** Non-Prod and Prod account **UINs**, same region (`ap-singapore`)? Wait N days in Non-Prod before Prod?
6. **SCP allow-list:** how is it managed today (Terraform, merge request, console)? Does it list image IDs or use another condition?
7. **Retention:** how many golden images to keep shared, and the grace period before old ones are unshared?
