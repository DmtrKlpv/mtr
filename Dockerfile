# =====================================================================
# MTR Music Server
#
# Собирается под linux/amd64 и linux/arm64.
#
# Зависимости ставятся колёсами (--only-binary=:all:): без этого pip молча
# пробует собрать пакет из исходников и падает на отсутствии gcc. С флагом
# падение происходит сразу и с понятным текстом.
# =====================================================================
FROM python:3.13-slim

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PYTHONPATH=/app \
    MTR_MUSIC_DIR=/music \
    MTR_DATA_DIR=/data \
    MTR_IPC_DIR=/dev/shm/mtr-ipc \
    MTR_PORT=4533 \
    MTR_LOW_MEM=0 \
    MTR_LOG_LEVEL=INFO

# ffmpeg нужен аудиоядру. Один слой с очисткой apt-списков.
# libwebp*: нужны для декодера WebP в Pillow. Без них PIL._webp не импортируется,
# и Pillow пишет «WEBP support not installed» — обложки WebP не уменьшаются.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ffmpeg \
        libwebp7 libwebpmux3 libwebpdemux2 \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# Зависимости копируются отдельно: слой pip переиспользуется, пока
# не изменился requirements.txt.
COPY requirements.txt ./
RUN pip install --no-cache-dir --only-binary=:all: \
        --extra-index-url https://www.piwheels.org/simple \
        -r requirements.txt

# --chown копирует сразу с нужным владельцем, без отдельного chown -R
# (он бы создал лишний слой, дублирующий весь код в образе).
COPY --chown=1000:1000 app ./app

# Проверка на этапе сборки: если пакет не попал в образ, сборка падает здесь,
# а не при запуске контейнера. Без этого ошибка «No module named app.db»
# видна только в журнале uvicorn, уже после старта.
RUN test -f app/db/database.py && python -c "import app.db.database, app.bootstrap" \
 && echo "образ: пакет app собран корректно"

# Скрипты обслуживания (самопроверка образа). Нужны внутри контейнера:
# docker exec mtr-app sh /app/scripts/selfcheck.sh
COPY --chown=1000:1000 scripts ./scripts

# Каталог состояния: обе БД, ключ шифрования, кэш обложек.
# /dev/shm/mtr-ipc создаётся в RAM при старте (app/config.py), на диск не попадает.
RUN mkdir -p /data/covers /music /dev/shm/mtr-ipc \
 && useradd --create-home --uid 1000 --user-group mtr \
 && chown -R mtr:mtr /data /dev/shm/mtr-ipc

USER mtr

EXPOSE 4533
VOLUME ["/music", "/data"]

# HEALTHCHECK в exec-форме одной строкой: точка с запятой внутри CMD
# превращала предыдущую версию в нерабочую конструкцию.
HEALTHCHECK --interval=10m --timeout=5s --start-period=15s --retries=3 \
    CMD ["python", "-c", "import os,urllib.request,sys; port=os.environ.get('MTR_PORT','4533'); sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:%s/healthz' % port, timeout=3).status == 200 else 1)"]

# Порт и остальные настройки читаются из окружения (app/config.py), поэтому CMD не меняется
# при смене порта. Один процесс uvicorn: приложение рассчитано на одного исполнителя.
CMD ["python", "-m", "app.server"]
