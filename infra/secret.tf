# Container for the Red Hat offline token. Terraform creates ONLY the secret, never
# the value, so the token is not in state. Add the value by hand as version v1:
#   console: SSM > secret > add version "v1" (plain text), or
#   tccli ssm PutSecretValue --SecretName <name> --VersionId v1 --SecretString "<token>"
resource "tencentcloud_ssm_secret" "rh_offline_token" {
  secret_name             = "${local.name_prefix}-rh-offline-token"
  description             = "Red Hat offline token for the Image Builder API. Value set manually (version v1)."
  is_enabled              = true
  recovery_window_in_days = 0
  tags                    = local.common_tags
}
# SHA-512 password hash for the temporary tmpadmin user on test images, so sudo
# works. Terraform creates ONLY the container. Add the value by hand as version v1:
#   openssl passwd -6          (prompts for the password; output starts with $6$)
#   console: SSM > secret > add version "v1" with that hash as plain text
# Store the HASH, never the plain password.
resource "tencentcloud_ssm_secret" "tmpadmin_pw_hash" {
  secret_name             = "${local.name_prefix}-tmpadmin-pw-hash"
  description             = "SHA-512 crypt hash for tmpadmin (test images only). Value set manually (version v1)."
  is_enabled              = true
  recovery_window_in_days = 0
  tags                    = local.common_tags
}
# GRUB boot loader password hash (CIS L1 "Set Boot Loader Password in grub2").
# Terraform creates ONLY the container. Add the value by hand as version v1:
#   grub2-mkpasswd-pbkdf2      (on the builder; copy the part starting grub.pbkdf2.sha512.)
# The plain password goes to the team password vault, never to Git or SSM.
resource "tencentcloud_ssm_secret" "grub_pw_hash" {
  secret_name             = "${local.name_prefix}-grub-pw-hash"
  description             = "GRUB2 PBKDF2 password hash baked into images. Value set manually (version v1)."
  is_enabled              = true
  recovery_window_in_days = 0
  tags                    = local.common_tags
}
# Tencent Cloud Workload Protection (CWP) agent install key (the -k= value of the
# console's Linux install command). Links installed agents to this account.
# NOT USED by the pipeline now: CWP is not installed in golden images (it would tie
# every instance to the Central account). Kept for the pending decision; see
# docs/PROGRESS.md. Terraform creates ONLY the container.
resource "tencentcloud_ssm_secret" "cwp_install_key" {
  secret_name             = "${local.name_prefix}-cwp-install-key"
  description             = "CWP (host security) agent install key for golden images. Value set manually (version v1)."
  is_enabled              = true
  recovery_window_in_days = 0
  tags                    = local.common_tags
}

# Red Hat Satellite CA certificate (PEM), baked into golden images so first-boot
# registration verifies the Satellite over HTTPS. Public certificate, kept in SSM so the
# build has one managed source. Terraform creates ONLY the container. Add the value by
# hand (console: SSM > secret > add version, plain text = the whole PEM including the
# BEGIN/END lines). Source on the Satellite: /var/www/html/pub/katello-server-ca.crt
# A new Satellite CA = add a new version (v2, ...) and pass it as satellite_ca_version
# to the run-golden TAT command.
resource "tencentcloud_ssm_secret" "satellite_ca_cert" {
  secret_name             = "${local.name_prefix}-satellite-ca-cert"
  description             = "Red Hat Satellite CA certificate (PEM) for golden image registration. Value set manually."
  is_enabled              = true
  recovery_window_in_days = 0
  tags                    = local.common_tags
}
