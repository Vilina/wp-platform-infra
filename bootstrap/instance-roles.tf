# -----------------------------------------------------------------------------
# IAM roles for the WordPress servers (EC2 instance profiles), one per environment
#
# Created here because the dev deploy role may not create IAM roles (it could
# otherwise give itself more rights). wp-app only attaches the profile by name
# (<name_prefix>-ec2) to its launch template.
#
# The servers may:
#   - read secrets named <name_prefix>-* (database credentials, WordPress keys)
#   - decrypt them with their environment's KMS keys, only through Secrets Manager
#   - mount and write their environment's EFS (wp-app mounts with the iam option,
#     so the file system checks this role)
#   - be reached with SSM Session Manager (no SSH keys or open ports)
#
# The keys and the file system are created after bootstrap, so they are matched
# by their Environment tag instead of by ARN.
# -----------------------------------------------------------------------------

data "aws_iam_policy_document" "instance_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "instance" {
  for_each = var.instance_roles

  name               = "${each.value.name_prefix}-ec2"
  description        = "WordPress servers (${each.key})"
  assume_role_policy = data.aws_iam_policy_document.instance_trust.json

  tags = {
    Environment = each.key
  }
}

data "aws_iam_policy_document" "instance" {
  for_each = var.instance_roles

  statement {
    sid       = "ReadEnvironmentSecrets"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = ["arn:${data.aws_partition.current.partition}:secretsmanager:${var.aws_region}:${data.aws_caller_identity.current.account_id}:secret:${each.value.name_prefix}-*"]
  }

  statement {
    sid       = "DecryptEnvironmentSecrets"
    actions   = ["kms:Decrypt"]
    resources = ["arn:${data.aws_partition.current.partition}:kms:${var.aws_region}:${data.aws_caller_identity.current.account_id}:key/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Environment"
      values   = [each.key]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["secretsmanager.${var.aws_region}.amazonaws.com"]
    }
  }

  statement {
    sid       = "MountEnvironmentEfs"
    actions   = ["elasticfilesystem:ClientMount", "elasticfilesystem:ClientWrite"]
    resources = ["arn:${data.aws_partition.current.partition}:elasticfilesystem:${var.aws_region}:${data.aws_caller_identity.current.account_id}:file-system/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Environment"
      values   = [each.key]
    }
  }
}

resource "aws_iam_role_policy" "instance" {
  for_each = var.instance_roles

  name   = "wordpress"
  role   = aws_iam_role.instance[each.key].id
  policy = data.aws_iam_policy_document.instance[each.key].json
}

resource "aws_iam_role_policy_attachment" "instance_ssm" {
  for_each = var.instance_roles

  role       = aws_iam_role.instance[each.key].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "instance" {
  for_each = var.instance_roles

  name = "${each.value.name_prefix}-ec2"
  role = aws_iam_role.instance[each.key].name

  tags = {
    Environment = each.key
  }
}
