"""Связь веб-процесса и worker-а.

Два процесса не делят соединение с БД и event loop. Связь — через три простых канала:

* команды — таблица `worker_commands` в mtr_music.db: веб пишет строку, worker читает
  необработанные и отмечает `handled_at`. Транзакционно, переживает перезапуск;
* статус — файл `worker_status.json` в каталоге MTR_IPC_DIR (по умолчанию tmpfs /dev/shm).
  Worker записывает его атомарно (os.replace), веб читает. Heartbeat внутри файла:
  по нему веб понимает, жив ли worker;
* активность — файл `activity.stamp` в том же каталоге: веб трогает его (не чаще раза
  в секунду), worker смотрит mtime;
* пробуждение — именованный канал `worker.wake` в том же каталоге: веб кладёт в него
  байт после постановки команды в очередь, worker спит на чтении. Без этого канала
  простой означал бы регулярный SELECT по mtr_music.db, а на NAS это будит диски.

В режиме MTR_LOW_MEM=1 worker работает внутри процесса веба, и оба канала (статус и
активность) заменяются объектом MemoryChannel без файлов. Канал пробуждения остаётся:
он тоже в RAM и обходится дешевле, чем опрос БД.

Каталог IPC вынесен в RAM намеренно: heartbeat пишется каждые несколько секунд, и на
HDD/NAS-массиве это не даёт диску уснуть.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import stat
import tempfile
import time
from pathlib import Path
from typing import Any

from app.utils.timeutil import utcnow_iso

logger = logging.getLogger(__name__)

# Worker считается живым, если его heartbeat младше этого срока.
# TTL 15 с: статус пишется не чаще раза в HEARTBEAT_WRITE_SEC, и heartbeat не должен
# казаться устаревшим между записями.
HEARTBEAT_TTL_SEC = 15.0
# Период записи heartbeat, когда состояние не меняется.
HEARTBEAT_WRITE_SEC = 5.0
# Как часто веб трогает файл активности (чтобы не писать на диск на каждый запрос).
TOUCH_EVERY_SEC = 1.0

COMMAND_KINDS = ("scan", "reload", "covers")
SCAN_MODES = ("full", "incremental")


def status_path(ipc_dir: Path) -> Path:
    return Path(ipc_dir) / "worker_status.json"


def stamp_path(ipc_dir: Path) -> Path:
    return Path(ipc_dir) / "activity.stamp"


def wake_path(ipc_dir: Path) -> Path:
    """Именованный канал пробуждения worker-а (tmpfs, рядом со статусом)."""
    return Path(ipc_dir) / "worker.wake"


# Команды (веб → worker)
async def enqueue(
    db, kind: str, payload: dict[str, Any] | None = None, *, ipc_dir: Path | None = None
) -> int:
    """Ставит команду в очередь. Неизвестный вид — ValueError.

    Если задан ipc_dir, после вставки будим worker-а: в простое он не опрашивает БД и без
    сигнала подхватил бы команду только на следующем heartbeat.
    """
    if kind not in COMMAND_KINDS:
        raise ValueError(f"неизвестная команда worker: {kind!r}")
    command_id = await db.execute(
        "INSERT INTO worker_commands (kind, payload, created_at) VALUES (?, ?, ?)",
        (kind, json.dumps(payload or {}, ensure_ascii=False), utcnow_iso()),
    )
    if ipc_dir is not None:
        notify(ipc_dir)
    return command_id


# Статус (worker → веб)
def write_status(path: Path, payload: dict[str, Any]) -> None:
    """Атомарная запись: читатель видит либо старый, либо новый файл целиком."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    body = {**payload, "heartbeat": time.time()}
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".status-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(body, handle, ensure_ascii=False)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def read_status(path: Path) -> dict[str, Any]:
    """Последний статус worker-а или пустой словарь (файла нет / повреждён)."""
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def worker_alive(status: dict[str, Any], now: float | None = None) -> bool:
    heartbeat = status.get("heartbeat")
    if not isinstance(heartbeat, (int, float)):
        return False
    current = time.time() if now is None else now
    return current - heartbeat < HEARTBEAT_TTL_SEC


# Активность (веб трогает, worker читает)
class ActivityStamp:
    """Веб-сторона: отмечает пользовательский запрос файлом. Совместима с ActivityTracker.touch()."""

    def __init__(self, path: Path) -> None:
        self.path = Path(path)
        self._last = float("-inf")

    def touch(self) -> None:
        now = time.monotonic()
        if now - self._last < TOUCH_EVERY_SEC:
            return
        self._last = now
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            with open(self.path, "a", encoding="utf-8"):
                pass
            os.utime(self.path, None)
        except OSError:
            # Нет записи на диск — не ломаем запрос пользователя.
            pass


class FileActivity:
    """Worker-сторона: «пользователь активен», если файл трогали менее window_sec назад.

    Интерфейс совпадает с ActivityTracker.busy(), поэтому CoverPass берёт его без изменений.
    """

    def __init__(self, path: Path, window_sec: float = 3.0) -> None:
        self.path = Path(path)
        self.window_sec = float(window_sec)

    def set_window(self, seconds: float) -> None:
        self.window_sec = max(0.0, float(seconds))

    def busy(self) -> bool:
        try:
            mtime = self.path.stat().st_mtime
        except OSError:
            return False
        return (time.time() - mtime) < self.window_sec


class MemoryChannel:
    """Статус и активность внутри одного процесса (MTR_LOW_MEM=1). Без файлов.

    Совмещает роли ActivityStamp (touch), FileActivity (busy/set_window) и файла статуса
    (publish/read), поэтому его можно передать и веб-слою, и worker-у.
    """

    def __init__(self) -> None:
        self._status: dict[str, Any] = {}
        self._touched = float("-inf")
        self._window = 3.0

    def publish(self, payload: dict[str, Any]) -> None:
        self._status = {**payload, "heartbeat": time.time()}

    def read(self) -> dict[str, Any]:
        return dict(self._status)

    def touch(self) -> None:
        self._touched = time.time()

    def set_window(self, seconds: float) -> None:
        self._window = max(0.0, float(seconds))

    def busy(self) -> bool:
        return (time.time() - self._touched) < self._window


# Пробуждение (веб → worker)
class WakeChannel:
    """Однобайтовый будильник worker-а: FIFO вместо опроса БД.

    Простой worker-а раньше означал SELECT по mtr_music.db каждые несколько секунд — на
    NAS это не давало дискам уснуть. Здесь worker спит на чтении FIFO, а веб после записи
    команды в очередь кладёт в канал один байт. Канал живёт на tmpfs: ни одного обращения
    к диску ни в простое, ни при пробуждении.

    Читающий конец открывается как O_RDWR|O_NONBLOCK: собственный «писатель» на том же
    дескрипторе исключает EOF и EPOLLHUP, из-за которых epoll закрутил бы цикл вхолостую.
    Если канал открыть не удалось, `available` = False, а wait() вырождается в обычный
    sleep по таймауту — команда подхватится на следующем проходе цикла.
    """

    def __init__(self, path: Path) -> None:
        self.path = Path(path)
        self._read_fd: int | None = None

    @property
    def available(self) -> bool:
        return self._read_fd is not None

    def open(self) -> bool:
        """Создаёт FIFO при необходимости и держит читающий конец открытым."""
        if self._read_fd is not None:
            return True
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            self._ensure_fifo()
            self._read_fd = os.open(self.path, os.O_RDWR | os.O_NONBLOCK)
        except OSError:
            logger.warning(
                "worker: канал пробуждения %s недоступен, простой будет по таймеру",
                self.path,
            )
            self._read_fd = None
            return False
        self.drain()
        return True

    def close(self) -> None:
        if self._read_fd is None:
            return
        try:
            os.close(self._read_fd)
        except OSError:
            pass
        self._read_fd = None

    def _ensure_fifo(self) -> None:
        """По пути должен лежать именно FIFO: файл от прошлой версии убираем."""
        try:
            mode = os.stat(self.path).st_mode
        except FileNotFoundError:
            os.mkfifo(self.path, 0o666)
            return
        except OSError:
            raise
        if not stat.S_ISFIFO(mode):
            os.unlink(self.path)
            os.mkfifo(self.path, 0o666)

    def drain(self) -> int:
        """Сбрасывает накопившиеся сигналы. Возвращает число прочитанных байт."""
        if self._read_fd is None:
            return 0
        total = 0
        while True:
            try:
                chunk = os.read(self._read_fd, 4096)
            except (BlockingIOError, InterruptedError):
                return total
            except OSError:
                return total
            if not chunk:
                return total
            total += len(chunk)

    def notify(self) -> bool:
        """Шлёт будильник worker-у. False — читателя нет или запись не удалась.

        Вызывается из веб-процесса на каждый запрос с командой: открытие и запись идут
        через память, поэтому цена — два системных вызова, без диска.
        """
        try:
            fd = os.open(self.path, os.O_WRONLY | os.O_NONBLOCK)
        except OSError:
            # ENXIO: worker не держит читающий конец (не запущен или спит по таймеру).
            return False
        try:
            os.write(fd, b"\x01")
        except OSError:
            return False
        finally:
            os.close(fd)
        return True

    async def wait(
        self, timeout: float | None = None, stop: asyncio.Event | None = None
    ) -> bool:
        """Ждёт байт пробуждения не дольше timeout. True — разбудили.

        stop прерывает ожидание при остановке worker-а; без канала ожидание
        вырождается в sleep, чтобы не крутить цикл вхолостую.
        """
        if self._read_fd is None:
            await asyncio.sleep(timeout if timeout else 0.0)
            return False
        fd = self._read_fd
        loop = asyncio.get_running_loop()
        hit: asyncio.Future[bool] = loop.create_future()

        def _on_readable() -> None:
            if not self.drain():
                # Пустое событие без данных: канал считаем сломанным, иначе цикл завертится.
                logger.warning(
                    "worker: канал %s отдаёт пустые события — переходим на таймер", self.path
                )
                self.close()
                loop.remove_reader(fd)
            if not hit.done():
                hit.set_result(True)

        stop_task = asyncio.ensure_future(stop.wait()) if stop is not None else None
        loop.add_reader(fd, _on_readable)
        try:
            waiters: set[asyncio.Future] = {hit}
            if stop_task is not None:
                waiters.add(stop_task)
            await asyncio.wait(waiters, timeout=timeout, return_when=asyncio.FIRST_COMPLETED)
            return hit.done() and not hit.cancelled() and bool(hit.result())
        finally:
            loop.remove_reader(fd)
            if not hit.done():
                hit.cancel()
            if stop_task is not None:
                stop_task.cancel()


def notify(ipc_dir: Path) -> bool:
    """Будит worker-а одним байтом в канал. False — читателя нет (worker не запущен)."""
    return WakeChannel(wake_path(ipc_dir)).notify()
