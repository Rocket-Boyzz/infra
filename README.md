# infra

내일의 장 배포·환경 구성 저장소. 앱 레포(backend·ai·frontend)는 "어떤 환경변수가 필요한지"만 정하고, 이 저장소는 "어디서 어떤 값으로 실행할지"를 맡는다.

## 환경변수·비밀값 관리

| 구분 | 위치 |
|---|---|
| 키 목록(값 없음) | `env/dev.env.example` |
| 실제 값 | GitHub 저장소 **Settings > Environments > `dev`** 의 Secrets (키 이름은 목록과 같게) |
| 서버의 `.env` | 배포할 때 `scripts/write-env.sh`가 Secrets 값으로 만든다 |

규칙
- 실제 값은 커밋하지 않는다(ADR-018). `.env`, `Key_Value.txt`는 `.gitignore`에 등록되어 있다.
- 키를 추가·삭제하면 `env/dev.env.example`과 GitHub Secrets를 함께 고친다.
- 값은 따옴표 없이 한 줄로 쓴다. backend는 `.env`를 따옴표째 읽는다.
- 서비스가 새 환경변수를 읽게 되면, 그 앱 레포의 `.env.example`에도 같은 이름으로 적는다.

### .env 만들기

```bash
# Secrets 값이 환경변수로 들어 있는 상태(GitHub Actions 등)에서 실행
scripts/write-env.sh env/dev.env.example .env
```

- `DB_URL`, `DB_USERNAME`, `DB_PASSWORD`가 비어 있으면 실패한다.
- 나머지 키는 비어 있으면 경고만 하고 건너뛴다(아직 사용처가 정해지지 않은 키).
- 값은 출력하지 않고 키 이름만 출력한다. 만들어진 `.env`는 권한 600이다.

## 아직 정하지 않은 것
- 배포 구성·환경 구분·CI/CD (ADR-022 미정). `docker-compose`와 배포 워크플로는 ROC-140에서 다룬다.
- 네이버 API 호출 주체(백엔드 / AI 서버)와 키를 넘길 서비스 (ADR-001)
- 사용할 LLM 모델 (ADR-003)
