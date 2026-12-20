terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.80" }
  }
}

provider "aws" {
  region = "us-east-2"
  default_tags {
    tags = { projeto = "engenharia-dados-cartoes", camada = "bootstrap" }
  }
}

variable "github_repo" {
  description = "usuario/repositorio no GitHub"
  type        = string
}

data "aws_caller_identity" "atual" {}

locals {
  conta   = data.aws_caller_identity.atual.account_id
  prefixo = "cartoes-${local.conta}" # nomes de bucket são globais: o ID da conta garante unicidade
}

# ---------- Bucket do state ----------
resource "aws_s3_bucket" "tfstate" {
  bucket = "${local.prefixo}-tfstate"
  lifecycle { prevent_destroy = true } # o state nunca pode sumir por acidente
}

resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" } # grátis
  }
}

resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket                  = aws_s3_bucket.tfstate.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Versões antigas do state expiram em 30 dias (evita custo acumulado)
resource "aws_s3_bucket_lifecycle_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  rule {
    id     = "limpar-versoes-antigas"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration { noncurrent_days = 30 }
  }
}

# ---------- OIDC: GitHub Actions entra na AWS sem chave ----------
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "confia_no_github" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repo}:*"] # só o SEU repositório
    }
  }
}

resource "aws_iam_role" "github" {
  name                 = "cartoes-github-terraform"
  assume_role_policy   = data.aws_iam_policy_document.confia_no_github.json
  max_session_duration = 3600
}

# Permissões mínimas: só recursos com o prefixo do projeto
data "aws_iam_policy_document" "permissoes_github" {
  statement {
    sid       = "StateDoTerraform"
    actions   = ["s3:ListBucket", "s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = [aws_s3_bucket.tfstate.arn, "${aws_s3_bucket.tfstate.arn}/*"]
  }
  statement {
    sid       = "BucketsDoProjeto"
    actions   = ["s3:*"]
    resources = ["arn:aws:s3:::${local.prefixo}-dev-*", "arn:aws:s3:::${local.prefixo}-dev-*/*"]
  }
  statement {
    sid       = "CatalogoJobsEConsultas"
    actions   = ["glue:*", "athena:*"]
    resources = ["*"] # Glue e Athena têm ARNs granulares; para estudo, simplificamos
  }
  statement {
    sid       = "TabelasDynamo"
    actions   = ["dynamodb:*"]
    resources = ["arn:aws:dynamodb:us-east-2:${local.conta}:table/cartoes-*"]
  }
  statement {
    sid       = "Orquestracao"
    actions   = ["states:*"]
    resources = ["arn:aws:states:us-east-2:${local.conta}:*:cartoes-*"]
  }
  statement {
    sid = "RolesDoProjeto"
    actions = [
      "iam:CreateRole", "iam:DeleteRole", "iam:GetRole", "iam:TagRole", "iam:UntagRole",
      "iam:UpdateAssumeRolePolicy", "iam:PutRolePolicy", "iam:GetRolePolicy",
      "iam:DeleteRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies",
      "iam:AttachRolePolicy", "iam:DetachRolePolicy", "iam:ListInstanceProfilesForRole",
      "iam:PassRole"
    ]
    resources = ["arn:aws:iam::${local.conta}:role/cartoes-*"]
  }
}

resource "aws_iam_role_policy" "github" {
  name   = "cartoes-terraform"
  role   = aws_iam_role.github.id
  policy = data.aws_iam_policy_document.permissoes_github.json
}

output "bucket_state" { value = aws_s3_bucket.tfstate.bucket }
output "role_github" { value = aws_iam_role.github.arn }
output "prefixo" { value = local.prefixo }