FROM ghcr.io/astral-sh/uv:0.13.12@sha256:9a080616fc96583cc7014041433121eec66b0e00d255a25b4d9ba81397716fbb AS uv

FROM python:3.12-slim@sha256:a6e34c598f2467ed0e9a8d349809fcd8b5c603269512df273a0bb1784edc11b1 AS runtime
ENV PYTHONUNBUFFERED=1 \
    UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PROJECT_ENVIRONMENT=/opt/venv
WORKDIR /app
RUN apt-get update && apt-get upgrade -y && rm -rf /var/lib/apt/lists/* \
    && python -m pip uninstall --yes pip
COPY --from=uv /uv /usr/local/bin/uv
COPY control-plane/pyproject.toml control-plane/uv.lock ./
COPY LICENSE NOTICE ./
RUN uv sync --frozen --no-dev --no-install-project
COPY control-plane/alembic.ini ./
COPY control-plane/alembic ./alembic
COPY control-plane/src ./src
RUN uv sync --frozen --no-dev
ENV PATH="/opt/venv/bin:$PATH"
USER 65532:65532
CMD ["uvicorn", "kosmoy_control_plane.main:app", "--host", "0.0.0.0", "--port", "8081"]
