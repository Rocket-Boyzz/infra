# CloudFront 대체 도메인(site_domain, api_domain)용 인증서.
# CloudFront는 us-east-1 ACM 인증서만 쓸 수 있어 이 파일의 리소스만 us-east-1에 만든다.
# 도메인 DNS는 내도메인.한국에서 관리하므로 Terraform이 검증 레코드를 만들지 않는다.
# 순서: 인증서만 먼저 apply → 검증 CNAME을 내도메인.한국에 입력 → 발급 후 전체 apply (docs/deploy-dev.md)

resource "aws_acm_certificate" "cloudfront" {
  provider = aws.us_east_1

  domain_name               = var.site_domain
  subject_alternative_names = [var.api_domain]
  validation_method         = "DNS"

  # 도메인을 바꿔 인증서를 다시 만들 때, CloudFront가 쓰던 인증서를 먼저 지우면 실패한다.
  lifecycle {
    create_before_destroy = true
  }
}

# 인증서가 발급(ISSUED)될 때까지 기다리는 리소스. 실제 AWS 리소스는 만들지 않는다.
# 검증 CNAME은 사용자가 내도메인.한국에 직접 넣어야 끝난다. 넣기 전에 전체 apply를 하면 여기서 약 75분(기본 시간 초과) 기다리다 실패한다.
# 실패해도 인증서는 state에 남으므로, CNAME을 넣고 다시 apply하면 된다.
#
# attach_custom_domain=false이면 만들지 않는다. 인증서는 항상 만들어 두어 검증 CNAME(dns_records 출력)을 먼저 받을 수 있다.
resource "aws_acm_certificate_validation" "cloudfront" {
  count    = var.attach_custom_domain ? 1 : 0
  provider = aws.us_east_1

  certificate_arn         = aws_acm_certificate.cloudfront.arn
  validation_record_fqdns = [for dvo in aws_acm_certificate.cloudfront.domain_validation_options : dvo.resource_record_name]
}

# count를 붙이기 전에 만든 상태(주소에 인덱스 없음)를 [0]으로 이어받는다. 없으면 검증 리소스를 지우고 다시 만든다.
moved {
  from = aws_acm_certificate_validation.cloudfront
  to   = aws_acm_certificate_validation.cloudfront[0]
}
