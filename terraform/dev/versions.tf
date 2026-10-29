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

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project     = "naeil-market"
      Environment = "dev"
      ManagedBy   = "terraform"
    }
  }
}
