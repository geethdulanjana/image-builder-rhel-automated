# TAT command that updates the pipeline from Git and runs it on the builder.
# Parameters are chosen at invoke time (console or pipeline/tat-invoke.sh).
# The content holds no secrets: the token is read from SSM at run time.
resource "tencentcloud_tat_command" "run_pipeline" {
  command_name       = "${local.name_prefix}-run-pipeline"
  description        = "git pull, then build a base image, upload to COS, import into CVM (variant=cvm|cvm-l2|tke, dry_run=0|1)."
  command_type       = "SHELL"
  username           = "root"
  working_directory  = "/opt/image-pipeline"
  timeout            = 7200
  enable_parameter   = true
  default_parameters = jsonencode({ variant = "cvm", dry_run = "1", os_type = "default", os_version = "default" })
  content            = <<-EOT
    #!/bin/bash
    set -euo pipefail
    export PATH=/usr/local/bin:/usr/bin:$PATH HOME=/root
    REPO='${var.pipeline_repo_url}'
    REF='${var.pipeline_ref}'
    D=/opt/image-pipeline/repo
    [ -d "$D/.git" ] || git clone "$REPO" "$D"
    git -C "$D" fetch --depth 1 origin "$REF"
    git -C "$D" checkout -q -f FETCH_HEAD
    echo "pipeline commit: $(git -C "$D" rev-parse --short HEAD)"
    export COS_BUCKET='${module.cos_images.bucket_name}'
    export RH_TOKEN_SECRET='${tencentcloud_ssm_secret.rh_offline_token.secret_name}'
    # Public key only (not secret). Private key: SSM secret ${module.ssh_keypair.ssm_secret_name}
    export TMPADMIN_PW_SECRET='${tencentcloud_ssm_secret.tmpadmin_pw_hash.secret_name}'
    export GRUB2_PW_SECRET='${tencentcloud_ssm_secret.grub_pw_hash.secret_name}'
    export TMPADMIN_SSH_KEY='${module.ssh_keypair.public_key_openssh}'
    exec "$D/pipeline/run-pipeline.sh" "{{variant}}" "{{dry_run}}" "{{os_type}}" "{{os_version}}"
  EOT

  tags {
    key   = "ManagedBy"
    value = "terraform"
  }
}