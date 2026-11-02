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

# Rocket-Boyzz/infra는 OIDC 토큰에 변경 불가능한 식별자(immutable subject)를 쓴다.
# 저장소 이름 대신 조직·저장소 ID가 들어가서, 이름이 바뀌거나 같은 이름을 다시 만들어도 다른 저장소가 역할을 받지 못한다.
# 값 확인: gh api repos/Rocket-Boyzz/infra/actions/oidc/customization/sub 의 sub_claim_prefix
variable "github_oidc_subject_prefix" {
  description = "배포 워크플로를 실행하는 GitHub 저장소의 OIDC sub 앞부분. 이 저장소의 Environment dev만 배포 역할을 받는다."
  type        = string
  default     = "repo:Rocket-Boyzz@339529233/infra@1433217883"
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

variable "backend_instance_type" {
  description = "backend EC2 유형"
  type        = string
  default     = "t3.small"
}

variable "ai_instance_type" {
  description = "AI 서버 EC2 유형"
  type        = string
  default     = "t3.small"
}

variable "internal_domain" {
  description = "VPC 안에서만 쓰는 도메인. backend는 ai.<이 도메인>으로 AI 서버를 부른다."
  type        = string
  default     = "naeil-dev.internal"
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

# 도메인은 내도메인.한국(kro.kr)에서 받았고 DNS도 그곳에서 관리한다(Route 53 호스팅 영역 없음).
variable "site_domain" {
  description = "홈페이지 주소. CloudFront가 화면(/)과 API(/api/*)를 모두 보낸다. 인증서의 기본 도메인이다."
  type        = string
  default     = "naeil-market.kro.kr"
}

variable "api_domain" {
  description = "API 전용 주소. 같은 CloudFront에서 /api/*와 /actuator/health만 응답하고 그 밖의 경로는 404다. site_domain의 하위 도메인으로 둔다(DNS 입력 이름 계산에 쓴다)."
  type        = string
  default     = "api.naeil-market.kro.kr"
}
