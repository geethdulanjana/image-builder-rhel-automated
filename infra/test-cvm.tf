# Test CVM launched from an imported base image, to check login, partitions,
# services and CIS settings. Private IP only, same subnet and SG as the builder.
# Off by default. Turn on/off without touching the builder:
#   terraform apply -var test_image_id=img-cxewgwlm      # create (base image)
#   terraform apply -var test_image_id=img-xxx -var test_cloud_monitor=true   # golden image
#   ... -var test_user_data_file=satellite.userdata.yaml   # with Satellite registration user data
#   terraform apply -var test_image_id=""                # destroy
# Log in from the builder as tmpadmin with the key in SSM (see outputs).
variable "test_image_id" {
  description = "Imported image to test (img-xxxxxxxx). Empty = no test CVM."
  type        = string
  default     = "img-mw4k7ckm"
}

variable "test_cloud_monitor" {
  description = "Enable Tencent Cloud Monitor at launch. true when testing a golden image (agent baked in, as in Prod); false for base images."
  type        = bool
  default     = true
}

variable "test_user_data_file" {
  description = "Optional local cloud-config file passed as user data (e.g. the Satellite snippet). Keep it out of Git: *.userdata.yaml is ignored."
  type        = string
  default     = "satellite.userdata.yaml"
}

variable "test_disk_encrypt" {
  description = "Encrypt the test CVM system disk (CBS encryption with KMS)."
  type        = bool
  default     = true
}

variable "test_disk_kms_key_id" {
  description = "Optional custom KMS key id for the test CVM disk. Empty = Tencent-managed default key."
  type        = string
  default     = ""
}

variable "test_instance_type" {
  type    = string
  default = "S5.MEDIUM4"
}

variable "test_system_disk_size" {
  description = "GB. Must be >= the image's disk size (partitions total ~30 GiB)."
  type        = number
  default     = 80
}

module "test_cvm" {
  source = "../modules/cvm"
  vpc_id = module.vpc.vpc_id
  instances = var.test_image_id == "" ? {} : {
    "image-test" = {
      name                   = "${local.name_prefix}-image-test"
      availability_zone      = var.subnets[var.builder_az_key].availability_zone
      image_id               = var.test_image_id
      instance_type          = var.test_instance_type
      subnet_id              = module.vpc.private_subnet_ids[local.builder_subnet_name]
      security_group_ids     = [module.security_groups.security_group_ids["builder"]]
      system_disk_type       = var.builder_system_disk_type
      system_disk_size       = var.test_system_disk_size
      key_ids                = [module.ssh_keypair.key_id]
      system_disk_encrypt    = var.test_disk_encrypt
      system_disk_kms_key_id = var.test_disk_kms_key_id == "" ? null : var.test_disk_kms_key_id
      user_data              = var.test_user_data_file == "" ? null : base64encode(file(var.test_user_data_file))
      # Test the image as built: no Tencent monitor/security agents added at launch
      # (they create world-writable files that fail CIS).
      disable_monitor_service  = !var.test_cloud_monitor
      disable_security_service = false
    }
  }
  tags = merge(local.common_tags, { Purpose = "image-test", SourceImage = var.test_image_id })
}

output "test_cvm_private_ip" {
  value = try(module.test_cvm.private_ips["image-test"], null)
}

output "test_cvm_ssh" {
  description = "Run on the builder."
  value = var.test_image_id == "" ? null : join(" && ", [
    "tccli ssm GetSecretValue --use-cvm-role --region ${var.region} --SecretName ${module.ssh_keypair.ssm_secret_name} --VersionId v1 | jq -r .SecretString > /dev/shm/k.pem",
    "chmod 600 /dev/shm/k.pem",
    "ssh -i /dev/shm/k.pem tmpadmin@${try(module.test_cvm.private_ips["image-test"], "")}",
  ])
}