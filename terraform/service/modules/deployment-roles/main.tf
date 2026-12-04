/**
* # Deployment Roles Module
*
* ## Description
*
* This module creates an IAM Role and OIDC provider for auto deployment
*
* ## Usage
*
* ```hcl
* module "deployment_roles" {
*   source = "../modules/deployment-roles"
*
*   product = var.product
*   org     = var.org
*   env     = var.env
*   region  = var.region
*   profile = var.profile
*   repository = var.repository
*   github_user = var.github_user
*   branch = var.branch
*   aws_account_id = var.aws_account_id
* }
* ```
*
*/

data "aws_caller_identity" "current" {}

# OIDC Provider for GitHub Actions
resource "aws_iam_openid_connect_provider" "github_actions" {
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.github_actions.certificates[0].sha1_fingerprint]
}

data "tls_certificate" "github_actions" {
  url = jsondecode(data.http.github_actions_openid_configuration.response_body).jwks_uri
}

data "http" "github_actions_openid_configuration" {
  url = "https://token.actions.githubusercontent.com/.well-known/openid-configuration"
}

# Lambda Deployment Role
resource "aws_iam_role" "github_actions_role" {
  name = "${var.product}-${var.org}-${var.env}-deploy-lambda"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Federated = aws_iam_openid_connect_provider.github_actions.arn
      }
      Action = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        },
        StringLike = {
          "token.actions.githubusercontent.com:sub" = [
            "repo:oqtopus-team/oqtopus-cloud:ref:refs/heads/*/#*-test-*",
            "repo:${var.github_user}/${var.repository}:ref:refs/heads/${var.branch}"
          ]
        }
      }
      Sid = ""
    }]
  })
}

resource "aws_iam_role_policy" "auto_deployment_policy" {
  name = "${var.product}-${var.org}-${var.env}-auto-deployment-policy"
  role = aws_iam_role.github_actions_role.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "iam:ListAccountAliases",
          "lambda:UpdateFunctionCode",
          "lambda:InvokeFunction",
          "lambda:TagResource",
          "lambda:CreateAlias",
          "lambda:UpdateAlias",
          "lambda:GetAlias",
          "lambda:PublishVersion"
        ]
        Resource = "*"
      },
      {
        # Publish the generated OpenAPI spec (deployment/<env> Makefile
        # `publish-*-schema-via-actions`) to the frontend-build bucket.
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "arn:aws:s3:::${var.product}-${var.org}-${var.env}-frontend-build/*"
      }
    ]
  })
  depends_on = [aws_iam_role.github_actions_role]
}

# Terraform Deployment Role (opt-in). Unlike the Lambda role above, this one
# trusts every ref of the repository so workflow_dispatch can deploy any
# branch to a sandbox environment (plus the sandbox environment subject, used
# by the gated apply job), and it carries admin permissions because terraform
# manages IAM/VPC/RDS/API Gateway across both stacks.
resource "aws_iam_role" "github_actions_terraform_role" {
  count = var.enable_terraform_deploy_role ? 1 : 0
  name  = "${var.product}-${var.org}-${var.env}-deploy-terraform"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Federated = aws_iam_openid_connect_provider.github_actions.arn
      }
      Action = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        },
        StringLike = {
          # ref:refs/heads/* covers the plan job (runs on any branch);
          # environment:sandbox covers the apply job, whose OIDC sub becomes
          # repo:.../.../:environment:sandbox once it references that environment.
          "token.actions.githubusercontent.com:sub" = [
            "repo:${var.github_user}/${var.repository}:ref:refs/heads/*",
            "repo:${var.github_user}/${var.repository}:environment:sandbox"
          ]
        }
      }
      Sid = ""
    }]
  })
}

resource "aws_iam_role_policy_attachment" "terraform_deploy_admin" {
  count      = var.enable_terraform_deploy_role ? 1 : 0
  role       = aws_iam_role.github_actions_terraform_role[0].name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}
