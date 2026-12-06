# Test Red Hat Satellite: runbook

Purpose: a **test** Satellite (60-day evaluation) in the build VPC to prove registration
and compliance tracking of golden-image CVMs before using the Non-Prod / Prod Satellites.
Scope: **registration and compliance only** (no content sync). Design:
[compliance-tracking-design.md](compliance-tracking-design.md).

| Item | Value |
|---|---|
| FQDN | `satellite-imgpipe.dialog.lk`: A record added **by hand** in the existing Private DNS zone `dialog.lk`; the build VPC must be attached to that zone |
| CVM | `MA5.LARGE32` (4 vCPU / 32 GB; the account only allows listed instance types), RHEL 9 (Tencent public image), 100 GB system + 100 GB data disk (`/var/lib/pulp`) |
| Network | subnet az1, SG `…-sg-satellite`: 22, 80, 443, 8443, 9090, 1883 from the VPC only |
| Org / location | `ImagePipeline` / `ap-singapore` |
| Terraform | `infra/satellite.tf` (`satellite_enabled`, off by default) |
| Install | `satellite/install-satellite.sh` (interactive, once) |

## 0. Before you start (Red Hat account)

1. Get the **Red Hat Satellite evaluation** (redhat.com, 60 days) on your Red Hat account.
2. In console.redhat.com > Inventory > **Activation keys**: create a key the Satellite
   server itself registers with. Note the **organization ID**.
3. In the Customer Portal > Subscriptions > **Subscription Allocations**: create an
   allocation of type Satellite (matching version), add subscriptions, **export the
   manifest** (`manifest.zip`). Needed in step 4.

## 1. Create the CVM and DNS

Pick the Tencent **public RHEL 9** image id in the CVM console (Images > Public images), then:

```bash
cd infra
terraform plan -var satellite_enabled=true -var satellite_image_id=img-xxxxxxxx -out tfout
terraform apply tfout
terraform output satellite_fqdn satellite_private_ip
```
The plan should add the Satellite CVM and its SG (no DNS).

Then, by hand in the Private DNS console, zone **`dialog.lk`**:
1. Add an **A record** `satellite-imgpipe` -> the `satellite_private_ip` output (TTL 300).
2. Make sure the zone is **associated with the build VPC** (`terraform output vpc_id`).
   Without it, CVMs in this VPC cannot resolve the name.
3. Check from the builder: `getent hosts satellite-imgpipe.dialog.lk`.

## 2. Install Satellite (once, about 30-45 min)

OrcaTerm passwordless login (root) on the Satellite CVM:
```bash
curl -fsSLO https://raw.githubusercontent.com/geethdulanjana/image-builder-rhel-automated/main/satellite/install-satellite.sh
bash install-satellite.sh
```
It sets the hostname and `/etc/hosts`, mounts the data disk, registers the server to
Red Hat (prompts for org ID and activation key), picks the newest `satellite-6.x` repo,
installs, and runs `satellite-installer` with the **OpenSCAP plugin** and **pull-mode
remote execution**. It prompts for the new **admin password** (store it in the vault).
Log: `/root/install-satellite.log`.

## 3. Check

```bash
satellite-maintain service status | tail -3
hammer ping
```
`hammer` asks for `admin` and the password.

### UI from your laptop (public CLB, testing only)

```bash
terraform apply -var satellite_enabled=true -var satellite_image_id=img-xxxxxxxx -var satellite_public_ui=true
terraform output satellite_ui_public_ip
```
`satellite_ui_admin_cidrs` (in `terraform.tfvars`) lists the only public IPs allowed (`/32`).
On the laptop, hosts file (`C:\Windows\System32\drivers\etc\hosts`):
`<CLB public IP>  satellite-imgpipe.dialog.lk`, then open `https://satellite-imgpipe.dialog.lk`
(self-signed CA warning is expected). TCP 443 is passed through; TLS ends on Satellite.
**Turn it off after testing:** `-var satellite_public_ui=false`. This exposes the Satellite
admin UI to the internet (IP allow-list + admin password); do not do this for real Satellites.

## 4. Manifest, activation key, SCAP content

Copy `manifest.zip` to the Satellite (for example via COS and `coscli`), then:
```bash
ORG=ImagePipeline
hammer subscription upload --organization "$ORG" --file manifest.zip
hammer activation-key create --organization "$ORG" --name golden-cvm-test \
  --lifecycle-environment Library --content-view "Default Organization View" --unlimited-hosts
```
SCAP content must be the **same SSG version as the golden image** (rule ids). The RHEL 9
`scap-security-guide` on the Satellite (same 0.1.82) does **not** contain `ssg-rhel10-ds.xml`.
Golden builds store the exact file in COS: `reports/<golden name>/ssg-rhel10-ds.xml` (+ `ssg-version.txt`).
Get it onto the Satellite with a pre-signed URL made on the builder
(`coscli signurl cos://<bucket>/reports/<golden name>/ssg-rhel10-ds.xml`), `curl -o` on the Satellite, then:
```bash
hammer scap-content create --organization "$ORG" --title "SSG RHEL 10 (golden image)" \
  --scap-file ssg-rhel10-ds.xml
```

### Tailoring file and compliance policy

The tailoring file = CIS profile minus the written exceptions (built from
`pipeline/stage3/allowed-failures-cvm-l2.txt` in Git), so a host that still matches the
golden image scores 100% and any failure is drift:
```bash
curl -fsSLO https://raw.githubusercontent.com/geethdulanjana/image-builder-rhel-automated/main/satellite/make-tailoring.sh
bash make-tailoring.sh cvm-l2 /root/usr/share/xml/scap/ssg/content/ssg-rhel10-ds.xml /root/tailoring-golden-cvm-l2.xml
hammer tailoring-file create --organization ImagePipeline --name "golden-cvm-l2" \
  --scap-file /root/tailoring-golden-cvm-l2.xml
```
The compliance policy (SCAP content + CIS L2 profile + this tailoring file, schedule,
host group) is created after the first host is registered.

## 5. Register a golden-image test CVM by hand (proves the path)

On a golden-image test CVM, as root:
```bash
curl -fsS -o /root/katello-ca.rpm http://satellite-imgpipe.dialog.lk/pub/katello-ca-consumer-latest.noarch.rpm
rpm -Uvh /root/katello-ca.rpm
subscription-manager register --org=ImagePipeline --activationkey=golden-cvm-test
```
The host should appear in Satellite > Hosts. After this works, the pipeline gets the
automatic first-boot registration and the tailoring/compliance policy (design section 6).

## Notes

- Test system: `satellite-installer` keeps the admin password in its answers file
  (`/etc/foreman-installer/scenarios.d/satellite-answers.yaml`, root only).
- The evaluation expires after 60 days; registered test hosts then stop receiving content.
- Remove: unregister hosts, `terraform apply -var satellite_enabled=false`, then delete the
  `satellite-imgpipe` A record in `dialog.lk` by hand.
