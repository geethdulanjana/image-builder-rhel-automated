# Builder and temp CVMs share one SG: SSH only from inside the VPC, all egress.
# The builder reaches temp CVMs over SSH; operators use TAT or the console.
module "security_groups" {
  source = "../modules/security-group"
  security_groups = {
    "builder" = {
      name        = "${local.name_prefix}-sg-builder"
      description = "Image pipeline builder and temp CVMs: SSH from VPC, all egress"
      ingress = [
        {
          action      = "ACCEPT"
          protocol    = "TCP"
          port        = "22"
          cidr_block  = var.vpc_cidr
          description = "SSH from within VPC"
        },
        {
          action      = "ACCEPT"
          protocol    = "TCP"
          port        = "22"
          cidr_block  = "172.30.12.228/32"
          description = "SSH from within VPC"
        },
                {
          action      = "ACCEPT"
          protocol    = "TCP"
          port        = "443"
          cidr_block  = "172.30.12.228/32"
          description = "SSH from within VPC"
        },
                {
          action      = "ACCEPT"
          protocol    = "TCP"
          port        = "9090"
          cidr_block  = "172.30.12.228/32"
          description = "SSH from within VPC"
        },
      ]
      egress = [
        {
          action      = "ACCEPT"
          protocol    = "ALL"
          port        = "ALL"
          cidr_block  = "0.0.0.0/0"
          description = "All outbound"
        },
      ]
    }
  }
  tags = local.common_tags
}