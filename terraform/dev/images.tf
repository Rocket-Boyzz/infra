# 상품 이미지 저장소(S3). backend가 STORAGE_TYPE=s3로 올리고, 브라우저는 CloudFront로 받는다.
#   backend 저장 키: product-images/<이미지 ID>.<확장자>
#   공개 주소: <DEV_BASE_URL>/product-images/... (CloudFront가 이 경로를 이 버킷으로 보낸다, frontend.tf)
# 버킷은 공개하지 않는다. CloudFront(OAC)만 읽고, backend 서버 IAM 역할만 쓰고 지운다(ec2.tf).

resource "aws_s3_bucket" "images" {
  bucket_prefix = "${var.name}-images-"
  # dev 환경이라 terraform destroy 때 올린 이미지도 함께 지운다.
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "images" {
  bucket                  = aws_s3_bucket.images.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_cloudfront_origin_access_control" "images" {
  name                              = "${var.name}-images"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

data "aws_iam_policy_document" "images_bucket" {
  statement {
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.images.arn}/product-images/*"]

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

resource "aws_s3_bucket_policy" "images" {
  bucket = aws_s3_bucket.images.id
  policy = data.aws_iam_policy_document.images_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.images]
}

# backend 서버는 이미지를 올리고 지우기만 한다(읽기는 CloudFront).
data "aws_iam_policy_document" "backend_images" {
  statement {
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.images.arn}/product-images/*"]
  }
}

resource "aws_iam_role_policy" "backend_images" {
  name   = "product-images"
  role   = aws_iam_role.server["backend"].id
  policy = data.aws_iam_policy_document.backend_images.json
}
