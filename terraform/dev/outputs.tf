output "base_url" {
  description = "dev 환경 주소(CloudFront)"
  value       = "https://${aws_cloudfront_distribution.this.domain_name}"
}

# GitHub 저장소 Settings > Environments > dev 의 Variables에 그대로 넣는다.
output "github_environment_variables" {
  description = "Environment dev 변수"
  value = {
    AWS_REGION                 = var.region
    AWS_ROLE_ARN               = aws_iam_role.github_deploy.arn
    ECR_REGISTRY               = split("/", aws_ecr_repository.app["backend"].repository_url)[0]
    ECR_REPOSITORY_PREFIX      = var.name
    DEPLOY_BUCKET              = aws_s3_bucket.deploy.bucket
    FRONTEND_BUCKET            = aws_s3_bucket.frontend.bucket
    IMAGE_BUCKET               = aws_s3_bucket.images.bucket
    CLOUDFRONT_DISTRIBUTION_ID = aws_cloudfront_distribution.this.id
    BACKEND_INSTANCE_ID        = aws_instance.server["backend"].id
    AI_INSTANCE_ID             = aws_instance.server["ai"].id
    AI_INTERNAL_URL            = "http://${aws_route53_record.ai.fqdn}:8000"
    DEV_BASE_URL               = "https://${aws_cloudfront_distribution.this.domain_name}"
  }
}

# Environment dev 의 Secrets(DB_URL, DB_USERNAME, DB_PASSWORD)에 넣는다.
# 나머지 Secrets(JWT_SECRET, 소셜 로그인, 네이버, OpenAI)는 직접 만든다: docs/deploy-dev.md
output "db_url" {
  description = "backend DB_URL"
  value       = "jdbc:postgresql://${aws_db_instance.this.address}:${aws_db_instance.this.port}/${var.db_name}"
}

output "db_username" {
  description = "backend DB_USERNAME"
  value       = var.db_username
}

output "db_password" {
  description = "backend DB_PASSWORD (terraform output -raw db_password)"
  value       = random_password.db.result
  sensitive   = true
}

# 팀원 로컬 접근 (docs/dev-data-access.md)
output "data_team_access" {
  description = "팀원 DB·S3 접근에 필요한 값. 비밀번호는 Parameter Store에서 읽는다"
  value = {
    iam_group            = aws_iam_group.data_team.name
    tunnel_instance_id   = aws_instance.server["backend"].id
    db_host              = aws_db_instance.this.address
    db_port              = aws_db_instance.this.port
    db_name              = var.db_name
    db_password_params   = { for k, p in aws_ssm_parameter.db_access_password : k => p.name }
    image_bucket         = aws_s3_bucket.images.bucket
    image_prefix         = "product-images/"
    image_public_baseurl = "https://${aws_cloudfront_distribution.this.domain_name}"
  }
}
