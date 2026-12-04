# Infrastructure for the automated hardened RHEL image pipeline (Tencent Cloud).
# One private VPC, two subnets in two AZs, public NAT egress, one builder CVM
# (RHEL 10.2) that runs the pipeline scripts / Ansible, and a COS bucket that
# holds the qcow2 files before ImportImage. Commands reach the builder via TAT
# (no inbound SSH from the internet).
terraform {
  required_version = ">= 1.5"
  required_providers {
    tencentcloud = {
      source  = "tencentcloudstack/tencentcloud"
      version = "~> 1.83"
    }
  }
  backend "cos" {
    region = "ap-singapore"
    bucket = "tf-state-nprod-1452370164"
    prefix = "image-builder-rhel-automated"
  }
}

provider "tencentcloud" {
  region = var.region
}

data "tencentcloud_sts_caller_identity" "current" {}

locals {
  name_prefix = "${var.project}-${var.environment}"
  common_tags = {
    "dialog:Environment"        = var.environment
    "dialog:Project"            = var.project
    "dialog:Department"         = "IT"
    "dialog:CostCenter"         = "Cloudops"
    "dialog:DataClassification" = "Cloudops"
    "dialog:Owner"              = "Geeth.Dulanjana"
    "dialog:ApplicationName"    = var.project
    "dialog:Budgetcode"         = "Cloudops"
    "dialog:CxoName"            = "IT"
    "ManagedBy"                 = "terraform"
  }

  # "ap-singapore-1" -> "...-subnet-1"
  subnet_names = {
    for k, s in var.subnets :
    k => "${local.name_prefix}-subnet-${element(split("-", s.availability_zone), length(split("-", s.availability_zone)) - 1)}"
  }
  builder_subnet_name = local.subnet_names[var.builder_az_key]
}

check "builder_az_key_valid" {
  assert {
    condition     = contains(keys(var.subnets), var.builder_az_key)
    error_message = "builder_az_key (\"${var.builder_az_key}\") must be one of: ${join(", ", keys(var.subnets))}."
  }
}