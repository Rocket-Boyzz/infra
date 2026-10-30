# 이미지 저장소(ECR)와 배포 파일 전달용 S3 버킷.

resource "aws_ecr_repository" "app" {
  for_each = toset(["backend", "ai"])

  name                 = "${var.name}/${each.key}"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "app" {
  for_each = aws_ecr_repository.app

  repository = each.value.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "최근 이미지 20개만 남긴다"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 20
      }
      action = { type = "expire" }
    }]
  })
}

# 워크플로가 compose.yaml·deploy.sh·.env를 올리고, EC2가 받아 간다. .env는 EC2가 받은 뒤 지운다.
resource "aws_s3_bucket" "deploy" {
  bucket_prefix = "${var.name}-deploy-"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "deploy" {
  bucket                  = aws_s3_bucket.deploy.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}
