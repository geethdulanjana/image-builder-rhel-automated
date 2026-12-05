# Role for the builder CVM. Credentials come from instance metadata, so no
# static keys live on the box.
module "cam" {
  source = "../modules/cam"
  policies = {
    "builder-cvm-image" = {
      name        = "${local.name_prefix}-policy-cvm-image"
      description = "Import, build, snapshot and share images; run temp CVMs"
      document = {
        version = "2.0"
        statement = [
          {
            effect = "allow"
            action = [
              "name/cvm:RunInstances",
              "name/cvm:DescribeInstances",
              "name/cvm:DescribeInstancesStatus",
              "name/cvm:StartInstances",
              "name/cvm:StopInstances",
              "name/cvm:TerminateInstances",
              "name/cvm:ImportImage",
              "name/cvm:DescribeImportImageOs",
              "name/cvm:CreateImage",
              "name/cvm:DescribeImages",
              "name/cvm:ModifyImageAttribute",
              "name/cvm:DeleteImages",
              "name/cvm:ModifyImageSharePermission",
              "name/cvm:DescribeImageSharePermission",
              "name/cvm:DescribeKeyPairs",
              "name/cvm:CreateKeyPair",
              "name/cvm:DeleteKeyPairs",
              "name/cvm:AssociateInstancesKeyPairs",
              "name/cvm:DisassociateInstancesKeyPairs",
              "name/cvm:DescribeSecurityGroups",
              "name/cvm:DescribeZones",
              "name/vpc:DescribeVpcs",
              "name/vpc:DescribeSubnets",
              "name/vpc:DescribeSecurityGroups",
              # Tags on temp CVMs and golden images (RunInstances / CreateImage TagSpecification)
              "name/tag:TagResources",
              "name/tag:AttachResourcesTag",
              "name/tag:GetResourceTags",
              "name/tag:DescribeResourceTagsByResourceIds",
              "name/finance:trade",
            ]
            resource = ["*"]
          },
        ]
      }
    }
    "builder-cos" = {
      name        = "${local.name_prefix}-policy-cos"
      description = "Read/write the image staging bucket"
      document = {
        version = "2.0"
        statement = [
          {
            effect   = "allow"
            action   = ["name/cos:*"]
            resource = ["qcs::cos:${var.region}:uid/${var.app_id}:${module.cos_images.bucket_name}/*"]
          },
          {
            effect   = "allow"
            action   = ["name/cos:HeadBucket", "name/cos:GetBucket", "name/cos:GetService"]
            resource = ["qcs::cos:${var.region}:uid/${var.app_id}:${module.cos_images.bucket_name}"]
          },
        ]
      }
    }
    "builder-ssm-read" = {
      name        = "${local.name_prefix}-policy-ssm-read"
      description = "Read secrets from SSM (SSH key, Red Hat token, agent secrets)"
      document = {
        version = "2.0"
        statement = [
          {
            effect   = "allow"
            action   = ["name/ssm:GetSecretValue", "name/ssm:DescribeSecret", "name/ssm:ListSecretVersionIds"]
            resource = ["*"]
          },
        ]
      }
    }
    "builder-tat" = {
      name        = "${local.name_prefix}-policy-tat"
      description = "Run TAT commands on temp CVMs for hardening and scans"
      document = {
        version = "2.0"
        statement = [
          {
            effect = "allow"
            action = [
              "name/tat:CreateCommand",
              "name/tat:ModifyCommand",
              "name/tat:DescribeCommands",
              "name/tat:InvokeCommand",
              "name/tat:RunCommand",
              "name/tat:DescribeInvocations",
              "name/tat:DescribeInvocationTasks",
              "name/tat:DescribeAutomationAgentStatus",
            ]
            resource = ["*"]
          },
        ]
      }
    }
  }

  roles = {
    "builder" = {
      name               = "${local.name_prefix}-role-builder"
      description        = "Role for the image pipeline builder CVM"
      trusted_services   = ["cvm.qcloud.com"]
      console_login      = false
      policy_ids         = []
      custom_policy_keys = ["builder-cvm-image", "builder-cos", "builder-ssm-read", "builder-tat"]
    }
  }
  tags = local.common_tags
}