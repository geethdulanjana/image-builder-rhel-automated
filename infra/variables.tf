variable "region" {
  type    = string
  default = "ap-singapore"
}

variable "project" {
  type = string
}

variable "environment" {
  type = string
}

variable "vpc_cidr" {
  description = "VPC CIDR from IPAM."
  type        = string
  validation {
    condition     = can(cidrnetmask(var.vpc_cidr))
    error_message = "vpc_cidr must be a valid CIDR block."
  }
}

variable "subnets" {
  description = "Subnets keyed by label; one per AZ."
  type = map(object({
    availability_zone = string
    cidr              = string
  }))
  validation {
    condition     = alltrue([for s in var.subnets : can(cidrnetmask(s.cidr))])
    error_message = "Every subnets[*].cidr must be a valid CIDR block."
  }
}

variable "builder_az_key" {
  description = "Key in var.subnets where the builder CVM and temp CVMs run."
  type        = string
}

variable "builder_image_id" {
  description = "Image for the builder CVM (RHEL 10.2 Tencent image)."
  type        = string
}

variable "builder_instance_type" {
  type    = string
  default = "SA5.MEDIUM4"
}

variable "builder_system_disk_type" {
  type    = string
  default = "CLOUD_BSSD"
}

variable "builder_system_disk_size" {
  description = "GB. qcow2 files are staged here before the COS upload, so leave room."
  type        = number
  default     = 100
}

variable "builder_data_disk_size" {
  description = "Optional data disk (GB) for qcow2 staging. 0 disables it."
  type        = number
  default     = 0
}

variable "bootstrap_enabled" {
  description = "Run scripts/builder-bootstrap.sh on first boot (installs tccli, coscli, ansible, openscap, git, jq)."
  type        = bool
  default     = true
}

variable "cos_bucket_prefix" {
  description = "COS bucket name prefix. The app id is appended."
  type        = string
}

variable "app_id" {
  description = "Tencent Cloud APPID (suffix of the COS bucket name)."
  type        = string
}

variable "cos_image_expiry_days" {
  description = "Delete staged images from COS after this many days."
  type        = number
  default     = 30
}
variable "pipeline_repo_url" {
  description = "Git URL (HTTPS) of the repo that contains the pipeline/ folder. The builder clones it at run time."
  type        = string
}

variable "pipeline_ref" {
  description = "Branch, tag or commit of the pipeline repo to run."
  type        = string
  default     = "main"
}

variable "cos_report_expiry_days" {
  description = "Keep golden-image scan reports in COS for this many days."
  type        = number
  default     = 365
}