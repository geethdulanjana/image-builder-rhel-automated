# Staging bucket for qcow2 files (Central account, same region as ImportImage).
module "cos_images" {
  source      = "../modules/cos"
  bucket_name = var.cos_bucket_prefix
  app_id      = var.app_id
  acl         = "private"
  force_clean = false
  lifecycle_rules = [
    { filter_prefix = "images/", expiration_days = var.cos_image_expiry_days },
    { filter_prefix = "reports/", expiration_days = var.cos_report_expiry_days },
  ]
  tags = local.common_tags
}