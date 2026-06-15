output "ecr_repository_urls" {
  value = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}

output "function_names" {
  value = { for k, f in aws_lambda_function.this : k => f.function_name }
}
