variable "vpc_id" {
  description = "VPC ID to launch instances into"
  type        = string
}

variable "instances" {
  description = <<EOT
Map of CVM instance definitions. Key = logical name (e.g. "bastion-1a").
Each object:
  - name                : display name of the instance
  - availability_zone   : AZ e.g. "ap-singapore-1"
  - image_id            : CVM image ID e.g. "img-xxxxxx"
  - instance_type       : e.g. "SA5.MEDIUM2" (2C4G)
  - subnet_id           : subnet to place the instance in
  - security_group_ids  : list of security group IDs
  - system_disk_type    : "CLOUD_BSSD" | "CLOUD_PREMIUM" | "CLOUD_SSD"
  - system_disk_size    : disk size in GB (min 50)
  - allocate_public_ip  : whether to assign a public IP
  - internet_bandwidth  : max outbound Mbps when allocate_public_ip = true
  - key_ids             : list of SSH key pair IDs
  - system_disk_encrypt : encrypt the system disk (default false; changing it replaces the instance)
  - system_disk_kms_key_id : optional custom KMS key id (default: Tencent-managed key)
  - data_disks[].encrypt / kms_key_id : same for data disks
EOT
  type = map(object({
    name               = string
    availability_zone  = string
    image_id           = string
    instance_type      = string
    subnet_id          = string
    security_group_ids = list(string)
    system_disk_type   = optional(string, "CLOUD_BSSD")
    system_disk_size   = optional(number, 50)
    # Disk encryption (Tencent CBS + KMS). Changing it on an existing instance REPLACES the instance.
    system_disk_encrypt    = optional(bool, false)
    system_disk_kms_key_id = optional(string) # empty = Tencent-managed default key
    key_ids                = optional(list(string), [])
    user_data              = optional(string)
    cam_role_name          = optional(string)
    # true = do not auto-install Tencent Cloud Monitor / host security agents at launch
    disable_monitor_service  = optional(bool, false)
    disable_security_service = optional(bool, false)
    data_disks = optional(list(object({
      disk_type   = string
      disk_size   = number
      snapshot_id = optional(string)
      encrypt     = optional(bool, false)
      kms_key_id  = optional(string)
    })))
  }))
  default = {}
}

variable "tags" {
  description = "Common tags applied to all instances"
  type        = map(string)
  default     = {}
}
