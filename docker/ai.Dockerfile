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
RUN useradd --system --uid 10001 --no-create-home app
USER app
ENV PATH="/app/.venv/bin:$PATH"
EXPOSE 8000
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
