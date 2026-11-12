# 프론트 정적 파일(S3)과 CloudFront. 브라우저는 CloudFront 주소 하나로 화면과 API를 함께 부른다.
#   /api/*, /actuator/health → backend EC2(8080, nginx가 원본 비밀 헤더 X-Origin-Verify를 확인한 뒤 backend로 전달)
#   /product-images/*        → 상품 이미지 S3 (images.tf)
#   그 밖의 경로            → S3 정적 파일 (확장자 없는 경로는 index.html)
# 주소(인증서는 domain.tf, DNS는 내도메인.한국):
#   site_domain → 위 경로 모두. CloudFront 기본 도메인(*.cloudfront.net)도 같은 동작으로 계속 쓸 수 있다.
#   api_domain  → /api/*, /actuator/health만. 그 밖의 경로는 spa-rewrite.js가 404를 돌려준다.

resource "aws_s3_bucket" "frontend" {
  bucket_prefix = "${var.name}-frontend-"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "frontend" {
  bucket                  = aws_s3_bucket.frontend.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_cloudfront_origin_access_control" "frontend" {
  name                              = "${var.name}-frontend"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

resource "aws_cloudfront_function" "spa_rewrite" {
  name    = "${var.name}-spa-rewrite"
  runtime = "cloudfront-js-2.0"
  publish = true
  # Windows에서 git이 줄바꿈을 CRLF로 바꿔 받아도 같은 코드가 올라가게 LF로 맞춘다.
  # 줄바꿈만 달라도 함수 수정으로 잡혀 불필요한 게시가 일어나기 때문이다.
  code = replace(templatefile("${path.module}/spa-rewrite.js", {
    api_domain = lower(var.api_domain)
  }), "\r\n", "\n")
}

data "aws_cloudfront_cache_policy" "optimized" {
  name = "Managed-CachingOptimized"
}

data "aws_cloudfront_cache_policy" "disabled" {
  name = "Managed-CachingDisabled"
}

data "aws_cloudfront_origin_request_policy" "all_viewer_except_host" {
  name = "Managed-AllViewerExceptHostHeader"
}

# backend 원본에 붙이는 비밀 헤더 값. tfstate에 남는다(DB 비밀번호와 같은 파일).
# 값은 terraform output -raw origin_verify_secret으로 꺼내 GitHub Secret ORIGIN_VERIFY_SECRET에 넣는다.
resource "random_password" "origin_verify" {
  length  = 48
  special = false
}

resource "aws_cloudfront_distribution" "this" {
  enabled             = true
  comment             = var.name
  default_root_object = "index.html"
  price_class         = "PriceClass_200"
  # attach_custom_domain=false(계정 이관 중)이면 대체 도메인 없이 기본 *.cloudfront.net 주소만 쓴다.
  aliases = var.attach_custom_domain ? [var.site_domain, var.api_domain] : []

  origin {
    origin_id                = "frontend"
    domain_name              = aws_s3_bucket.frontend.bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.frontend.id
  }

  origin {
    origin_id                = "images"
    domain_name              = aws_s3_bucket.images.bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.images.id
  }

  # CloudFront → EC2 구간은 dev에서는 HTTP다. 보안 그룹은 8080을 CloudFront 접두사 목록에만 여는데,
  # 이 목록은 다른 사람의 CloudFront 배포도 포함한다. 그래서 비밀 헤더를 붙이고 backend 서버의 nginx가
  # 값이 맞을 때만 backend로 넘긴다(공통 ADR-054). 사용자가 같은 이름의 헤더를 보내도 CloudFront가 이 값으로 덮어쓴다.
  origin {
    origin_id   = "backend"
    domain_name = aws_eip.backend.public_dns

    custom_header {
      name  = "X-Origin-Verify"
      value = random_password.origin_verify.result
    }

    custom_origin_config {
      http_port              = 8080
      https_port             = 443
      origin_protocol_policy = "http-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  default_cache_behavior {
    target_origin_id       = "frontend"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]
    cache_policy_id        = data.aws_cloudfront_cache_policy.optimized.id
    compress               = true

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.spa_rewrite.arn
    }
  }

  ordered_cache_behavior {
    path_pattern             = "/api/*"
    target_origin_id         = "backend"
    viewer_protocol_policy   = "https-only"
    allowed_methods          = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods           = ["GET", "HEAD"]
    cache_policy_id          = data.aws_cloudfront_cache_policy.disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
    compress                 = true
  }

  # 이미지 키에 매번 새 이미지 ID가 들어가 같은 주소의 내용이 바뀌지 않으므로 오래 캐시한다.
  # api_domain에서는 이미지도 내보내지 않도록 같은 함수를 연결한다(이미지 키는 확장자가 있어 경로는 바뀌지 않는다).
  ordered_cache_behavior {
    path_pattern           = "/product-images/*"
    target_origin_id       = "images"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]
    cache_policy_id        = data.aws_cloudfront_cache_policy.optimized.id
    compress               = true

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.spa_rewrite.arn
    }
  }

  ordered_cache_behavior {
    path_pattern             = "/actuator/health"
    target_origin_id         = "backend"
    viewer_protocol_policy   = "https-only"
    allowed_methods          = ["GET", "HEAD"]
    cached_methods           = ["GET", "HEAD"]
    cache_policy_id          = data.aws_cloudfront_cache_policy.disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  # 발급이 끝난 인증서만 연결되도록 검증 리소스의 ARN을 쓴다.
  # SNI 방식이라 추가 요금이 없다. 기본 *.cloudfront.net 주소는 CloudFront 기본 인증서로 계속 응답한다.
  # attach_custom_domain=false이면 CloudFront 기본 인증서만 쓰고 ACM 인증서·검증 리소스를 참조하지 않는다.
  viewer_certificate {
    cloudfront_default_certificate = var.attach_custom_domain ? null : true
    acm_certificate_arn            = var.attach_custom_domain ? one(aws_acm_certificate_validation.cloudfront[*].certificate_arn) : null
    ssl_support_method             = var.attach_custom_domain ? "sni-only" : null
    minimum_protocol_version       = var.attach_custom_domain ? "TLSv1.2_2021" : null
  }
}

data "aws_iam_policy_document" "frontend_bucket" {
  statement {
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.frontend.arn}/*"]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.this.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "frontend" {
  bucket = aws_s3_bucket.frontend.id
  policy = data.aws_iam_policy_document.frontend_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.frontend]
}
