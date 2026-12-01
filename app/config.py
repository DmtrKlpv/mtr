"""Конфигурация приложения.

Все значения читаются из переменных окружения (12-factor). Имена MTR_* имеют приоритет,
старые имена (MUSIC_DIR, DATA_DIR, ...) читаются как запасной вариант для совместимости
с уже развёрнутыми docker-compose.yml.
"""

from __future__ import annotations

import logging
import os
from dataclasses import dataclass
from pathlib import Path

logger = logging.getLogger(__name__)

# Значение по умолчанию для каталога с музыкой (Docker volume).
DEFAULT_MUSIC_DIR = "/music"
# Значение по умолчанию для каталога состояния (БД, ключи, кэш обложек).
DEFAULT_DATA_DIR = "/data"
DEFAULT_PORT = 4533
# Служебные файлы (heartbeat, статус воркера, метка активности) живут в RAM, чтобы не писать на диск.
DEFAULT_IPC_DIR = "/dev/shm/mtr-ipc"
FALLBACK_IPC_DIR = "/tmp/mtr-ipc"
# Лимит страничного кэша SQLite на одно соединение (отрицательное значение = KiB).
LOW_MEM_SQLITE_CACHE_KIB = 8000

USERS_DB_NAME = "mtr_users.db"
MUSIC_DB_NAME = "mtr_music.db"


def _env_first(keys: tuple[str, ...], default: str) -> str:
    """Первое непустое значение из списка переменных окружения."""
    for key in keys:
        raw = os.environ.get(key)
        if raw is not None and raw.strip():
            return raw.strip()
    return default


def _env_str(key: str, default: str) -> str:
    """Читает строковую переменную окружения, отбрасывая пустые значения."""
    return _env_first((key,), default)


def _env_int(key: str, default: int, *, minimum: int, maximum: int) -> int:
    """Целочисленная переменная с ограничением диапазона.

    Некорректное значение не роняет запуск — возвращается значение по умолчанию.
    """
    raw = _env_str(key, "")
    if not raw:
        return default
    try:
        value = int(raw)
    except ValueError:
        return default
    return max(minimum, min(value, maximum))


def _env_bool(key: str, default: bool) -> bool:
    """Булева переменная: 1/true/yes/on — истина."""
    raw = _env_str(key, "")
    if not raw:
        return default
    return raw.lower() in ("1", "true", "yes", "on")


def _env_path(keys: tuple[str, ...], default: Path) -> Path:
    """Путь из первой заданной переменной окружения."""
    return Path(_env_first(keys, str(default))).expanduser()


# Файловые системы в RAM. Всё остальное (ext4, btrfs, overlayfs в контейнере, сетевые
# шары) физически пишет на диск — для heartbeat это недопустимо.
RAM_FSTYPES = ("tmpfs", "ramfs")
# /proc/mounts экранирует пробелы и переводы строк в путях восьмеричными кодами.
_MOUNT_ESCAPES = {r"\040": " ", r"\011": "\t", r"\012": "\n", r"\134": "\\"}


def _unescape_mount_path(raw: str) -> str:
    for escaped, plain in _MOUNT_ESCAPES.items():
        raw = raw.replace(escaped, plain)
    return raw


def mount_fstype(path: Path) -> str | None:
    """Тип ФС, на которой лежит путь (по самому длинному совпадению в /proc/mounts).

    None — определить не удалось: не Linux, нет /proc/mounts или путь не существует.
    """
    try:
        table = Path("/proc/mounts").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    try:
        target = Path(path).resolve()
    except OSError:
        return None
    best_point = ""
    best_type: str | None = None
    for line in table.splitlines():
        parts = line.split()
        if len(parts) < 3:
            continue
        point = _unescape_mount_path(parts[1])
        if not (target == Path(point) or str(target).startswith(point.rstrip("/") + "/")):
            continue
        if len(point) >= len(best_point):
            best_point = point
            best_type = parts[2]
    return best_type


def is_ram_dir(path: Path) -> bool | None:
    """True — каталог в RAM (tmpfs/ramfs), False — на диске, None — неизвестно."""
    fstype = mount_fstype(Path(path))
    if fstype is None:
        return None
    return fstype in RAM_FSTYPES


def resolve_ipc_dir(preferred: str) -> Path:
    """Каталог IPC: создаётся автоматически, но принимается только в RAM.

    Heartbeat и метка активности пишутся каждые несколько секунд, поэтому каталог
    на диске (в том числе /tmp в контейнере Synology, где /tmp лежит на массиве)
    не даёт винчестерам уснуть. Кандидат без tmpfs/ramfs отбрасывается, даже если
    он доступен на запись: сначала пробуем preferred, потом /tmp/mtr-ipc.
    Если RAM-каталога нет вовсе — работаем на диске и честно предупреждаем в лог.
    """
    writable: Path | None = None
    for candidate in (Path(preferred).expanduser(), Path(FALLBACK_IPC_DIR)):
        try:
            candidate.mkdir(parents=True, exist_ok=True)
        except OSError:
            continue
        if not os.access(candidate, os.W_OK | os.X_OK):
            continue
        if is_ram_dir(candidate) is not False:
            return candidate
        if writable is None:
            writable = candidate
    if writable is not None:
        logger.warning(
            "IPC-каталог %s не на tmpfs: heartbeat будет будить диски. "
            "Задайте MTR_IPC_DIR в RAM, например /dev/shm/mtr-ipc",
            writable,
        )
        return writable
    logger.warning(
        "IPC-каталог недоступен на запись (%s, %s): worker-статус работать не будет",
        preferred,
        FALLBACK_IPC_DIR,
    )
    return Path(FALLBACK_IPC_DIR)


@dataclass(frozen=True, slots=True)
class Settings:
    """Неизменяемый снимок конфигурации.

    Создаётся один раз при старте приложения и передаётся в сервисы явно,
    чтобы не таскать глобальное состояние и упростить тестирование.
    """

    music_dir: Path
    data_dir: Path
    users_db: Path
    music_db: Path
    covers_dir: Path
    secret_key: str | None
    secret_key_file: Path
    # Каталог для heartbeat, статуса worker и метки активности (обычно tmpfs).
    ipc_dir: Path = Path(DEFAULT_IPC_DIR)
    port: int = DEFAULT_PORT
    # Режим для слабых устройств (1–2 ГБ RAM): worker живёт в процессе веба, без IPC-файлов.
    low_mem: bool = False
    # Лимит кэша SQLite на соединение; None — значение SQLite по умолчанию.
    sqlite_cache_kib: int | None = None
    # Версия Subsonic API, которую мы декларируем клиентам.
    subsonic_api_version: str = "1.16.1"
    # Формат транскодирования по умолчанию (используется на этапе 2).
    default_transcode: str = "raw"
    # Максимум одновременных процессов ffmpeg. Защита от исчерпания CPU:
    # каждый транскод занимает ядро, а сервер не должен падать от 20 вкладок.
    max_transcodes: int = 4
    # Наблюдение за каталогом (watchfiles). Выключено по умолчанию.
    watch_enabled: bool = False
    # Принудительный опрос вместо inotify — для Windows-монтирований.
    watch_polling: bool = False
    # Период опроса в мс (только при watch_polling). 1000 — разумный компромисс:
    # задержка ~1-3 с при 0.2% ядра на 200 файлах.
    watch_poll_ms: int = 1000
    # Страховочный инкрементальный скан, секунд; 0 — выключен.
    scan_interval_sec: int = 0
    # Secure-флаг на cookie сессии: включать при работе за HTTPS.
    cookie_secure: bool = False
    # Уровень логов приложения и uvicorn.
    log_level: str = "INFO"
    # Сколько файлов разбирать параллельно при сканировании.
    scan_concurrency: int = 4
    # Обложка: сначала картинка из каталога альбома (cover.jpg, folder.png,
    # front, orig, pic в любом регистре), и только потом — картинка из тегов
    # аудиофайла. Выключено — прежний порядок (сначала теги).
    cover_prefer_folder_image: bool = True
    # Цвет акцента интерфейса. Значение — имя пресета из static/theme.css;
    # сам цвет живёт в CSS, здесь только выбор.
    accent_color: str = "blue"

    @classmethod
    def from_env(cls) -> "Settings":
        """Собирает конфигурацию из окружения.

        MTR_MUSIC_DIR (MUSIC_DIR)  — каталог с музыкальной библиотекой (только чтение по смыслу).
        MTR_DATA_DIR (DATA_DIR)    — каталог состояния: обе БД, ключ шифрования, кэш обложек.
        MTR_IPC_DIR                — RAM-каталог для heartbeat и статуса (см. resolve_ipc_dir).
        MTR_PORT                   — порт HTTP-сервера (по умолчанию 4533).
        MTR_LOW_MEM                — 1: worker в процессе веба и ограниченный кэш SQLite.
        USERS_DB / MUSIC_DB        — явные пути к файлам БД (по умолчанию в DATA_DIR).
        MTR_SECRET_KEY_FILE        — файл с ключом шифрования. По умолчанию DATA_DIR/secret.key,
                                     создаётся автоматически при первом старте: ключ живёт
                                     в томе с данными и переживает пересоздание контейнера.
        """
        music_dir = _env_path(("MTR_MUSIC_DIR", "MUSIC_DIR"), Path(DEFAULT_MUSIC_DIR))
        data_dir = _env_path(("MTR_DATA_DIR", "DATA_DIR"), Path(DEFAULT_DATA_DIR))
        low_mem = _env_bool("MTR_LOW_MEM", False)

        users_db = _env_path(("USERS_DB",), data_dir / USERS_DB_NAME)
        music_db = _env_path(("MUSIC_DB",), data_dir / MUSIC_DB_NAME)
        covers_dir = _env_path(("COVERS_DIR",), data_dir / "covers")

        return cls(
            music_dir=music_dir,
            data_dir=data_dir,
            users_db=users_db,
            music_db=music_db,
            covers_dir=covers_dir,
            secret_key=os.environ.get("MTR_SECRET_KEY") or None,
            secret_key_file=_env_path(("MTR_SECRET_KEY_FILE",), data_dir / "secret.key"),
            ipc_dir=resolve_ipc_dir(_env_str("MTR_IPC_DIR", DEFAULT_IPC_DIR)),
            port=_env_int("MTR_PORT", DEFAULT_PORT, minimum=1, maximum=65535),
            low_mem=low_mem,
            sqlite_cache_kib=LOW_MEM_SQLITE_CACHE_KIB if low_mem else None,
            subsonic_api_version=_env_str("MTR_SUBSONIC_VERSION", "1.16.1"),
            default_transcode=_env_str("MTR_DEFAULT_TRANSCODE", "raw"),
            max_transcodes=_env_int("MTR_MAX_TRANSCODES", 4, minimum=1, maximum=64),
            watch_enabled=_env_bool("MTR_WATCH", False),
            watch_polling=_env_bool("MTR_WATCH_POLL", False),
            watch_poll_ms=_env_int("MTR_WATCH_POLL_MS", 1000, minimum=100, maximum=60000),
            scan_interval_sec=_env_int("MTR_SCAN_INTERVAL", 0, minimum=0, maximum=86400),
            cookie_secure=_env_bool("MTR_COOKIE_SECURE", False),
            log_level=_env_str("MTR_LOG_LEVEL", "INFO").upper(),
            scan_concurrency=_env_int("MTR_SCAN_CONCURRENCY", 4, minimum=1, maximum=32),
        )

    def ensure_directories(self) -> None:
        """Создаёт каталоги состояния, если их ещё нет.

        Каталог с музыкой намеренно НЕ создаётся: если volume не проброшен,
        мы хотим это заметить, а не молча получить пустую библиотеку.
        """
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.users_db.parent.mkdir(parents=True, exist_ok=True)
        self.music_db.parent.mkdir(parents=True, exist_ok=True)
        self.covers_dir.mkdir(parents=True, exist_ok=True)
