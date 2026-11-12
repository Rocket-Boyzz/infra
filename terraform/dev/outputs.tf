output "base_url" {
  description = "dev 홈페이지 주소(site_domain). 화면과 API(/api/v1)를 함께 보낸다. attach_custom_domain=false여도 이 주소를 그대로 낸다(CloudFront에 연결되기 전에는 접속되지 않는다. 그때는 cloudfront_domain으로 접속한다)."
  value       = "https://${var.site_domain}"
}

output "api_base_url" {
  description = "dev API 전용 주소(api_domain). /api/*와 /actuator/health만 응답한다. attach_custom_domain=false여도 이 주소를 그대로 낸다(연결되기 전에는 접속되지 않는다)."
  value       = "https://${var.api_domain}"
}

output "custom_domain_attached" {
  description = "CloudFront에 site_domain·api_domain이 붙어 있는지(attach_custom_domain). false면 cloudfront_domain 주소로만 접속한다."
  value       = var.attach_custom_domain
}

output "cloudfront_domain" {
  description = "CloudFront 기본 도메인. https://<값> 으로도 화면·API에 접속할 수 있고, 내도메인.한국 접속 주소 CNAME의 값이다."
  value       = aws_cloudfront_distribution.this.domain_name
}

# 내도메인.한국 관리 화면에 넣을 레코드. 입력칸 오른쪽에 ".<site_domain>"이 이미 붙어 있어 input_name만 넣는다.
# certificate_validation 값은 인증서를 만든 뒤에 정해진다(docs/deploy-dev.md "도메인 연결").
output "dns_records" {
  description = "내도메인.한국에 넣을 CNAME: 인증서 검증용(도메인별)과 접속 주소용(CloudFront로)"
  value = {
    certificate_validation = [
      for dvo in aws_acm_certificate.cloudfront.domain_validation_options : {
        domain     = dvo.domain_name
        type       = dvo.resource_record_type
        name       = dvo.resource_record_name
        input_name = trimsuffix(trimsuffix(dvo.resource_record_name, "."), ".${var.site_domain}")
        value      = dvo.resource_record_value
      }
    ]
    site_access = [
      for domain in [var.site_domain, var.api_domain] : {
        domain     = domain
        type       = "CNAME"
        name       = domain
        input_name = domain == var.site_domain ? "(루트, 이름 비움)" : trimsuffix(domain, ".${var.site_domain}")
        value      = aws_cloudfront_distribution.this.domain_name
      }
    ]
  }
}

# GitHub 저장소 Settings > Environments > dev 의 Variables에 그대로 넣는다.
# DEV_BASE_URL은 OAuth 허용 콜백 주소·이미지 공개 주소·Smoke Test 주소에 쓰인다. 홈페이지 주소(site_domain)로 둔다.
# attach_custom_domain=false인 동안에도 이 값은 site_domain 주소다. 아직 연결되지 않았으면 Smoke Test가 실패하므로
# 그 기간에는 DEV_BASE_URL만 https://<cloudfront_domain>으로 직접 바꿔 쓴다(docs/account-migration.md 3-7).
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
    DEV_BASE_URL               = "https://${var.site_domain}"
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

# CloudFront가 backend 원본에 붙이는 비밀 헤더 값. Environment dev 의 Secret ORIGIN_VERIFY_SECRET에 넣는다(docs/deploy-dev.md).
output "origin_verify_secret" {
  description = "backend ORIGIN_VERIFY_SECRET (terraform output -raw origin_verify_secret)"
  value       = random_password.origin_verify.result
  sensitive   = true
}
