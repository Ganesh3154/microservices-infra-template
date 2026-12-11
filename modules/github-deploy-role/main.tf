# IAM role a GitHub Actions job assumes through OIDC. Jobs that set
# `environment:` present the subject repo:<repository>:environment:<env>,
# so the role is scoped to one repo and one GitHub environment.

variable "name" {
  type = string
}

variable "oidc_provider_arn" {
  type = string
}

variable "repository" {
  type        = string
  description = "owner/repo, or GitHub's immutable form owner@<owner-id>/repo@<repo-id>."
}

variable "github_environment" {
  type = string
}

variable "policy_json" {
  type = string
}

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.repository}:environment:${var.github_environment}"]
    }
  }
}

resource "aws_iam_role" "this" {
  name               = var.name
  assume_role_policy = data.aws_iam_policy_document.assume.json
}

resource "aws_iam_role_policy" "this" {
  name   = "deploy"
  role   = aws_iam_role.this.id
  policy = var.policy_json
}

output "arn" {
  value = aws_iam_role.this.arn
}
