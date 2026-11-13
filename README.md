# infra

내일의 장 배포·환경 구성 저장소. 앱 레포(backend·ai·frontend)는 "어떤 환경변수가 필요한지"만 정하고, 이 저장소는 "어디서 어떤 값으로 실행할지"를 맡는다.

## 환경변수·비밀값 관리

| 구분 | 위치 |
|---|---|
| 키 목록(값 없음) | 서버별로 나눈다: `env/dev.backend.env.example`, `env/dev.ai.env.example` |
| 실제 값 | GitHub 저장소 **Settings > Environments > `dev`** 의 Secrets (키 이름은 목록과 같게) |
| 서버의 `.env` | 배포할 때 `scripts/write-env.sh`가 그 서버의 목록에 있는 Secrets로만 만든다 |

규칙
- 실제 값은 커밋하지 않는다(ADR-018). `.env`, `Key_Value.txt`는 `.gitignore`에 등록되어 있다.
- 키는 그 키를 읽는 서버의 목록에만 둔다. AI 서버에는 DB 키를 넘기지 않는다.
- 키를 추가·삭제하면 해당 서버의 목록 파일, `deploy/dev/<서버>.compose.yaml`의 `environment`, GitHub Secrets를 함께 고친다.
- 값은 따옴표 없이 한 줄로 쓴다. backend는 `.env`를 따옴표째 읽는다.
- 서비스가 새 환경변수를 읽게 되면, 그 앱 레포의 `.env.example`에도 같은 이름으로 적는다.

### .env 만들기

```bash
# Secrets 값이 환경변수로 들어 있는 상태(GitHub Actions 등)에서 실행
scripts/write-env.sh env/dev.backend.env.example .env
```

- 목록에 있는 필수 키(`DB_URL`, `DB_USERNAME`, `DB_PASSWORD`, `JWT_SECRET`, 이미지 저장소 4개, `ORIGIN_VERIFY_SECRET`, `GRAFANA_ADMIN_PASSWORD`, `SLACK_WEBHOOK_URL`)의 값이 비어 있으면 실패한다. 필수 키 목록은 `scripts/write-env.sh`의 `REQUIRED_KEYS`에 있다.
- 나머지 키는 비어 있으면 경고만 하고 건너뛴다(아직 사용처가 정해지지 않은 키).
- 값은 출력하지 않고 키 이름만 출력한다. 만들어진 `.env`는 권한 600이다.

## dev 환경 배포

CloudFront·S3(프론트) → backend EC2 → AI EC2, RDS PostgreSQL 구성을 Terraform으로 만들고, `Deploy dev` 워크플로로 배포한다. backend와 AI 서버는 서로 다른 EC2에서 실행한다. 앱 레포 main에 push되면 그 서비스만 배포한다(앱 레포에 요청 워크플로 추가 필요). 기능 브랜치는 `develop`으로 PR을 보내고, `develop` → `main` 병합 때 배포된다(infra 기본 브랜치도 `main`). 브랜치 흐름과 전환 순서는 [브랜치와 배포](docs/deploy-dev.md#브랜치와-배포)에 있다. 설정·배포·확인 방법은 [docs/deploy-dev.md](docs/deploy-dev.md)에 있다.

backend 서버에서 Prometheus가 backend·AI 메트릭과 두 서버의 자원(node-exporter)을 15초마다 수집하고, Grafana가 대시보드(API·AI, 서버 자원)로 보여 준다. 두 화면은 서버 안(`127.0.0.1:9090`, `127.0.0.1:3000`)에만 열려 있고 SSM 포트 포워딩으로 본다. 보는 방법과 설정 바꾸는 법은 [Prometheus](docs/deploy-dev.md#prometheus), [Grafana](docs/deploy-dev.md#grafana)에 있다. Grafana 관리자 비밀번호 Secret(`GRAFANA_ADMIN_PASSWORD`)은 필수다.

장애·지연은 Grafana 알림이 Slack(팀 워크스페이스 rocketboyzz의 채널 `C0CGGNLT8N7`)으로 알린다(ROC-143). 규칙은 서비스 다운(`up` 0, 2분), AI 작업 실패(최근 1시간 실패율 20% 초과·AI 서버 401), 서버 자원(CPU 90%·사용 가능 메모리 300MiB 미만·디스크 85%·스왑 200MiB 초과)이다. Slack Incoming Webhook 주소 Secret(`SLACK_WEBHOOK_URL`)은 필수이고 `https://hooks.slack.com/services/...` 형식만 받는다. 규칙 표·Webhook 발급·테스트·한계(backend 서버가 죽으면 알림이 없다)는 [알림](docs/deploy-dev.md#알림-grafana--slack)에 있다.

주소: 홈페이지 `https://naeil-market.kro.kr`(화면·API), API 전용 `https://api.naeil-market.kro.kr`(`/api/*`, `/actuator/health`만). 도메인 연결을 마친 뒤부터 쓸 수 있다. 도메인은 내도메인.한국에서 관리한다. 연결 방법은 [도메인 연결](docs/deploy-dev.md#3-도메인-연결-내도메인한국).

| 폴더 | 내용 |
|---|---|
| `terraform/dev/` | AWS dev 환경 |
| `docker/` | backend·ai 이미지 |
| `deploy/dev/` | 서버별 compose, 서버에서 실행하는 배포 스크립트, 서버로 함께 보내는 설정 파일(`prometheus.yml`, `grafana/`(대시보드·알림), 목록은 `backend.files`) |
| `.github/workflows/deploy-dev.yml` | 배포 워크플로 |

## 아직 정하지 않은 것
- 배포 구성 확정·환경 구분 (ADR-022 미정). 지금 구성은 아키텍처 다이어그램 §5를 따른 dev 환경이다.
- 사용할 LLM 모델 (ADR-003)
