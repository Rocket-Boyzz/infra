# dev 환경 배포 (ROC-140)

아키텍처 다이어그램 §5 배포 구상을 dev 환경에 맞게 줄여 구성했다. backend와 AI 서버는 서로 다른 EC2에 배포한다.

```
브라우저 ─HTTPS─ CloudFront ─┬─ /*                        → S3 (프론트 정적 파일, 확장자 없는 경로는 index.html)
                             ├─ /product-images/*         → S3 (상품 이미지. backend가 올림)
                             └─ /api/*, /actuator/health → backend EC2:8080 (nginx, X-Origin-Verify 확인) → backend ─┬─ http://ai.naeil-dev.internal:8000 → AI EC2 (외부 비공개)
                                                                                                                └─ RDS PostgreSQL (프라이빗 서브넷)

backend EC2 안: prometheus(127.0.0.1:9090) ─ 15초마다 ─┬─ backend:8080/actuator/prometheus (compose 네트워크, nginx를 거치지 않음)
                                                      ├─ ai.naeil-dev.internal:8000/metrics → AI EC2
                                                      ├─ host.docker.internal:9100 → 이 서버의 node-exporter (서버 자원)
                                                      ├─ ai.naeil-dev.internal:9100 → AI EC2의 node-exporter (서버 자원)
                                                      └─ 자기 자신
              grafana(127.0.0.1:3000) ─ prometheus:9090 ─ 대시보드 "API·AI", "서버 자원"
```

CloudFront가 backend 원본 요청에 비밀 헤더 `X-Origin-Verify`를 붙이고, backend 서버의 nginx(`edge` 컨테이너)가 값이 맞을 때만 backend로 넘긴다(없거나 틀리면 403). 보안 그룹이 8080을 여는 CloudFront 접두사 목록에는 다른 사람의 CloudFront 배포도 들어 있어, 보안 그룹만으로는 우리 CloudFront에서 온 요청인지 가릴 수 없기 때문이다(공통 ADR-054, 제안). 값 설정과 적용 순서는 [CloudFront 원본 확인](#cloudfront-원본-확인-x-origin-verify)에 있다.

| 구성 | 내용 | 파일 |
|---|---|---|
| 네트워크 | VPC, 퍼블릭 서브넷 2(EC2), 프라이빗 서브넷 2(RDS). NAT 없음 | `terraform/dev/network.tf` |
| 서버 | backend EC2, AI EC2 각 1대(t3.small, Amazon Linux 2023, Docker). SSH 없이 SSM으로 접속·배포. backend 서버는 8080을 nginx(`edge`)가 받고 backend 컨테이너는 포트를 공개하지 않음 | `terraform/dev/ec2.tf`, `deploy/dev/backend.compose.yaml` |
| 서버 간 연결 | backend → `ai.naeil-dev.internal`(VPC 내부 DNS). AI 8000과 node-exporter 9100은 backend 보안 그룹에서만 받음 | `terraform/dev/ec2.tf`, `network.tf` |
| 모니터링 | backend 서버의 `prometheus` 컨테이너가 backend·AI 메트릭과 두 서버의 자원(node-exporter)을 15초마다 수집(보관 15일·2GB). `grafana` 컨테이너가 대시보드 2개(API·AI, 서버 자원)를 보여 준다. 두 화면(9090·3000)은 서버 안 `127.0.0.1`에만 열고 SSM 포트 포워딩으로 본다. Grafana 알림 규칙 7개(서비스 다운·AI 작업 실패·서버 자원)가 장애·지연을 Slack으로 알린다(ROC-143). [Prometheus](#prometheus), [서버 자원 수집](#서버-자원-수집-node_exporter), [Grafana](#grafana), [알림](#알림-grafana--slack) | `deploy/dev/backend.compose.yaml`, `ai.compose.yaml`, `prometheus.yml`, `grafana/` |
| DB | RDS PostgreSQL 17(db.t4g.micro). backend 서버만 접속. Multi-AZ 없음 | `terraform/dev/rds.tf` |
| 프론트 | S3 + CloudFront. 주소는 `naeil-market.kro.kr`(화면·API), `api.naeil-market.kro.kr`(API만), CloudFront 기본 도메인 | `terraform/dev/frontend.tf`, `domain.tf` |
| 상품 이미지 | S3(비공개). backend가 서버 IAM 역할로 올리고 지우며, 브라우저는 CloudFront `/product-images/*`로 받음 | `terraform/dev/images.tf` |
| 이미지·배포 파일 | ECR(`naeil-dev/backend`, `naeil-dev/ai`), 배포용 S3 | `terraform/dev/deploy.tf` |
| GitHub 권한 | OIDC 역할. 이 저장소 Environment `dev`에서만 받음 | `terraform/dev/github-oidc.tf` |
| 이미지 | backend·ai Dockerfile(앱 레포를 빌드 컨텍스트로 씀) | `docker/` |
| 서버 실행 | 서버별 compose, 서버에서 실행하는 배포 스크립트, 서버로 함께 보내는 추가 설정 파일(`<서버>.files`에 적힌 것) | `deploy/dev/` |
| 환경변수 목록 | 서버별 키 목록(값 없음). AI 서버에는 DB 키를 넘기지 않음 | `env/dev.backend.env.example`, `env/dev.ai.env.example` |
| 워크플로 | 배포할 서비스 결정 → 빌드 → ECR → AI 배포 → backend 배포 → 프론트 배포 → Smoke Test | `.github/workflows/deploy-dev.yml`, `scripts/plan-deploy.sh` |

## 처음 한 번 설정

### 1. AWS 리소스 만들기
AWS CLI 자격 증명과 Terraform(1.6 이상)이 있는 PC에서 실행한다. 상태 파일(`terraform.tfstate`)에 DB 비밀번호가 들어가므로 커밋하지 않고(.gitignore에 등록됨) 안전하게 보관한다.

```bash
cd terraform/dev
terraform init
terraform apply
```

- AWS 계정에 GitHub OIDC 공급자가 이미 있으면 `terraform apply -var create_github_oidc_provider=false`로 실행한다.
- CloudFront 도메인 인증서는 검증 CNAME을 내도메인.한국에 넣어야 발급된다. 넣기 전에 전체 `terraform apply`를 하면 발급을 약 75분 기다리다 실패하므로(인증서는 남고 검증만 실패. CNAME을 넣고 다시 apply하면 된다), 처음 만들 때도 [3. 도메인 연결](#3-도메인-연결-내도메인한국) 순서로 인증서를 먼저 만든다.
- 배포 역할은 OIDC 토큰의 sub가 `<github_oidc_subject_prefix>:environment:dev`일 때만 받는다. infra 저장소는 변경 불가능한 식별자(immutable subject)를 써서 sub가 `repo:Rocket-Boyzz@<조직 ID>/infra@<저장소 ID>:...` 형식이다. 값은 `gh api repos/Rocket-Boyzz/infra/actions/oidc/customization/sub`의 `sub_claim_prefix`로 확인한다. 맞지 않으면 배포가 "Not authorized to perform sts:AssumeRoleWithWebIdentity"로 실패한다.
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
| `JWT_SECRET` | JWT 서명 키. `openssl rand -base64 48` 결과. 없으면 backend가 뜨지 않는다 | backend |
| `KAKAO_CLIENT_ID`, `KAKAO_CLIENT_SECRET` | 카카오 로그인 키(REST API 키, Client Secret). 선택(비우면 그 제공자 로그인 불가) | backend. `*_CLIENT_ID`는 프론트 빌드에도 넘김 |
| `NAVER_CLIENT_ID`, `NAVER_CLIENT_SECRET` | 네이버 로그인 키. 선택 | backend. `*_CLIENT_ID`는 프론트 빌드에도 넘김 |
| `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET` | 구글 로그인 키. 선택 | backend. `*_CLIENT_ID`는 프론트 빌드에도 넘김 |
| `NAVER_DATALAB_CLIENT_ID`, `NAVER_DATALAB_CLIENT_SECRET` | 네이버 데이터랩 쇼핑인사이트 키. 네이버 API Hub(네이버 클라우드)에서 발급한 API Key ID·API Key(ROC-226). 위 네이버 로그인 키(네이버 개발자센터)와 다른 키다. 선택(비워도 backend는 뜨고 항목이 failed(AUTH)로 처리됨) | backend |
| `NAVER_SEARCHAD_CUSTOMER_ID`, `NAVER_SEARCHAD_API_KEY`, `NAVER_SEARCHAD_SECRET_KEY` | 네이버 검색광고 API 키(월간 검색 수, 공통 ADR-025). 선택(셋 중 하나라도 비면 월간 검색 수 조회 없이 `searchVolume`이 빈 배열) | backend |
| `OPENAI_API_KEY` | OpenAI 키. AI 서버의 모든 LLM 호출이 쓴다. 비우면 LLM 호출이 실패한다 | AI |
| `LANGSMITH_API_KEY` | LangSmith 키(ADR-019). 선택(비우면 실행 추적을 보내지 않음) | AI |
| `ORIGIN_VERIFY_SECRET` | CloudFront가 backend 원본에 붙이는 비밀 헤더 값. `terraform output -raw origin_verify_secret`. 영문자·숫자 32~128자. **필수**: 없으면 backend 배포가 멈춘다. 등록 순서는 [CloudFront 원본 확인](#cloudfront-원본-확인-x-origin-verify) | backend |
| `ORIGIN_VERIFY_SECRET_NEXT` | 위 값을 교체할 때만 쓰는 새 값. 평소에는 만들지 않는다(없거나 비면 `ORIGIN_VERIFY_SECRET`과 같게 취급) | backend |
| `GRAFANA_ADMIN_PASSWORD` | Grafana 관리자(`admin`) 비밀번호. `openssl rand -base64 24` 결과. 12~128자, 영문자·숫자와 `+ / = . _ -` 만(따옴표·`$`·`#`·공백은 `.env`를 깨뜨려 배포가 거절한다). **필수**: 없으면 backend 배포가 멈춘다. 등록 순서와 바꾸는 방법은 [Grafana](#grafana) | backend |
| `SLACK_WEBHOOK_URL` | Grafana 알림을 보낼 Slack Incoming Webhook 주소(팀 워크스페이스 rocketboyzz의 채널 `C0CGGNLT8N7`). `https://hooks.slack.com/services/...` 형식만 받는다. 주소 자체가 비밀값이다. **필수**: 없거나 형식이 틀리면 backend 배포가 멈춘다. 발급·등록 순서는 [알림](#알림-grafana--slack) | backend |
| `AI_SERVICE_TOKEN` | backend → AI 서버 서비스 토큰(공통 ADR-034). 두 서버에 같은 값을 넣는다. `openssl rand -base64 48` 결과. 선택: 비우면 backend가 Authorization 헤더 없이 부르고, AI 서버는 `/ai/v1/` 검증을 하지 않는다(시작할 때 경고 로그만 남김). 값이 있으면 AI 서버가 Bearer 토큰을 이 값과 비교한다(ai ROC-193) | backend, AI |
| `APP_REPOS_TOKEN` | backend·ai·frontend 저장소 Contents 읽기 권한만 준 fine-grained 토큰(비공개 저장소 checkout용) | 워크플로 |

```bash
terraform output -raw db_password | gh secret set DB_PASSWORD --env dev -R Rocket-Boyzz/infra
```

- 소셜 로그인 클라이언트 ID는 프론트 빌드(`VITE_OAUTH_*_CLIENT_ID`)에도 같은 값으로 들어간다. 브라우저에 공개되는 값이고, Client Secret은 프론트에 넘기지 않는다.
- 프론트는 `VITE_API_BASE_URL`을 비워서 빌드한다. 앱이 같은 출처의 `/api/v1`을 부르고, CloudFront가 `/api/*`를 backend로 보낸다.
- backend의 이미지 저장소(`STORAGE_TYPE=s3`, `S3_BUCKET`, `S3_REGION`, `IMAGE_PUBLIC_BASE_URL`)와 소셜 로그인 콜백 주소(`OAUTH_ALLOWED_REDIRECT_URIS`), AI 서버 주소(`AI_BASE_URL`)는 Secrets가 아니다. 워크플로가 위 Variables(`IMAGE_BUCKET`, `AWS_REGION`, `DEV_BASE_URL`, `AI_INTERNAL_URL`)로 채운다.
  - 콜백 주소: `<DEV_BASE_URL>/oauth/callback/kakao`, `.../naver`, `.../google`. 소셜 로그인을 쓰려면 각 제공자 개발자 콘솔에 같은 주소를 등록한다.
- AI 서버 설정 중 비밀값이 아닌 17개는 `dev` Environment의 Variables에 직접 넣는다(Terraform 출력에는 없다). 모두 선택이고, 비우면 ai 기본값을 쓴다. 키 이름과 설명은 ai 레포 `.env.example`과 같다(`env/dev.ai.env.example`). 다만 ai 쪽에서 주석 처리된 선택 키 `OPENAI_BASE_URL`·`LANGSMITH_ENDPOINT`는 연결하지 않았으므로, Variable로 등록해도 서버에 들어가지 않는다. 팀이 정한 값(ROC-294)은 아래 표의 "등록할 값"이다.

  | 이름 | 값 | 비울 때 | 등록할 값 |
  |---|---|---|---|
  | `INSIGHT_MODEL` | 인사이트 모델(LiteLLM `공급자/모델` 형식) | `openai/gpt-6-luna` | `openai/gpt-6-luna` |
  | `DECISION_MODEL` | 카테고리 분류 모델(OpenAI Decisions API 직접 호출이라 공급자 없이 모델 이름만) | `gpt-6-luna` | `gpt-6-luna` |
  | `IDEA_MODEL` | 1차 분석 요소 분해 모델 | `openai/gpt-6-luna` | `openai/gpt-6-luna` |
  | `TREND_MODEL` | 트렌드 해석 모델(JSON 스키마 strict 구조화 출력 지원 필요) | `openai/gpt-6-luna` | `openai/gpt-6-luna` |
  | `TREND_REASONING_EFFORT` | 트렌드 해석 생각 정도(`minimal`·`low`·`medium`·`high`). 비우거나 `none`이면 보내지 않음 | `none` | `none` |
  | `INTRO_DRAFT_MODEL` | 상품 설명 초안 모델(같은 조건) | `openai/gpt-6-luna` | `openai/gpt-6-luna` |
  | `INTRO_CHECK_MODEL` | 설명 초안 부적절 내용 검사 모델(같은 조건) | `openai/gpt-6-luna` | `openai/gpt-6-luna` |
  | `LLM_TIMEOUT_SECONDS` | LLM 호출 한 번의 시간 상한(초) | 60 | `60` |
  | `BANNED_JUDGE_MODE` | 금지 표현 LLM 판정. `warn`은 판정해 기록만, `off`는 부르지 않음. 그 밖의 값은 `off`로 보고 경고 로그 | `warn` | `warn` |
  | `BANNED_JUDGE_MODEL` | 금지 표현 판정 모델(같은 조건) | `openai/gpt-6-luna` | `openai/gpt-6-luna` |
  | `BANNED_JUDGE_INSIGHT_TIMEOUT_SECONDS` | 인사이트 판정 호출 한 번의 시간 상한(초). 넘으면 건너뜀 | 15 | `15` |
  | `BANNED_JUDGE_TREND_TIMEOUT_SECONDS` | 트렌드 판정 호출 한 번의 시간 상한(초) | 25 | `25` |
  | `IDEA_WAIT_TTL_SECONDS` | 1차 분석이 네이버 조회 결과를 기다리는 시간(초) | 1800 | `1800` |
  | `AI_MONTHLY_BUDGET_USD` | 한국 시간 기준 이번 달 LLM 누적 비용(USD) 상한. 넘으면 새 생성 요청을 503 `AI_BUDGET_EXCEEDED`로 거절. 0이면 거절하지 않음 | 20 | `20` |
  | `LANGSMITH_TRACING` | `true`면 실행 추적을 보낸다(`LANGSMITH_API_KEY`도 있어야 함) | 보내지 않음 | - |
  | `LANGSMITH_PROJECT` | 추적이 쌓일 LangSmith 프로젝트 이름 | default 프로젝트 | - |
  | `LANGSMITH_WORKSPACE_ID` | 조직 단위 API 키일 때 워크스페이스 ID. 워크스페이스 전용 키면 비움 | - | - |

  `AI_BUDGET_FILE`은 Variable로 만들지 않는다. compose가 `/app/var/ai_budget.json`으로 고정한다(아래 예산 파일 볼륨).

  ```bash
  gh variable set LANGSMITH_TRACING --env dev --body true -R Rocket-Boyzz/infra
  ```

- **월 예산 누적 파일 볼륨(ROC-294):** AI 서버는 이번 달 LLM 누적 비용을 `/app/var/ai_budget.json`에 적는다. compose의 이름 있는 볼륨 `ai_var`(서버에서는 `naeil-dev-ai_ai_var`)가 이 폴더에 붙어 있어서 재배포·재시작·컨테이너 재생성에도 남는다(`deploy.sh`는 `down -v`를 하지 않는다). 볼륨을 지우면(`docker compose down -v`, `docker volume rm`) 이번 달 누적이 0으로 돌아가 상한 검사가 처음부터 다시 센다. 볼륨이 없으면(마운트 전 이미지) ai가 쓰기 실패 경고를 남기고 메모리로만 센다.

  ```bash
  # SSM Session Manager로 AI 서버에 들어가 확인한다.
  docker compose -p naeil-dev-ai exec ai cat /app/var/ai_budget.json
  ```

마지막으로 저장소 변수(Repository variables) `DEV_DEPLOY_ENABLED`를 `true`로 둔다. 이 값이 없으면 워크플로는 실행되지만 작업을 모두 건너뛴다.

### 3. 도메인 연결 (내도메인.한국)
같은 CloudFront에 주소 두 개를 붙인다. 기존 CloudFront 기본 도메인(`https://<cloudfront_domain 출력>`)도 지금처럼 계속 동작한다.

| 주소 | 응답 |
|---|---|
| `https://naeil-market.kro.kr` (`site_domain`) | 화면(`/`)과 API(`/api/v1`) 모두. 화면은 같은 출처의 `/api/v1`을 부른다 |
| `https://api.naeil-market.kro.kr` (`api_domain`) | `/api/*`, `/actuator/health`만. 그 밖의 경로(화면 `/`, `/product-images/*` 포함)는 404 |

- 도메인은 내도메인.한국(kro.kr, 무료)에서 받았고 DNS도 그곳에서 관리한다. Route 53 호스팅 영역은 쓰지 않아 Terraform이 DNS 레코드를 만들지 않는다. 레코드는 사람이 내도메인.한국 관리 화면에 넣는다.
- CloudFront 인증서는 us-east-1(버지니아 북부) ACM에만 만들 수 있어 인증서만 us-east-1에 둔다(`terraform/dev/domain.tf`). 나머지 리소스는 서울 리전 그대로다. ACM 공인 인증서와 SNI 방식 연결은 추가 요금이 없다.
- 내도메인.한국 입력칸은 오른쪽에 `.naeil-market.kro.kr`이 이미 붙어 있다. 이름에는 그 앞부분만 넣는다(예: `_abc123`, `_def456.api`, `api`).
- `api.naeil-market.kro.kr`의 404는 CloudFront 함수(`terraform/dev/spa-rewrite.js`)가 Host 헤더를 보고 돌려준다.

순서(`terraform/dev`에서 실행):

0. 시작 전에 내도메인.한국 **도메인 관리 > 도메인 > 고급설정(DNS) > 별칭(CNAME)** 에서 이름 칸을 비우면 루트(`naeil-market.kro.kr` 자체)에 CNAME을 넣을 수 있는지 확인한다. 루트 CNAME을 못 넣으면 홈페이지 주소를 하위 도메인으로 바꿔야 하고(`site_domain` 변수), 그러면 인증서를 다시 만들어야 하므로 1단계 전에 확인한다. CloudFront는 고정 IP가 없어 A 레코드로는 대신할 수 없다.
1. 인증서만 먼저 만든다. 검증을 기다리지 않아 바로 끝난다.
   ```bash
   terraform apply -target=aws_acm_certificate.cloudfront
   ```
2. 검증 레코드(CNAME 2개: `naeil-market.kro.kr`용, `api.naeil-market.kro.kr`용)를 확인한다. `-target` apply 뒤에는 출력이 갱신되지 않을 수 있어 state를 본다.
   ```bash
   terraform state show aws_acm_certificate.cloudfront   # domain_validation_options의 resource_record_name·resource_record_value
   ```
   - 또는 `aws acm describe-certificate --region us-east-1 --certificate-arn <위 state의 arn> --query 'Certificate.DomainValidationOptions[].ResourceRecord'`
   - 또는 AWS 콘솔 > Certificate Manager(리전: 버지니아 북부) > 인증서 > 도메인
3. 내도메인.한국 관리 화면에 검증 CNAME 2개를 넣는다.
   - 이름: `resource_record_name`에서 `.naeil-market.kro.kr.`을 뺀 앞부분. `naeil-market.kro.kr`용은 `_xxxx`, `api.naeil-market.kro.kr`용은 `_xxxx.api` 형식이다.
   - 값: `resource_record_value`(`_xxxx.xxxx.acm-validations.aws.`). 끝의 `.`을 입력칸이 받지 않으면 빼고 넣은 뒤, 아래 조회로 값이 그대로 나오는지 확인한다.
   - 조회: `nslookup -type=CNAME _xxxx.naeil-market.kro.kr`
   - 발급(상태 `ISSUED`)까지 보통 수 분~30분 걸린다. ACM 콘솔이나 `aws acm describe-certificate ... --query Certificate.Status`로 확인한다. 72시간 안에 검증되지 않으면 인증서가 실패 상태가 되어 다시 만들어야 한다(`terraform apply -replace=aws_acm_certificate.cloudfront`, 검증 CNAME 값이 바뀌므로 다시 넣는다).
4. 발급되면 전체를 적용한다. 인증서 검증 대기, CloudFront 대체 도메인·인증서 연결, CloudFront 함수 수정이 반영된다. CloudFront 배포 반영에 수 분이 걸린다.
   ```bash
   terraform plan    # 인증서 검증 추가, CloudFront·함수는 수정(~)이어야 한다. 교체(-/+)가 있으면 멈추고 확인한다
   terraform apply
   terraform output dns_records
   ```
   - CloudFront 함수 수정이 `412 PreconditionFailed`로 실패하면, 새 코드는 함수의 DEVELOPMENT 단계에 올라갔고 게시(LIVE 반영)만 안 된 상태다. 이때 다시 plan을 돌려도 함수 변경이 나오지 않으므로(DEVELOPMENT 코드만 비교), 직접 게시한 뒤 다시 apply한다(2026-11-02 실제로 겪음).
     ```bash
     aws cloudfront describe-function --name naeil-dev-spa-rewrite --stage DEVELOPMENT --query ETag --output text
     aws cloudfront publish-function --name naeil-dev-spa-rewrite --if-match <위 ETag>
     terraform apply
     ```
5. 내도메인.한국에 접속 주소 CNAME 2개를 넣는다. 값은 `terraform output -raw cloudfront_domain`(`dxxxx.cloudfront.net`)이다.

   | 이름 입력 | 주소 | 값 |
   |---|---|---|
   | (비움 또는 루트 표시) | `naeil-market.kro.kr` | CloudFront 기본 도메인 |
   | `api` | `api.naeil-market.kro.kr` | CloudFront 기본 도메인 |

   - 루트 줄은 이름 칸을 비우고 넣는다(0단계에서 확인한 방식).
6. GitHub **Settings > Environments > `dev`** 의 변수 `DEV_BASE_URL`을 `terraform output github_environment_variables`의 값(`https://naeil-market.kro.kr`)으로 바꾼다.
   ```bash
   gh variable set DEV_BASE_URL --env dev --body "$(terraform output -raw base_url)" -R Rocket-Boyzz/infra
   ```
   - `DEV_BASE_URL`은 backend의 소셜 로그인 허용 콜백 주소(`OAUTH_ALLOWED_REDIRECT_URIS`), 이미지 공개 주소(`IMAGE_PUBLIC_BASE_URL`), Smoke Test 주소에 쓰인다.
   - 바꾸면 허용 콜백 주소가 새 주소(`https://naeil-market.kro.kr/oauth/callback/*`)만 남는다. 기존 CloudFront 기본 도메인으로도 화면은 열리지만, 소셜 로그인 콜백은 새 주소 기준이라 그 주소에서는 소셜 로그인이 되지 않는다.
   - backend는 이미지 주소를 DB에 저장하지 않고 응답할 때 `IMAGE_PUBLIC_BASE_URL`로 만든다. 다시 배포하면 이미지 주소도 `https://naeil-market.kro.kr/product-images/...`로 바뀐다(DB 변경 없음).
   - 접속 주소 CNAME(5단계)이 퍼지기 전에 바꾸면 Smoke Test가 실패한다.
7. 카카오·네이버·구글 개발자 콘솔에 콜백 주소를 등록한다: `https://naeil-market.kro.kr/oauth/callback/kakao`, `.../naver`, `.../google`.
8. 다시 배포하고 확인한다. backend `.env`는 배포할 때 만들어지므로 backend를 다시 배포해야 새 `DEV_BASE_URL`이 반영된다(Actions > **Deploy dev** > Run workflow, `all` 또는 `backend`).
   ```bash
   scripts/smoke-dev.sh https://naeil-market.kro.kr
   curl -s -o /dev/null -w '%{http_code}\n' https://api.naeil-market.kro.kr/                 # 404
   curl -s -o /dev/null -w '%{http_code}\n' https://api.naeil-market.kro.kr/actuator/health  # 200 (backend가 떠 있을 때)
   ```

## CloudFront 원본 확인 (X-Origin-Verify)
(ROC-204, 공통 ADR-054 제안) backend 서버의 8080은 우리 CloudFront가 보낸 요청만 받는다. 값은 Terraform이 만들고, CloudFront와 backend 서버의 nginx가 같은 값을 쓴다.

| 구성 | 내용 |
|---|---|
| CloudFront | backend 원본(`/api/*`, `/actuator/health`)에 `X-Origin-Verify: <값>`을 붙인다. 사용자가 같은 이름의 헤더를 보내도 이 값으로 덮어쓴다 |
| backend 서버 nginx(`edge`) | 서버의 8080을 받는다. 헤더가 `ORIGIN_VERIFY_SECRET`(교체 중에는 `ORIGIN_VERIFY_SECRET_NEXT`도)과 같으면 `backend:8080`으로 넘기고 아니면 403. `X-Origin-Verify`는 backend로 넘기지 않는다 |
| backend 컨테이너 | 호스트에 포트를 공개하지 않는다. 서버 안 요청(컨테이너 헬스체크, backend → AI 확인)은 nginx를 거치지 않아 헤더가 필요 없다 |
| `/actuator/prometheus` | 헤더가 맞아도 `edge`가 404로 막는다(ROC-141, 메트릭은 Prometheus가 compose 네트워크로 직접 읽는다). `/actuator/health`와 `/api/*`는 그대로다 |
| 보안 그룹·CloudFront 경로·Smoke Test | 그대로다 |

- 값이 없으면 compose와 `scripts/write-env.sh`가 실패한다. 검사가 빠진 채로 열리지 않는다.
- `edge`는 접근 로그를 남기지 않는다. 요청 로그는 backend가 남긴다.
- 로컬에서 backend compose를 확인할 때는 이미지 변수와 함께 더미 값도 준다(`GRAFANA_ADMIN_PASSWORD`도 필수다). 값이 없으면 `config`도 실패한다(의도한 동작).
  ```bash
  BACKEND_IMAGE=check ORIGIN_VERIFY_SECRET=dummydummydummydummydummydummy00 GRAFANA_ADMIN_PASSWORD=dummydummydummy docker compose -f deploy/dev/backend.compose.yaml config
  ```
- backend 배포 때마다 `deploy.sh`가 `edge`를 새 설정으로 다시 만든다(값만 바뀐 배포에서도 낡은 값이 남지 않게). backend도 매번 다시 만들어지므로 추가 중단은 짧다.
- 서버에서 `docker compose config`를 실행하면 nginx 설정에 들어간 값이 그대로 출력된다. 화면을 공유하거나 로그에 붙이지 않는다.

### 적용 순서 (반드시 이 순서)
1. **Terraform apply.** CloudFront가 헤더를 보내기 시작한다. backend 서버는 아직 헤더를 보지 않으므로 서비스는 그대로다.
   ```bash
   cd terraform/dev
   terraform plan    # random_password.origin_verify 추가, aws_cloudfront_distribution.this는 수정(~). 교체(-/+)가 있으면 멈추고 확인한다
   terraform apply
   ```
2. **Secret 등록.**
   ```bash
   terraform output -raw origin_verify_secret | gh secret set ORIGIN_VERIFY_SECRET --env dev -R Rocket-Boyzz/infra
   ```
3. **backend 배포.** Actions > **Deploy dev** > Run workflow > `backend`(infra main에 이 변경이 병합되면 자동으로도 돈다). nginx가 적용된다.

순서가 바뀌면 안 된다. 3을 1보다 먼저 하면 CloudFront가 헤더를 보내지 않아 **모든 API가 403**이 된다. 3을 2보다 먼저 하면 `.env`를 만드는 단계에서 멈춰 배포가 실패하고, 서버는 이전 상태 그대로다. 이 변경이 infra main에 병합되면(develop → main 병합 PR) 배포가 자동으로 돌므로, 병합 전에 1~2를 끝낸다.

### 확인
- 배포 로그: `deploy-backend` 작업의 `== backend 8080 원본 헤더 확인` 단계가 `헤더 없음 → 403 확인`, `ORIGIN_VERIFY_SECRET → 200 확인`(교체 중에는 `ORIGIN_VERIFY_SECRET_NEXT → 200 확인`도)을 출력한다. 하나라도 어긋나면 배포가 실패한다. 값은 서버 `.env`에서 읽어 임시 파일로 넘기며 로그에 남지 않는다.
- 배포 후: `scripts/smoke-dev.sh <DEV_BASE_URL>`의 `/actuator/health`가 200이다. CloudFront가 붙인 헤더가 nginx를 통과한다는 뜻이다.
- 서버 안(SSM 접속 후): 헤더 없이 부르면 403이고, 컨테이너 둘 다 healthy다.
  ```bash
  curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/actuator/health   # 403
  docker compose -p naeil-dev-backend ps
  ```
- 헤더 덮어쓰기: 사용자가 틀린 값을 보내도 CloudFront가 덮어써서 통과한다. 적용 뒤 한 번 확인한다(ADR-054 "확인 필요").
  ```bash
  curl -s -o /dev/null -w '%{http_code}\n' -H 'X-Origin-Verify: wrong' https://naeil-market.kro.kr/actuator/health   # 200
  ```

### 값 교체
유출이 의심될 때 한다(주기는 정하지 않았다). 값이 바뀌는 동안에도 요청이 끊기지 않도록 nginx가 두 값을 함께 받게 한 뒤 CloudFront를 바꾼다. 새 값은 Terraform이 만들어야 CloudFront와 같아지므로, 새 값만 먼저 만들어 state에 둔다.

1. 새 값만 만든다. CloudFront는 아직 그대로다.
   ```bash
   cd terraform/dev
   terraform apply -replace=random_password.origin_verify -target=random_password.origin_verify
   ```
   - **이 뒤 3단계 전까지 일반 `terraform apply`를 하지 않는다.** 하면 CloudFront가 새 값을 먼저 보내서 nginx가 아직 모르는 값이라 **모든 API가 403**이 된다.
2. 새 값을 `ORIGIN_VERIFY_SECRET_NEXT`에 넣고 backend를 배포한다. nginx가 기존 값과 새 값을 모두 받는다. 배포의 양성 확인(`ORIGIN_VERIFY_SECRET_NEXT → 200 확인`)이 통과해야 nginx가 새 값을 실제로 받는다는 뜻이므로, 이 단계가 실패하면 3으로 넘어가지 않는다.
   ```bash
   terraform output -raw origin_verify_secret | gh secret set ORIGIN_VERIFY_SECRET_NEXT --env dev -R Rocket-Boyzz/infra
   ```
3. CloudFront에 새 값을 반영한다. 배포 상태가 `Deployed`가 될 때까지 기다린다(수 분). 그 사이에는 기존 값을 보내는 엣지와 새 값을 보내는 엣지가 섞여 있다.
   ```bash
   terraform apply
   ```
4. `ORIGIN_VERIFY_SECRET`을 새 값으로 바꾸고 `ORIGIN_VERIFY_SECRET_NEXT`를 지운 뒤 backend를 다시 배포한다. 이제 기존 값은 받지 않는다.
   ```bash
   terraform output -raw origin_verify_secret | gh secret set ORIGIN_VERIFY_SECRET --env dev -R Rocket-Boyzz/infra
   gh secret delete ORIGIN_VERIFY_SECRET_NEXT --env dev -R Rocket-Boyzz/infra
   ```

1~3 사이에 `terraform plan`을 돌리면 CloudFront 수정이 보이는 것이 정상이다. 3이 끝나기 전에 4를 하면 CloudFront가 아직 기존 값을 보내는 동안 API가 403이 된다.

### 문제가 생겼을 때
| 증상 | 원인 | 조치 |
|---|---|---|
| 배포가 `ORIGIN_VERIFY_SECRET` 필수 키 오류로 멈춤 | Secret 미등록 또는 영문자·숫자 32~128자가 아님 | 적용 순서 2를 한 뒤 다시 배포 |
| 배포는 성공했는데 Smoke Test의 `/actuator/health`가 403 | Secret 값이 CloudFront가 보내는 값과 다름, 또는 Terraform apply 전 | `terraform output -raw origin_verify_secret`과 Secret 값을 맞추고 `terraform plan`이 "No changes"인지 확인한 뒤 다시 배포 |
| 배포 로그 `원본 헤더 확인`에서 실패 | 8080이 헤더를 확인하지 않음(`edge`가 안 뜸 등) | SSM으로 접속해 `docker compose -p naeil-dev-backend ps`, `docker logs naeil-dev-backend-edge-1` 확인 |

### 되돌리기
infra 변경(ROC-204)을 되돌려(revert) 머지하고 backend를 배포한다. backend 컨테이너가 다시 8080을 직접 공개하고 `edge`는 `--remove-orphans`로 지워진다. CloudFront의 헤더와 Secret은 남아 있어도 backend가 무시하므로 급하지 않으면 그대로 둔다. 되돌린 동안에는 다른 사람의 CloudFront 배포로 backend에 닿는 길이 다시 열린다.

## Prometheus
(ROC-141, 공통 ADR-046 제안) backend 서버의 backend compose에 `prometheus` 서비스를 더해 backend·AI 메트릭을 모은다. 새 서버·IAM·CloudFront 변경은 없다. 대시보드(Grafana)는 [Grafana](#grafana), 서버 자원 수집(ROC-142)은 [서버 자원 수집](#서버-자원-수집-node_exporter)에 있고, 알림은 Grafana 자체 알림 기능으로 한다([알림](#알림-grafana--slack), ROC-143). Alertmanager 컨테이너는 만들지 않았다.

| 항목 | 내용 |
|---|---|
| 이미지 | Docker Hub 공식 `prom/prometheus`를 정확한 버전으로 고정(`backend.compose.yaml`) |
| 자원 | 컨테이너 메모리 상한 256MB, 스왑 추가 사용 없음(`memswap_limit: 256m`), Go 메모리 목표 200MiB(`GOMEMLIMIT`). 7일 실측 최대 116MiB(2026-11-12)라 그대로 둔다. backend 컨테이너 상한은 [메모리 예산](#메모리-예산) |
| 수집 대상 | `backend` → `http://backend:8080/actuator/prometheus`(같은 compose 네트워크, nginx `edge`를 거치지 않음), `ai` → `http://ai.naeil-dev.internal:8000/metrics`, `node`(두 서버의 node-exporter, `instance` 라벨이 `backend`·`ai`), `prometheus`(자기 자신) |
| 시계열 상한 | job마다 `sample_limit`(backend 20000, ai·prometheus 5000, node 2000). 고유값 라벨을 실수로 넣어 시계열이 폭증해도 메모리 상한을 지키려는 안전장치다. 넘으면 그 수집이 버려지고 `/targets`에 `sample limit exceeded`로 DOWN이 보인다 |
| 대상 쪽 조건 | 서버에 떠 있는 이미지가 메트릭 경로를 낼 때만 UP이다. `backend`는 backend 레포 ROC-105 이후 이미지, `ai`는 ai 레포 ROC-81(2026-10-30 병합) 이후 이미지로 다시 배포돼야 한다. 그전 이미지는 `/actuator/prometheus`·`/metrics`가 없어 404로 DOWN이다(배포 실패 아님) |
| backend 메트릭 경로 스위치 | backend 이미지는 `ACTUATOR_EXPOSURE`(기본 `health,info`)로 actuator 노출 목록을 정한다(backend ROC-326, 토큰 없는 `/actuator/prometheus` 노출 점검 결과). `backend.compose.yaml`이 `ACTUATOR_EXPOSURE: health,info,prometheus`를 **고정값**으로 넣어 메트릭 경로를 켠다. 이 값이 없으면 `backend` 수집 대상이 404로 DOWN이다. 빈 값으로 두면 `/actuator/health`까지 사라져 healthcheck가 실패하므로 `.env`에서 받지 않는다. 밖에서는 여전히 막혀 있다(CloudFront 경로 제한과 `edge`가 404) |
| 주기·보관 | 15초마다 수집. 15일 또는 2GB 중 먼저 닿는 쪽에서 지움. 데이터는 이름 있는 볼륨 `naeil-dev-backend_prometheus_data`라 재배포·재시작·컨테이너 재생성에도 남는다 |
| 화면 | 서버 안 `127.0.0.1:9090`에만 연다. 인증이 없으므로 서버 밖으로 열지 않는다. 관리 API·`/-/reload`(lifecycle)는 꺼져 있다 |
| 설정 파일 | `deploy/dev/prometheus.yml`. `deploy/dev/backend.files`에 적혀 있어 backend 배포 때 서버의 `/opt/naeil-dev/backend/config/`로 간다 |
| 라벨 규칙 | 사용자 ID·상품 ID·jobId·traceId 같은 고유값을 라벨에 넣지 않는다(시계열이 무한히 늘어난다) |

backend 서버 8080은 `edge`가 헤더 없는 요청을 403으로 막지만(공통 ADR-054), Prometheus는 compose 네트워크로 `backend:8080`을 직접 읽으므로 막히지 않는다. 호스트의 `127.0.0.1:8080`은 `edge`라서 403이다. 서버 안에서 확인할 때 헷갈리지 않게 주의한다.

반대로 `edge`는 헤더가 맞아도 `/actuator/prometheus`를 404로 막는다(방어 계층). CloudFront 동작을 넓히거나 비밀 헤더가 새도 메트릭이 서버 밖으로 나가지 않게 하려는 것이고, `/actuator/health`와 `/api/*`는 그대로 backend로 간다.

배포 순서: `deploy.sh`는 backend·edge를 먼저 띄우고 원본 헤더 확인(403/200)과 backend → AI 확인까지 마친 뒤 **맨 마지막에** node-exporter → Prometheus → Grafana 순서로 띄운다. 모니터링 문제로 배포가 실패해도 backend와 `edge`는 이미 새 상태이고 원본 헤더 확인은 끝난 뒤다. 한 단계가 실패해도 나머지 단계는 계속하고, 모두 끝난 뒤 실패한 단계 이름을 알리며 배포를 실패로 끝낸다.

### 보는 방법
SSM 포트 포워딩으로 내 PC의 `localhost:9090`을 서버의 `127.0.0.1:9090`에 연결한다. SSH와 외부 포트는 쓰지 않는다.

1. 처음 한 번, AWS CLI용 [Session Manager 플러그인](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)을 설치한다(`session-manager-plugin --version`으로 확인). 접속하는 IAM 사용자·역할에 `ssm:StartSession` 권한이 필요하다.
2. 포트 포워딩을 연다. 이 명령을 실행해 둔 동안만 연결된다(`Ctrl+C`로 닫음). 인스턴스 ID는 `gh variable get BACKEND_INSTANCE_ID --env dev -R Rocket-Boyzz/infra` 또는 `terraform output github_environment_variables`에 있다.
   ```bash
   aws ssm start-session --target <BACKEND_INSTANCE_ID> --region ap-northeast-2 \
     --document-name AWS-StartPortForwardingSession \
     --parameters portNumber=9090,localPortNumber=9090
   ```
3. 브라우저에서 `http://localhost:9090/targets`를 연다. 대상 5개(`prometheus`, `backend`, `ai`, `node`의 `backend`·`ai`)의 상태를 본다. `prometheus`는 항상 `UP`이고, `backend`·`ai`는 위 "대상 쪽 조건"을 만족하는 이미지가 떠 있어야 `UP`이다(아니면 404로 `DOWN`). `node`는 두 서버의 node-exporter가 떠 있으면 `UP`이다. 쿼리는 `http://localhost:9090/graph`에서 한다(예: `up`).
   - 내 PC의 9090이 이미 쓰이고 있으면 `localPortNumber=19090`처럼 바꾸고 `http://localhost:19090`으로 연다.

### 확인
- 배포 로그: `deploy-backend` 작업이 원본 헤더 확인과 backend → AI 확인 뒤에 `== backend node-exporter`, `== backend prometheus`(다시 만들었는지 이유와 함께), `Prometheus /-/ready → 200 확인`, `== Prometheus 수집 대상` 아래에 대상별 `up`·`down`을 출력하고, 이어서 `== backend grafana`와 `Grafana /api/health → 200 확인`을 출력한다. 컨테이너가 건강해지지 않거나 준비 상태가 200이 아니면 배포가 실패한다. **수집 대상이 `down`인 것은 실패가 아니다**(backend·ai 이미지가 메트릭 경로 이전 버전이거나, AI 서버가 꺼져 있을 수 있다). 처음 배포 직후 `down`이면 몇 분 뒤 `/targets`에서 다시 본다.
- 서버 안(SSM 접속 후):
  ```bash
  curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9090/-/ready   # 200
  docker compose -p naeil-dev-backend ps                                    # backend·edge·prometheus·grafana·node-exporter 모두 healthy
  docker stats --no-stream                                                  # 컨테이너별 MEM USAGE가 상한 안인지(backend 960MiB, grafana 384MiB, prometheus 256MiB, node-exporter 48MiB)
  free -m                                                                   # 서버 전체 메모리·스왑(Swap used가 계속 늘면 메모리 부족)
  docker inspect -f '{{.State.OOMKilled}} {{.RestartCount}}' naeil-dev-backend-backend-1   # backend가 메모리 부족으로 죽었는지·재시작 횟수(false 0이 정상)
  docker logs naeil-dev-backend-backend-1 2>&1 | grep 'Started'             # backend 기동 시간(재시작이 있었다면 여러 줄)
  docker exec naeil-dev-backend-backend-1 java -XX:MaxRAMPercentage=60 -XX:+UseG1GC -XX:+PrintFlagsFinal -version 2>&1 | grep -E 'MaxHeapSize|UseG1GC'   # 컨테이너 상한 기준 힙 최대(603979776, 576MiB)·G1 확인. jcmd는 JRE 이미지에 없어 새 JVM으로 확인한다
  docker exec naeil-dev-backend-prometheus-1 du -sh /prometheus             # 보관 데이터 크기(2GB 상한)
  ```
- 첫 배포 뒤 `docker stats`와 `free -m` 값을 보고 backend·Prometheus·Grafana 메모리 설정이 적절한지 판단한다. t3.small(2GB)에 스왑 2GB 구성이라 backend·nginx·Prometheus·Grafana·node-exporter가 함께 돈다([메모리 예산](#메모리-예산)).

### 설정 바꾸는 법
1. `deploy/dev/prometheus.yml`을 고친다. 수집 대상 추가, 주기 변경 등.
2. PR 전에 문법을 확인한다(`promtool`은 `prom/prometheus` 이미지에 들어 있다).
   ```bash
   docker run --rm -v "$PWD/deploy/dev/prometheus.yml:/etc/prometheus/prometheus.yml:ro" --entrypoint promtool prom/prometheus:v3.15.1 check config /etc/prometheus/prometheus.yml
   ```
   Windows Git Bash에서는 `MSYS_NO_PATHCONV=1`을 앞에 붙이고 `$PWD` 대신 `$(pwd -W)`를 쓴다.
3. infra main에 병합되면(develop → main 병합 PR) `Deploy dev`가 자동으로 돌고(`deploy/dev/**` 변경), 다음 backend 배포 때 반영된다. 바로 반영하려면 Actions > **Deploy dev** > Run workflow > `backend`.
   - 배포는 마지막으로 성공 적용한 설정의 sha256(서버의 `/opt/naeil-dev/backend/prometheus.applied.sha256`)과 새 설정을 비교한다. 다르면 Prometheus 컨테이너를 새로 만들어 새 설정을 읽게 한다(파일 내용만 바뀐 배포에서 compose가 컨테이너를 다시 만드는지는 보장되지 않는다). 파일 하나를 마운트하므로 배포가 `config/`를 새 폴더로 바꿔도 실행 중인 컨테이너는 만들 때의 파일(내용이 같음)을 계속 읽고, 다시 시작될 때 새 파일을 붙인다. 설정이 같아도 컨테이너가 없거나 `running`·`healthy`가 아니면 다시 만든다. 설정이 같고 건강하면 다시 만들지 않는다.
   - 수집 데이터는 볼륨에 있어 남고, 다시 만드는 몇 초 동안 수집이 한두 번 비는 것은 정상이다.
   - 설정이 잘못되면 컨테이너가 건강해지지 않아 배포가 실패한다(backend·edge와 원본 헤더 확인은 이미 끝난 뒤다). 실패한 설정은 "적용됨"으로 기록되지 않으므로, 고친 설정으로 다시 배포하면 복구된다.
4. 반영 확인: SSM 접속 후 `curl -s http://127.0.0.1:9090/api/v1/status/config`에 바뀐 내용이 있는지, 또는 `/targets`를 본다.

Alertmanager 설정처럼 backend 서버로 보낼 파일이 더 생기면: `deploy/dev/`에 파일을 만들고 `deploy/dev/backend.files`에 한 줄 더한 뒤, compose에서 `./config/<경로>`로 마운트한다. 워크플로는 고치지 않아도 된다. `scripts/pack-service-files.sh`가 목록의 파일을 하나로 묶어 `$DEPLOY_PREFIX/files.tgz`로 올리고, 서버의 `deploy.sh`가 받아 `config/`에 푼다(서버 역할은 배포 버킷 목록을 볼 수 없어 파일 이름을 하나씩 받을 수 없다). 다만 `config/`는 배포마다 새 폴더로 바뀌고 마운트한 파일의 내용만 바뀐 배포에서는 compose가 그 컨테이너를 다시 만들지 않을 수 있으므로, 파일을 읽는 서비스가 Prometheus·Grafana 말고도 생기면 `deploy.sh`에서 파일 하나를 마운트하면 `up_with_config`(설정 해시가 바뀌었을 때 다시 만듦), 폴더를 마운트하면 Grafana처럼 배포마다 다시 만들게 한다.

### 알아 둘 점
- **서버가 꺼지면 수집도 멈춘다.** 서버를 중지하는 동안(비용 절감) 데이터가 비고, 켜면 이어서 쌓인다. 볼륨은 EC2 루트 디스크에 있어 중지해도 남는다. 새 서버로 바꾸면(교체) 데이터는 사라진다.
- AI 서버가 꺼져 있으면 `ai` 대상과 `node`의 `ai`는 `down`이다. 배포는 실패하지 않는다.
- Prometheus는 설정이 바뀌었을 때(또는 건강하지 않을 때)만 다시 시작한다. 메모리가 상한(256MB)에 닿으면 스왑을 쓰지 않고 컨테이너가 OOM으로 멈추고 `restart: unless-stopped`로 다시 뜬다.
- 이미지는 Docker Hub에서 받는다. 서버가 인증 없이 받으므로 Docker Hub의 익명 pull 한도(IP당 시간당 횟수)에 걸리면 배포가 실패할 수 있다. 그때는 잠시 뒤 다시 배포한다.
- 고정 비용이 늘지 않는다. 새 AWS 리소스 없이 기존 backend 서버의 루트 디스크(30GB) 안에서 최대 2GB를 쓴다.

### 문제가 생겼을 때
| 증상 | 원인 | 조치 |
|---|---|---|
| 배포가 `container naeil-dev-backend-prometheus-1 is unhealthy`로 실패 | `prometheus.yml` 문법 오류, 볼륨 권한·디스크 문제 | SSM 접속 후 `docker logs naeil-dev-backend-prometheus-1`. 설정 오류면 위 `promtool`로 고쳐 다시 배포 |
| 배포가 `Prometheus /-/ready가 HTTP ... 입니다`로 실패 | 컨테이너는 떴지만 아직 준비 전이거나 포트 충돌 | `docker compose -p naeil-dev-backend ps`, 다시 배포 |
| `/targets`에서 `backend`가 `sample limit exceeded`로 DOWN | 라벨에 고유값(사용자 ID·상품 ID 등)이 들어가 시계열이 폭증(`ai`도 같음) | 앱 레포에서 그 라벨을 없앤다. `prometheus.yml`의 `sample_limit`을 올리는 것은 메모리 상한(256MB)을 다시 따져 본 뒤에 한다 |
| `/targets`에서 `backend`가 DOWN | backend가 아직 시작 중이거나, 떠 있는 이미지가 ROC-105 이전이라 `/actuator/prometheus`가 없음(404), 또는 컨테이너에 `ACTUATOR_EXPOSURE`가 `prometheus`를 포함하지 않음(ROC-326, `docker exec naeil-dev-backend-backend-1 printenv ACTUATOR_EXPOSURE`로 확인) | `docker compose -p naeil-dev-backend ps`, `/targets`의 오류 문구(`context deadline exceeded`, `404` 등)를 본다. 서버 안에서 `docker exec naeil-dev-backend-prometheus-1 wget -qO- http://backend:8080/actuator/prometheus`로 같은 경로를 직접 읽어 본다 |
| `/targets`에서 `node`의 `ai`가 DOWN | AI 서버 꺼짐, 보안 그룹에 9100 규칙이 없음(Terraform apply 전), AI 서버에 node-exporter가 없음 | 오류가 timeout이면 `terraform apply`(아래 "서버 자원 수집")와 AI 서버 배포를 확인한다 |
| `/targets`에서 `ai`가 DOWN | AI 서버 꺼짐, 보안 그룹, 떠 있는 ai 이미지가 ROC-81 이전이라 `/metrics`가 없음(404) | 오류 문구가 `404`면 ai를 다시 배포하고, `no such host`면 내부 DNS, `connection refused`·timeout이면 AI 서버·보안 그룹을 본다 |
| 포트 포워딩이 `TargetNotConnected` | 서버가 꺼졌거나 SSM 에이전트 미연결 | EC2 상태 확인 |

### 되돌리기
infra 변경(ROC-141)을 되돌려(revert) 머지하고 backend를 배포한다. `--remove-orphans`가 `prometheus` 컨테이너를 지운다. 데이터 볼륨은 남으므로 완전히 지우려면 서버에서 `docker volume rm naeil-dev-backend_prometheus_data`를 실행한다. S3의 `dev/backend/files.tgz`와 서버의 `/opt/naeil-dev/backend/config/`는 남아도 영향이 없다.

## 서버 자원 수집 (node_exporter)
(ROC-142) 두 서버의 CPU·메모리·스왑·디스크·네트워크를 Prometheus가 읽게 한다. 두 서버의 compose에 `node-exporter` 서비스를 더했다(`prom/node-exporter`를 정확한 버전으로 고정). 새 서버·IAM은 없고, 보안 그룹 규칙 하나만 늘었다.

| 항목 | 내용 |
|---|---|
| 자원 | 컨테이너 메모리 상한 48MB, 스왑 없음, Go 메모리 목표 38MiB. 평소 7~20MB를 쓴다. 최소 권한으로 띄운다(`cap_drop: ALL`, `no-new-privileges`, 읽기 전용 파일시스템) |
| 수집기 | `cpu`, `meminfo`, `filesystem`, `diskstats`, `netdev`, `loadavg`, `stat`, `time`, `uname`만 켠다. 나머지 수집기와 exporter 자신의 메트릭(`go_*`)은 끈다. 가상 인터페이스(`docker0`·`veth*`·`br-*`)와 tmpfs는 뺀다 |
| 시계열 | 서버당 수백 개(로컬 Docker Desktop VM, CPU 22개·파일시스템 54개에서 679개). `prometheus.yml`의 `node` job `sample_limit`은 2000이다 |
| 네트워크 방식 | 두 서버 모두 **호스트 네트워크**(`network_mode: host`)다. compose 네트워크(브리지)에 두면 컨테이너 안의 `eth0`만 보여 서버의 실제 네트워크 사용량이 틀리게 나오기 때문이다. 호스트의 `/`를 읽기 전용으로 마운트(`/:/host:ro,rslave`)하고 `pid: host`로 서버 기준 디스크 목록을 읽는다 |
| backend 서버에서 읽는 길 | 호스트 네트워크라 포트를 공개하는 것이 아니라 호스트의 모든 인터페이스에 9100이 열린다. backend 서버의 보안 그룹에는 9100 규칙이 없어 서버 밖에서는 닿지 않는다. compose 네트워크의 Prometheus는 `extra_hosts`의 `host.docker.internal:host-gateway`로 호스트의 9100을 읽는다 |
| AI 서버에서 읽는 길 | Prometheus가 `ai.naeil-dev.internal:9100`을 읽는다. AI 보안 그룹이 **backend 보안 그룹에서 오는 9100만** 연다(`terraform/dev/network.tf`의 `ai_node_exporter_from_backend`). 외부·다른 서버에는 열지 않는다(ADR-001) |
| 배포 | 각 서버의 `deploy.sh`가 서비스(backend 또는 ai)를 먼저 띄우고 확인을 마친 뒤 node-exporter를 띄운다. `127.0.0.1:9100/metrics`가 200이어야 한다 |

### 적용 순서
1. 보안 그룹 규칙을 만든다(사용자가 실행). plan은 규칙 1개 추가, 변경·삭제 0개다.
   ```bash
   cd terraform/dev
   terraform plan
   terraform apply
   ```
   apply 전에 배포가 먼저 돌면 `node`의 `ai` 대상이 timeout으로 `down`일 뿐 배포는 실패하지 않는다. apply 뒤 몇 분 안에 `up`이 된다.
2. infra 변경을 develop에 병합한 뒤 main으로 병합하고(자동 배포는 main 병합 때 돈다) `Deploy dev`를 `all`로 실행한다(AI → backend 순서로 배포된다).
3. `/targets`에서 `node`의 `backend`·`ai`가 `UP`인지 본다([Prometheus 보는 방법](#보는-방법)).

### 알아 둘 점
- AI 서버의 node-exporter가 뜨지 않으면 `deploy-ai`가 실패하고, `deploy-backend`는 건너뛴다(앞 작업이 실패하면 backend 배포를 시작하지 않는 기존 규칙). 이때는 Actions > **Deploy dev** > Run workflow에서 서비스를 `backend`로 골라 다시 실행하면 backend는 배포된다.
- 로컬 Docker Desktop(Windows·Mac)에서는 `rslave` 마운트가 거절되고(`path / is mounted on / but it is not a shared or slave mount`) `host-gateway`가 서버 VM이 아니라 내 PC를 가리킨다. 서버(Amazon Linux)에서는 이 구성이 맞다. 로컬에서 확인하려면 [Grafana 설정 바꾸는 법](#설정-바꾸는-법-1)의 방법으로 `rslave`를 뺀 복사본을 쓴다.
- node-exporter 이미지는 Docker Hub에서 받는다(Prometheus와 같은 익명 pull 한도).

### 되돌리기
infra 변경(ROC-142)을 되돌려 머지하고 두 서버를 배포한다. `--remove-orphans`가 `node-exporter` 컨테이너를 지운다. 보안 그룹 규칙은 `terraform apply`로 지워진다(남아 있어도 영향은 없다).

## Grafana
(ROC-142) backend 서버의 backend compose에 `grafana` 서비스를 더해 Prometheus 데이터를 대시보드로 본다. 같은 서버에 두므로 **추가 고정 비용은 없다**(새 EC2·보안 그룹·CloudFront·nginx 변경 없음). 접근은 Prometheus와 같이 SSM 포트 포워딩뿐이다(공통 ADR-031·046·054 유지). 메모리는 ADR-046이 "Grafana를 들이면 같은 서버에 둘 수 있는지 다시 본다"고 한 대로 [메모리 예산](#메모리-예산)에서 따졌다.

| 항목 | 내용 |
|---|---|
| 이미지 | Docker Hub 공식 `grafana/grafana-oss`를 정확한 버전으로 고정(`backend.compose.yaml`). 디스크에 약 1.5GB를 쓴다(루트 디스크 30GB 안) |
| 자원 | 메모리 상한 384MB, 스왑 없음(`memswap_limit`), Go 메모리 목표 320MiB(상한의 약 83%). 로컬 유휴 측정은 약 160MiB였으나 서버 실측(2026-11-12)에서 하루 사이 154MiB에서 274MiB로 늘어 이전 상한 320MB에 가까워져 384MB로 올렸다(ROC-144) |
| 화면 | 서버 안 `127.0.0.1:3000`에만 연다. 서버 밖으로 열지 않는다 |
| 로그인 | 사용자 `admin`, 비밀번호는 Secret `GRAFANA_ADMIN_PASSWORD`. 익명 접근·회원가입·조직 만들기는 꺼져 있다. 로그인에 5번 연속 실패하면 그 사용자는 몇 분 동안 잠긴다 |
| 외부 호출 | 없다. 사용 통계·업데이트 확인·뉴스·Gravatar·외부 스냅샷·플러그인 자동 설치를 모두 껐다 |
| 데이터소스 | `Prometheus`(`http://prometheus:9090`, uid `prometheus`)가 파일로 등록된다. 화면에서 고칠 수 없다 |
| 대시보드 | 폴더 **내일의 장**에 2개: `API·AI`(홈), `서버 자원`. JSON 파일이라 화면에서 고친 내용은 저장되지 않는다 |
| 알림 | 폴더 **내일의 장**의 알림 규칙 7개와 Slack 수신처. 설정은 `provisioning/alerting/`이고 화면에서 고칠 수 없다. [알림](#알림-grafana--slack) |
| 설정 파일 | `deploy/dev/grafana/` 아래(`provisioning/`, `dashboards/`). `deploy/dev/backend.files`에 적혀 있어 backend 배포 때 서버의 `/opt/naeil-dev/backend/config/grafana/`로 가고, Grafana는 그때마다 다시 만들어져 읽는다 |
| 데이터 | 이름 있는 볼륨 `naeil-dev-backend_grafana_data`(사용자·설정). 재배포·재시작·컨테이너 재생성에도 남는다. `docker compose down -v`는 지운다 |

### 처음 켜기 (순서)
1. **Secret을 먼저 등록한다**(사용자가 실행). 이 Secret이 없으면 backend 배포가 `Write .env` 단계에서 멈춘다. 값은 화면에 찍지 않는다.
   ```bash
   openssl rand -base64 24 | gh secret set GRAFANA_ADMIN_PASSWORD --env dev -R Rocket-Boyzz/infra
   ```
   값은 비밀번호 관리자에 따로 적어 둔다(Secret은 다시 읽을 수 없다).
2. [서버 자원 수집의 적용 순서](#적용-순서) 1번(`terraform apply`)을 한다.
3. infra 변경을 develop에 병합하고, Secret을 등록한 뒤 main으로 병합한다. Secret을 등록하기 전에 main에 병합하면 main push로 `Deploy dev`가 자동으로 돌고, `deploy-ai`는 성공하지만 `deploy-backend`가 `오류: 필수 키가 비어 있습니다: GRAFANA_ADMIN_PASSWORD`로 멈춘다(서버는 바뀌지 않는다). Secret을 등록한 뒤 다시 실행하면 된다.
4. 배포 로그에서 `== backend grafana`와 `Grafana /api/health → 200 확인`을 본다. `경고: Grafana 프로비저닝 오류 로그가 있습니다`가 나오면 아래 문제 해결을 본다.

### 보는 방법
Prometheus와 같다. SSM 포트 포워딩으로 내 PC의 `localhost:3000`을 서버의 `127.0.0.1:3000`에 연결한다([Session Manager 플러그인 설치와 인스턴스 ID는 Prometheus 보는 방법](#보는-방법)).

```bash
aws ssm start-session --target <BACKEND_INSTANCE_ID> --region ap-northeast-2 \
  --document-name AWS-StartPortForwardingSession \
  --parameters portNumber=3000,localPortNumber=3000
```

브라우저에서 `http://localhost:3000`을 열고 `admin`과 Secret의 비밀번호로 로그인한다. 처음 화면이 `API·AI` 대시보드이고, 왼쪽 메뉴의 Dashboards > **내일의 장** 폴더에 두 대시보드가 있다. 내 PC의 3000이 이미 쓰이면 `localPortNumber=13000`처럼 바꾸고 `http://localhost:13000`으로 연다. 다만 Grafana의 주소 설정(`GF_SERVER_ROOT_URL`)이 `http://localhost:3000/`이라 3000이 아닌 포트로 열면 화면 안의 일부 링크(공유·알림 링크 등)가 3000으로 가서 어긋날 수 있다. 가능하면 3000을 쓰고, 다른 프로그램이 3000을 쓰고 있으면 그것을 잠시 끈다. Prometheus(9090)와 함께 보려면 터미널을 하나 더 열어 `portNumber=9090,localPortNumber=9090` 포워딩을 따로 연다.

### 대시보드 구성
데이터가 없을 때(해당 이미지가 메트릭을 아직 내지 않거나 서버가 꺼졌을 때)는 패널이 `No data`·`요청 없음`으로 보이고 오류는 아니다. 쿼리는 모두 dev Prometheus에서 확인한 것을 쓴다. 시간 범위 기본값은 최근 3시간, 새로고침 30초다.

| 대시보드 | 구역 | 패널 |
|---|---|---|
| **API·AI** (`naeil-api-ai`) | 한눈에 보기 | 수집 대상 상태(UP/DOWN), backend 초당 요청·5xx 오류율·3초 안에 끝난 요청 비율·처리 중 요청, AI 초당 요청·5xx 오류율·401(최근 1시간)·실행 중 작업·작업 실패율, backend JVM 힙 |
| | backend API | API별 초당 요청, 상태 코드별 초당 요청, 오류율(4xx·5xx), 3초 안에 끝난 요청 비율, 처리 중 요청, API별 평균·최대 응답 시간, 오류가 난 API 표(최근 1시간) |
| | backend ↔ AI 접수 수 | backend가 받은 요청과 AI가 접수한 요청 비교(1차 분석·인사이트·소개글 초안, 최근 1시간) |
| | backend JVM·DB | JVM 힙 메모리, DB 커넥션 풀(HikariCP), backend CPU 사용률 |
| | AI 서버 | AI 요청(경로·상태별), 5xx 오류율, 요청 p95 응답 시간, 작업 결과(최근 1시간), 작업 실패율, 작업 p95 처리 시간, 실행 중 작업 |
| **서버 자원** (`naeil-server`) | 한눈에 보기 | CPU 사용률, 메모리 사용률, 디스크 사용률(`/`), 로드, 부팅 후 시간 |
| | CPU | 사용률, 사용 내역(user·system·iowait·steal), 로드 평균 |
| | 메모리 | 사용·가용, 사용률, 스왑 사용량 |
| | 디스크 | 사용률(`/`), 남은 용량, I/O 처리량, IOPS, 사용 시간 비율 |
| | 네트워크 | 수신·송신, 오류·버려진 패킷 |

- `서버 자원`은 위쪽 **서버** 선택(`backend`·`ai`, 여러 개 선택 가능)으로 서버를 고른다. 값은 `prometheus.yml`의 `node` job `instance` 라벨이다.
- 색 기준(오류율 1%·5%, 3초 안 비율 90%·99%, CPU 70%·90% 등)은 임의 값이다. 팀 목표가 정해지면 JSON의 `thresholds`를 고친다.
- p95 응답 시간은 AI 서버만 있다. backend는 p95를 내지 않고 평균·최대와 3초 안 비율을 쓴다(공통 ADR-056).
- 3초 안 비율은 backend 이미지가 SLO 구간(`le="3.0"`)을 내는 버전(ROC-105 이후)일 때만 나온다.

### 설정 바꾸는 법
1. `deploy/dev/grafana/` 아래 파일을 고친다. 대시보드는 `dashboards/*.json`이다. Grafana 화면에서 패널을 고친 뒤 대시보드 설정(톱니바퀴) > JSON Model 내용을 복사해 파일에 붙이는 방식이 쉽다. 데이터소스 uid는 `prometheus`로 둔다. 새 파일을 만들면 `deploy/dev/backend.files`에 한 줄을 더한다.
2. PR 전에 확인한다. JSON 문법은 `python3 -m json.tool deploy/dev/grafana/dashboards/api-ai.json > /dev/null`, 묶음 확인은 `scripts/pack-service-files.sh backend /tmp/backend.files.tgz`다.
3. (선택) 로컬 Docker에서 Grafana와 Prometheus만 잠깐 띄워 프로비저닝 오류와 쿼리 오류를 본다. 로컬에서는 `rslave`와 `host-gateway`가 안 맞으므로 복사본을 고쳐 쓴다.
   ```bash
   T=$(mktemp -d) && mkdir "$T/config"
   scripts/pack-service-files.sh backend "$T/files.tgz" && tar -xzf "$T/files.tgz" -C "$T/config"
   sed 's#:ro,rslave#:ro#' deploy/dev/backend.compose.yaml > "$T/compose.yaml"
   printf 'BACKEND_IMAGE=check\nORIGIN_VERIFY_SECRET=checkcheckcheckcheckcheckcheck00\nGRAFANA_ADMIN_PASSWORD=localtestpassword\n' > "$T/.env"
   (cd "$T" && docker compose -p grafana-check up -d --no-deps --wait grafana prometheus)
   # http://localhost:3000 (admin / localtestpassword). 끝나면 지운다.
   (cd "$T" && docker compose -p grafana-check down -v)
   ```
4. infra main에 병합되면(develop → main 병합 PR) `Deploy dev`가 자동으로 돌고(`deploy/dev/**` 변경) 다음 backend 배포 때 반영된다. 바로 반영하려면 Actions > **Deploy dev** > Run workflow > `backend`.
   - Grafana는 backend를 배포할 때마다 **항상 다시 만든다**(몇 초 동안 화면이 끊긴다. 사용자·설정은 볼륨에 남는다). 배포가 `config/`를 매번 새 폴더로 바꾸고 옛 폴더를 지우는데, Grafana는 폴더 전체를 마운트하므로 다시 만들지 않으면 실행 중인 컨테이너가 지워진 옛 폴더를 보게 되기 때문이다. Prometheus처럼 설정 해시를 비교하지 않는다.
   - 설정이 잘못되면 컨테이너가 건강해지지 않거나 `/api/health`가 200이 아니어서 배포가 실패한다(backend·edge와 원본 헤더 확인은 이미 끝난 뒤다). 대시보드 JSON 오류는 Grafana가 뜬 채로 그 대시보드만 빠질 수 있어, 배포 로그의 `경고: Grafana 프로비저닝 오류 로그가 있습니다` 줄을 본다.

### 비밀번호 바꾸기
`GRAFANA_ADMIN_PASSWORD`는 Grafana를 **처음 만들 때(볼륨이 비어 있을 때)만** 관리자 비밀번호가 된다. 나중에 Secret만 바꾸고 배포해도 기존 비밀번호는 그대로다(로컬에서 확인함). 바꾸려면 둘 중 하나를 한다.
- 비밀번호만 바꾸기: Secret을 새 값으로 등록하고(위 명령), SSM으로 서버에 접속해 같은 값을 적용한다. 값이 화면·기록에 남지 않게 입력받는다.
  ```bash
  read -rsp '새 비밀번호: ' NEW_PW; echo
  docker exec naeil-dev-backend-grafana-1 grafana cli admin reset-admin-password "$NEW_PW"; unset NEW_PW
  ```
  실행하는 동안 서버의 프로세스 목록에 값이 잠깐 보인다(서버는 SSM 접속자만 접근한다).
- 처음부터 다시: `docker compose -p naeil-dev-backend stop grafana && docker compose -p naeil-dev-backend rm -f grafana && docker volume rm naeil-dev-backend_grafana_data` 뒤 backend를 배포하면 Secret 값으로 새로 만든다(Grafana에서 직접 만든 설정은 사라진다. 대시보드는 파일이라 그대로다).

### 알아 둘 점
- 화면에서 비밀번호를 5번 연속 틀리면 그 사용자가 몇 분 동안 잠긴다(맞는 비밀번호도 막힌다).
- 서버가 꺼지면 Grafana도 꺼지고, 켜면 다시 뜬다(`restart: unless-stopped`). 데이터는 Prometheus가 가진다.
- 메모리가 상한(384MB)에 닿으면 스왑을 쓰지 않고 컨테이너가 OOM으로 멈추고 다시 뜬다. 그런 일이 보이면 상한을 올리기 전에 [메모리 예산](#메모리-예산)을 다시 본다.
- 이미지는 Docker Hub에서 받는다(Prometheus와 같은 익명 pull 한도).
- 알림(ROC-143)은 이 Grafana의 알림 기능으로 보낸다. 규칙·수신처·`SLACK_WEBHOOK_URL` Secret은 [알림](#알림-grafana--slack)에 있다. 그 Secret이 비면 Grafana가 기동하지 못한다.

### 문제가 생겼을 때
| 증상 | 원인 | 조치 |
|---|---|---|
| 배포가 `GRAFANA_ADMIN_PASSWORD` 필수 키·형식 오류로 멈춤 | Secret 미등록, 또는 12~128자·허용 문자(영문자·숫자·`+ / = . _ -`)가 아님 | 위 "처음 켜기" 1번대로 등록하고 다시 배포 |
| 배포가 `container naeil-dev-backend-grafana-1 is unhealthy`로 실패 | 대시보드·프로비저닝 파일 오류, 볼륨 권한·디스크 문제, 메모리 부족 | SSM 접속 후 `docker logs naeil-dev-backend-grafana-1`. 파일 오류면 로컬 확인 방법으로 고쳐 다시 배포 |
| 배포가 `Grafana /api/health가 HTTP ... 입니다`로 실패 | 컨테이너는 떴지만 아직 준비 전 | `docker compose -p naeil-dev-backend ps`, 다시 배포 |
| 로그인이 안 됨 | 비밀번호가 Secret과 다름(처음 만든 뒤 Secret만 바꾼 경우), 또는 5번 틀려 잠김 | 몇 분 기다린 뒤 다시 시도. 안 되면 위 "비밀번호 바꾸기" |
| 배포가 `container naeil-dev-backend-grafana-1 is unhealthy`로 실패하고 로그에 `Failed to provision alerting` | 알림 파일 오류(수신처 주소가 비었거나 규칙·템플릿 문법 오류) | 로그의 이유를 보고 [알림 문제 해결](#문제가-생겼을-때-3) |
| 대시보드가 안 보임 | 프로비저닝 오류 | `docker logs naeil-dev-backend-grafana-1 2>&1 \| grep -i provisioning` |
| 패널이 `No data` | 해당 대상이 `DOWN`(이미지가 메트릭 경로 이전 버전, 서버 꺼짐) | Prometheus `/targets`를 본다([Prometheus 문제 해결](#문제가-생겼을-때-1)) |
| `서버 자원`에서 `ai`만 비어 있음 | AI 보안 그룹의 9100 규칙이 없음, AI 서버의 node-exporter가 없음 | 위 "서버 자원 수집"의 적용 순서 |

### 되돌리기
infra 변경(ROC-142)을 되돌려 머지하고 backend를 배포한다. `--remove-orphans`가 `grafana`·`node-exporter` 컨테이너를 지운다. 데이터 볼륨은 남으므로 완전히 지우려면 서버에서 `docker volume rm naeil-dev-backend_grafana_data`를 실행한다. Secret `GRAFANA_ADMIN_PASSWORD`는 되돌린 뒤에는 쓰이지 않는다(필수 키 검사도 함께 되돌려진다).

## 알림 (Grafana → Slack)
(ROC-143, 공통 ADR 번호 미정) Grafana 자체 알림 기능(Grafana-managed alerting)이 Prometheus를 1분마다 조회해 기준을 넘으면 Slack으로 알린다. Alertmanager 컨테이너는 따로 없다. 새 서버·IAM·보안 그룹 변경은 없다(Slack 호출은 backend 서버의 아웃바운드 `0.0.0.0/0`을 쓴다).

| 항목 | 내용 |
|---|---|
| 수신처 | Slack 팀 워크스페이스 rocketboyzz의 채널 `C0CGGNLT8N7`. Incoming Webhook 주소로 보낸다(주소가 채널에 묶여 있다) |
| 비밀값 | GitHub `dev` Environment Secret `SLACK_WEBHOOK_URL` → `.env` → compose의 grafana 환경변수 → 수신처 파일의 `$SLACK_WEBHOOK_URL`. 코드·문서·로그에 값을 쓰지 않는다(ADR-018). Slack 전송이 실패하면 Grafana 로그에 주소 전체가 찍히므로 `docker logs` 출력을 공유하지 않는다 |
| 설정 파일 | `deploy/dev/grafana/provisioning/alerting/` 아래 4개: `contact-points.yaml`(수신처), `notification-policies.yaml`(묶기·간격), `templates.yaml`(메시지 모양), `rules.yaml`(규칙). `backend.files`에 적혀 있어 backend 배포 때 서버로 간다 |
| 화면 | Grafana(SSM 포트 포워딩, [보는 방법](#보는-방법-1)) 왼쪽 메뉴 Alerting > Alert rules. 파일로 올린 규칙·수신처·정책은 읽기 전용이라 화면에서 고치거나 지울 수 없다(API로 시도해도 거절됨). 지금 알림 상태와 다음 평가 시각은 화면에서 볼 수 있다 |
| 보내는 간격 | 처음 알림은 30초 모았다가 보낸다(`group_wait`). 같은 묶음에 알림이 더해지거나 해결되면 5분 뒤(`group_interval`), 계속 발생 중이면 4시간마다 다시(`repeat_interval`) 알린다. 같은 알림 이름·같은 대상(`instance`)은 한 메시지로 묶는다. 해결되면 해결 메시지도 간다 |

### 규칙
모든 규칙은 폴더 **내일의 장**, 평가 주기 1분이다. 쿼리는 대시보드와 같은 필터·표현이고, 비율은 분자 `or vector(0)`·분모 `> 0`(ROC-142 #32)을 따른다. **지속**은 조건이 이 시간 계속 참이어야 알림이 나간다(그 전에는 Pending). "데이터 없음"은 쿼리 결과가 비었을 때, "평가 오류"는 Prometheus를 못 읽는 등 평가가 실패했을 때의 처리다.

| 규칙(그룹) | 조건 | 지속 | severity | 데이터 없음 | 평가 오류 |
|---|---|---|---|---|---|
| **서비스 다운**(서비스 다운) | `up{job=~"backend\|ai\|prometheus\|node"}`가 0인 대상마다(job·instance). 앱(backend·ai), 서버 자원 수집기(node, instance backend·ai), Prometheus | 2분 | critical | NoData 알림(`up`이 아예 안 읽힘) | Error 알림 |
| **AI 작업 실패율 높음**(AI 작업) | 최근 1시간 끝난 작업(COMPLETED\|FAILED) 중 FAILED 비율 20% 초과. 끝난 작업이 3건 이상일 때만 | 5분 | warning | OK(작업이 없거나 3건 미만이면 알림 없음) | Error 알림 |
| **AI 서버 401 (서비스 토큰 불일치)**(AI 작업) | AI 서버(`/ai/*`)가 최근 5분에 401을 1건 이상 돌려줌(backend와 AI의 `AI_SERVICE_TOKEN` 불일치) | 1분 | critical | OK | Error 알림 |
| **서버 CPU 사용률 높음**(서버 자원) | 서버(backend·ai)별 CPU 사용률 90% 초과 | 10분 | warning | OK | Error 알림 |
| **서버 사용 가능 메모리 부족**(서버 자원) | 서버별 `MemAvailable` 300MiB 미만(ADR-065 기준) | 5분 | critical | OK | Error 알림 |
| **서버 디스크 사용률 높음**(서버 자원) | 서버별 루트(`/`) 디스크 사용률 85% 초과 | 5분 | warning | OK | Error 알림 |
| **서버 스왑 사용량 높음**(서버 자원) | 서버별 스왑 사용량 200MiB 초과. 두 서버 모두 스왑 2GB가 있다(user_data.sh). 스왑을 쓰지 않게 막은 컨테이너(backend·prometheus·grafana)는 상한에 닿으면 스왑 대신 OOM으로 재시작한다 | 10분 | warning | OK | Error 알림 |

- **데이터 없음 OK의 이유:** 서버 자원 규칙은 node-exporter가 내려가 값이 사라지면 결과가 비는데, 그 경우는 `서비스 다운`(job node)이 알린다. AI 작업 규칙은 작업이 한 번도 없으면 `ai_jobs_total` 시계열이 아예 없어 정상이다. 작업이 없을 때 알림이 가면 안 되므로 OK로 둔다.
- **평가 오류 Error의 이유:** Prometheus가 죽거나 쿼리가 틀려 평가를 못 하면 조용히 넘기지 않고 `DatasourceError` 알림을 보낸다(메시지에는 어느 규칙인지가 나온다). 서버가 통째로 죽은 경우는 아래 한계다.
- 임계값은 임의로 잡은 값이다. 운영하면서 `rules.yaml`의 숫자(`params`, `for`)를 조정한다.
- severity(critical·warning)는 라벨로만 붙는다. 지금은 수신처가 하나라 메시지에서 구분하지 않는다.

메시지는 한국어 짧은 요약이다. 예시(서버 자원 규칙):
```
[발생] 서버 사용 가능 메모리 부족
발생 [backend] 서버 사용 가능 메모리가 부족함
  backend 서버의 사용 가능 메모리가 250MiB로 5분 넘게 300MiB 아래입니다. ...
  시작: 11-11 13:47 KST
```
무엇이(규칙)·어느 서버(`[instance]`)·현재 값·발생/해결 시각(KST)이 들어간다. 개인 데이터·비밀값은 없다. 메시지 제목의 Grafana 링크는 서버 안(`localhost:3000`)에만 열려 있어 SSM 포트 포워딩을 켠 PC에서만 열린다.

### 처음 켜기 (순서)
1. **Slack Incoming Webhook을 발급한다**(사용자가 한다). 팀 Slack 워크스페이스 rocketboyzz에서 앱(Incoming Webhooks)으로 Webhook을 만들고 알림을 받을 채널(`C0CGGNLT8N7`)을 고른 뒤 `https://hooks.slack.com/services/...` 주소를 복사한다. 이 주소를 가진 사람은 누구나 그 채널에 글을 쓸 수 있으므로 채팅·문서·PR에 붙이지 않는다.
2. **Secret을 등록한다**(사용자가 실행). 값은 프롬프트에 붙여 넣는다(명령줄·기록에 남지 않는다).
   ```bash
   gh secret set SLACK_WEBHOOK_URL --env dev -R Rocket-Boyzz/infra
   ```
   주소 형식이 `https://hooks.slack.com/services/` + 영문자·숫자·`/ _ -`가 아니면 배포가 `Write .env` 단계에서 거절한다.
3. infra 변경을 develop에 병합하고, Secret을 등록한 뒤 main으로 병합한다. **Secret을 등록하기 전에 main에 병합하면** main push로 `Deploy dev`가 돌고 `deploy-backend`가 `오류: 필수 키가 비어 있습니다: SLACK_WEBHOOK_URL`로 멈춘다(서버는 바뀌지 않는다). Secret을 등록한 뒤 다시 실행하면 된다.
4. 배포 로그의 `Grafana /api/health → 200 확인`을 본 뒤, 아래 테스트를 한다.

### 테스트
- **Slack 연결만 확인(장애 없이):** Grafana 화면 Alerting > Contact points에서 `naeil-slack`의 **Test**로 테스트 알림을 보낸다(Test가 보이지 않으면 아래 실제 경로 확인을 쓴다). 팀 채널에 가므로 미리 알리고 한다.
- **실제 경로 확인(dev 한정):** AI 서버를 잠깐 멈춘다. 약 2분(+30초 모음) 뒤 `서비스 다운`(job ai) 알림이 오고, 다시 켜면 해결 메시지가 온다. 멈추는 동안 dev AI 호출은 실패한다.
  ```bash
  # SSM으로 AI 서버에 접속해서
  docker compose -p naeil-dev-ai stop ai
  docker compose -p naeil-dev-ai start ai
  ```
- **규칙 상태 확인:** Alerting > Alert rules에서 규칙 7개가 모두 보이고 정상 상태(Normal)인지 본다. 파일의 규칙이 안 보이면 [문제 해결](#문제가-생겼을-때-3)을 본다.

### 설정 바꾸는 법
1. `deploy/dev/grafana/provisioning/alerting/` 아래 파일을 고친다. 임계값·지속 시간은 `rules.yaml`, 보내는 간격은 `notification-policies.yaml`, 메시지는 `templates.yaml`이다. 새 파일을 만들면 `deploy/dev/backend.files`에 한 줄을 더한다.
2. `rules.yaml`의 Go 템플릿(`{{ $labels.instance }}` 등)은 `$`를 그대로 쓴다(규칙 파일은 환경변수로 치환되지 않는다). 수신처 파일(`contact-points.yaml`)의 `$SLACK_WEBHOOK_URL`은 환경변수로 치환된다. 템플릿 파일에는 `$`를 쓰지 않는다.
3. PR 전에 확인한다. `rules.yaml`은 Grafana 형식이라 `promtool check rules`가 직접 읽지 못한다. PromQL은 쿼리만 꺼내 임시 Prometheus 규칙 파일로 `promtool check rules`를 돌리거나, 로컬 Grafana에 올려 규칙 상태(`health`)가 `ok`인지 본다. 로컬 Grafana 프로비저닝은 [Grafana 설정 바꾸는 법](#설정-바꾸는-법-1)의 방법으로 확인하되, 더미 주소로 Slack 호출이 일어나지 않게 compose 복사본의 grafana에 `extra_hosts: ["hooks.slack.com:127.0.0.1"]`을 더하고 `.env`의 `SLACK_WEBHOOK_URL`에 더미(`https://hooks.slack.com/services/TDUMMY/BDUMMY/dummy`)를 넣는다. Prometheus는 띄우지 않는다.
4. 병합되면 `Deploy dev`가 다음 backend 배포 때 반영한다(Grafana는 매번 다시 만들어진다. 알림 상태·silence는 볼륨에 남는다).
- **규칙·수신처를 지울 때:** 파일에서 항목만 지워서는 Grafana 볼륨에서 지워지지 않는다(로컬에서 확인함). 같은 파일에 `deleteRules: [{orgId: 1, uid: <규칙 uid>}]`(수신처는 `deleteContactPoints`)를 적고 한 번 배포한 뒤 그 줄과 항목을 지운다.
- **Webhook 주소 바꾸기·폐기:** Slack에서 새 Webhook을 발급하고 Secret을 같은 이름으로 다시 등록한 뒤 backend를 배포한다(Grafana가 다시 만들어지며 새 값을 읽는다). 주소가 새어 나갔다면 Slack에서 옛 Webhook을 먼저 폐기한다.
- **임시로 조용히 하기:** 서버를 일부러 꺼 두거나 점검할 때는 Grafana 화면 Alerting > Silences에서 시간을 정해 알림을 끈다(볼륨에 저장되고 만료되면 다시 알린다).

### 한계
- **backend 서버가 죽으면 알림이 없다.** Prometheus·Grafana가 같은 서버에서 돌아서, 서버가 통째로 꺼지거나 EC2가 죽으면 알림을 보낼 쪽도 함께 죽는다. 서버를 일부러 꺼 둔 동안(비용 절감을 위해 EC2를 중지)에도 마찬가지다. 서버 밖에서 지켜 보려면 별도 구성(AWS CloudWatch 알람 등)이 필요하고 이번 범위가 아니다.
- **AI 서버만 꺼 두면 `서비스 다운` 알림이 간다**(job ai와 node, 2분 뒤). 일부러 껐다면 위 silence를 쓴다. AI 서버 배포에서 이미지를 받느라 AI가 2분 넘게 내려가 있어도 알림이 올 수 있다.
- API 5xx·3초 지연 규칙은 이번에 만들지 않았다. 대시보드로만 본다.
- 서버에 떠 있는 backend·ai 이미지가 메트릭 경로가 생기기 전 버전(backend ROC-105, ai ROC-81 이전)이면 수집이 404로 DOWN이 되어 `서비스 다운` 알림이 간다. develop → main 전환 뒤의 main 이미지는 둘 다 메트릭 경로가 있다([전환 순서](#develop--main-전환-순서-roc-145)).
- AI 서버 401은 시계열이 새로 생긴 뒤 **첫 한 건**을 놓친다(Prometheus `increase`의 성질). 토큰이 틀리면 요청마다 401이라 곧 이어서 잡힌다.
- 알림 상태는 Grafana 볼륨에 있다. 볼륨을 지우면(`docker compose down -v`, 처음부터 다시) 진행 중이던 알림 상태가 초기화된다.
- Slack 전송이 실패하면(주소 폐기·Slack 장애) Grafana가 재시도하지만 결국 메시지가 가지 않을 수 있다. 그 사실은 Grafana 화면(Alerting > Contact points)과 Grafana 로그에만 남는다. 이때 Grafana 로그에는 Webhook 주소 전체가 찍히므로 로그를 붙여 넣거나 공유하지 않는다(노출됐다면 Slack에서 주소를 폐기하고 다시 발급한다).
- 알림 기능을 켠 Grafana의 메모리는 서버 실측(2026-11-12)에서 하루 사이 154MiB에서 274MiB로 늘었다. 상한은 320MB에서 384MB로 올렸고(ROC-144), 계속 늘어나는지 `docker stats`로 본다([메모리 예산](#메모리-예산)).
- t3.small은 CPU 크레딧이 떨어지면 CPU가 눌려 CPU 알림이 길게 이어질 수 있다.

### 문제가 생겼을 때
| 증상 | 원인 | 조치 |
|---|---|---|
| 배포가 `필수 키가 비어 있습니다: SLACK_WEBHOOK_URL` 또는 `Slack Incoming Webhook 주소여야 합니다`로 멈춤 | Secret 미등록, 또는 주소 형식이 아님 | 위 "처음 켜기" 2번 |
| Grafana가 기동하지 못하고 로그에 `Failed to provision alerting` | 알림 파일 오류. 수신처 주소가 비면 `recipient must be specified`가 나온다. 규칙·템플릿 문법 오류도 같은 오류로 멈춘다 | `docker logs naeil-dev-backend-grafana-1 2>&1 \| grep -i provision`의 이유를 보고 파일을 고쳐 다시 배포 |
| 규칙은 보이는데 Slack에 안 옴 | Webhook 폐기·오타, 채널 변경, Slack 장애 | Contact points에서 `naeil-slack` Test. 안 되면 Webhook을 새로 발급해 Secret을 다시 등록 |
| 규칙 상태가 `Error`이고 `DatasourceError` 알림이 옴 | Prometheus가 꺼졌거나 쿼리가 틀림 | `docker compose -p naeil-dev-backend ps`로 prometheus 확인, Alert rules의 규칙 상세에서 오류 메시지 확인 |
| 규칙이 `Pending`에서 안 넘어감 | 조건은 맞지만 지속 시간(`for`)이 안 지남 | 정상. 지속 시간을 기다린다 |
| 서비스 다운인데 알림이 없음 | 서버 자체가 죽음(위 한계), 또는 2분이 안 지남 | 서버 상태는 EC2 콘솔·SSM으로 본다 |

### 되돌리기
infra 변경(ROC-143)을 되돌려 머지하고 backend를 배포한다. 파일로 올린 규칙·수신처·정책·템플릿은 파일에서 지워도 Grafana 볼륨에 남으므로, 깨끗이 없애려면 `deleteRules`·`deleteContactPoints`로 지운 뒤 되돌리거나 Grafana 볼륨을 지운다(`docker volume rm naeil-dev-backend_grafana_data`, 위 [비밀번호 바꾸기](#비밀번호-바꾸기)의 "처음부터 다시"). Secret `SLACK_WEBHOOK_URL`은 되돌린 뒤에는 쓰이지 않는다(필수 키 검사도 함께 되돌려진다). 불필요해진 Webhook은 Slack에서 폐기한다.

## 메모리 예산
backend 서버(t3.small, 메모리 1,909MB, 스왑 2GB)에서 컨테이너별 상한과 실사용이다. 상한은 2026-11-12 서버 실측(7일)으로 정했다(ROC-144). 이전에는 backend에 상한이 없어 JVM 힙 최대가 서버 전체의 75%(1,434MB)였고, 부하 뒤 프로세스가 832MB까지 커져 서버 사용 가능 메모리가 330MB(알림 기준 300MB 근처)로 떨어졌다.

| 구성 | 메모리 상한 | 실측(2026-11-12, 7일 최대) |
|---|---|---|
| backend | 960MB(스왑 없음). JVM `MaxRAMPercentage=60`으로 힙 최대 약 576MB | 힙 사용 464MB(커밋 537MB), 비힙 186MB, 스레드 82개, 부하 뒤 프로세스 832MB(이전 설정) |
| grafana | 384MB(스왑 없음) | 하루 사이 154MB에서 274MB로 증가 |
| prometheus | 256MB(스왑 없음) | 116MB |
| node-exporter | 48MB(스왑 없음) | 11MB |
| edge(nginx) | 32MB | 4MB |
| OS·Docker·SSM 에이전트 등 | - | 약 250MB |
| **합계** | 상한 합 1,680MB + OS 약 250MB | 평소 사용 가능 메모리 400~700MB 예상(알림 기준 300MB) |

- backend 상한 960MB의 산정: 힙 최대 약 576MB(상한의 60%, 실측 최대 464MB보다 큼) + 힙 밖. 힙 밖은 비힙 최대 186MB에 스레드 스택(스레드 82개)·GC 자료구조·direct buffer·malloc이 더해진다. 이전 프로세스 최대 832MB에서 힙이 최대 576MB까지 차면 약 870MB라 960MB와의 여유는 약 90MB(10%)로 넉넉하지 않다.
- JVM 옵션은 `docker/backend.Dockerfile`의 `-XX:MaxRAMPercentage=60 -XX:+UseG1GC -XX:+ExitOnOutOfMemoryError`다. `UseG1GC`는 명시한 것이다. 메모리가 약 1,792MB 미만이면 JVM이 G1 대신 SerialGC를 고르는데, 지금까지 G1이었으므로 부하 시 일시정지 특성을 바꾸지 않으려는 것이다. 힙이 모자라면 프로세스가 끝나고 `restart: unless-stopped`가 컨테이너를 다시 띄운다. 다시 뜨는 동안 1~2분 502가 난다.
- 모든 컨테이너가 동시에 상한까지 쓰면 1,680MB에 OS 250MB를 더해 서버 메모리(1,909MB)를 조금 넘는다. 상한은 폭주를 막는 안전선이고 평소 사용량은 훨씬 낮다. 모니터링 컨테이너와 backend는 스왑을 쓰지 않게 해(`memswap_limit`) 스왑으로 서버 전체가 느려지는 일을 막았다.
- 판단 기준(권장): 새 상한 배포 뒤 며칠 `free -m`의 `available`이 300MB 아래로 반복해서 내려가거나 컨테이너 OOM 재시작이 보이면, 상한을 올리기 전에 Grafana를 AI 서버로 옮기거나 인스턴스 크기를 키우는 것을 사용자가 결정한다(고정 비용이 늘면 먼저 확인한다).
- AI 서버(t3.small)는 ai 컨테이너 상한 1GB(실측 RSS 7일 최대 229MB)와 node-exporter 48MB다. ai는 `memswap_limit`을 두지 않아 상한에 닿으면 최대 1GB까지 스왑을 쓴다(생략하면 스왑은 `mem_limit`만큼이다). AI 작업이 프로세스 메모리에만 있어(ai 레포 `app/jobs.py` 주석) OOM으로 재시작하면 진행 중인 작업이 사라지기 때문이다.

## 배포하기
바뀐 서비스만 새로 빌드·배포하고, 나머지 서비스는 떠 있는 그대로 둔다. Smoke Test는 매번 전체 경로를 확인한다.

| 실행 이벤트 | 배포하는 서비스 |
|---|---|
| **앱 레포 main push** (아래 워크플로를 각 앱 레포에 넣은 뒤) | push된 레포의 서비스. ref는 push된 `main` 커밋 |
| **수동:** Actions > **Deploy dev** > Run workflow | 고른 서비스(`all`·`backend`·`ai`·`frontend`). ref는 입력값(기본 `main`). 다른 브랜치·태그·커밋도 입력해서 고를 수 있다 |
| **infra main push:** `docker/`, `deploy/dev/`, `env/dev.*.env.example`, 배포 스크립트, 워크플로가 바뀔 때 | 전부(앱 코드는 각 앱 레포 `main`) |

- 기능 브랜치를 `develop`에 병합하는 것만으로는 배포되지 않는다. `develop`을 `main`으로 병합할 때 배포된다([브랜치와 배포](#브랜치와-배포)).
- dispatch의 `client_payload`에 `backend_ref`·`ai_ref`·`frontend_ref`가 하나도 없으면 3개 서비스를 모두 `main`(기본값)으로 배포한다. 일부만 배포하려면 그 서비스의 ref만 넣는다.
- 처음 배포는 수동 실행 `all`로 한다. 서비스 하나만 배포해도 Smoke Test가 나머지 서비스까지 확인하기 때문이다.
- 같은 서비스의 배포는 들어온 순서대로 하나씩 한다. 배포 중에 같은 레포에 push가 여러 번 들어오면 마지막 커밋만 배포한다. 다른 서비스의 배포는 서로 막지 않는다.
- 배포 중에는 그 서버의 컨테이너를 바꾸는 동안(backend는 최대 1~2분) 요청이 실패할 수 있다.
- 배포에 실패하면 이전 컨테이너가 이미 내려가 있을 수 있다. 수동 실행에서 서비스와 이전 커밋을 지정해 다시 배포한다.

직접 dispatch를 보내려면(ref가 있는 서비스만 배포한다):

```bash
gh api repos/Rocket-Boyzz/infra/dispatches -f event_type=deploy-dev -f "client_payload[backend_ref]=main"
```

### 브랜치와 배포
배포 기준은 각 레포의 `main`이다(팀 Git 규칙: `main`이 배포 기준, `develop`이 개발 통합).

```
기능 브랜치(type/ROC-키) ─ PR ─> develop   (배포되지 않음)
develop ─ 병합 PR ─> main                  (앱 레포는 request-dev-deploy가 dispatch를 보내 배포, infra는 main push 트리거로 배포)
```

- **infra 기본 브랜치는 `main`이다.** `repository_dispatch`는 항상 기본 브랜치의 워크플로·스크립트·compose로 돈다. 수동 실행(`workflow_dispatch`)도 **Use workflow from**을 바꾸지 않으면 기본 브랜치로 돈다. 기본 브랜치가 아직 `develop`이면 dispatch가 `develop`의 워크플로로 돌고, 그 워크플로의 `plan-deploy.sh`·compose도 `develop` 것이다. 기본 브랜치는 사용자가 GitHub 저장소 설정(Settings > General > Default branch)에서 바꾼다.
- **새 작업 PR의 base는 `develop`으로 지정한다.** 기본 브랜치가 `main`이면 PR 기본 base도 `main`이 되므로 `gh pr create --base develop`을 쓴다(웹에서는 base 드롭다운에서 고른다).
- **핫픽스는 `main`에 직접 올릴지, `develop`을 거칠지 팀이 정하지 않았다(미정).** 정해지기 전에는 임의로 `main`에 직접 push하지 않는다.
- 수동 실행의 ref 기본값은 `main`이다. 병합 전의 `develop`이나 기능 브랜치를 배포해 보려면 ref에 그 이름을 입력한다.

### develop → main 전환 순서 (ROC-145)
배포 기준을 `develop`에서 `main`으로 바꿀 때의 순서다. 순서가 어긋나면 `main`에 아직 없는 코드를 배포하거나, 옛 `develop` 워크플로가 도는 동안 배포가 섞인다.

이 변경(ROC-145 PR)은 **전환 당일에** infra `develop`에 병합하고 곧바로 전환을 진행한다. 전환 전에 미리 `develop`에 넣지 않는다. 병합하면 수동 실행의 ref 기본값이 `main`으로 바뀌고 infra `develop` push로는 배포되지 않으므로, 전환이 끝나기 전에 이 상태로 오래 두지 않는다.

1. `DEV_DEPLOY_ENABLED`를 끈다(Variables에서 `'true'`가 아닌 값으로). 사용자가 한다.
2. 이 PR(ROC-145)을 infra `develop`에 병합한다. 1번 뒤에 한다. 병합은 infra 담당자가 한다.
3. 앱 레포 3곳(backend·ai·frontend)의 `request-dev-deploy.yml`(ROC-267·268·269로 이미 `develop`에 있고 `branches: [develop]`이다) 트리거를 `branches: [main]`으로 바꾸는 PR을 `develop`에 병합한다. 앱 레포 담당자가 한다.
4. 5개 레포(backend·ai·frontend·infra·qa)에서 `develop` → `main` 병합 PR을 올리고 병합한다. 병합은 레포 담당자가 한다. 앱 레포 `main`에 병합되면 3번에서 바꾼 트리거가 dispatch를 보내고 infra `main` push 트리거도 돌지만, 1번에서 껐으므로 배포는 건너뛴다.
5. 병합이 끝났는지 확인한다. 각 레포의 `main`이 `develop`의 최신 커밋을 모두 포함해야 하므로 아래 값이 **0**이어야 한다(`develop`이 `main`보다 앞선 커밋 수).
   ```bash
   for repo in backend ai frontend infra; do
     echo "$repo: $(gh api repos/Rocket-Boyzz/$repo/compare/main...develop --jq .ahead_by)"
   done
   ```
6. infra 기본 브랜치를 `main`으로 바꾼다. 사용자가 한다.
7. 스위치를 켜기 전에 **필요한 Secret 등록과 `terraform apply`가 끝났는지** 확인한다. 2026-11-12 기준으로 ROC-141·142의 apply와 `GRAFANA_ADMIN_PASSWORD`·`SLACK_WEBHOOK_URL`·`AI_SERVICE_TOKEN` Secret 등록은 끝났다. 이후 새 키나 리소스가 생겼으면 그것도 확인한다. 또 GitHub `dev` Environment에 배포 브랜치 제한이 생겼다면 `main`을 허용해야 한다(2026-11-12 기준 제한 없음).
8. `DEV_DEPLOY_ENABLED`를 켠다. 사용자가 한다.
9. Actions > **Deploy dev** > Run workflow로 `all`을 ref 기본값(`main`) 그대로 실행하고, 로그의 `배포: backend (main)` 같은 줄과 Smoke Test 통과를 확인한다.

> **주의:** 2번(이 PR이 `develop`에 들어간 뒤)부터 9번 전까지는 수동 실행의 ref 기본값 `main`에 아직 `develop`의 코드가 없을 수 있다. 이 구간에 수동 실행하려면 ref를 `develop`으로 직접 입력한다.

후속(이 PR 밖): `Rocket-Boyzz/qa`의 `Test dev` 워크플로 ref 기본값(`develop`)과 qa 레포 Environment(`develop`만 배포 허용)는 qa 담당이 `main` 기준으로 바꿔야 한다.

### 되돌리기
전환 뒤 문제가 생겨 `develop` 기준으로 돌아갈 때의 순서다. 순서를 지킨다.

1. `DEV_DEPLOY_ENABLED`를 끈다.
2. infra 기본 브랜치를 `develop`으로 되돌린다. dispatch가 `develop`의 워크플로로 돌게 하기 위해서다.
3. ROC-145 변경을 되돌리는(revert) PR을 infra `develop`에 병합한다. 그래야 `develop` push 트리거(`branches: [develop]`)와 ref 기본값 `develop`이 돌아온다. 이 PR이 병합 커밋이면 `git revert -m 1 <병합 커밋>`으로 만든다.
4. 앱 레포 3곳의 `request-dev-deploy.yml` 트리거를 `branches: [develop]`으로 되돌리는 PR을 각 앱 레포 `develop`에 병합한다.
5. `DEV_DEPLOY_ENABLED`를 켜고, 수동 실행으로 확인한다.

### 앱 레포 main push 때 자동 배포 연결
각 앱 레포(backend·ai·frontend)에 아래 파일을 넣는다. 앱 레포 작업이라 각 레포 담당자가 넣는다.

1. infra 저장소에 dispatch를 보낼 토큰을 만든다.
   - fine-grained 토큰, Repository access는 `Rocket-Boyzz/infra`만, 권한은 **Contents: Read and write**(dispatch에 필요한 권한).
   - 이 권한으로는 infra에 push도 할 수 있으므로 다른 곳에 쓰지 않는다. 토큰에는 만료일이 있고 만든 사람 계정에 묶이므로, 장기적으로는 GitHub App 토큰으로 바꾼다.
2. 각 앱 레포 **Settings > Secrets and variables > Actions** 에 `INFRA_DISPATCH_TOKEN`으로 넣는다.
3. 각 앱 레포에 `.github/workflows/request-dev-deploy.yml`을 추가한다. 아래는 backend용이고, ai·frontend는 `backend_ref`만 `ai_ref`·`frontend_ref`로 바꾼다.

```yaml
name: Request dev deploy

# main에 push되면(develop → main 병합 포함) infra 저장소의 Deploy dev 워크플로에 이 레포의 배포를 요청한다(push된 main 커밋을 배포).
# 실제 빌드·배포·확인은 infra에서 한다: https://github.com/Rocket-Boyzz/infra/actions/workflows/deploy-dev.yml
on:
  push:
    branches: [main]
    paths-ignore:
      - docs/**
      - '**/*.md'

permissions: {}

jobs:
  dispatch:
    if: github.repository_owner == 'Rocket-Boyzz'
    runs-on: ubuntu-latest
    timeout-minutes: 5
    steps:
      - name: Request dev deploy
        env:
          GH_TOKEN: ${{ secrets.INFRA_DISPATCH_TOKEN }}
          SHA: ${{ github.sha }}
        run: |
          gh api repos/Rocket-Boyzz/infra/dispatches \
            -f event_type=deploy-dev \
            -f "client_payload[backend_ref]=$SHA"
```

배포 결과는 앱 레포가 아니라 infra 저장소의 Actions > **Deploy dev** 에서 본다.

## 배포 결과 확인 (요청 왕복)
워크플로가 자동으로 확인한다.

| 확인 | 위치 |
|---|---|
| AI 컨테이너 헬스체크 통과 | `deploy-ai` 작업 로그 (`docker compose up --wait`) |
| backend·edge(nginx) 컨테이너 헬스체크 통과 | `deploy-backend` 작업 로그 |
| backend 서버 8080이 헤더 없는 요청에 403 | `deploy-backend` 작업 로그 (`deploy/dev/deploy.sh`). backend를 배포할 때만 확인한다 |
| backend 컨테이너 → AI 서버(`ai.naeil-dev.internal:8000/health`) | `deploy-backend` 작업 로그 (`deploy/dev/deploy.sh`). backend를 배포할 때만 확인한다 |
| node-exporter `/metrics` 200 | `deploy-ai`·`deploy-backend` 작업 로그 (`deploy/dev/deploy.sh`). 서버마다 그 서버를 배포할 때 확인한다 |
| Prometheus 컨테이너 건강, `/-/ready` 200, 수집 대상 상태(로그만, DOWN이어도 실패 아님) | `deploy-backend` 작업 로그 (`deploy/dev/deploy.sh`). backend를 배포할 때만 확인한다 |
| Grafana 컨테이너 건강, `/api/health` 200(대시보드 내용은 확인하지 않음, 프로비저닝 오류 로그는 경고로만 알림) | `deploy-backend` 작업 로그 (`deploy/dev/deploy.sh`). backend를 배포할 때만 확인한다 |
| 알림 파일(수신처·정책·템플릿·규칙) 오류 | 파일이 틀리면 Grafana가 기동하지 못해 위 Grafana 컨테이너 건강 확인이 실패한다. 규칙이 실제로 도는지·Slack으로 가는지는 배포 로그에 없다. [알림 테스트](#테스트) |
| 브라우저 경로: CloudFront → 프론트 `/`, SPA 경로, backend `/actuator/health` | `smoke-test` 작업 (`scripts/smoke-dev.sh`) |

서버에 직접 들어가야 하면 SSM Session Manager를 쓴다(`aws ssm start-session --target <BACKEND_INSTANCE_ID 또는 AI_INSTANCE_ID>`). 서비스 파일은 `/opt/naeil-dev/<서버>`에 있다.

## 아직 하지 않은 것
- **알림 범위:** 서비스 다운·AI 작업 실패·서버 자원만 알린다(ROC-143). API 5xx·3초 지연 규칙은 만들지 않았다. backend 서버 자체가 죽으면(같은 서버의 Prometheus·Grafana도 죽음) 알림이 가지 않는다([한계](#한계)).
- **메모리 상한 재측정:** 2026-11-12 실측으로 backend 960MB·grafana 384MB·ai 1GB 상한을 정했다(ROC-144). 새 상한을 배포한 뒤 며칠 `docker stats`·`free -m`으로 다시 측정해, 사용 가능 메모리와 OOM 재시작이 기대한 범위인지 확인하고 필요하면 조정한다([메모리 예산](#메모리-예산)).
- **앱 레포 자동 배포 연결:** 위 `request-dev-deploy.yml`은 앱 레포 3곳의 `develop`에 이미 들어 있다(ROC-267·268·269, `branches: [develop]`). 전환 때 `branches: [main]`으로 바꾼다([전환 순서](#develop--main-전환-순서-roc-145)).
- **develop → main 전환(ROC-145):** 위 [전환 순서](#develop--main-전환-순서-roc-145)를 아직 하지 않았다. 이 변경은 전환 당일에 `develop`에 병합한다. 전환 전에는 infra 기본 브랜치가 `develop`이라 dispatch가 `develop` 워크플로로 돈다. 핫픽스 절차는 팀이 정하지 않았다.
- **AI만 배포할 때 backend → AI 확인:** backend 배포 때만 확인한다. AI만 배포하면 AI 컨테이너 헬스체크만 본다.
- **CloudFront → backend 구간 HTTPS:** 브라우저 → CloudFront는 HTTPS(`naeil-market.kro.kr` 인증서, [3. 도메인 연결](#3-도메인-연결-내도메인한국))지만, CloudFront → backend EC2 구간은 HTTP다. 보안 그룹은 CloudFront 접두사 목록(다른 사람의 CloudFront 포함)만 허용하고, 우리 CloudFront에서 온 요청인지는 nginx가 비밀 헤더로 확인한다([CloudFront 원본 확인](#cloudfront-원본-확인-x-origin-verify)). 헤더도 이 구간에서는 암호화되지 않는다.
- **CloudFront를 거쳐 오는 남용 제한:** 요청 수 제한은 정하지 않았다(ADR-054 범위 밖).
- **AI 서버 프라이빗 서브넷:** NAT Gateway나 VPC 엔드포인트가 없어 AI EC2도 퍼블릭 서브넷에 두고(이미지 pull용 외부 연결), 들어오는 요청은 보안 그룹으로 backend 서버만 허용한다.
- **backend가 AI를 부르는 API:** AI 서버 주소(`AI_BASE_URL`, Variable `AI_INTERNAL_URL`)와 서비스 토큰(`AI_SERVICE_TOKEN`)은 backend에 넣었다(ROC-185). 실제로 AI를 부르는 기능은 ROC-186이 배포될 때부터 동작한다. 그 전에는 backend 컨테이너 네트워크에서 AI를 직접 불러 연결을 확인한다.
- **AI 서버의 서비스 토큰 검증:** `AI_SERVICE_TOKEN`을 AI 서버 `.env`에도 넣고, ai 서버가 `/ai/v1/` 요청의 Bearer 토큰을 이 값과 비교한다(ai ROC-193, 공통 ADR-045). 값이 비어 있으면 검증하지 않는다. 두 서버의 값이 다르면 401이 나고 Grafana 알림이 온다.
- **소셜 로그인 콜백 화면:** frontend develop에 `/oauth/callback/*` 화면이 아직 없다. 생기면 각 제공자 콘솔에 dev 콜백 주소를 등록한다.
- **backend의 네이버 트렌드 API 키:** 키 5개(`NAVER_DATALAB_*`, `NAVER_SEARCHAD_*`)는 목록·compose·워크플로에 연결했다(ROC-145). 값이 없으면 `write-env.sh`가 경고만 하고 건너뛴다. 실제 값은 위 Secrets 표대로 사용자가 등록해야 동작하고, 등록하기 전에는 데이터랩 항목이 failed(AUTH), 월간 검색 수는 빈 배열로 나온다.
- **Terraform 상태 공유:** 로컬 상태 파일. 여러 명이 적용하게 되면 S3 backend로 옮긴다.
- 정해지지 않은 결정: 스테이징·운영 환경 구분(ADR-022).
