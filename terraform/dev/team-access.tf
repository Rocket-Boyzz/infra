# 팀원이 로컬 PC에서 dev DB와 상품 이미지에 접근하는 권한 (ROC-166)
#   - DB: RDS는 인터넷에 열지 않는다. backend EC2를 거치는 SSM 포트 포워딩으로만 접속한다.
#   - S3: 이미지 버킷의 product-images/ 아래만 목록·읽기·쓰기·삭제한다.
#   - DB 계정 비밀번호: 용도별(조회용·적재용)로 만들어 Parameter Store(SecureString)에 둔다.
# 사람별 IAM 사용자는 관리자가 콘솔에서 만들고(MFA 필수) 이 그룹에 넣는다. Terraform은 사용자를 만들지 않는다.
# 사용법: docs/dev-data-access.md

locals {
  db_access_users = ["naeil_reader", "naeil_loader"]
}

resource "random_password" "db_access" {
  for_each = toset(local.db_access_users)

  length  = 32
  special = false
}

resource "aws_ssm_parameter" "db_access_password" {
  for_each = toset(local.db_access_users)

  name        = "/${var.name}/db/${each.key}/password"
  description = "dev DB ${each.key} password (scripts/dev-db-roles.sql)"
  type        = "SecureString"
  value       = random_password.db_access[each.key].result
}

resource "aws_iam_group" "data_team" {
  name = "${var.name}-data-team"
}

# 콘솔 첫 로그인 때 비밀번호를 바꿀 수 있게 한다.
resource "aws_iam_group_policy_attachment" "data_team_change_password" {
  group      = aws_iam_group.data_team.name
  policy_arn = "arn:aws:iam::aws:policy/IAMUserChangePassword"
}

data "aws_iam_policy_document" "data_team" {
  # backend EC2로 포트 포워딩 세션만 연다. SessionDocumentAccessCheck로 셸 세션은 막는다.
  statement {
    sid     = "PortForwardToBackend"
    actions = ["ssm:StartSession"]
    resources = [
      aws_instance.server["backend"].arn,
      "arn:aws:ssm:${var.region}::document/AWS-StartPortForwardingSessionToRemoteHost",
    ]
    condition {
      test     = "BoolIfExists"
      variable = "ssm:SessionDocumentAccessCheck"
      values   = ["true"]
    }
  }

  # 자기가 연 세션만 끝내거나 이어 붙인다. IAM 사용자의 세션 ID는 "<사용자 이름>-<임의값>"이다.
  statement {
    sid       = "OwnSessions"
    actions   = ["ssm:TerminateSession", "ssm:ResumeSession"]
    resources = ["arn:aws:ssm:*:*:session/$${aws:username}-*"]
  }

  # 조회용·적재용 DB 계정 비밀번호를 읽는다. 마스터 계정(backend용) 비밀번호는 여기 없다.
  statement {
    sid       = "ReadDbAccessPasswords"
    actions   = ["ssm:GetParameter", "ssm:GetParameters"]
    resources = [for p in aws_ssm_parameter.db_access_password : p.arn]
  }

  statement {
    sid       = "DecryptViaSsm"
    actions   = ["kms:Decrypt"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${var.region}.amazonaws.com"]
    }
  }

  statement {
    sid       = "ListProductImages"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.images.arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["product-images/*", "product-images/"]
    }
  }

  statement {
    sid       = "ReadWriteProductImages"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.images.arn}/product-images/*"]
  }
}

resource "aws_iam_group_policy" "data_team" {
  name   = "dev-data-access"
  group  = aws_iam_group.data_team.name
  policy = data.aws_iam_policy_document.data_team.json
}
