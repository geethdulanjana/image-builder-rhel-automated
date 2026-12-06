# Test Red Hat Satellite (evaluation) for registration and compliance tracking of
# golden-image CVMs. Design: docs/compliance-tracking-design.md, runbook:
# docs/satellite-test.md. Off by default:
#   terraform apply -var satellite_enabled=true -var satellite_image_id=img-xxxxxxxx
# Registration and compliance only (no content sync), so the data disk is small.

variable "satellite_enabled" {
  description = "Create the test Satellite CVM."
  type        = bool
  default     = false
}

variable "satellite_image_id" {
  description = "Tencent public RHEL 9 image for the Satellite server (Satellite runs on RHEL 9)."
  type        = string
  default     = "img-no79qnob"
}

variable "satellite_instance_type" {
  description = "4 vCPU / 32 GB memory-optimised (Red Hat minimum 4 vCPU / 20 GB). The account allows only listed types (CAM deny policy 287576758)."
  type        = string
  default     = "MA5.LARGE32"
}

variable "satellite_data_disk_size" {
  description = "GB for /var/lib/pulp and the database (no content sync)."
  type        = number
  default     = 100
}

variable "private_dns_domain" {
  description = "Private DNS zone attached to the VPC."
  type        = string
  default     = "imgpipe.internal"
}

check "satellite_image_set" {
  assert {
    condition     = !var.satellite_enabled || startswith(var.satellite_image_id, "img-")
    error_message = "Set satellite_image_id (a Tencent public RHEL 9 image) when satellite_enabled = true."
  }
}

locals {
  satellite_fqdn = "satellite.${var.private_dns_domain}"
}

module "satellite_sg" {
  source = "../modules/security-group"
  security_groups = {
    "satellite" = {
      name        = "${local.name_prefix}-sg-satellite"
      description = "Test Satellite: registration, smart proxy, pull-mode remote execution from the VPC"
      ingress = [
        for r in [
          { port = "22", d = "SSH from VPC (admin)" },
          { port = "80", d = "HTTP: bootstrap, katello-ca-consumer" },
          { port = "443", d = "HTTPS: registration, API, UI" },
          { port = "8443", d = "Smart proxy / registration (older clients)" },
          { port = "9090", d = "Smart proxy (OpenSCAP report upload)" },
          { port = "1883", d = "MQTT: pull-mode remote execution" },
          ] : {
          action      = "ACCEPT"
          protocol    = "TCP"
          port        = r.port
          cidr_block  = var.vpc_cidr
          description = r.d
        }
      ]
      egress = [
        {
          action      = "ACCEPT"
          protocol    = "ALL"
          port        = "ALL"
          cidr_block  = "0.0.0.0/0"
          description = "All outbound (Red Hat CDN, subscription, manifest)"
        },
      ]
    }
  }
  tags = local.common_tags
}

module "satellite_cvm" {
  source = "../modules/cvm"
  vpc_id = module.vpc.vpc_id
  instances = var.satellite_enabled ? {
    "satellite" = {
      name               = "${local.name_prefix}-satellite"
      availability_zone  = var.subnets[var.builder_az_key].availability_zone
      image_id           = var.satellite_image_id
      instance_type      = var.satellite_instance_type
      subnet_id          = module.vpc.private_subnet_ids[local.builder_subnet_name]
      security_group_ids = [module.satellite_sg.security_group_ids["satellite"]]
      system_disk_type   = var.builder_system_disk_type
      system_disk_size   = 100
      key_ids            = [module.ssh_keypair.key_id]
      data_disks = [{
        disk_type = var.builder_system_disk_type
        disk_size = var.satellite_data_disk_size
      }]
    }
  } : {}
  tags = merge(local.common_tags, { Purpose = "satellite-test" })
}

# Private DNS: forward record for clients. Reverse resolution for the Satellite
# installer is set in /etc/hosts on the server (see the runbook).
resource "tencentcloud_private_dns_zone" "main" {
  domain             = var.private_dns_domain
  remark             = "Image pipeline private zone"
  dns_forward_status = "DISABLED"
  vpc_set {
    region      = var.region
    uniq_vpc_id = module.vpc.vpc_id
  }
}

resource "tencentcloud_private_dns_record" "satellite" {
  count        = var.satellite_enabled ? 1 : 0
  zone_id      = tencentcloud_private_dns_zone.main.id
  sub_domain   = "satellite"
  record_type  = "A"
  record_value = module.satellite_cvm.private_ips["satellite"]
  ttl          = 300
}

output "satellite_fqdn" {
  value = var.satellite_enabled ? local.satellite_fqdn : null
}

output "satellite_private_ip" {
  value = try(module.satellite_cvm.private_ips["satellite"], null)
}

output "satellite_instance_id" {
  value = try(module.satellite_cvm.instance_ids["satellite"], null)
}