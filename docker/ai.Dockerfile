# syntax=docker/dockerfile:1
# AI 서버(FastAPI) 이미지. 빌드 컨텍스트는 ai 저장소 루트다.
#   docker build -f infra/docker/ai.Dockerfile ai/
# Python 버전은 ai 저장소의 .python-version(3.13)과 맞춘다.

FROM python:3.13-slim
COPY --from=ghcr.io/astral-sh/uv:0.8 /uv /bin/uv

ENV UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PYTHON_DOWNLOADS=never \
    PYTHONUNBUFFERED=1
WORKDIR /app

# 의존성 설치를 소스와 분리해 캐시를 살린다. uv.lock과 다르면 빌드가 실패한다.
COPY pyproject.toml uv.lock .python-version ./
RUN uv sync --locked --no-dev --no-install-project

COPY app app
# /app/var는 월 예산 누적 파일(ai_budget.json)을 쓰는 자리다(ROC-294). /app은 root 소유라 app 사용자가 폴더를 만들지 못하므로
# 여기서 app 소유로 미리 만든다. 이름 있는 볼륨은 처음 만들어질 때 이미지 폴더의 소유자를 따라가므로(compose의 ai_var),
# 이 폴더가 app 소유여야 볼륨에도 쓸 수 있다.
RUN useradd --system --uid 10001 --no-create-home app \
    && install -d -o app -g app /app/var
USER app
ENV PATH="/app/.venv/bin:$PATH"
EXPOSE 8000
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
