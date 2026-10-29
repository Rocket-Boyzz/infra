variable "region" {
  description = "AWS 리전"
  type        = string
  default     = "ap-northeast-2"
}

variable "name" {
  description = "리소스 이름 접두어"
  type        = string
  default     = "naeil-dev"
}

variable "github_repository" {
  description = "배포 워크플로를 실행하는 GitHub 저장소(owner/name). 이 저장소의 Environment dev만 배포 역할을 받는다."
  type        = string
  default     = "Rocket-Boyzz/infra"
}

variable "create_github_oidc_provider" {
  description = "GitHub OIDC 공급자를 만들지 여부. AWS 계정에 이미 있으면 false로 둔다(계정당 하나)."
  type        = bool
  default     = true
}

variable "vpc_cidr" {
  description = "VPC CIDR"
  type        = string
  default     = "10.20.0.0/16"
}

variable "ec2_instance_type" {
  description = "backend·AI 컨테이너를 함께 띄우는 EC2 유형"
  type        = string
  default     = "t3.small"
}

variable "db_instance_class" {
  description = "RDS 인스턴스 유형"
  type        = string
  default     = "db.t4g.micro"
}

variable "db_engine_version" {
  description = "PostgreSQL 메이저 버전(backend 로컬 compose와 같게)"
  type        = string
  default     = "17"
}

variable "db_name" {
  description = "RDS에 만들 DB 이름"
  type        = string
  default     = "naeil"
}

variable "db_username" {
  description = "RDS 마스터 사용자 이름"
  type        = string
  default     = "naeil_app"
}
