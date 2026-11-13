# 퍼블릭 서브넷 2개(EC2), 프라이빗 서브넷 2개(RDS). NAT Gateway는 두지 않는다(아키텍처 §5 "제안 요소").

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, 2)
}

resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = var.name }
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id

  tags = { Name = var.name }
}

resource "aws_subnet" "public" {
  count = 2

  vpc_id                  = aws_vpc.this.id
  cidr_block              = cidrsubnet(var.vpc_cidr, 8, count.index)
  availability_zone       = local.azs[count.index]
  map_public_ip_on_launch = true

  tags = { Name = "${var.name}-public-${count.index}" }
}

resource "aws_subnet" "private" {
  count = 2

  vpc_id            = aws_vpc.this.id
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, count.index + 10)
  availability_zone = local.azs[count.index]

  tags = { Name = "${var.name}-private-${count.index}" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }

  tags = { Name = "${var.name}-public" }
}

resource "aws_route_table_association" "public" {
  count = 2

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# 서버 보안 그룹. SSH는 열지 않고 SSM으로 접속한다.
#   backend: CloudFront 접두사 목록에서 오는 8080만 받는다. 이 목록은 다른 사람의 CloudFront도 포함하므로
#            누가 보냈는지는 nginx가 원본 비밀 헤더(X-Origin-Verify)로 확인한다(frontend.tf, 공통 ADR-054).
#   ai:      backend 서버에서 오는 8000만 받는다(외부 비공개, ADR-001).
data "aws_ec2_managed_prefix_list" "cloudfront" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}

resource "aws_security_group" "server" {
  for_each = toset(["backend", "ai"])

  name        = "${var.name}-${each.key}"
  description = "${each.key} server"
  vpc_id      = aws_vpc.this.id
}

resource "aws_vpc_security_group_ingress_rule" "backend_from_cloudfront" {
  security_group_id = aws_security_group.server["backend"].id
  prefix_list_id    = data.aws_ec2_managed_prefix_list.cloudfront.id
  ip_protocol       = "tcp"
  from_port         = 8080
  to_port           = 8080
}

resource "aws_vpc_security_group_ingress_rule" "ai_from_backend" {
  security_group_id            = aws_security_group.server["ai"].id
  referenced_security_group_id = aws_security_group.server["backend"].id
  ip_protocol                  = "tcp"
  from_port                    = 8000
  to_port                      = 8000
}

# AI 서버의 node_exporter(9100)를 backend 서버의 Prometheus가 읽는다. 출처는 backend 보안 그룹뿐이다.
# 규칙 설명(description)은 AWS가 영문·숫자·일부 기호만 받는다.
resource "aws_vpc_security_group_ingress_rule" "ai_node_exporter_from_backend" {
  security_group_id            = aws_security_group.server["ai"].id
  referenced_security_group_id = aws_security_group.server["backend"].id
  ip_protocol                  = "tcp"
  from_port                    = 9100
  to_port                      = 9100
  description                  = "node_exporter 9100 from backend (Prometheus)"
}

resource "aws_vpc_security_group_egress_rule" "server_all" {
  for_each = aws_security_group.server

  security_group_id = each.value.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# RDS: backend 서버에서 오는 5432만 받는다. AI 서버는 DB에 접속하지 않는다.
resource "aws_security_group" "db" {
  name        = "${var.name}-db"
  description = "PostgreSQL from backend only"
  vpc_id      = aws_vpc.this.id
}

resource "aws_vpc_security_group_ingress_rule" "db_from_app" {
  security_group_id            = aws_security_group.db.id
  referenced_security_group_id = aws_security_group.server["backend"].id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}
