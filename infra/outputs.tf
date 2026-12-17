output "vpc_id" {
  value = module.vpc.vpc_id
}

output "subnet_ids" {
  description = "Subnet key -> subnet id."
  value       = { for k, name in local.subnet_names : k => module.vpc.private_subnet_ids[name] }
}

output "builder_subnet_id" {
  value = module.vpc.private_subnet_ids[local.builder_subnet_name]
}

output "security_group_id" {
  value = module.security_groups.security_group_ids["builder"]
}

output "builder_instance_id" {
  value = module.cvm.instance_ids["image-pipeline-builder"]
}

output "builder_private_ip" {
  value = module.cvm.private_ips["image-pipeline-builder"]
}

output "builder_cam_role" {
  value = module.cam.role_names["builder"]
}

output "cos_bucket" {
  value = module.cos_images.bucket_name
}

output "ssh_key_secret_name" {
  description = "SSM secret holding the private key."
  value       = module.ssh_keypair.ssm_secret_name
}
output "tat_command_id" {
  value = tencentcloud_tat_command.run_pipeline.id
}

output "rh_token_secret_name" {
  value = tencentcloud_ssm_secret.rh_offline_token.secret_name
}

output "tmpadmin_pw_secret_name" {
  value = tencentcloud_ssm_secret.tmpadmin_pw_hash.secret_name
}

output "grub_pw_secret_name" {
  value = tencentcloud_ssm_secret.grub_pw_hash.secret_name
}

output "tat_golden_command_id" {
  value = tencentcloud_tat_command.run_golden.id
}

output "cwp_key_secret_name" {
  value = tencentcloud_ssm_secret.cwp_install_key.secret_name
}

output "satellite_ca_secret_name" {
  description = "SSM secret holding the Satellite CA certificate (PEM) for golden builds"
  value       = tencentcloud_ssm_secret.satellite_ca_cert.secret_name
}
