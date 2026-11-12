terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }

  # 상태 파일은 아직 로컬(terraform.tfstate)에 둔다. 커밋하지 않는다(.gitignore).
  # 팀이 함께 적용하게 되면 S3 backend로 옮긴다.
}

# 두 provider가 같은 공통 태그를 쓰도록 한곳에 둔다.
locals {
  default_tags = {
    Project     = "naeil-market"
    Environment = "dev"
    ManagedBy   = "terraform"
  }
}

provider "aws" {
  region = var.region

  # 다른 AWS 계정에 잘못 apply하는 것을 막는 안전장치. 빈 값이면 제한하지 않는다(docs/account-migration.md).
  allowed_account_ids = var.allowed_account_id == "" ? null : [var.allowed_account_id]

  default_tags {
    tags = local.default_tags
  }
}

# CloudFront에 붙이는 인증서는 us-east-1 ACM에만 만들 수 있다(domain.tf).
# 다른 리소스는 모두 위 기본 provider(var.region)를 쓴다.
provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"

  allowed_account_ids = var.allowed_account_id == "" ? null : [var.allowed_account_id]

  default_tags {
    tags = local.default_tags
  }
}
