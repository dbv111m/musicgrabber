# ==== Builder: python-зависимости в изолированный prefix ====
# (multi-stage: в финальный слой уходит чистый site-packages без pip-кешей)
FROM python:3.12-slim AS deps
RUN pip install --prefix=/install --no-cache-dir \
    fastapi~=0.128.0 \
    uvicorn[standard]~=0.40.0 \
    httpx~=0.28.1 \
    pydantic~=2.12.5 \
    mutagen~=1.47.0 \
    playwright~=1.58.0 \
    bcrypt~=4.2.0 \
    pycryptodome~=3.23.0

# ==== Runtime ====
FROM python:3.12-slim

# curl — для автообновлений yt-dlp/obscura (apt-слой без списков; libchromaprint убран — тянул debian-ffmpeg, кодом не используется)
RUN apt-get update && apt-get install -y --no-install-recommends \
    curl gosu tini \
    && rm -rf /var/lib/apt/lists/*

# Static ffmpeg+ffprobe: раньше ffmpeg тянули из apt (~350МБ с библиотеками),
# статическая сборка ~80МБ на оба бинарника (план облегчения 2026-12-12).
COPY --from=mwader/static-ffmpeg:9.1 /ffmpeg /ffprobe /usr/local/bin/

# yt-dlp (последний релиз, arch-aware)
RUN ARCH=$(dpkg --print-architecture) && \
    if [ "$ARCH" = "arm64" ]; then \
        YT_DLP_BIN="yt-dlp_linux_aarch64"; \
    else \
        YT_DLP_BIN="yt-dlp"; \
    fi && \
    curl -L "https://github.com/yt-dlp/yt-dlp/releases/latest/download/${YT_DLP_BIN}" \
        -o /usr/local/bin/yt-dlp && \
    chmod a+rx /usr/local/bin/yt-dlp

# deno для yt-dlp: JS-runtime для player-челленджей YouTube. 92MB, но
# yt-dlp деградирует без него (усечённый список форматов).
COPY --from=denoland/deno:bin-2.9.7 /deno /usr/local/bin/deno

# Obscura: лёгкий headless-браузер (~78MB бинарник, CDP-совместим).
# Daemon стартует в entrypoint.sh на 127.0.0.1:9222 (OBSCURA_SERVE=false
# отключает), Amazon/Spotify скрейперы подключаются через BROWSER_ENDPOINT.
RUN ARCH=$(dpkg --print-architecture) && \
    if [ "$ARCH" = "arm64" ]; then \
        OBSCURA_TAR="obscura-aarch64-linux.tar.gz"; \
    else \
        OBSCURA_TAR="obscura-x86_64-linux.tar.gz"; \
    fi && \
    curl -L "https://github.com/h4ckf0r0day/obscura/releases/latest/download/${OBSCURA_TAR}" \
        -o /tmp/obscura.tar.gz && \
    tar xzf /tmp/obscura.tar.gz -C /usr/local/bin obscura && \
    chmod a+rx /usr/local/bin/obscura && \
    rm -f /tmp/obscura.tar.gz

# Python-зависимости из builder (site-packages без pip-кешей)
COPY --from=deps /install /usr/local

# apprise НЕ входит в образ: ленивый импорт в notifications.py, нужен
# только для Apprise-каналов (план облегчения 2026-12-12). Нужен —
# верните строку apprise~=1.9.3 в builder.

# Create app directory
WORKDIR /app

# Copy application files
COPY *.py /app/
COPY static /app/static/
COPY entrypoint.sh /app/

# Create data directory for SQLite
RUN mkdir -p /data

# Make entrypoint executable
RUN chmod +x /app/entrypoint.sh

# Expose port (default; override with LISTEN_PORT env var)
EXPOSE 8080

# Health check - uses LISTEN_PORT if set, falls back to 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
    CMD curl -f http://localhost:${LISTEN_PORT:-8080}/ || exit 1

# Write print() output as it happens. Without this stdout is a pipe, Python
# block-buffers it, and app output turns up in docker logs late, out of order
# with uvicorn's (which goes to stderr), or not at all until something else
# happens to flush. Down here rather than at the top so it does not rebuild
# every layer above it.
ENV PYTHONUNBUFFERED=1

# Reap short-lived browser children as well as forwarding shutdown signals.
ENTRYPOINT ["/usr/bin/tini", "--"]

# Run the application
CMD ["/app/entrypoint.sh"]
