terraform {
  required_version = ">= 1.9"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

# 認証は環境変数（AWS_ACCESS_KEY_ID 等）で渡す。
# Cursor の `aws login` プロファイルは login_session 方式で provider が直接解釈
# できないため、deploy.sh が `aws configure export-credentials` で env に展開する。
provider "aws" {
  region = var.region
}

locals {
  # 比較する2つのランタイム実装
  variants = toset(["std", "sdk"])
}

# 各バリアントのイメージを置く ECR リポジトリ
resource "aws_ecr_repository" "this" {
  for_each     = local.variants
  name         = "${var.project}-${each.key}"
  force_delete = true # 検証用: 中身ごと消せるように
}

# Lambda 実行ロール（2関数で共有。CloudWatch Logs へ書ければよい）
resource "aws_iam_role" "lambda" {
  name = "${var.project}-exec"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "basic" {
  role       = aws_iam_role.lambda.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# scratch コンテナイメージで動く Lambda（arm64）をバリアントごとに作成
resource "aws_lambda_function" "this" {
  for_each      = local.variants
  function_name = "${var.project}-${each.key}"
  role          = aws_iam_role.lambda.arn

  package_type  = "Image"
  image_uri     = "${aws_ecr_repository.this[each.key].repository_url}:${var.image_tag}"
  architectures = ["arm64"]

  memory_size = 128
  timeout     = 10
}
