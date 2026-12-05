# Pipeline: stages 1 and 2

Runs on the builder CVM. Builds the base qcow2 with Red Hat Image Builder, uploads it
to COS, imports it as a Tencent custom image and waits until it is usable.
Design and status: [../docs/PROGRESS.md](../docs/PROGRESS.md).

| File | Role |
|---|---|
| `run-pipeline.sh` | Entry point (used by TAT). Reads the Red Hat token from SSM, runs the playbook. |
| `ansible/site.yml` | Orchestrates the steps. Variants `cvm` (RHEL 10.2) and `tke` (RHEL 9.8). |
| `build-image.sh` | Red Hat Image Builder API client. `build-image.ps1` is the Windows equivalent. |
| `import-to-tencent.sh` | `check-os`, `upload`, `import`, `wait`, `run`. |
| `request-*.json` | Base image definitions (`request-rhel10-cvm.json` L1, `request-rhel10-cvm-l2.json` L2, `request-rhel9-tke.json`). Bump `image_name` version on every change. |
| `files/` | Files baked into the image, referenced from requests as `"data": "@file:<path>"`: `cloud.cfg`, `skel/*` (0640 dotfiles), `sshd-cis-allowgroups.conf`, `cis-instance.service`. `ds-activate.*` is kept for Stage 3. |
| `tat-invoke.sh` | Optional: start the TAT command from a shell and wait for the result. |
| `golden.sh` | Stages 3-5: temp CVM from a base image, `stage3/` steps via TAT, scan gate, cleanup, CreateImage (TAT command `run-golden`). |
| `stage3/` | Steps run on the temp CVM as root (`10-disk`, `20-agents`, `30-users`, `40-hardening`, `80-scan`, `90-cleanup`) and the allowed-failures lists per variant. |

## Normal use: TAT

TAT console, command `rhel-img-pipeline-shared-run-pipeline`, run on the builder.
Each run pulls the latest `main` from Git first.

| Parameter | Values |
|---|---|
| `variant` | `cvm` (RHEL 10.2, CIS L1), `cvm-l2` (RHEL 10.2, CIS L2), `tke` (RHEL 9.8, paused) |
| `dry_run` | `1` = ImportImage dry run, `0` = real import |
| `os_type`, `os_version` | `default`, or a Tencent import OS name/version |

The full log stays on the builder in `/var/log/image-pipeline/`. TAT keeps only the last 24 KB of output.

From a shell instead of the console:

    export COMMAND_ID=<terraform output tat_command_id> INSTANCE_ID=<terraform output builder_instance_id>
    ./tat-invoke.sh cvm 1

## Manual run on the builder (as root)

    cd /opt/image-pipeline/repo/pipeline
    ./run-pipeline.sh cvm 1

Without Ansible:

    ./build-image.sh build request-rhel10-cvm.json /opt/image-pipeline/images
    COS_BUCKET=rhel-img-pipeline-1452370164 OS_VERSION=10 \
      ./import-to-tencent.sh run /opt/image-pipeline/images/rhel10-cvm-cis-l1-v1.0.8.qcow2

The build is skipped when the qcow2 for that image name already exists.
