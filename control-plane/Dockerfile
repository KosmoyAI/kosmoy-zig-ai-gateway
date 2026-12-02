FROM ghcr.io/astral-sh/uv:0.12.24@sha256:3af4716e991d6956a41e573eab705d0ee08500cd829ed30293eb8472f372c65a AS uv

FROM python:3.15-slim@sha256:08a4c22c92b79ec821a7ad49768480039ee5b7accac3955228e75366e30abc8e AS runtime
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
