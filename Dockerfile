# syntax=docker/dockerfile:1

# --- Stage 1: Builder ---
# Use Debian 13 (Trixie) so the system Python (/usr/bin/python3) and glibc ABI
# match gcr.io/distroless/python3-debian13.
FROM debian:trixie-slim AS builder

ENV DEBIAN_FRONTEND=noninteractive \
    UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PYTHON=/usr/bin/python3 \
    UV_PYTHON_DOWNLOADS=never

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        python3 \
        python3-venv \
    && rm -rf /var/lib/apt/lists/*

COPY --from=ghcr.io/astral-sh/uv:latest /uv /usr/local/bin/uv

WORKDIR /app

# Install third-party dependencies first for better layer caching.
COPY pyproject.toml uv.lock ./
COPY gerrit_mcp_server_task/pyproject.toml ./gerrit_mcp_server_task/
COPY gerrit_mcp_server_depends_on/pyproject.toml ./gerrit_mcp_server_depends_on/
COPY gerrit_mcp_server_code_owners/pyproject.toml ./gerrit_mcp_server_code_owners/

RUN uv sync --frozen --no-dev --no-install-workspace

# Copy application and workspace extension sources, then install them non-editably
# into /app/.venv so all packages, package data, and entry points are self-contained.
COPY gerrit_mcp_server ./gerrit_mcp_server
COPY gerrit_mcp_server_task ./gerrit_mcp_server_task
COPY gerrit_mcp_server_depends_on ./gerrit_mcp_server_depends_on
COPY gerrit_mcp_server_code_owners ./gerrit_mcp_server_code_owners

RUN uv sync --frozen --no-dev --no-editable \
    && LOG_PATH="$(/app/.venv/bin/python -c 'import sysconfig; print(sysconfig.get_path("purelib") + "/server.log")')" \
    && touch "$LOG_PATH" \
    && chown 65532:65532 "$LOG_PATH"

# gerrit-mcp-server invokes `curl` as a subprocess, which is not included in
# distroless. Stage the curl binary and its non-core shared libraries.
RUN mkdir -p /curl-root/usr/bin /curl-root/opt/curl/lib \
    && cp /usr/bin/curl /curl-root/usr/bin/curl \
    && ldd /usr/bin/curl \
        | awk '/=> \// {print $3}' \
        | grep -Ev '/((libc|libm|libdl|librt|libpthread|libgcc_s)\.so(\.|$)|ld-linux)' \
        | sort -u \
        | xargs -I{} cp -L {} /curl-root/opt/curl/lib/

# --- Stage 2: Runtime ---
FROM gcr.io/distroless/python3-debian13:nonroot AS runtime

LABEL org.opencontainers.image.source="https://github.com/zbleness/gerrit-mcp-server" \
      org.opencontainers.image.description="An MCP server for interacting with Gerrit" \
      org.opencontainers.image.licenses="Apache-2.0"

WORKDIR /app

COPY --from=builder /app/.venv /app/.venv
COPY --from=builder /curl-root/usr/bin/curl /usr/bin/curl
COPY --from=builder /curl-root/opt/curl/lib /opt/curl/lib

ENV PATH="/app/.venv/bin:/usr/local/bin:/usr/bin:/bin" \
    LD_LIBRARY_PATH="/opt/curl/lib" \
    PYTHONUNBUFFERED=1

EXPOSE 6322

ENTRYPOINT ["/app/.venv/bin/python", "-m", "gerrit_mcp_server.main"]
CMD ["--host", "0.0.0.0", "--port", "6322"]
