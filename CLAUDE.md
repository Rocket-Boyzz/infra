# 내일의 장

기업이 테스트 상품을 등록하면 가상 쇼핑몰에서 소비자의 조회·가상 구매 반응을 모아 수요 검증 대시보드와 AI 인사이트로 돌려주는 서비스.

- 개발 기간: 2026-10-26 ~ 11-20. Must 기능 우선.
- 저장소: `Rocket-Boyzz/frontend`(React·TypeScript), `backend`(Spring Boot), `ai`(FastAPI·LangGraph), `infra`, `qa`, `tomorrow-market`(공통 문서)
- Jira 프로젝트: `ROC`(내일의장)

## 작업 방식
- 팀 문서(Confluence·ADR) 내용이 필요하면 `docs-reader` 서브에이전트에 묻는다. 세션당 하나만 만들고, 이후에는 같은 docs-reader를 이어서 부른다.
- 코드 구현은 `implementer` 서브에이전트에 맡긴다. 작업을 넘길 때 Jira 키, 대상 저장소, 완료 기준, docs-reader에게 받은 내용 중 그 작업에 필요한 부분을 함께 준다.
- 구현이 끝나면 `reviewer` 서브에이전트로 검토한다.
- 메인 에이전트는 작업을 나누고, 결과를 모아 사용자에게 보고한다.
- Jira 키가 없는 작업은 Git 작업 전에 사용자에게 키를 확인한다.
- 작업 중 설계·정책·범위에 대한 결정이 나오면 `adr` 스킬로 기록할지 사용자에게 묻는다.

## 팀 지침 (스킬)
| 스킬 | 언제 |
|---|---|
| `git-convention` | 브랜치·커밋 작성 |
| `code-convention` | 코드 작성·수정 |
| `jira-workflow` | Jira Task 등록·상태 관리, 에픽 선택 |
| `adr` | 결정을 기록하거나, 이미 정해진 결정이 있는지 찾을 때 |
| `infra-convention` | Terraform·Docker·워크플로·배포 스크립트·환경변수 작성·수정·검토 |

API·AI 서버 규칙(`api-convention`, `ai-agent-rules`)과 `.feature` 테스트 규칙(`bdd-test`)은 앱 레포에만 있다. infra 작업에 그 내용이 필요하면 docs-reader로 Confluence 원문을 읽는다.

---

# 이 저장소: infra

- 역할: dev 환경 AWS 구성(Terraform), backend·ai 이미지(Dockerfile), 서버 실행(compose), 배포(GitHub Actions `Deploy dev`), 환경변수 키 목록
- 스택: Terraform(AWS provider 6), Docker·Docker Compose, GitHub Actions, Bash
- 설정·배포·확인 방법: `README.md`, `docs/deploy-dev.md`

## 명령어
bash(Windows는 Git Bash) 기준이다.
- Terraform 검사: `cd terraform/dev && terraform fmt -check -recursive && terraform validate && terraform plan`
- 스크립트 문법: `bash -n scripts/*.sh deploy/dev/deploy.sh`
- 이미지 빌드(앱 레포가 옆 폴더에 있을 때): `docker build -f infra/docker/backend.Dockerfile backend/`, `docker build -f infra/docker/ai.Dockerfile ai/`
- compose 확인(이미지 변수는 아무 값이나): `BACKEND_IMAGE=check ORIGIN_VERIFY_SECRET=checkcheckcheckcheckcheckcheck00 GRAFANA_ADMIN_PASSWORD=checkcheckcheck01 docker compose -f deploy/dev/backend.compose.yaml config`, `AI_IMAGE=check docker compose -f deploy/dev/ai.compose.yaml config`
  - backend는 `ORIGIN_VERIFY_SECRET`(공통 ADR-054)·`GRAFANA_ADMIN_PASSWORD`(공통 ADR-065) 둘 중 하나라도 없으면 config가 실패한다. `config` 출력에 이 값이 그대로 찍히므로 더미 값만 쓴다.
- 배포 후 확인: `scripts/smoke-dev.sh` (또는 `Deploy dev` 워크플로의 Smoke Test)

## 이 저장소에서 지킬 것
- `terraform apply`·`destroy`와 AWS 리소스를 바꾸는 명령은 Claude가 실행하지 않는다. plan 결과를 보여 주고 사용자가 실행한다.
- 실제 비밀값, `terraform.tfstate`, `*.tfvars`, `.env`는 커밋하지 않는다. 상태 파일에는 DB 비밀번호가 들어 있다.
- 환경변수 키를 바꾸면 `env/dev.<서버>.env.example`, `deploy/dev/<서버>.compose.yaml`, GitHub Secrets를 함께 고친다.
- 배포 스위치(`DEV_DEPLOY_ENABLED`)와 GitHub Secrets·변수는 사용자가 바꾼다.
- 고정 비용이 늘어나는 AWS 리소스는 예상 비용과 함께 먼저 확인한다.
- frontend·backend·ai 코드는 고치지 않는다. 앱 레포에 필요한 변경은 목록으로 알린다.

## 브랜치

- `git-convention`을 따른다. 최신 `develop`에서 `type/ROC-키` 브랜치(예: `chore/ROC-166`)를 만들고, PR은 `develop`으로 보낸다.
- `main`에는 직접 커밋하지 않는다.

## 테스트

> **상태: 초안 (팀 합의 필요)**
> QA 담당(박태정)이 제안한 내용입니다. 팀 합의 후 이 표시를 지우고 확정합니다.
> 합의 전까지는 아래 규칙을 권장 사항으로 따릅니다.

- 기능을 구현할 때 단위 테스트를 **같은 PR에** 함께 작성한다.
- 구현 전에 `docs/qa/test-requirements.md`에서 관련 항목을 찾아 테스트로 옮긴다. (QA가 추가할 예정. 파일이 없으면 이 항목은 건너뛴다.)
- 테스트 이름에 TC ID를 남긴다. 예: 워크플로 job 이름이나 스크립트 주석에 TC ID를 남긴다
- 테스트 도구: 이미지 빌드 검증, 컨테이너 기동·헬스체크, 배포 Smoke Test
- PR 전에 로컬에서 검증 명령을 실행해 통과를 확인한다. (구성 확정 후 실제 명령을 기입한다.)
- QA 문서 원본과 전체 테스트 계획은 `Rocket-Boyzz/qa` 레포에 있다.
