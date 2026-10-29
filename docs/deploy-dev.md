# dev 환경 배포 (ROC-140)

아키텍처 다이어그램 §5 배포 구상을 dev 환경에 맞게 줄여 구성했다. backend와 AI 서버는 서로 다른 EC2에 배포한다.

```
브라우저 ─HTTPS─ CloudFront ─┬─ /*                        → S3 (프론트 정적 파일, 확장자 없는 경로는 index.html)
                             └─ /api/*, /actuator/health → backend EC2:8080 ─┬─ http://ai.naeil-dev.internal:8000 → AI EC2 (외부 비공개)
                                                                             └─ RDS PostgreSQL (프라이빗 서브넷)
```

| 구성 | 내용 | 파일 |
|---|---|---|
| 네트워크 | VPC, 퍼블릭 서브넷 2(EC2), 프라이빗 서브넷 2(RDS). NAT 없음 | `terraform/dev/network.tf` |
| 서버 | backend EC2, AI EC2 각 1대(t3.small, Amazon Linux 2023, Docker). SSH 없이 SSM으로 접속·배포 | `terraform/dev/ec2.tf` |
| 서버 간 연결 | backend → `ai.naeil-dev.internal`(VPC 내부 DNS). AI 8000은 backend 보안 그룹에서만 받음 | `terraform/dev/ec2.tf`, `network.tf` |
| DB | RDS PostgreSQL 17(db.t4g.micro). backend 서버만 접속. Multi-AZ 없음 | `terraform/dev/rds.tf` |
| 프론트 | S3 + CloudFront(기본 도메인) | `terraform/dev/frontend.tf` |
| 이미지·배포 파일 | ECR(`naeil-dev/backend`, `naeil-dev/ai`), 배포용 S3 | `terraform/dev/deploy.tf` |
| GitHub 권한 | OIDC 역할. 이 저장소 Environment `dev`에서만 받음 | `terraform/dev/github-oidc.tf` |
| 이미지 | backend·ai Dockerfile(앱 레포를 빌드 컨텍스트로 씀) | `docker/` |
| 서버 실행 | 서버별 compose, 서버에서 실행하는 배포 스크립트 | `deploy/dev/` |
| 환경변수 목록 | 서버별 키 목록(값 없음). AI 서버에는 DB 키를 넘기지 않음 | `env/dev.backend.env.example`, `env/dev.ai.env.example` |
| 워크플로 | 빌드 → ECR → AI 배포 → backend 배포 → 프론트 배포 → Smoke Test | `.github/workflows/deploy-dev.yml` |

## 처음 한 번 설정

### 1. AWS 리소스 만들기
AWS CLI 자격 증명과 Terraform(1.6 이상)이 있는 PC에서 실행한다. 상태 파일(`terraform.tfstate`)에 DB 비밀번호가 들어가므로 커밋하지 않고(.gitignore에 등록됨) 안전하게 보관한다.

```bash
cd terraform/dev
terraform init
terraform apply
```

- AWS 계정에 GitHub OIDC 공급자가 이미 있으면 `terraform apply -var create_github_oidc_provider=false`로 실행한다.
- 비용이 나가는 리소스: EC2 t3.small 2대, RDS db.t4g.micro, 고정 IP·퍼블릭 IP, Route 53 내부 호스팅 영역, CloudFront·S3·ECR 사용량.

### 2. GitHub 설정 (infra 저장소)
**Settings > Environments > `dev`** 를 만들고 아래를 넣는다.

Variables: `terraform output github_environment_variables`의 값을 같은 이름으로 넣는다.

```bash
terraform output -json github_environment_variables \
  | jq -r 'to_entries[] | "\(.key) \(.value)"' \
  | while read -r key value; do gh variable set "$key" --env dev --body "$value" -R Rocket-Boyzz/infra; done
```

Secrets:

| 이름 | 값 | 넘기는 서버 |
|---|---|---|
| `DB_URL` | `terraform output -raw db_url` | backend |
| `DB_USERNAME` | `terraform output -raw db_username` | backend |
| `DB_PASSWORD` | `terraform output -raw db_password` | backend |
| `OPENAI_API_KEY` | OpenAI 키. 아직 쓰는 곳이 없으면 비워 둬도 된다 | AI |
| `APP_REPOS_TOKEN` | backend·ai·frontend 저장소 Contents 읽기 권한만 준 fine-grained 토큰(비공개 저장소 checkout용) | 워크플로 |

```bash
terraform output -raw db_password | gh secret set DB_PASSWORD --env dev -R Rocket-Boyzz/infra
```

마지막으로 저장소 변수(Repository variables) `DEV_DEPLOY_ENABLED`를 `true`로 둔다. 이 값이 없으면 워크플로는 실행되지만 작업을 모두 건너뛴다.

## 배포하기
- **수동:** Actions > **Deploy dev** > Run workflow. backend·ai·frontend의 ref를 고를 수 있다(기본 `develop`).
- **infra develop push:** `docker/`, `deploy/dev/`, `env/dev.*.env.example`, 배포 스크립트, 워크플로가 바뀌면 자동 실행.
- **앱 레포에서:** `repository_dispatch` 이벤트 `deploy-dev`를 보내면 실행된다. 앱 레포 쪽 연결(develop push 때 dispatch 보내기)은 각 레포 작업이다.

```bash
gh api repos/Rocket-Boyzz/infra/dispatches -f event_type=deploy-dev -F client_payload[backend_ref]=develop
```

## 배포 결과 확인 (요청 왕복)
워크플로가 자동으로 확인한다.

| 확인 | 위치 |
|---|---|
| AI 컨테이너 헬스체크 통과 | `deploy-ai` 작업 로그 (`docker compose up --wait`) |
| backend 컨테이너 헬스체크 통과 | `deploy-backend` 작업 로그 |
| backend 컨테이너 → AI 서버(`ai.naeil-dev.internal:8000/health`) | `deploy-backend` 작업 로그 (`deploy/dev/deploy.sh`) |
| 브라우저 경로: CloudFront → 프론트 `/`, SPA 경로, backend `/actuator/health` | `smoke-test` 작업 (`scripts/smoke-dev.sh`) |

서버에 직접 들어가야 하면 SSM Session Manager를 쓴다(`aws ssm start-session --target <BACKEND_INSTANCE_ID 또는 AI_INSTANCE_ID>`). 서비스 파일은 `/opt/naeil-dev/<서버>`에 있다.

## 아직 하지 않은 것
- **도메인(Route 53)·HTTPS 인증서:** 도메인이 없어 CloudFront 기본 도메인을 쓴다. CloudFront → backend EC2 구간은 HTTP다(보안 그룹이 CloudFront 외 접근을 막음).
- **AI 서버 프라이빗 서브넷:** NAT Gateway나 VPC 엔드포인트가 없어 AI EC2도 퍼블릭 서브넷에 두고(이미지 pull용 외부 연결), 들어오는 요청은 보안 그룹으로 backend 서버만 허용한다.
- **backend가 AI를 부르는 API와 주소 설정:** backend 코드에 아직 AI 호출이 없다. backend가 AI 서버 주소를 읽는 환경변수 이름이 정해지면 `env/dev.backend.env.example`과 `backend.compose.yaml`에 `http://ai.naeil-dev.internal:8000`으로 넣는다. 그 전까지는 backend 컨테이너 네트워크에서 AI를 직접 불러 연결을 확인한다.
- **backend의 RDS 사용:** backend develop은 아직 H2를 쓴다. PostgreSQL 설정(PR #41, ROC-103)이 병합되면 `DB_URL` 등을 읽는다.
- **상품 이미지 업로드용 S3:** 업로드 기능 작업 때 추가한다(아키텍처 §4).
- **Terraform 상태 공유:** 로컬 상태 파일. 여러 명이 적용하게 되면 S3 backend로 옮긴다.
- 정해지지 않은 결정: 스테이징·운영 환경 구분(ADR-022), 네이버 키를 넘길 서버(ADR-001).
