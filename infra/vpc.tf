module "vpc" {
  source         = "../modules/vpc"
  vpc_name       = "${local.name_prefix}-vpc"
  vpc_cidr       = var.vpc_cidr
  public_subnets = []
  private_subnets = [
    for k, s in var.subnets : {
      name              = local.subnet_names[k]
      cidr              = s.cidr
      availability_zone = s.availability_zone
      route_table_key   = "default"
    }
  ]
  tags = local.common_tags
}

# No NAT gateway and no internet route: subnets use the VPC default route table.
module "route_tables" {
  source                 = "../modules/route-tables"
  vpc_id                 = module.vpc.vpc_id
  default_route_table_id = module.vpc.default_route_table_id
  public_subnets         = module.vpc.public_subnet_cidrs
  private_subnets        = module.vpc.private_subnet_cidrs
  route_tables           = {}
  tags                   = local.common_tags
}