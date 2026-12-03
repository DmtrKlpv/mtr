#!/bin/sh
# ============================================================================
# MTR Music Server — универсальный установщик
#
# Один скрипт для двух миров:
#   * слабые проприетарные NAS (QNAP QTS, Synology DSM, Asustor ADM,
#     TerraMaster TOS, ARMv7/ARM64, 1–2 ГБ RAM) — нативная установка без Docker;
#   * полноценные серверы и старшие NAS (TrueNAS SCALE, OMV, Unraid,
#     Debian/Ubuntu) — Docker Compose.
#
# Что делает:
#   1. определяет ОС, архитектуру, тип NAS, объём RAM, наличие Docker и
#      систему инициализации (systemd / Entware / Synology rc.d);
#   2. находит предыдущую установку и предлагает обновление с сохранением баз,
#      чистую переустановку (с резервной копией или без) либо переезд;
#   3. даёт выбрать тома и порт, подсказывая свободное место;
#   4. разворачивает выбранный режим и настраивает автозапуск;
#   5. проверяет, что порт отвечает, и печатает URL и команды управления.
#
# Скрипт POSIX-совместим: sh/dash/ash (busybox)/bash.
#
# Флаги (всё необязательное — без флагов работает интерактивно):
#   --mode docker|native      режим развёртывания
#   --music PATH              каталог с музыкой, только чтение (MTR_MUSIC_DIR):
#                             абсолютный путь к существующему каталогу; файлы не изменяются
#   --data PATH               каталог состояния    (MTR_DATA_DIR)
#   --app-dir PATH            куда положить код и venv
#   --port N                  порт HTTP (по умолчанию 4533)
#   --low-mem 0|1             экономичный режим
#   --reinstall keep|clean|move
#   -y, --yes                 не задавать вопросов (принимать значения по умолчанию)
#   -h, --help                эта справка
#
# Примеры:
#   sh install.sh                                  # интерактивно
#   sh install.sh --mode native --low-mem 1 -y     # слабый NAS, всё по умолчанию
#   sh install.sh --mode docker --music /mnt/tank/media/music -y
# ============================================================================

set -u

APP_NAME="MTR Music Server"
APP_VERSION=""          # своя версия у установщика не хранится — берётся из app/__init__.py
DEFAULT_PORT=4533
UNIT_NAME="mtr-music"
SERVICE_NAME="S99mtr-music-server"
STATE_FILE="/etc/mtr-music-server.conf"
MAX_LOG_BYTES=4194304   # 4 МБ: порог ротации лога в RAM
LOG_IN_SHM="/dev/shm/mtr-server.log"

# --- значения, которые заполняются по ходу работы ---------------------------
SCRIPT_DIR=""          # каталог, откуда запущен скрипт
SRC_DIR=""             # каталог с исходниками (там, где лежит app/main.py)
APP_DIR=""             # куда ставим код (может совпадать с SRC_DIR)
MUSIC_DIR=""           # MTR_MUSIC_DIR
DATA_DIR=""            # MTR_DATA_DIR
PORT=""                # MTR_PORT
LOW_MEM=""             # MTR_LOW_MEM (0/1)
MODE=""                # docker | native
SCENARIO=""            # keep | clean | move
ASSUME_YES=0

OSTYPE=""
ARCH=""
OS_PRETTY=""
NAS_TYPE="linux"
NAS_NAME="Linux"
RAM_MB=0
VOL_FILE=""

HAVE_DOCKER=0
DOCKER_BIN=""
COMPOSE_CMD=""
INIT_TYPE=""           # systemd | sysv | none
PYTHON_BIN=""
VENV_DIR=""
VENV_MODE=""           # venv | target
LIBS_DIR=""

PREV_FOUND=0
PREV_MODE=""
PREV_APP_DIR=""
PREV_DATA_DIR=""
PREV_MUSIC_DIR=""
PREV_PORT=""
PREV_LOW_MEM=""
PREV_INIT=""
PREV_DOCKER=0
PREV_SYSTEMD=0
PREV_SYSV=""
PREV_DATA_CANDIDATE=""

BACKUP_PATH=""

# --- цвета ------------------------------------------------------------------
c_reset=""; c_bold=""; c_dim=""; c_red=""; c_grn=""; c_yel=""; c_cyan=""
if [ -t 1 ] && [ "${NO_COLOR:-}" = "" ]; then
    c_reset=$(printf '\033[0m')
    c_bold=$(printf '\033[1m')
    c_dim=$(printf '\033[2m')
    c_red=$(printf '\033[31m')
    c_grn=$(printf '\033[32m')
    c_yel=$(printf '\033[33m')
    c_cyan=$(printf '\033[36m')
fi

# --- вывод ------------------------------------------------------------------
say()  { printf '%s\n' "$*"; }
info() { printf '  %s\n' "$*"; }
# Ключ-значение в сводках: подпись выровнена по одной колонке
kv()   { printf '  %-14s %s\n' "$1:" "$2"; }
step() { printf '\n%s==> %s%s\n' "$c_bold$c_cyan" "$*" "$c_reset"; }
ok()   { printf '  %s[OK] %s%s
' "$c_grn" "$*" "$c_reset"; }
warn() { printf '  %s[WARN] %s%s
' "$c_yel" "$*" "$c_reset"; }
die()  { printf '
%s[ERR] %s%s
' "$c_red" "$*" "$c_reset" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# --- версия -------------------------------------------------------------------
# Установщик не носит собственную версию: он всегда показывает версию
# приложения, которую ставит, — читаем её из app/__init__.py рядом со скриптом.
app_version() {
    av_file="$SRC_DIR/app/__init__.py"
    av=""
    if [ -f "$av_file" ]; then
        av=$(awk -F'"' '/^__version__/{print $2; exit}' "$av_file" 2>/dev/null)
        [ -n "$av" ] || av=$(awk -F"'" '/^__version__/{print $2; exit}' "$av_file" 2>/dev/null)
    fi
    [ -n "$av" ] || av="не определена"
    printf '%s' "$av"
}

center() {
    # $1 — текст, $2 — ширина. Считаем именно символы: в C-локали ${#x} и wc -m
    # мерят байты, и кириллица уезжает влево. Для UTF-8 поправляем по числу
    # не-ASCII байт (2 байта на кириллический символ).
    cn_text=$1
    cn_width=${2:-34}
    cn_bytes=${#cn_text}
    cn_len=$(printf '%s' "$cn_text" | LC_ALL=C.UTF-8 wc -m 2>/dev/null | tr -d ' \t')
    case "$cn_len" in ''|*[!0-9]*) cn_len=0 ;; esac
    if [ "$cn_len" = 0 ] || [ "$cn_len" = "$cn_bytes" ]; then
        cn_na=$(printf '%s' "$cn_text" | LC_ALL=C tr -d '\000-\177' | wc -c | tr -d ' \t')
        case "$cn_na" in ''|*[!0-9]*) cn_na=0 ;; esac
        cn_len=$(( cn_bytes - cn_na / 2 ))
    fi
    cn_pad=$(( (cn_width - cn_len) / 2 ))
    [ "$cn_pad" -gt 0 ] || cn_pad=0
    printf '%*s%s' "$cn_pad" "" "$cn_text"
}

# --- пути ---------------------------------------------------------------------
# Канонизируем путь: ~ раскрываем, //, /./ и /../ схлопываем, симлинки
# разворачиваем (pwd -P). Каталог не создаём, не копируем и не меняем —
# только читаем. $2=soft разрешает несуществующий последний компонент
# (нужно для каталога состояния: при первой установке его ещё нет).
abspath() {
    ap_in=$1
    case "$ap_in" in
        "~")    ap_in=$HOME ;;
        "~/"*)  ap_tail=${ap_in#\~}; ap_in=$HOME$ap_tail ;;
        "")     return 1 ;;
        /*)     : ;;
        *)      return 1 ;;   # относительный путь: в Docker он считается от compose-файла
    esac
    if [ -d "$ap_in" ]; then
        ( cd "$ap_in" 2>/dev/null && pwd -P ) && return 0
        return 1
    fi
    [ "${2:-strict}" = soft ] || return 1
    ap_base=$(basename "$ap_in")
    ap_parent=$(dirname "$ap_in")
    ap_parent=$(cd "$ap_parent" 2>/dev/null && pwd -P) || return 1
    printf '%s/%s' "${ap_parent%/}" "$ap_base"
}

# $1 лежит внутри $2 (или совпадает)? Сравнение по каноническим путям.
path_under() {
    pu_a=$1 ; pu_b=$2
    [ -n "$pu_a" ] && [ -n "$pu_b" ] || return 1
    [ "$pu_a" = "$pu_b" ] && return 0
    case "$pu_a" in
        "${pu_b%/}"/*) return 0 ;;
    esac
    return 1
}

# Значение -> безопасное для sh-присваивания: пути с пробелами иначе рвут
# state-файл и SysV-сервис (export MTR_MUSIC_DIR=/my music).
shq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# Значение -> безопасное для systemd Environment="K=V".
sdq() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

# ============================================================================
# Ввод
# ============================================================================

# ask "вопрос" "значение по умолчанию" -> REPLY
ask() {
    a_prompt=$1
    a_default=${2:-}
    if [ "$ASSUME_YES" = 1 ]; then
        REPLY=$a_default
        printf '  %s [%s]: %s\n' "$a_prompt" "$a_default" "$a_default"
        return 0
    fi
    printf '  %s [%s]: ' "$a_prompt" "$a_default"
    IFS= read -r REPLY || REPLY=""
    [ -n "$REPLY" ] || REPLY=$a_default
    return 0
}

# confirm "вопрос" yes|no -> код возврата
confirm() {
    cf_prompt=$1
    cf_default=${2:-no}
    while :; do
        if [ "$ASSUME_YES" = 1 ]; then
            cf_ans=$cf_default
            printf '  %s [%s]: %s\n' "$cf_prompt" "$cf_default" "$cf_ans"
        else
            printf '  %s [%s]: ' "$cf_prompt" "$cf_default"
            IFS= read -r cf_ans || cf_ans=""
            [ -n "$cf_ans" ] || cf_ans=$cf_default
        fi
        case "$cf_ans" in
            y|Y|yes|YES|Yes|да|Да|д) return 0 ;;
            n|N|no|NO|No|нет|Нет|н) return 1 ;;
            *) printf '    ответьте yes или no\n' ;;
        esac
    done
}

usage() {
    awk 'NR == 1 { next } /^# =====/ { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

# ============================================================================
# Обнаружение окружения
# ============================================================================

detect_os() {
    OSTYPE=$(uname -s 2>/dev/null || echo unknown)
    ARCH=$(uname -m 2>/dev/null || echo unknown)
    OS_PRETTY=$OSTYPE
    if [ -r /etc/os-release ]; then
        OS_PRETTY=$(. /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-${NAME:-$OSTYPE}}")
    fi
}

detect_ram() {
    RAM_MB=0
    if [ -r /proc/meminfo ]; then
        RAM_MB=$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)
    fi
    case "$RAM_MB" in ''|*[!0-9]*) RAM_MB=0 ;; esac
}

# Тип NAS определяется по служебным файлам платформы, а не по именам томов:
# /volume1 есть и у Synology, и у Asustor, и у TerraMaster.
detect_nas() {
    if [ -f /etc/config/uLinux.conf ] || [ -d /share/CACHEDEV1_DATA ] || [ -d /share/MD0_DATA ]; then
        NAS_TYPE=qnap;      NAS_NAME="QNAP QTS"
    elif [ -f /etc.defaults/VERSION ] && grep -qi synology /etc.defaults/VERSION 2>/dev/null; then
        NAS_TYPE=synology;  NAS_NAME="Synology DSM"
    elif [ -f /etc/nas.conf ] || [ -d /usr/builtin ]; then
        NAS_TYPE=asustor;   NAS_NAME="Asustor ADM"
    elif [ -d /etc/tos ] || [ -d /usr/etc/tos ] || [ -d /Volume1 ]; then
        NAS_TYPE=terramaster; NAS_NAME="TerraMaster TOS"
    elif [ -f /etc/version ] && grep -qi truenas /etc/version 2>/dev/null; then
        NAS_TYPE=truenas;   NAS_NAME="TrueNAS SCALE"
    elif [ -f /etc/unraid-version ]; then
        NAS_TYPE=unraid;    NAS_NAME="Unraid"
    elif [ -f /etc/openmediavault/config.xml ]; then
        NAS_TYPE=omv;       NAS_NAME="OpenMediaVault"
    else
        NAS_TYPE=linux;     NAS_NAME="Linux"
    fi
}

detect_docker() {
    HAVE_DOCKER=0
    COMPOSE_CMD=""
    if have docker && docker info >/dev/null 2>&1; then
        DOCKER_BIN=$(command -v docker)
        HAVE_DOCKER=1
        if docker compose version >/dev/null 2>&1; then
            COMPOSE_CMD="docker compose"
        elif have docker-compose; then
            COMPOSE_CMD="docker-compose"
        else
            HAVE_DOCKER=0
        fi
    elif have docker; then
        # бинарник есть, но демон не отвечает (например, не запущен)
        DOCKER_BIN=$(command -v docker)
    fi
}

# Порядок важен: на DSM 7 нет systemd, на QNAP с Entware живёт /opt/etc/init.d.
detect_init() {
    INIT_TYPE=none
    if [ -d /run/systemd/system ] && have systemctl; then
        INIT_TYPE=systemd
    elif [ -d /opt/etc/init.d ] && [ -w /opt/etc/init.d ]; then
        INIT_TYPE=sysv
    elif [ -d /usr/local/etc/rc.d ] && [ -w /usr/local/etc/rc.d ]; then
        INIT_TYPE=sysv
    fi
}

# Список смонтированных томов под установку. Файл, а не массив: POSIX sh.
add_volume() {
    av_path=$1
    [ -d "$av_path" ] || return 0
    case "$av_path" in */.|*/..|*/.@*|*/.recycle|*/.snapshot*) return 0 ;; esac
    grep -qxF "$av_path" "$VOL_FILE" 2>/dev/null && return 0
    printf '%s\n' "$av_path" >> "$VOL_FILE"
}

collect_volumes() {
    VOL_FILE=${TMPDIR:-/tmp}/mtr-volumes.$$
    : > "$VOL_FILE"

    # QNAP
    for d in /share/CACHEDEV*_DATA /share/MD*_DATA /share/external/*; do add_volume "$d"; done
    # Synology / Asustor / TerraMaster
    for d in /volume[0-9]* /volumeUSB* /Volume[0-9]* /VolumeUSB*; do add_volume "$d"; done
    # TrueNAS / OMV / Unraid / обычный Linux
    for d in /mnt/* /media/* /srv/*; do add_volume "$d"; done

    # Если ничего не нашли — предлагаем корень текущего пользователя и /home
    if [ ! -s "$VOL_FILE" ]; then
        for d in /home /root /var/lib; do add_volume "$d"; done
    fi
}

# Свободное место на томе, человекочитаемо (пусто, если df не ответил)
free_space() {
    fs_path=$1
    df -kP "$fs_path" 2>/dev/null | awk 'NR==2 {
        kb = $4 + 0
        if (kb >= 1048576) printf "%d ГБ", kb / 1048576
        else if (kb >= 1024) printf "%d МБ", kb / 1024
        else printf "%d КБ", kb
    }'
}

# ============================================================================
# Выбор из списка
# ============================================================================

# menu_choose "Заголовок" файл_со_списком "путь_по_умолчанию"
# Результат — в REPLY.
menu_choose() {
    mc_title=$1
    mc_file=$2
    mc_default=${3:-}
    mc_count=0

    printf '\n%s\n' "$mc_title"
    while IFS= read -r mc_line; do
        mc_count=$((mc_count + 1))
        mc_free=$(free_space "$mc_line")
        if [ -n "$mc_free" ]; then
            printf '  %2d) %s %s(%s свободно)%s\n' "$mc_count" "$mc_line" "$c_dim" "$mc_free" "$c_reset"
        else
            printf '  %2d) %s\n' "$mc_count" "$mc_line"
        fi
    done < "$mc_file"
    printf '  %2d) указать путь вручную\n' "$((mc_count + 1))"

    while :; do
        if [ "$ASSUME_YES" = 1 ]; then
            mc_ans=$mc_default
            [ -n "$mc_ans" ] || mc_ans=1
            printf '  Выбор [1-%d]: %s\n' "$((mc_count + 1))" "$mc_ans"
        else
            printf '  Выбор [1-%d] (Enter — %s): ' "$((mc_count + 1))" "${mc_default:-нет}"
            IFS= read -r mc_ans || mc_ans=""
            [ -n "$mc_ans" ] || mc_ans=$mc_default
        fi

        [ -n "$mc_ans" ] || { printf '    нужен номер из списка\n'; continue; }

        case "$mc_ans" in
            *[!0-9]*)
                # ввели путь целиком
                REPLY=$mc_ans
                return 0
                ;;
        esac

        if [ "$mc_ans" -ge 1 ] 2>/dev/null && [ "$mc_ans" -le "$mc_count" ] 2>/dev/null; then
            REPLY=$(sed -n "${mc_ans}p" "$mc_file")
            return 0
        fi
        if [ "$mc_ans" = "$((mc_count + 1))" ]; then
            printf '  Путь: '
            if [ "$ASSUME_YES" = 1 ]; then REPLY=""; else IFS= read -r REPLY || REPLY=""; fi
            [ -n "$REPLY" ] && return 0
            printf '    пустой путь\n'
            continue
        fi
        printf '    нет такого пункта\n'
    done
}

choose_music_dir() {
    # Подсказка по умолчанию: типовые имена каталогов на найденных томах
    md_default=""
    while IFS= read -r md_vol; do
        for md_sub in Multimedia/Music music Music media/music Media/Music; do
            if [ -d "$md_vol/$md_sub" ]; then md_default="$md_vol/$md_sub"; break; fi
        done
        [ -n "$md_default" ] && break
    done < "$VOL_FILE"
    while IFS= read -r md_vol; do
        [ -n "$md_default" ] && break
        md_default=$md_vol
    done < "$VOL_FILE"
    [ -n "$md_default" ] || md_default="/"



    md_try=0
    while :; do
        md_try=$((md_try + 1))
        # В режиме -y повторять вопрос некому: три неудачных круга — это ошибка, а не цикл.
        if [ "$ASSUME_YES" = 1 ] && [ "$md_try" -gt 3 ]; then
            die "каталог музыки не задан: укажите --music /путь/к/музыке (каталог должен существовать)"
        fi
        menu_choose "Каталог музыки (MTR_MUSIC_DIR; только чтение, файлы не изменяются)" "$VOL_FILE" "$md_default"
        printf '\n%s\n' "         Нужен каталог, где ЛЕЖИТ музыка (например /share/Music или /mnt/tank/media/music)."
        printf '%s\n' "           MTR только читает его: файлы, теги и обложки рядом с треками не меняются,"
        printf '%s\n' "           в Docker каталог монтируется как /music:ro. Путь абсолютный, пробелы допустимы."
        printf '%s\n' "           Каталог должен существовать — установщик его не создаёт."
        case "$REPLY" in
            /*) : ;;
            *) printf '    нужен абсолютный путь\n'; continue ;;
        esac
        if [ ! -d "$REPLY" ]; then
            printf '    каталог не существует: %s\n' "$REPLY"
            continue
        fi
        if ! md_norm=$(abspath "$REPLY"); then
            printf '    не удалось разобрать путь: %s\n' "$REPLY"
            continue
        fi
        MUSIC_DIR=$md_norm
        return 0
    done
}

choose_data_dir() {
    d_default=""
    while IFS= read -r dd_vol; do
        d_default=$dd_vol
        break
    done < "$VOL_FILE"


    while :; do
        menu_choose "Каталог установки и состояния (MTR_DATA_DIR: БД, secret.key, обложки)" "$VOL_FILE" "$d_default"
        printf '\n%s\n' "         Под состояние лучше отдельный том, SSD или USB-накопитель —"
        printf '%s\n' "           тогда основной массив дисков остаётся спать."
        case "$REPLY" in
            /*) : ;;
            *) printf '    нужен абсолютный путь\n'; continue ;;
        esac
        DATA_DIR=$REPLY
        if [ -d "$DATA_DIR" ] && [ -n "$(ls -A "$DATA_DIR" 2>/dev/null)" ]; then
            if [ -f "$DATA_DIR/mtr_music.db" ] || [ -f "$DATA_DIR/secret.key" ]; then
                warn "в $DATA_DIR уже есть данные MTR — они будут использованы"
            else
                warn "каталог $DATA_DIR содержит данные — установка создаст папку $DATA_DIR/mtr-data"
            fi
        fi
        return 0
    done
}

choose_port() {
    cp_def=${PORT:-$DEFAULT_PORT}
    while :; do
        if [ "$ASSUME_YES" = 1 ]; then
            cp_ans=$cp_def
            printf '\n  Порт HTTP (MTR_PORT) [%s]: %s\n' "$cp_def" "$cp_ans"
        else
            printf '\n  Порт HTTP (MTR_PORT) [%s]: ' "$cp_def"
            IFS= read -r cp_ans || cp_ans=""
            [ -n "$cp_ans" ] || cp_ans=$cp_def
        fi
        case "$cp_ans" in
            ''|*[!0-9]*) printf '    нужен номер 1-65535\n'; continue ;;
        esac
        if [ "$cp_ans" -lt 1 ] || [ "$cp_ans" -gt 65535 ]; then
            printf '    нужен номер 1-65535\n'
            continue
        fi
        if port_in_use "$cp_ans"; then
            warn "порт $cp_ans уже занят — выберите другой"
            [ "$ASSUME_YES" = 1 ] && warn "продолжаем: возможно, это прошлая установка MTR"
            PORT=$cp_ans
            return 0
        fi
        PORT=$cp_ans
        return 0
    done
}

port_in_use() {
    piu_port=$1
    if have python3; then
        if python3 - "$piu_port" >/dev/null 2>&1 <<'PYEOF'
import socket, sys
s = socket.socket()
s.settimeout(1)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except OSError:
    sys.exit(1)
sys.exit(0)
PYEOF
        then
            return 0
        fi
    fi
    if have nc && nc -z 127.0.0.1 "$piu_port" >/dev/null 2>&1; then return 0; fi
    if have netstat && netstat -tln 2>/dev/null | awk '{print $4}' | grep -q ":$piu_port\$" 2>/dev/null; then
        return 0
    fi
    return 1
}

http_ok() {
    hk_url=$1
    if have curl && curl -fsS -m 3 -o /dev/null "$hk_url" 2>/dev/null; then return 0; fi
    if have wget && wget -q -O /dev/null -T 3 "$hk_url" >/dev/null 2>&1; then return 0; fi
    if have python3; then
        if python3 - "$hk_url" >/dev/null 2>&1 <<'PYEOF'
import sys, urllib.request
try:
    urllib.request.urlopen(sys.argv[1], timeout=3).read(64)
except Exception:
    sys.exit(1)
sys.exit(0)
PYEOF
        then
            return 0
        fi
    fi
    return 1
}

# ============================================================================
# Существующая установка
# ============================================================================

# Каталог данных прошлой Docker-установки: берём из монтирования /data контейнера mtr-app.
# Нужен, когда state-файла нет (ставили вручную), а чистая переустановка должна знать, что удалять.
docker_data_dir() {
    have docker || return 1
    docker inspect mtr-app \
        --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' 2>/dev/null
}

detect_existing() {
    PREV_FOUND=0
    PREV_DOCKER=0
    PREV_SYSTEMD=0
    PREV_SYSV=""
    PREV_DATA_CANDIDATE=""

    # 1. Собственный state-файл — самый надёжный источник
    if [ -r "$STATE_FILE" ]; then
        # shellcheck disable=SC1090
        . "$STATE_FILE" 2>/dev/null || true
        PREV_MODE=${MTR_INSTALL_MODE:-}
        PREV_APP_DIR=${MTR_INSTALL_APP_DIR:-}
        PREV_DATA_DIR=${MTR_INSTALL_DATA_DIR:-}
        PREV_MUSIC_DIR=${MTR_INSTALL_MUSIC_DIR:-}
        PREV_PORT=${MTR_INSTALL_PORT:-}
        PREV_LOW_MEM=${MTR_INSTALL_LOW_MEM:-}
        PREV_INIT=${MTR_INSTALL_INIT:-}
        [ -n "$PREV_MODE" ] && PREV_FOUND=1
    fi

    # 2. Docker-контейнер
    if have docker && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx 'mtr-app'; then
        PREV_DOCKER=1
        PREV_FOUND=1
        [ -n "$PREV_MODE" ] || PREV_MODE=docker
    fi

    # 3. Службы автозапуска
    if [ -f "/etc/systemd/system/$UNIT_NAME.service" ]; then
        PREV_SYSTEMD=1
        PREV_FOUND=1
        [ -n "$PREV_MODE" ] || PREV_MODE=native
        [ -n "$PREV_INIT" ] || PREV_INIT=systemd
    fi
    for svc in "/opt/etc/init.d/$SERVICE_NAME" "/usr/local/etc/rc.d/$SERVICE_NAME.sh"; do
        if [ -f "$svc" ]; then
            PREV_SYSV=$svc
            PREV_FOUND=1
            [ -n "$PREV_MODE" ] || PREV_MODE=native
            [ -n "$PREV_INIT" ] || PREV_INIT=sysv
        fi
    done

    # 4. Данные в типовых местах (если state-файла нет — например, ставили вручную)
    if [ -z "$PREV_DATA_DIR" ]; then
        for cand in \
            /share/CACHEDEV*_DATA/Container/mtr-data \
            /share/CACHEDEV*_DATA/mtr-data \
            /volume*/docker/mtr-data \
            /volume*/mtr-data \
            /mnt/*/apps/mtr-data \
            /mnt/*/mtr-data \
            /srv/mtr-data \
            /opt/mtr-data
        do
            [ -d "$cand" ] || continue
            if [ -f "$cand/mtr_music.db" ] || [ -f "$cand/secret.key" ]; then
                PREV_DATA_CANDIDATE=$cand
                PREV_FOUND=1
                break
            fi
        done
    fi

    # 5. Каталог, откуда запущен установщик, уже содержит данные рядом
    if [ "$PREV_FOUND" = 0 ] && [ -f "$SRC_DIR/data/mtr_music.db" ]; then
        PREV_DATA_CANDIDATE="$SRC_DIR/data"
        PREV_FOUND=1
    fi

    [ -n "$PREV_DATA_DIR" ] || PREV_DATA_DIR=$PREV_DATA_CANDIDATE
    [ -n "$PREV_APP_DIR" ] || PREV_APP_DIR=""
}

show_existing() {
    step "Найдена предыдущая установка"
    [ -n "$PREV_MODE" ]     && info "режим:          $PREV_MODE"
    [ -n "$PREV_APP_DIR" ]  && info "Код:            $PREV_APP_DIR"
    [ -n "$PREV_DATA_DIR" ] && info "Данные:         $PREV_DATA_DIR"
    [ -n "$PREV_MUSIC_DIR" ] && info "Библиотека:     $PREV_MUSIC_DIR"
    [ -n "$PREV_PORT" ]     && info "Порт:           $PREV_PORT"
    [ "$PREV_DOCKER" = 1 ]  && info "контейнер:      mtr-app (docker)"
    [ "$PREV_SYSTEMD" = 1 ] && info "служба:         $UNIT_NAME.service (systemd)"
    [ -n "$PREV_SYSV" ]     && info "служба:         $PREV_SYSV"
    [ -n "$PREV_DATA_DIR" ] && [ -d "$PREV_DATA_DIR" ] && \
        info "в данных:       $(ls "$PREV_DATA_DIR" 2>/dev/null | tr '\n' ' ')"
}

choose_scenario() {
    while :; do
        printf '\n  Что делаем?\n'
        printf '  %2d) Обновить, сохранив базы и настройки %s(рекомендуется)%s\n' 1 "$c_dim" "$c_reset"
        printf '  %2d) Чистая переустановка, данные удалить\n' 2
        printf '  %2d) Установить в другое место / сменить пути и режим\n' 3
        printf '  %2d) Выйти\n' 4
        if [ "$ASSUME_YES" = 1 ]; then
            sc_ans=1
            printf '  Выбор [1-4]: %s\n' "$sc_ans"
        else
            printf '  Выбор [1-4] (Enter — 1): '
            IFS= read -r sc_ans || sc_ans=""
            [ -n "$sc_ans" ] || sc_ans=1
        fi
        case "$sc_ans" in
            1) SCENARIO=keep;  return 0 ;;
            2) SCENARIO=clean; return 0 ;;
            3) SCENARIO=move;  return 0 ;;
            4) say ""; info "выход без изменений"; exit 0 ;;
            *) printf '    нет такого пункта\n' ;;
        esac
    done
}

# Переносим параметры прошлой установки в текущие переменные
apply_previous_state() {
    [ -n "$PREV_MODE" ]      && MODE=$PREV_MODE
    [ -n "$PREV_APP_DIR" ]   && APP_DIR=$PREV_APP_DIR
    [ -n "$PREV_DATA_DIR" ]  && DATA_DIR=$PREV_DATA_DIR
    [ -n "$PREV_MUSIC_DIR" ] && MUSIC_DIR=$PREV_MUSIC_DIR
    [ -n "$PREV_PORT" ]      && PORT=$PREV_PORT
    [ -n "$PREV_LOW_MEM" ]   && LOW_MEM=$PREV_LOW_MEM
    [ -n "$PREV_INIT" ]      && INIT_TYPE=$PREV_INIT
}

# Защита от rm -rf по корню и по томам целиком
is_safe_target() {
    st_path=$1
    [ -n "$st_path" ] || return 1
    case "$st_path" in
        /|/mnt|/media|/srv|/share|/volume?|/volume??|/Volume?|/Volume??|/home|/root|/etc|/usr|/opt|/var|/tmp|/data|/music)
            return 1 ;;
    esac
    [ ${#st_path} -ge 6 ] || return 1
    return 0
}

wipe_data() {
    wd_dir=$1
    # Пустой путь раньше приводил к «mkdir: can't create directory ''» — проверяем до любых действий.
    [ -n "$wd_dir" ] || die "каталог данных не определён — очистка отменена, данные не тронуты"
    case "$wd_dir" in
        /*) : ;;
        *)  die "каталог данных должен быть абсолютным путём, а получено «$wd_dir»" ;;
    esac
    if [ ! -d "$wd_dir" ]; then
        mkdir -p "$wd_dir" || die "не удалось создать $wd_dir"
        return 0
    fi
    if [ -z "$(ls -A "$wd_dir" 2>/dev/null)" ]; then
        return 0
    fi
    if ! is_safe_target "$wd_dir"; then
        die "отказ: $wd_dir выглядит как системный путь, удаление запрещено"
    fi

    warn "будут удалены базы, ключ шифрования и кэш обложек в $wd_dir"
    if confirm "Сделать резервную копию перед удалением?" yes; then
        wd_ts=$(date +%Y%m%d-%H%M%S)
        BACKUP_PATH="${wd_dir}.bak.${wd_ts}"
        wd_size=$(du -sh "$wd_dir" 2>/dev/null | awk '{print $1}')
        info "копирую БД:   $wd_dir"
        info "            -> $BACKUP_PATH$( [ -n "$wd_size" ] && printf ' (%s)' "$wd_size" )"
        cp -a "$wd_dir" "$BACKUP_PATH" 2>/dev/null || die "не удалось скопировать $wd_dir в $BACKUP_PATH"
        ok "БД сохранена: $wd_dir -> $BACKUP_PATH"
    else
        if ! confirm "Удалить данные без возможности восстановления?" no; then
            die "отменено пользователем"
        fi
        BACKUP_PATH=""
    fi
    rm -rf "$wd_dir" || die "не удалось удалить $wd_dir"
    mkdir -p "$wd_dir" || die "не удалось создать $wd_dir"
}

# ============================================================================
# Выбор режима
# ============================================================================

choose_mode() {
    mdv_docker_note="Docker недоступен"
    [ "$HAVE_DOCKER" = 1 ] && mdv_docker_note="найден: $COMPOSE_CMD"

    while :; do
        printf '\n  Режим развёртывания:\n'
        printf '  %2d) Docker (рекомендуется для TrueNAS, Linux, NAS от 4 ГБ RAM) — %s\n' 1 "$mdv_docker_note"
        printf '  %2d) Нативно, без Docker (рекомендуется для 1–2 ГБ RAM и проприетарных NAS)\n' 2
        if [ "$PREV_DOCKER" = 1 ] && [ "$SCENARIO" = clean ]; then
            info "сейчас установлен Docker-контейнер mtr-app: можно остаться на Docker или перейти на нативный режим"
            info "при переходе контейнер mtr-app удаляется, базы и настройки в $DATA_DIR остаются на месте"
        fi
        if [ "$RAM_MB" -gt 0 ] 2>/dev/null && [ "$RAM_MB" -le 2048 ]; then
            info "RAM ${RAM_MB} МБ: для нативного режима будет включён MTR_LOW_MEM=1"
        fi
        # DEF_MODE хранит имя режима, в меню — номера: переводим, иначе «нет такого пункта».
        case "$DEF_MODE" in
            docker) mdv_def=1 ;;
            native) mdv_def=2 ;;
            *)      mdv_def=1 ;;
        esac
        if [ "$ASSUME_YES" = 1 ]; then
            mdv_ans=$mdv_def
            printf '  Выбор [1-2]: %s\n' "$mdv_ans"
        else
            printf '  Выбор [1-2] (Enter — %s): ' "$mdv_def"
            IFS= read -r mdv_ans || mdv_ans=""
            [ -n "$mdv_ans" ] || mdv_ans=$mdv_def
        fi
        case "$mdv_ans" in
            1) MODE=docker ;;
            2) MODE=native ;;
            *) printf '    нет такого пункта\n'; continue ;;
        esac
        if [ "$MODE" = docker ] && [ "$HAVE_DOCKER" != 1 ]; then
            warn "Docker не найден или демон не отвечает"
            if ! confirm "Всё равно продолжить в режиме Docker?" no; then continue; fi
        fi
        return 0
    done
}

decide_low_mem() {
    if [ "$RAM_MB" -gt 0 ] 2>/dev/null && [ "$RAM_MB" -le 2048 ]; then
        LOW_MEM=1
        ok "RAM ${RAM_MB} МБ — включаем MTR_LOW_MEM=1 (worker внутри веб-процесса, кэш SQLite 8 МБ)"
    else
        LOW_MEM=0
        [ "$RAM_MB" -gt 0 ] && ok "RAM ${RAM_MB} МБ — обычный режим (MTR_LOW_MEM=0)"
        [ "$RAM_MB" = 0 ] && warn "объём RAM определить не удалось — обычный режим (MTR_LOW_MEM=0)"
    fi
}

# ============================================================================
# Установка: Docker
# ============================================================================

write_compose_override() {
    co_file="$APP_DIR/docker-compose.override.yml"
    cat > "$co_file" <<EOF
# Сгенерировано install.sh $(date +%Y-%m-%d\ %H:%M:%S)
# Базовый docker-compose.yml не меняется: здесь только выбранные пути и порт.
services:
  mtr:
    container_name: mtr-app
    ports:
      - "${PORT}:4533"
    environment:
      MTR_MUSIC_DIR: /music
      MTR_DATA_DIR: /data
      MTR_IPC_DIR: /dev/shm/mtr-ipc
      MTR_PORT: "4533"
      MTR_LOW_MEM: "${LOW_MEM}"
    volumes:
      - "${MUSIC_DIR}:/music:ro"
      - "${DATA_DIR}:/data"
    tmpfs:
      - /dev/shm:rw,noexec,nosuid,size=64m
EOF
    ok "docker-compose.override.yml: music=$MUSIC_DIR data=$DATA_DIR port=$PORT low_mem=$LOW_MEM"
}

install_docker() {
    [ "$HAVE_DOCKER" = 1 ] || die "Docker недоступен: установите docker и docker compose"

    mkdir -p "$DATA_DIR" || die "не удалось создать $DATA_DIR"
    # В образе сервер работает от uid 1000: даём ему владение состоянием.
    if ! chown -R 1000:1000 "$DATA_DIR" 2>/dev/null; then
        warn "не удалось сменить владельца $DATA_DIR на 1000:1000 —"
        warn "если контейнер не сможет писать в /data, выполните вручную: chown -R 1000:1000 $DATA_DIR"
    fi

    write_compose_override

    if [ "$SCENARIO" = keep ] || [ "$SCENARIO" = move ]; then
        info "останавливаем прежний контейнер (данные на томе не трогаем)"
    fi

    cd "$APP_DIR" || die "не удалось перейти в $APP_DIR"
    # Пересоздаём контейнер начисто: состояние всё равно в $DATA_DIR на хосте.
    if docker ps -a --format '{{.Names}}' | grep -qx 'mtr-app'; then
        docker rm -f mtr-app >/dev/null 2>&1 || true
    fi

    step "Сборка образа и запуск контейнера"
    $COMPOSE_CMD -f docker-compose.yml -f docker-compose.override.yml up -d --build \
        || die "docker compose up завершился ошибкой (см. вывод выше)"
    ok "контейнер mtr-app запущен"
}

# ============================================================================
# Установка: нативно
# ============================================================================

pick_python() {
    PYTHON_BIN=""
    for pc_bin in /opt/bin/python3 /usr/bin/python3 /usr/local/bin/python3 /opt/bin/python; do
        [ -x "$pc_bin" ] || continue
        if "$pc_bin" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' >/dev/null 2>&1; then
            PYTHON_BIN=$pc_bin
            break
        fi
    done
    if [ -z "$PYTHON_BIN" ] && have python3; then
        if python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' >/dev/null 2>&1; then
            PYTHON_BIN=$(command -v python3)
        fi
    fi

    if [ -z "$PYTHON_BIN" ]; then
        warn "Python 3.10+ не найден"
        if have opkg; then
            if confirm "Установить python3 через opkg (Entware)?" yes; then
                opkg update >/dev/null 2>&1 || true
                opkg install python3 python3-pip python3-venv >/dev/null 2>&1 || \
                    opkg install python3 python3-pip >/dev/null 2>&1 || true
                for pc_bin in /opt/bin/python3 /opt/bin/python; do
                    [ -x "$pc_bin" ] && PYTHON_BIN=$pc_bin && break
                done
            fi
        fi
    fi
    [ -n "$PYTHON_BIN" ] || die "нужен Python 3.10 или новее (пакет python3)"
    ok "Python: $PYTHON_BIN ($("$PYTHON_BIN" -V 2>&1))"
}

install_system_packages() {
    # На малой RAM компиляция cryptography/Pillow почти гарантированно валит OOM.
    # Поэтому сначала пробуем готовые пакеты системы.
    if have opkg; then
        step "Пакеты Entware"
        if confirm "Поставить системные пакеты через opkg (python3, python3-pip, cryptography, pillow, ffmpeg)?" yes; then
            opkg update >/dev/null 2>&1 || true
            for pkg in python3 python3-pip python3-cryptography python3-pillow ffmpeg; do
                if opkg status "$pkg" >/dev/null 2>&1; then
                    ok "$pkg уже установлен"
                else
                    if opkg install "$pkg" >/dev/null 2>&1; then ok "$pkg установлен"
                    else warn "$pkg поставить не удалось (продолжаем)"; fi
                fi
            done
        fi
        return 0
    fi

    if have apt-get; then
        if ! dpkg -s python3-venv >/dev/null 2>&1; then
            warn "нет python3-venv — venv может не создаться"
            info "поставьте: sudo apt-get install -y python3-venv ffmpeg"
        fi
    fi
    if ! have ffmpeg; then
        warn "ffmpeg не найден — транскодирование работать не будет"
        case "$NAS_TYPE" in
            synology) info "DSM: opkg install ffmpeg (Entware) или пакет ffmpeg из Центра пакетов" ;;
            qnap)     info "QTS: установите ffmpeg через Entware (opkg install ffmpeg)" ;;
            *)        info "поставьте: apt-get install -y ffmpeg" ;;
        esac
    fi
}

prepare_python_env() {
    VENV_DIR="$APP_DIR/venv"
    LIBS_DIR="$APP_DIR/pylibs"
    VENV_MODE=venv

    if ! "$PYTHON_BIN" -c 'import venv' >/dev/null 2>&1; then
        warn "модуль venv отсутствует — ставим зависимости в $LIBS_DIR (--target)"
        VENV_MODE=target
        mkdir -p "$LIBS_DIR"
        return 0
    fi

    if [ -d "$VENV_DIR" ] && [ "$REBUILD_VENV" = 1 ]; then
        info "пересоздаём venv"
        rm -rf "$VENV_DIR"
    fi

    if [ ! -x "$VENV_DIR/bin/python" ]; then
        info "создаём venv --system-site-packages (видит пакеты opkg/системы — не нужно собирать колёса)"
        if ! "$PYTHON_BIN" -m venv --system-site-packages "$VENV_DIR" >/dev/null 2>&1; then
            warn "venv создать не удалось — ставим зависимости в $LIBS_DIR (--target)"
            VENV_MODE=target
            mkdir -p "$LIBS_DIR"
            return 0
        fi
    fi

    if ! "$VENV_DIR/bin/python" -m pip --version >/dev/null 2>&1; then
        "$VENV_DIR/bin/python" -m ensurepip --upgrade >/dev/null 2>&1 || true
    fi
    if ! "$VENV_DIR/bin/python" -m pip --version >/dev/null 2>&1; then
        warn "pip в venv недоступен — ставим зависимости в $LIBS_DIR (--target)"
        VENV_MODE=target
        mkdir -p "$LIBS_DIR"
        return 0
    fi
    ok "venv: $VENV_DIR"
}

pip_run() {
    if [ "$VENV_MODE" = venv ]; then
        "$VENV_DIR/bin/python" -m pip install --no-cache-dir --disable-pip-version-check "$@"
    else
        "$PYTHON_BIN" -m pip install --no-cache-dir --disable-pip-version-check --target "$LIBS_DIR" "$@"
    fi
}

install_requirements() {
    step "Зависимости Python"

    [ -f "$APP_DIR/requirements.txt" ] || die "нет $APP_DIR/requirements.txt"

    # watchfiles тянет Rust-модуль: на проприетарных NAS он часто не собирается
    # и валит установку OOM. Ставим её отдельно и не считаем обязательной —
    # без неё приложение переходит на периодический скан.
    grep -v '^[[:space:]]*watchfiles' "$APP_DIR/requirements.txt" > "$APP_DIR/requirements.native.txt"

    if pip_run -r "$APP_DIR/requirements.native.txt"; then
        ok "основные зависимости установлены"
    else
        warn "установка не удалась — пробуем без изоляции сборки"
        if pip_run --no-build-isolation -r "$APP_DIR/requirements.native.txt"; then
            ok "зависимости установлены (--no-build-isolation)"
        else
            warn "полный набор собрать не удалось; пробуем минимальный"
            pip_run fastapi uvicorn aiosqlite mutagen websockets || \
                die "не удалось установить даже минимальный набор — проверьте pip и сеть"
            warn "Pillow/cryptography берутся из системы (opkg/apt), иначе обложки и пароли не заработают"
        fi
    fi

    if pip_run --only-binary=:all: watchfiles >/dev/null 2>&1; then
        ok "watchfiles установлен (inotify-наблюдение за библиотекой)"
    else
        warn "watchfiles не установлен — будет периодический скан (это штатный режим)"
    fi
}

write_launcher() {
    if [ "$VENV_MODE" = venv ]; then
        rl_python="$VENV_DIR/bin/python"
    else
        rl_python="$PYTHON_BIN"
    fi

    cat > "$APP_DIR/run-server.sh" <<EOF
#!/bin/sh
# Запуск MTR Music Server в нативном режиме. Файл создан install.sh.
# Лог живёт в RAM: /dev/shm (или /tmp), с ротацией по размеру — диск не тревожим.
APP_DIR="$APP_DIR"
LIBS_DIR="$LIBS_DIR"
PYTHON_BIN="$rl_python"
LOG_FILE="\${MTR_LOG_FILE:-$LOG_IN_SHM}"

if ! ( : >> "\$LOG_FILE" ) 2>/dev/null; then
    LOG_FILE="/tmp/mtr-server.log"
fi

if [ -f "\$LOG_FILE" ]; then
    size=\$(wc -c < "\$LOG_FILE" 2>/dev/null || echo 0)
    if [ "\${size:-0}" -gt $MAX_LOG_BYTES ] 2>/dev/null; then
        tail -c 1048576 "\$LOG_FILE" > "\$LOG_FILE.rot" 2>/dev/null && mv "\$LOG_FILE.rot" "\$LOG_FILE"
    fi
fi

cd "\$APP_DIR" || exit 1
export PYTHONPATH="\$APP_DIR\$([ -d "\$LIBS_DIR" ] && printf ':%s' "\$LIBS_DIR")\${PYTHONPATH:+:\$PYTHONPATH}"
export PYTHONUNBUFFERED=1
export PYTHONDONTWRITEBYTECODE=1
exec "\$PYTHON_BIN" -m app.server >>"\$LOG_FILE" 2>&1
EOF
    chmod +x "$APP_DIR/run-server.sh"
    ok "лаунчер: $APP_DIR/run-server.sh (лог $LOG_IN_SHM)"
}

env_lines() {
    printf 'MTR_MUSIC_DIR=%s\n' "$MUSIC_DIR"
    printf 'MTR_DATA_DIR=%s\n' "$DATA_DIR"
    printf 'MTR_IPC_DIR=%s\n' "/dev/shm/mtr-ipc"
    printf 'MTR_PORT=%s\n' "$PORT"
    printf 'MTR_LOW_MEM=%s\n' "$LOW_MEM"
    printf 'MTR_LOG_LEVEL=%s\n' "INFO"
}

write_systemd_unit() {
    su_path="/etc/systemd/system/$UNIT_NAME.service"
    env_lines > /tmp/mtr-env.$$
    {
        printf '[Unit]\n'
        printf 'Description=%s\n' "$APP_NAME"
        printf 'Documentation=file://%s/README.md\n' "$APP_DIR"
        printf 'After=network-online.target\n'
        printf 'Wants=network-online.target\n\n'
        printf '[Service]\n'
        printf 'Type=simple\n'
        printf 'WorkingDirectory=%s\n' "$APP_DIR"
        printf 'Environment="PATH=/opt/bin:/opt/sbin:/usr/local/bin:/usr/bin:/bin"\n'
        printf 'Environment="PYTHONUNBUFFERED=1"\n'
        while IFS= read -r sl_line; do
            printf 'Environment="%s"\n' "$(sdq "$sl_line")"
        done < /tmp/mtr-env.$$
        printf 'ExecStart=%s/run-server.sh\n' "$APP_DIR"
        printf 'Restart=on-failure\n'
        printf 'RestartSec=5\n'
        printf 'TimeoutStopSec=30\n'
        printf 'KillSignal=SIGINT\n'
        printf 'KillMode=mixed\n'
        printf 'Nice=5\n\n'
        printf '[Install]\n'
        printf 'WantedBy=multi-user.target\n'
    } > "$su_path" || die "не удалось записать $su_path"
    rm -f /tmp/mtr-env.$$

    systemctl daemon-reload >/dev/null 2>&1 || true
    ok "служба: $su_path"
}

# SysV-скрипт для Entware (/opt/etc/init.d) и Synology rc.d (/usr/local/etc/rc.d)
write_sysv_service() {
    sv_path=$1
    sv_pidfile="/var/run/mtr-music-server.pid"
    case "$NAS_TYPE" in
        qnap|asustor) sv_pidfile="/opt/var/run/mtr-music-server.pid" ;;
        synology)     sv_pidfile="/var/run/mtr-music-server.pid" ;;
    esac
    mkdir -p "$(dirname "$sv_pidfile")" 2>/dev/null || sv_pidfile="/tmp/mtr-music-server.pid"

    env_lines > /tmp/mtr-env.$$

    {
        printf '#!/bin/sh\n'
        printf '# %s — стартовый скрипт (создан install.sh)\n' "$APP_NAME"
        printf '### BEGIN INIT INFO\n'
        printf '# Provides:          mtr-music-server\n'
        printf '# Required-Start:    $network\n'
        printf '# Default-Start:     2 3 4 5\n'
        printf '# Default-Stop:      0 1 6\n'
        printf '# Short-Description: %s\n' "$APP_NAME"
        printf '### END INIT INFO\n\n'
        printf 'ENABLED=yes\n'
        printf 'DESC="%s"\n' "$APP_NAME"
        printf 'APP_DIR="%s"\n' "$APP_DIR"
        printf 'PID_FILE="%s"\n' "$sv_pidfile"
        printf 'PATH=/opt/bin:/opt/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin\n'
        printf 'export PATH\n'
        while IFS= read -r sv_line; do
            printf 'export %s\n' "$(shq "$sv_line")"
        done < /tmp/mtr-env.$$
        printf 'export PYTHONUNBUFFERED=1\n\n'
        printf 'start_service() {\n'
        printf '    if [ -f "$PID_FILE" ]; then\n'
        printf '        pid=$(cat "$PID_FILE" 2>/dev/null)\n'
        printf '        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then\n'
        printf '            echo "$DESC уже запущен (pid $pid)"\n'
        printf '            return 0\n'
        printf '        fi\n'
        printf '    fi\n'
        printf '    mkdir -p "$(dirname "$PID_FILE")" 2>/dev/null\n'
        printf '    cd "$APP_DIR" || exit 1\n'
        printf '    "$APP_DIR/run-server.sh" &\n'
        printf '    echo $! > "$PID_FILE"\n'
        printf '    echo "$DESC запущен (pid $(cat "$PID_FILE"))"\n'
        printf '}\n\n'
        printf 'stop_service() {\n'
        printf '    if [ ! -f "$PID_FILE" ]; then echo "$DESC не запущен"; return 0; fi\n'
        printf '    pid=$(cat "$PID_FILE" 2>/dev/null)\n'
        printf '    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then\n'
        printf '        kill -INT "$pid" 2>/dev/null\n'
        printf '        i=0\n'
        printf '        while kill -0 "$pid" 2>/dev/null && [ $i -lt 30 ]; do sleep 1; i=$((i+1)); done\n'
        printf '        kill -0 "$pid" 2>/dev/null && kill -TERM "$pid" 2>/dev/null\n'
        printf '    fi\n'
        printf '    rm -f "$PID_FILE"\n'
        printf '    echo "$DESC остановлен"\n'
        printf '}\n\n'
        printf 'case "$1" in\n'
        printf '    start)   start_service ;;\n'
        printf '    stop)    stop_service ;;\n'
        printf '    restart) stop_service; sleep 1; start_service ;;\n'
        printf '    status)\n'
        printf '        if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then\n'
        printf '            echo "$DESC работает (pid $(cat "$PID_FILE"))"\n'
        printf '        else echo "$DESC не запущен"; fi ;;\n'
        printf '    *) echo "Использование: $0 {start|stop|restart|status}"; exit 1 ;;\n'
        printf 'esac\n'
    } > "$sv_path" || die "не удалось записать $sv_path"

    rm -f /tmp/mtr-env.$$
    chmod +x "$sv_path"
    ok "служба: $sv_path"
}

install_service() {
    case "$INIT_TYPE" in
        systemd)
            write_systemd_unit
            systemctl enable "$UNIT_NAME" >/dev/null 2>&1 || warn "не удалось включить автозапуск $UNIT_NAME"
            systemctl restart "$UNIT_NAME" || die "не удалось запустить $UNIT_NAME (journalctl -u $UNIT_NAME -n 50)"
            ok "автозапуск: systemd ($UNIT_NAME)"
            ;;
        sysv)
            case "$NAS_TYPE" in
                synology) write_sysv_service "/usr/local/etc/rc.d/$SERVICE_NAME.sh" ;;
                *)        write_sysv_service "/opt/etc/init.d/$SERVICE_NAME" ;;
            esac
            if [ "$NAS_TYPE" = synology ]; then
                "/usr/local/etc/rc.d/$SERVICE_NAME.sh" start >/dev/null 2>&1 || die "служба не запустилась"
            else
                "/opt/etc/init.d/$SERVICE_NAME" start >/dev/null 2>&1 || die "служба не запустилась"
            fi
            ok "автозапуск: SysV init.d"
            ;;
        *)
            warn "система инициализации не найдена — автозапуск не настроен"
            info "запуск вручную: $APP_DIR/run-server.sh &"
            ;;
    esac
}

stop_previous_service() {
    if [ "$PREV_DOCKER" = 1 ] && have docker; then
        info "останавливаем контейнер mtr-app"
        docker stop mtr-app >/dev/null 2>&1 || true
    fi
    if [ "$PREV_SYSTEMD" = 1 ] && have systemctl; then
        info "останавливаем $UNIT_NAME.service"
        systemctl stop "$UNIT_NAME" >/dev/null 2>&1 || true
    fi
    if [ -n "$PREV_SYSV" ] && [ -x "$PREV_SYSV" ]; then
        info "останавливаем $PREV_SYSV"
        "$PREV_SYSV" stop >/dev/null 2>&1 || true
    fi
}

# Копирование кода из архива в целевой каталог (venv и data не трогаем)
sync_code() {
    sc_src=$1
    sc_dst=$2
    [ "$sc_src" = "$sc_dst" ] && return 0
    [ -n "$sc_dst" ] || die "пустой каталог установки"

    mkdir -p "$sc_dst" || die "не удалось создать $sc_dst"

    # Старый код удаляем целиком: иначе остаются модули, которых уже нет в проекте.
    if [ -d "$sc_dst/app" ] && [ "$sc_dst" != "/" ]; then
        rm -rf "$sc_dst/app"
    fi

    for sc_item in app scripts tests requirements.txt requirements-dev.txt \
                   docker-compose.yml Dockerfile .dockerignore pytest.ini \
                   README.md FEATURES.md LICENSE install.sh install-in-docker.sh
    do
        [ -e "$sc_src/$sc_item" ] || continue
        if [ -d "$sc_src/$sc_item" ]; then
            mkdir -p "$sc_dst/$sc_item"
            cp -a "$sc_src/$sc_item/." "$sc_dst/$sc_item/" 2>/dev/null || die "копирование $sc_item не удалось"
        else
            cp -a "$sc_src/$sc_item" "$sc_dst/$sc_item" 2>/dev/null || die "копирование $sc_item не удалось"
        fi
    done
    ok "код обновлён: $sc_dst"
}

install_native() {
    step "Нативная установка"
    # Переезд с Docker на нативный режим: контейнер больше не нужен, данные лежат в $DATA_DIR.
    if [ "$PREV_DOCKER" = 1 ] && have docker; then
        info "удаляем контейнер mtr-app: дальше сервер работает нативно"
        docker rm -f mtr-app >/dev/null 2>&1 || true
        ok "контейнер mtr-app удалён (образ и данные в $DATA_DIR не тронуты)"
    fi
    pick_python
    install_system_packages
    prepare_python_env
    install_requirements
    write_launcher
    install_service
}

# ============================================================================
# State-файл и вспомогательная команда mtr-ctl
# ============================================================================

save_state() {
    cat > "$STATE_FILE" <<EOF
# Состояние установки MTR Music Server. Файл создан install.sh, можно удалить.
MTR_INSTALL_MODE=$MODE
MTR_INSTALL_APP_DIR=$(shq "$APP_DIR")
MTR_INSTALL_MUSIC_DIR=$(shq "$MUSIC_DIR")
MTR_INSTALL_DATA_DIR=$(shq "$DATA_DIR")
MTR_INSTALL_PORT=$PORT
MTR_INSTALL_LOW_MEM=$LOW_MEM
MTR_INSTALL_INIT=$INIT_TYPE
MTR_INSTALL_NAS=$NAS_TYPE
MTR_INSTALL_DATE="$(date +%Y-%m-%d\ %H:%M:%S)"
EOF
    ok "состояние записано: $STATE_FILE"
}

install_helper() {
    hb_dir=/usr/local/bin
    if [ "$INIT_TYPE" = sysv ] && [ "$NAS_TYPE" != synology ] && [ -d /opt/bin ]; then
        hb_dir=/opt/bin
    fi
    mkdir -p "$hb_dir" 2>/dev/null || { warn "не удалось создать $hb_dir"; return 0; }
    hb_file="$hb_dir/mtr-ctl"

    case "$INIT_TYPE" in
        systemd) hb_call="systemctl \"\$@\" $UNIT_NAME" ; hb_kind=systemd ;;
        sysv)
            case "$NAS_TYPE" in
                synology) hb_svc="/usr/local/etc/rc.d/$SERVICE_NAME.sh" ;;
                *)        hb_svc="/opt/etc/init.d/$SERVICE_NAME" ;;
            esac
            hb_call="\"$hb_svc\" \"\$@\"" ; hb_kind=sysv ;;
        *) hb_call="echo 'автозапуск не настроен'" ; hb_kind=none ;;
    esac

    cat > "$hb_file" <<EOF
#!/bin/sh
# mtr-ctl — управление MTR Music Server (создан install.sh)
MODE="$MODE"
PORT="$PORT"
LOG_FILE="$LOG_IN_SHM"
APP_DIR="$APP_DIR"

case "\$1" in
    start|stop|restart|status)
        if [ "$hb_kind" = none ]; then
            echo "Автозапуск не настроен. Ручной запуск: \$APP_DIR/run-server.sh &"
            exit 0
        fi
        $hb_call
        ;;
    logs)
        [ -f "\$LOG_FILE" ] || LOG_FILE="/tmp/mtr-server.log"
        exec tail -n 200 -f "\$LOG_FILE"
        ;;
    url)
        echo "http://127.0.0.1:\$PORT"
        ;;
    info)
        echo "режим:     \$MODE"
        echo "код:       \$APP_DIR"
        echo "данные:    $DATA_DIR"
        echo "музыка:    $MUSIC_DIR (только чтение)"
        echo "порт:      \$PORT"
        echo "лог:       \$LOG_FILE"
        ;;
    *)
        echo "Использование: mtr-ctl {start|stop|restart|status|logs|url|info}"
        exit 1
        ;;
esac
EOF
    chmod +x "$hb_file" 2>/dev/null || true
    ok "команда управления: $hb_file"
}

# ============================================================================
# Проверка и отчёт
# ============================================================================

verify_install() {
    step "Проверка"

    vi_waited=0
    vi_ok=0
    while [ "$vi_waited" -lt 30 ]; do
        if http_ok "http://127.0.0.1:$PORT/healthz"; then
            vi_ok=1
            break
        fi
        # контейнер мог упасть сразу — не ждём зря
        if [ "$MODE" = docker ] && have docker; then
            vi_state=$(docker inspect -f '{{.State.Status}}' mtr-app 2>/dev/null || echo "")
            if [ "$vi_state" = exited ] || [ "$vi_state" = dead ]; then break; fi
        fi
        sleep 1
        vi_waited=$((vi_waited + 1))
        if [ "$vi_waited" -eq 5 ] || [ "$vi_waited" -eq 15 ]; then
            printf '  %s... ждём готовности (%d с)%s\n' "$c_dim" "$vi_waited" "$c_reset"
        fi
    done

    if [ "$vi_ok" = 1 ]; then
        ok "сервер отвечает на 127.0.0.1:$PORT (за ${vi_waited} с)"
        return 0
    fi

    warn "сервер не ответил за 30 секунд"
    if [ "$MODE" = docker ] && have docker; then
        info "статус контейнера:"
        docker ps -a --filter name=mtr-app --format '  {{.Names}}  {{.Status}}' 2>/dev/null || true
        info "последние строки лога:"
        docker logs --tail 30 mtr-app 2>&1 | sed 's/^/    /' || true
    else
        info "последние строки лога:"
        if [ -f "$LOG_IN_SHM" ]; then tail -n 30 "$LOG_IN_SHM" | sed 's/^/    /'
        elif [ -f /tmp/mtr-server.log ]; then tail -n 30 /tmp/mtr-server.log | sed 's/^/    /'
        else info "(лог пуст или файл ещё не создан)"; fi
    fi
    return 1
}

local_ips() {
    if have hostname && hostname -I >/dev/null 2>&1; then
        hostname -I 2>/dev/null | tr ' ' '\n' | grep -v '^$' | head -5
    elif have ip; then
        ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -5
    elif have ifconfig; then
        ifconfig 2>/dev/null | awk '/inet /{print $2}' | grep -v '127.0.0.1' | head -5
    fi
}

report() {
    vi_rc=$1
    say ""
    say "=================================================================="
    printf '%s %s %s%s\n' "$c_bold" "$APP_NAME" "v$APP_VERSION" "$c_reset"
    say "=================================================================="
    kv "сценарий"      "$SCENARIO"
    kv "режим"         "$MODE$( [ "$MODE" = native ] && printf ' (%s)' "$INIT_TYPE" )"
    kv "инициализация" "$INIT_TYPE"
    kv "код"           "$APP_DIR"
    kv "данные"        "$DATA_DIR"
    kv "музыка"        "$MUSIC_DIR (только чтение)"
    kv "порт"          "$PORT"
    kv "MTR_LOW_MEM"   "$LOW_MEM"
    kv "источники"     "$SRC_DIR"
    if [ "$MODE" = docker ]; then kv "docker" "$COMPOSE_CMD"; fi
    kv "система"       "$OS_PRETTY ($ARCH, $NAS_NAME, ${RAM_MB} МБ)"
    say ""
    if [ "$vi_rc" = 1 ]; then
        printf '  %sСервер не ответил — смотрите лог выше.%s\n' "$c_yel" "$c_reset"
    fi
    printf '  Открыть:  %shttp://%s:%s%s\n' "$c_cyan" "$(local_ips | head -1 | sed 's/^$/127.0.0.1/')" "$PORT" "$c_reset"
    say   "  Локально: http://127.0.0.1:$PORT"

    say ""
    say "  Управление:"
    case "$INIT_TYPE" in
        systemd)
            info "systemctl status  $UNIT_NAME"
            info "systemctl restart $UNIT_NAME"
            info "journalctl -u $UNIT_NAME -f     (или: mtr-ctl logs)"
            ;;
        sysv)
            case "$NAS_TYPE" in
                synology) svc_show="/usr/local/etc/rc.d/$SERVICE_NAME.sh" ;;
                *)        svc_show="/opt/etc/init.d/$SERVICE_NAME" ;;
            esac
            info "$svc_show restart"
            info "mtr-ctl logs     (лог в RAM: $LOG_IN_SHM)"
            ;;
        *)
            info "$APP_DIR/run-server.sh &"
            info "лог: $LOG_IN_SHM"
            ;;
    esac
    if [ "$MODE" = docker ]; then
        info "cd $APP_DIR && $COMPOSE_CMD logs -f --tail 100"
        info "cd $APP_DIR && $COMPOSE_CMD restart"
    fi

    say ""
    if [ -n "$BACKUP_PATH" ]; then
        printf '  %sРезервная копия старых данных: %s%s\n' "$c_grn" "$BACKUP_PATH" "$c_reset"
        info "вернуть данные: остановить сервис и скопировать файлы обратно"
    fi
    info "Первый вход: страница создаст администратора, пароль нигде не хранится"
    say ""
}

# ============================================================================
# Итоговое подтверждение
# ============================================================================

confirm_summary() {
    step "Итог"
    kv "сценарий"      "$SCENARIO"
    kv "режим"         "$MODE$( [ "$MODE" = native ] && printf ' (%s)' "$INIT_TYPE" )"
    kv "код"           "$APP_DIR"
    kv "музыка"        "$MUSIC_DIR (только чтение)"
    kv "данные"        "$DATA_DIR"
    kv "порт"          "$PORT"
    kv "MTR_LOW_MEM"   "$LOW_MEM"
    if [ -n "$BACKUP_PATH" ]; then kv "резервная копия" "$BACKUP_PATH"; fi
    say ""
    if ! confirm "Начинаем установку?" yes; then
        die "отменено пользователем"
    fi
}

# ============================================================================
# main
# ============================================================================

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --mode)      MODE=${2:-}; shift 2 ;;
            --mode=*)    MODE=${1#*=}; shift ;;
            --music|--music-dir) MUSIC_DIR=${2:-}; shift 2 ;;
            --music=*|--music-dir=*) MUSIC_DIR=${1#*=}; shift ;;
            --data|--data-dir)   DATA_DIR=${2:-}; shift 2 ;;
            --data=*|--data-dir=*) DATA_DIR=${1#*=}; shift ;;
            --app-dir)   APP_DIR=${2:-}; shift 2 ;;
            --app-dir=*) APP_DIR=${1#*=}; shift ;;
            --port)      PORT=${2:-}; shift 2 ;;
            --port=*)    PORT=${1#*=}; shift ;;
            --low-mem)   LOW_MEM=${2:-}; shift 2 ;;
            --low-mem=*) LOW_MEM=${1#*=}; shift ;;
            --reinstall) SCENARIO=${2:-}; shift 2 ;;
            --reinstall=*) SCENARIO=${1#*=}; shift ;;
            -y|--yes)    ASSUME_YES=1; shift ;;
            -h|--help)   usage; exit 0 ;;
            *)           die "неизвестный аргумент: $1 (см. --help)" ;;
        esac
    done

    case "${MODE:-}" in ''|docker|native) : ;; *) die "--mode: только docker или native" ;; esac
    case "${SCENARIO:-}" in ''|keep|clean|move) : ;; *) die "--reinstall: только keep, clean или move" ;; esac
    case "${LOW_MEM:-}" in ''|0|1) : ;; *) die "--low-mem: только 0 или 1" ;; esac
}

need_root() {
    [ "$(id -u)" = 0 ] && return 0
    if have sudo; then
        info "для установки нужны права root — перезапуск через sudo"
        exec sudo -E sh "$0" "$@"
    fi
    die "запустите от root: sudo sh $0"
}

banner() {
    APP_VERSION=$(app_version)
    say ""
    # Арт: три буквы M T R по 10 колонок, между буквами ровно 2 пробела — всего 34.
    MTR_ART='██      ██  ██████████  ██████████
███    ███      ██      ██      ██
████  ████      ██      ██████████
██  ██  ██      ██      ██  ██
██      ██      ██      ██    ██
██      ██      ██      ██      ██'
    # Сначала имя продукта, под ним арт, под артом — версия приложения.
    printf '%s%s%s\n' "$c_bold" "$APP_NAME" "$c_reset"
    printf '%s\n' "$c_cyan"
    printf '%s\n' "$MTR_ART"
    printf '%s%s\n' "$c_dim" "$(center "версия $APP_VERSION")"
    printf '%s\n\n' "$c_reset"
}

show_environment() {
    step "Окружение"
    info "система:      $OS_PRETTY ($OSTYPE)"
    info "архитектура:  $ARCH"
    info "платформа:    $NAS_NAME"
    info "RAM:          ${RAM_MB} МБ"
    # MEM: 2048 -> совет
    if [ "$RAM_MB" -gt 0 ] 2>/dev/null && [ "$RAM_MB" -le 2048 ]; then
        warn "мало памяти: рекомендуется нативный режим с MTR_LOW_MEM=1"
    elif [ "$RAM_MB" -gt 0 ]; then
        info "Docker:       $( [ "$HAVE_DOCKER" = 1 ] && echo "$COMPOSE_CMD" || echo 'не найден' )"
    fi
    info "инициализация: $INIT_TYPE"
    info "исходники:    $SRC_DIR"
}

main() {
    parse_args "$@"

    # Каталог скрипта = каталог исходников
    SCRIPT_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd) || die "не удалось определить каталог скрипта"
    [ -f "$SCRIPT_DIR/app/main.py" ] || die "рядом со скриптом нет app/main.py — распакуйте архив целиком"
    SRC_DIR=$SCRIPT_DIR

    banner
    need_root "$@"

    detect_os
    detect_ram
    detect_nas
    detect_docker
    detect_init
    collect_volumes
    show_environment

    detect_existing
    if [ "$PREV_FOUND" = 1 ]; then
        show_existing
    else
        step "Предыдущая установка не найдена — установка с нуля"
    fi

    if [ "$PREV_FOUND" = 1 ] && [ -z "$SCENARIO" ]; then
        choose_scenario
    fi
    [ -n "${SCENARIO:-}" ] || SCENARIO=move

    case "$SCENARIO" in
        keep|clean)
            [ "$PREV_FOUND" = 1 ] || die "сценарий $SCENARIO требует существующей установки"
            apply_previous_state
            stop_previous_service
            # Прошлый режим мог стать недоступным (Docker снесли) — тогда спрашиваем заново.
            if [ "$MODE" = docker ] && [ "$HAVE_DOCKER" != 1 ]; then
                warn "прошлый режим — docker, но Docker недоступен: выбор режима заново"
                MODE=""
                DEF_MODE=native
            fi
            if [ "$SCENARIO" = clean ]; then
                # Режим спросим заново, когда пути уже известны: контейнер прошлой установки
                # может быть заменён нативным режимом (и наоборот).
                MODE=""
                DEF_MODE=${PREV_MODE:-}
            fi
            ;;
        move)
            : # пути спросим ниже
            ;;
    esac

    # --- пути и параметры ---------------------------------------------------
    if [ -z "${MUSIC_DIR:-}" ]; then
        step "Выбор каталогов"
        choose_music_dir
    fi
    if [ -z "${DATA_DIR:-}" ]; then
        # state-файла может не быть (ставили вручную) — каталог данных виден в монтировании контейнера
        dd_prev=$(docker_data_dir 2>/dev/null) || dd_prev=""
        if [ -n "$dd_prev" ]; then
            DATA_DIR=$dd_prev
            info "каталог данных прошлой установки: $DATA_DIR"
        fi
    fi
    if [ -z "${DATA_DIR:-}" ]; then
        if [ "$SCENARIO" = clean ] || [ "$SCENARIO" = keep ]; then
            step "Каталог данных"
            warn "прежний каталог данных определить не удалось"
            info "укажите его вручную: чистая переустановка удаляет базы именно там"
            # Без --data не подставляем случайный том: чистка удалит чужие файлы.
            [ "$ASSUME_YES" = 1 ] && die "каталог данных не определён — передайте --data /путь/к/данным"
        fi
        choose_data_dir
    fi

    # --- каталог музыки: только чтение -----------------------------------------
    # Содержимое библиотеки установщик не копирует, не переименовывает и не
    # удаляет — ни при установке, ни при чистой переустановке (wipe_data трогает
    # только каталог состояния). Проверки ниже нужны ровно для этого.
    md_norm=$(abspath "$MUSIC_DIR" 2>/dev/null) || die "каталог музыки: нужен существующий абсолютный путь, получено «$MUSIC_DIR» (например /share/Music)"
    MUSIC_DIR=$md_norm
    [ -n "$DATA_DIR" ] && dd_norm=$(abspath "$DATA_DIR" soft 2>/dev/null) && DATA_DIR=$dd_norm
    if [ -n "$DATA_DIR" ] && [ "$MUSIC_DIR" = "$DATA_DIR" ]; then
        die "каталог музыки и каталог состояния совпадают: $MUSIC_DIR — выберите для музыки отдельный каталог"
    fi
    if [ -n "$DATA_DIR" ] && path_under "$MUSIC_DIR" "$DATA_DIR"; then
        die "каталог музыки $MUSIC_DIR лежит внутри каталога состояния $DATA_DIR — при чистой переустановке он был бы удалён. Укажите каталог вне $DATA_DIR."
    fi
    if [ -n "$DATA_DIR" ] && path_under "$DATA_DIR" "$MUSIC_DIR"; then
        warn "каталог состояния $DATA_DIR лежит внутри каталога музыки — сканер увидит БД и обложки как треки"
    fi

    # --- данные: удалить или сохранить (пути к этому моменту уже известны) -------------------
    if [ "$SCENARIO" = clean ]; then
        step "Чистая переустановка"
        wipe_data "$DATA_DIR"
    elif [ "$SCENARIO" = keep ]; then
        step "Обновление с сохранением данных"
        [ -d "$DATA_DIR" ] || mkdir -p "$DATA_DIR"
        ok "данные сохраняются: $DATA_DIR"
    fi

    if [ -z "${APP_DIR:-}" ]; then
        APP_DIR=$SRC_DIR
        if [ "$SCENARIO" = move ] && [ -n "$PREV_APP_DIR" ] && [ "$PREV_APP_DIR" = "$SRC_DIR" ]; then
            : # ставим поверх: код в том же каталоге
        fi
    fi
    if [ "$APP_DIR" != "$SRC_DIR" ]; then
        sync_code "$SRC_DIR" "$APP_DIR"
    fi
    if path_under "$MUSIC_DIR" "$APP_DIR"; then
        die "каталог музыки $MUSIC_DIR лежит внутри каталога кода $APP_DIR — выберите отдельный каталог"
    fi

    if [ -z "${PORT:-}" ]; then
        choose_port
    fi

    if [ -z "${LOW_MEM:-}" ]; then
        decide_low_mem
    fi

    if [ -z "${MODE:-}" ]; then
        DEF_MODE=docker
        if [ "$HAVE_DOCKER" != 1 ] || { [ "$RAM_MB" -gt 0 ] 2>/dev/null && [ "$RAM_MB" -le 2048 ]; }; then
            DEF_MODE=native
        fi
        # При чистой переустановке сохраняем прошлый режим как предлагаемый по умолчанию,
        # но нативный режим остаётся доступным выбором — и при малой RAM предлагается он.
        if [ "$SCENARIO" = clean ] && [ -n "${PREV_MODE:-}" ]; then
            DEF_MODE=$PREV_MODE
            if [ "$RAM_MB" -gt 0 ] 2>/dev/null && [ "$RAM_MB" -le 2048 ]; then
                DEF_MODE=native
                warn "RAM ${RAM_MB} МБ — по умолчанию предлагается нативный режим (без Docker)"
            fi
        fi
        choose_mode
    fi

    # Финальная проверка: путь уже канонизирован выше — убеждаемся, что каталог
    # на месте и читается. Содержимое не трогаем.
    [ -d "$MUSIC_DIR" ] || die "каталог музыки не найден: $MUSIC_DIR (нужен существующий абсолютный путь, например /share/Music)"
    [ -r "$MUSIC_DIR" ] && [ -x "$MUSIC_DIR" ] || die "каталог музыки недоступен на чтение: $MUSIC_DIR (проверьте права на шар/том)"

    confirm_summary

    mkdir -p "$APP_DIR" "$DATA_DIR" || die "не удалось создать рабочие каталоги"

    # --- установка ----------------------------------------------------------
    REBUILD_VENV=0
    [ "$SCENARIO" = clean ] && REBUILD_VENV=1

    if [ "$MODE" = docker ]; then
        install_docker
    else
        install_native
    fi

    save_state
    install_helper

    verify_install
    VI_RC=$?
    report "$VI_RC"

    rm -f "$VOL_FILE" 2>/dev/null || true
    [ "$VI_RC" = 0 ] || exit 1
}

# MTR_INSTALL_NO_MAIN=1 — только определить функции (используется автотестами скрипта)
[ "${MTR_INSTALL_NO_MAIN:-0}" = 1 ] || main "$@"
