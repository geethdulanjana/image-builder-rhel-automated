# Builder CVM: RHEL 10.2 Tencent image, private IP only.
module "cvm" {
  source = "../modules/cvm"
  vpc_id = module.vpc.vpc_id
  instances = {
    "image-pipeline-builder" = {
      name               = "${local.name_prefix}-builder"
      availability_zone  = var.subnets[var.builder_az_key].availability_zone
      image_id           = var.builder_image_id
      instance_type      = var.builder_instance_type
      subnet_id          = module.vpc.private_subnet_ids[local.builder_subnet_name]
      security_group_ids = [module.security_groups.security_group_ids["builder"]]
      system_disk_type   = var.builder_system_disk_type
      system_disk_size   = var.builder_system_disk_size
      key_ids            = [module.ssh_keypair.key_id]
      cam_role_name      = module.cam.role_names["builder"]
      user_data          = var.bootstrap_enabled ? base64encode(file("${path.module}/scripts/builder-bootstrap.sh")) : null
      data_disks = var.builder_data_disk_size > 0 ? [{
        disk_type = var.builder_system_disk_type
        disk_size = var.builder_data_disk_size
      }] : null
    }
  }
  tags = local.common_tags
}