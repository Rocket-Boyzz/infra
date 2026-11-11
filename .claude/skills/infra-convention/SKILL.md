---
name: infra-convention
description: 내일의 장 infra 저장소 규칙(Terraform·Dockerfile·compose·GitHub Actions·배포 스크립트 작성, AWS 리소스 이름·태그·리전, 비밀값·상태 파일, IAM·보안 그룹, 비용, plan → apply 순서, PR 전 검증 명령). infra 저장소의 Terraform, Dockerfile, compose, 워크플로, 셸 스크립트, 환경변수 목록을 작성·수정·검토할 때 사용한다.
---

# infra 규칙

출처: 이 저장소의 `README.md`·`docs/deploy-dev.md`·`terraform/dev/`, Confluence「아키텍처 다이어그램」§5, 공통 ADR-001·018·022·031. 공통 규칙은 `code-convention`을 따른다.

## 구성
| 위치 | 내용 |
|---|---|
| `terraform/dev/` | AWS dev 환경(네트워크, EC2 2대, RDS, S3·CloudFront, ECR, 배포 버킷, GitHub OIDC 역할) |
| `docker/` | backend·ai 이미지 (`<서비스>.Dockerfile`, `<서비스>.Dockerfile.dockerignore`) |
| `deploy/dev/` | 서버별 compose, 서버에서 실행하는 `deploy.sh` |
| `.github/workflows/deploy-dev.yml` | `Deploy dev` 워크플로 |
| `scripts/` | 배포 대상 고르기, 원격 배포, `.env` 만들기, Smoke Test |
| `env/` | 서버별 환경변수 키 목록(값 없음) |

- 환경은 dev 하나다. 운영·스테이징 구성과 공개 도메인은 미정(ADR-022)이므로 임의로 만들지 않는다.
- dev 구성은 ADR-031(제안)과 아키텍처 다이어그램 §5를 따른다. 구성을 바꾸면 두 문서도 고쳐야 하는지 사용자에게 알린다.

## Terraform
- 리전은 `var.region`(`ap-northeast-2`), 리소스 이름은 `var.name`(`naeil-dev`)으로 시작한다.
- 공통 태그(`Project`, `Environment`, `ManagedBy`)는 provider의 `default_tags`로 붙인다. 리소스마다 반복하지 않는다.
- 바뀔 수 있는 값은 `variables.tf`에 기본값·`description`과 함께 둔다. 같은 값을 여러 파일에 직접 쓰지 않는다.
- 주석은 기존 파일처럼 한국어로, 이유·제약을 쓴다.
- 공급자 버전은 `versions.tf`에서만 바꾸고 `.terraform.lock.hcl`을 함께 커밋한다.
- 상태 파일은 로컬(`terraform/dev/terraform.tfstate`)에 있고 DB 비밀번호가 들어 있다. 커밋·공유·출력하지 않는다. `*.tfvars`도 커밋하지 않는다.

### plan과 apply
1. `terraform fmt -recursive` → `terraform validate` → `terraform plan`
2. plan 결과를 보여 준다: 추가·변경·삭제 개수, 삭제·교체(`-/+`) 대상.
3. 의도하지 않은 삭제·교체가 있으면 멈추고 알린다.
4. `apply`·`destroy`와 AWS 리소스를 바꾸는 CLI 명령은 Claude가 실행하지 않는다. 사용자가 plan을 확인하고 직접 실행한다.
5. apply 뒤에는 다시 plan을 돌려 "No changes"를 확인한다.

## 비밀값·환경변수
- 실제 값은 GitHub `dev` Environment Secrets에만 둔다. 코드·문서·로그·PR 본문에 값을 쓰지 않는다(ADR-018).
- 키 목록은 `env/dev.<서버>.env.example`에 값 없이 둔다. 그 키를 읽는 서버의 목록에만 둔다(AI 서버에는 DB 키를 넘기지 않는다).
- 키를 추가·삭제하면 목록 파일, `deploy/dev/<서버>.compose.yaml`의 `environment`, GitHub Secrets를 함께 고친다. 앱 레포 `.env.example`과 이름을 맞춘다.
- 서버의 `.env`는 배포 때 `scripts/write-env.sh`가 만들고, 배포 버킷에서는 지운다. 이미지에 비밀값을 넣지 않는다.
- IAM 사용자·액세스 키·비밀번호 같은 계정 정보는 Claude가 만들거나 입력하지 않는다.

## 보안
| 항목 | 규칙 |
|---|---|
| 호출 경로 | 브라우저 → CloudFront → backend. AI 서버는 backend에서만, RDS는 backend 서버에서만 접근(ADR-001) |
| 보안 그룹 | 출처는 다른 보안 그룹이나 CloudFront 관리형 접두사 목록. `0.0.0.0/0` 인바운드를 추가하지 않는다 |
| 서버 접속 | SSH 키·22번 포트 대신 SSM |
| EC2 | IMDSv2 필수(`http_tokens = "required"`), 디스크 암호화 |
| RDS | `publicly_accessible = false`, 저장소 암호화 |
| S3 | 공개 차단, CloudFront OAC로만 읽음 |
| IAM | 필요한 동작·리소스만 허용. GitHub 배포 역할은 OIDC로, 이 저장소의 `dev` Environment에서만 받는다. 장기 액세스 키를 만들지 않는다 |

## Docker·compose
- 이미지 태그는 워크플로의 `IMAGE_TAG`(`run_id-run_attempt`)를 쓴다. ECR 태그는 덮어쓸 수 없다.
- compose의 `environment`에는 목록 파일에 있는 키만 넘긴다.

## GitHub Actions·셸 스크립트
- 배포는 저장소 변수 `DEV_DEPLOY_ENABLED`가 `'true'`일 때만 돈다. 이 값은 사용자가 바꾼다.
- `permissions`는 필요한 것만(`contents: read`, `id-token: write`).
- 셸 스크립트는 `#!/usr/bin/env bash`와 `set -euo pipefail`로 시작한다. 맨 위 주석에 어디서 실행하고 무엇을 하는지 적는다.
- `*.sh`는 LF로 저장한다(`.gitattributes`).
- 비밀값을 `echo`하거나 `set -x`로 출력하지 않는다. 키 이름만 출력한다.

## 비용
- dev는 최소 사양(EC2 `t3.small`, RDS `db.t4g.micro` 단일 AZ)을 쓴다.
- NAT Gateway, Multi-AZ, 상시 켜 두는 유료 서비스처럼 고정 비용이 늘어나는 구성은 먼저 예상 비용과 함께 사용자에게 확인한다.
- 쓰지 않을 때는 EC2·RDS를 중지한다. RDS는 중지 7일 뒤 자동으로 다시 켜진다.

## PR 전 검증
바꾼 것에 해당하는 명령을 실행하고, 실행하지 못한 것은 PR·보고에 그렇게 적는다.

| 바꾼 것 | 확인 |
|---|---|
| Terraform | `terraform fmt -check -recursive`, `terraform validate`, `terraform plan` (요약을 PR 본문에) |
| 셸 스크립트 | `bash -n <파일>`, 있으면 `shellcheck` |
| Dockerfile | `docker build` |
| compose | backend: `BACKEND_IMAGE=check ORIGIN_VERIFY_SECRET=checkcheckcheckcheckcheckcheck00 GRAFANA_ADMIN_PASSWORD=checkcheckcheck01 docker compose -f <파일> config`, ai: `AI_IMAGE=check docker compose -f <파일> config`. 원본 비밀 값·Grafana 관리자 비밀번호는 더미만 쓴다(`config` 출력에 그대로 찍힘, 공통 ADR-054·065) |
| 배포 동작 | 배포 후 `Deploy dev`의 Smoke Test 또는 `scripts/smoke-dev.sh` |

- 테스트 규칙은 `CLAUDE.md`의 "테스트" 절(QA 초안)을 따른다. TC ID는 워크플로 job 이름이나 스크립트 주석에 남긴다.

## 다른 저장소
- frontend·backend·ai 코드는 고치지 않는다. 앱 레포에 필요한 변경(환경변수 이름, 배포 요청 워크플로 등)은 목록으로 알린다.
