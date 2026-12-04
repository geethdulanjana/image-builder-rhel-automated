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