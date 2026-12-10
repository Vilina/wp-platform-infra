# -----------------------------------------------------------------------------
# IAM roles for the WordPress servers (EC2 instance profiles), one per environment
#
# Created here because the dev deploy role may not create IAM roles (it could
# otherwise give itself more rights). wp-app only attaches the profile by name
# (<name_prefix>-ec2) to its launch template.
#
# The servers may:
#   - read secrets named <name_prefix>-* (database credentials); the platform's
#     secrets key already allows decrypting through Secrets Manager
#   - be reached with SSM Session Manager (no SSH keys or open ports)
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
