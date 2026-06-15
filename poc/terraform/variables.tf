variable "region" {
  type    = string
  default = "ap-northeast-1"
}

variable "aws_profile" {
  type    = string
  default = "blog-poc-tmp"
}

variable "project" {
  type    = string
  default = "smallest-lambda-poc"
}

variable "image_tag" {
  type    = string
  default = "v1"
}
