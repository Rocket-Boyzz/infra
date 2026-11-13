# backend와 AI 서버를 각각 다른 EC2(Amazon Linux 2023, Docker)에 띄운다.
# 배포는 GitHub Actions가 SSM Run Command로 deploy/dev/deploy.sh를 실행한다.
# NAT Gateway가 없어 두 서버 모두 퍼블릭 서브넷에 두고(이미지 pull용), 들어오는 요청은 보안 그룹으로 막는다.

locals {
  servers = {
    backend = { instance_type = var.backend_instance_type, subnet_index = 0 }
    ai      = { instance_type = var.ai_instance_type, subnet_index = 1 }
  }
}

data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "server" {
  for_each = local.servers

  name               = "${var.name}-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

resource "aws_iam_role_policy_attachment" "server_ssm" {
  for_each = local.servers

  role       = aws_iam_role.server[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy_attachment" "server_ecr" {
  for_each = local.servers

  role       = aws_iam_role.server[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

# 자기 서버의 배포 파일(compose.yaml, .env, deploy.sh)만 받고 .env를 지운다.
data "aws_iam_policy_document" "server_deploy_bucket" {
  for_each = local.servers

  statement {
    actions   = ["s3:GetObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.deploy.arn}/dev/${each.key}/*"]
  }
}

resource "aws_iam_role_policy" "server_deploy_bucket" {
  for_each = local.servers

  name   = "deploy-bucket"
  role   = aws_iam_role.server[each.key].id
  policy = data.aws_iam_policy_document.server_deploy_bucket[each.key].json
}

resource "aws_iam_instance_profile" "server" {
  for_each = local.servers

  name = "${var.name}-${each.key}"
  role = aws_iam_role.server[each.key].name
}

resource "aws_instance" "server" {
  for_each = local.servers

  ami                    = data.aws_ssm_parameter.al2023.value
  instance_type          = each.value.instance_type
  subnet_id              = aws_subnet.public[each.value.subnet_index].id
  vpc_security_group_ids = [aws_security_group.server[each.key].id]
  iam_instance_profile   = aws_iam_instance_profile.server[each.key].name
  user_data              = file("${path.module}/user_data.sh")

  root_block_device {
    volume_type = "gp3"
    volume_size = 30
    encrypted   = true
  }

  # 컨테이너(Docker 브리지 네트워크)에서도 IAM 역할 자격 증명을 받도록 응답 홉을 2로 둔다.
  # backend는 이 자격 증명으로 상품 이미지를 S3에 올린다(images.tf).
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  # 새 AMI가 나와도 서버를 다시 만들지 않는다.
  lifecycle {
    ignore_changes = [ami, user_data]
  }

  tags = { Name = "${var.name}-${each.key}" }
}

# CloudFront 오리진 주소가 바뀌지 않도록 backend에만 고정 IP를 붙인다.
resource "aws_eip" "backend" {
  instance = aws_instance.server["backend"].id
  domain   = "vpc"

  tags = { Name = "${var.name}-backend" }
}

# backend는 VPC 안에서만 보이는 이름(ai.<내부 도메인>)으로 AI 서버를 부른다.
resource "aws_route53_zone" "internal" {
  name = var.internal_domain

  vpc {
    vpc_id = aws_vpc.this.id
  }
}

resource "aws_route53_record" "ai" {
  zone_id = aws_route53_zone.internal.zone_id
  name    = "ai.${var.internal_domain}"
  type    = "A"
  ttl     = 60
  records = [aws_instance.server["ai"].private_ip]
}
