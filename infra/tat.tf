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
# TAT command for stages 3-5 (golden image). Launches a temp CVM from the newest
# base image, runs pipeline/stage3 steps through TAT, scan gate, cleanup,
# CreateImage, terminates the temp CVM. See docs/stage3-design.md.
resource "tencentcloud_tat_command" "run_golden" {
  command_name       = "${local.name_prefix}-run-golden"
  description        = "Build a golden image. Params: variant, base_image (latest|img-...), keep_on_fail (0|1), satellite_ca_version (SSM)."
  command_type       = "SHELL"
  username           = "root"
  working_directory  = "/opt/image-pipeline"
  timeout            = 10800
  enable_parameter   = true
  default_parameters = jsonencode({ variant = "cvm-l2", base_image = "latest", keep_on_fail = "0", satellite_ca_version = "v1" })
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
    export GIT_COMMIT=$(git -C "$D" rev-parse --short HEAD)
    echo "pipeline commit: $GIT_COMMIT"
    export REGION='${var.region}'
    export ZONE='${var.subnets[var.builder_az_key].availability_zone}'
    export VPC_ID='${module.vpc.vpc_id}'
    export SUBNET_ID='${module.vpc.private_subnet_ids[local.builder_subnet_name]}'
    export SG_ID='${module.security_groups.security_group_ids["builder"]}'
    export KEY_ID='${module.ssh_keypair.key_id}'
    export COS_BUCKET='${module.cos_images.bucket_name}'
    export SATELLITE_CA_SECRET='${tencentcloud_ssm_secret.satellite_ca_cert.secret_name}'
    export SATELLITE_CA_VERSION='{{satellite_ca_version}}'
    export TAGS_JSON='${jsonencode([for k, v in local.common_tags : { Key = k, Value = v }])}'
    exec bash "$D/pipeline/golden.sh" "{{variant}}" "{{base_image}}" "{{keep_on_fail}}"
  EOT

  tags {
    key   = "ManagedBy"
    value = "terraform"
  }
}

# TKE worker-node golden image (RHEL 9.8, CIS L2): same golden.sh as run-golden with the
# variant fixed to tke, so a CVM build and a TKE build cannot be mixed up. The temp CVM
# disk follows the base image size (86 GB for the TKE base).
resource "tencentcloud_tat_command" "run_golden_tke" {
  command_name       = "${local.name_prefix}-run-golden-tke"
  description        = "Build a TKE node golden image (RHEL 9). Params: base_image (img-...), keep_on_fail (0|1), satellite_ca_version."
  command_type       = "SHELL"
  username           = "root"
  working_directory  = "/opt/image-pipeline"
  timeout            = 10800
  enable_parameter   = true
  default_parameters = jsonencode({ base_image = "latest", keep_on_fail = "0", satellite_ca_version = "v1" })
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
    export GIT_COMMIT=$(git -C "$D" rev-parse --short HEAD)
    echo "pipeline commit: $GIT_COMMIT"
    export REGION='${var.region}'
    export ZONE='${var.subnets[var.builder_az_key].availability_zone}'
    export VPC_ID='${module.vpc.vpc_id}'
    export SUBNET_ID='${module.vpc.private_subnet_ids[local.builder_subnet_name]}'
    export SG_ID='${module.security_groups.security_group_ids["builder"]}'
    export KEY_ID='${module.ssh_keypair.key_id}'
    export COS_BUCKET='${module.cos_images.bucket_name}'
    export SATELLITE_CA_SECRET='${tencentcloud_ssm_secret.satellite_ca_cert.secret_name}'
    export SATELLITE_CA_VERSION='{{satellite_ca_version}}'
    export TAGS_JSON='${jsonencode([for k, v in local.common_tags : { Key = k, Value = v }])}'
    exec bash "$D/pipeline/golden.sh" tke "{{base_image}}" "{{keep_on_fail}}"
  EOT
  tags {
    key   = "ManagedBy"
    value = "terraform"
  }
}