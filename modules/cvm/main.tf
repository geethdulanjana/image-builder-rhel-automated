terraform {
  required_providers {
    tencentcloud = {
      source  = "tencentcloudstack/tencentcloud"
      version = "~> 1.83"
    }
  }
}

resource "tencentcloud_instance" "this" {
  for_each = var.instances

  instance_name           = each.value.name
  availability_zone       = each.value.availability_zone
  image_id                = each.value.image_id
  instance_type           = each.value.instance_type
  subnet_id               = each.value.subnet_id
  vpc_id                  = var.vpc_id
  orderly_security_groups = each.value.security_group_ids

  system_disk_type = each.value.system_disk_type
  system_disk_size = each.value.system_disk_size

  system_disk_encrypt    = each.value.system_disk_encrypt
  system_disk_kms_key_id = each.value.system_disk_encrypt ? each.value.system_disk_kms_key_id : null

  allocate_public_ip         = false
  internet_max_bandwidth_out = 0

  # Data disks (optional) — used for LVM partitions on hardened images
  dynamic "data_disks" {
    for_each = each.value.data_disks != null ? each.value.data_disks : []
    content {
      data_disk_type        = data_disks.value.disk_type
      data_disk_size        = data_disks.value.disk_size
      data_disk_snapshot_id = lookup(data_disks.value, "snapshot_id", null)
      encrypt               = data_disks.value.encrypt
      kms_key_id            = data_disks.value.encrypt ? data_disks.value.kms_key_id : null
    }
  }

  key_ids       = each.value.key_ids
  user_data     = each.value.user_data != null ? each.value.user_data : null
  cam_role_name = each.value.cam_role_name != null ? each.value.cam_role_name : null

  disable_monitor_service  = each.value.disable_monitor_service
  disable_security_service = each.value.disable_security_service

  tags = merge(var.tags, { Role = each.key })
}
