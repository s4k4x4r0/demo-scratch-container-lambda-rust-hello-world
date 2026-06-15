terraform {
  required_version = ">= 1.9"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region  = var.region
  profile = var.aws_profile
}

# scratch イメージを置く ECR リポジトリ
resource "aws_ecr_repository" "this" {
  name         = var.project
  force_delete = true # 検証用: 中身ごと消せるように
}

# Lambda 実行ロール（最小: CloudWatch Logs へ書ければよい）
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

# scratch コンテナイメージで動く Lambda（arm64）
resource "aws_lambda_function" "this" {
  function_name = var.project
  role          = aws_iam_role.lambda.arn

  package_type  = "Image"
  image_uri     = "${aws_ecr_repository.this.repository_url}:${var.image_tag}"
  architectures = ["arm64"]

  memory_size = 128
  timeout     = 10
}
