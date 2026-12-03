#!/bin/sh
# ============================================================================
# MTR — сборка релизного архива с уникальным номером версии
#
#   scripts/release.sh [--out DIR] [--no-bump] [--dry-run]
#
# Версия берётся из app/__init__.py. Если архив с этой версией уже лежит в out/,
# номер патча увеличивается на единицу (0.25.4 -> 0.25.5), новая версия
# прописывается в app/__init__.py, README.md и FEATURES.md, и только после
# этого собирается архив. Так два прогона подряд не дают двух архивов
# с одинаковым номером версии.
#
# Имя архива: mtr-<версия>-<YYYYmmdd-HHMMSS>.tar.gz
# Мусор (__pycache__, .pytest_cache, *.pyc, out/, .git) в архив не попадает.
# ============================================================================
set -eu

SRC_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR="$SRC_DIR/out"
BUMP=1
DRY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --out)     OUT_DIR=${2:?--out требует путь}; shift 2 ;;
        --out=*)   OUT_DIR=${1#--out=}; shift ;;
        --no-bump) BUMP=0; shift ;;
        --dry-run) DRY=1; shift ;;
        -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)         printf 'неизвестный аргумент: %s\n' "$1" >&2; exit 2 ;;
    esac
done

version_of() {
    awk -F'"' '/^__version__/{print $2; exit}' "$SRC_DIR/app/__init__.py"
}

# --- проверки ---------------------------------------------------------------
[ -f "$SRC_DIR/app/__init__.py" ] || { printf 'нет app/__init__.py в %s\n' "$SRC_DIR" >&2; exit 1; }
VER=$(version_of)
case "$VER" in
    [0-9]*.[0-9]*.[0-9]*) ;;
    *) printf 'версия в app/__init__.py не распознана: "%s"\n' "$VER" >&2; exit 1 ;;
esac

has_archive() {
    [ -d "$OUT_DIR" ] || return 1
    for f in "$OUT_DIR"/mtr-"$1"-*.tar.gz; do
        [ -e "$f" ] && return 0
    done
    return 1
}

# --- уникальность версии ----------------------------------------------------
if has_archive "$VER"; then
    if [ "$BUMP" = 0 ]; then
        printf 'архив версии %s уже есть в %s (--no-bump)\n' "$VER" "$OUT_DIR" >&2
        exit 1
    fi
    OLD=$VER
    maj=${VER%%.*}
    rest=${VER#*.}
    min=${rest%%.*}
    pat=${rest#*.}
    new_pat=$((pat + 1))
    VER="$maj.$min.$new_pat"
    printf 'версия %s уже собрана — поднимаю до %s\n' "$OLD" "$VER"
    if [ "$DRY" = 1 ]; then
        printf '[dry-run] правка app/__init__.py, README.md, FEATURES.md -> %s\n' "$VER"
        exit 0
    fi
    sed -i "s/^__version__ = \".*\"/__version__ = \"$VER\"/" "$SRC_DIR/app/__init__.py"
    sed -i "s/^\*\*Версия:\*\* .*/**Версия:** $VER/" "$SRC_DIR/README.md" "$SRC_DIR/FEATURES.md"
    grep -q "^__version__ = \"$VER\"" "$SRC_DIR/app/__init__.py" || {
        printf 'не удалось прописать версию %s\n' "$VER" >&2; exit 1; }
fi

STAMP=$(date -u +%Y%m%d-%H%M%S)
NAME="mtr-$VER-$STAMP"
[ "$DRY" = 1 ] && { printf '[dry-run] %s/%s.tar.gz\n' "$OUT_DIR" "$NAME"; exit 0; }

# --- сборка -----------------------------------------------------------------
mkdir -p "$OUT_DIR"
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/mtr-release.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT INT TERM

mkdir -p "$STAGE/$NAME"
( cd "$SRC_DIR" && tar cf - \
    --exclude='__pycache__' \
    --exclude='.pytest_cache' \
    --exclude='*.pyc' \
    --exclude='*.pyo' \
    --exclude='.git' \
    --exclude='.venv' \
    --exclude='venv' \
    --exclude='./out' \
    . ) | ( cd "$STAGE/$NAME" && tar xf - )

# install.sh и остальные скрипты должны ехать исполняемыми
chmod +x "$STAGE/$NAME/install.sh" 2>/dev/null || true
[ -f "$STAGE/$NAME/install-in-docker.sh" ] && chmod +x "$STAGE/$NAME/install-in-docker.sh"
[ -d "$STAGE/$NAME/scripts" ] && chmod +x "$STAGE/$NAME"/scripts/*.sh 2>/dev/null || true

( cd "$STAGE" && tar czf "$OUT_DIR/$NAME.tar.gz" "$NAME" )
( cd "$OUT_DIR" && sha256sum "$NAME.tar.gz" > "$NAME.tar.gz.sha256" )

SIZE=$(wc -c < "$OUT_DIR/$NAME.tar.gz" | tr -d ' ')
FILES=$(tar tzf "$OUT_DIR/$NAME.tar.gz" | wc -l | tr -d ' ')
printf 'готово: %s\n' "$OUT_DIR/$NAME.tar.gz"
printf 'версия %s, файлов %s, размер %s КБ\n' "$VER" "$FILES" "$((SIZE / 1024))"
