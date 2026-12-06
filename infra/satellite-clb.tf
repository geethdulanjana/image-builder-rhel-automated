# Public access to the test Satellite UI (owner request, testing only).
# Public CLB, TCP 443 passed through to Satellite:443 (TLS ends on Satellite, its own
# certificate). Only the CIDRs in satellite_ui_admin_cidrs can connect (CLB security
# group; backend SG check bypassed so the client IP is not dropped by the Satellite SG).
#   terraform apply -var satellite_enabled=true -var satellite_public_ui=true ...
# On your laptop: hosts file "<CLB public IP>  satellite-imgpipe.dialog.lk",
# then https://satellite-imgpipe.dialog.lk  (self-signed CA warning is expected).
# Turn off after testing: -var satellite_public_ui=false

variable "satellite_public_ui" {
  description = "Create a public CLB for the Satellite UI (testing only)."
  type        = bool
  default     = false
}

variable "satellite_ui_admin_cidrs" {
  description = "Public source CIDRs allowed to reach the Satellite UI through the CLB (e.g. [\"203.0.113.10/32\"])."
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for c in var.satellite_ui_admin_cidrs : can(cidrnetmask(c)) && c != "0.0.0.0/0"])
    error_message = "satellite_ui_admin_cidrs must be valid CIDRs and must not be 0.0.0.0/0."
  }
}

check "satellite_ui_cidrs_set" {
  assert {
    condition     = !var.satellite_public_ui || length(var.satellite_ui_admin_cidrs) > 0
    error_message = "Set satellite_ui_admin_cidrs when satellite_public_ui = true."
  }
}

locals {
  satellite_ui_enabled = var.satellite_enabled && var.satellite_public_ui
}

module "satellite_clb_sg" {
  source = "../modules/security-group"
  security_groups = local.satellite_ui_enabled ? {
    "satellite-clb" = {
      name        = "${local.name_prefix}-sg-satellite-clb"
      description = "Public CLB for the test Satellite UI: HTTPS from admin IPs only"
      ingress = [
        for c in var.satellite_ui_admin_cidrs : {
          action      = "ACCEPT"
          protocol    = "TCP"
          port        = "443"
          cidr_block  = c
          description = "Satellite UI from admin IP"
        }
      ]
      egress = [
        {
          action      = "ACCEPT"
          protocol    = "ALL"
          port        = "ALL"
          cidr_block  = "0.0.0.0/0"
          description = "CLB to backend"
        },
      ]
    }
  } : {}
  tags = local.common_tags
}

module "satellite_clb" {
  count           = local.satellite_ui_enabled ? 1 : 0
  source          = "../modules/clb"
  clb_name        = "${local.name_prefix}-clb-satellite"
  network_type    = "OPEN"
  vpc_id          = module.vpc.vpc_id
  security_groups = [module.satellite_clb_sg.security_group_ids["satellite-clb"]]
  pass_to_target  = true
  listeners = {
    "https-443" = {
      port              = 443
      protocol          = "TCP"
      health_check_type = "TCP"
      targets = [{
        instance_id = module.satellite_cvm.instance_ids["satellite"]
        port        = 443
      }]
    }
  }
  tags = merge(local.common_tags, { Purpose = "satellite-test-ui" })
}

output "satellite_ui_public_ip" {
  description = "Put this in your hosts file as satellite-imgpipe.dialog.lk."
  value       = try(module.satellite_clb[0].clb_vip, null)
}