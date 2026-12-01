"""Канал пробуждения worker-а и выбор RAM-каталога для IPC.

Оба механизма нужны ради одной цели: в простое не должно быть ни одного обращения к диску.
FIFO в tmpfs заменяет опрос БД, а строгая проверка tmpfs не даёт положить heartbeat на
диск (типичный случай — /tmp внутри контейнера Synology, он лежит на массиве).
"""
from __future__ import annotations

import asyncio
import os
import stat
import threading
import time
from pathlib import Path

import pytest

from app import config as config_mod
from app.config import is_ram_dir, mount_fstype, resolve_ipc_dir
from app.worker import ipc
from app.worker.ipc import WakeChannel, wake_path


@pytest.fixture
def wake(tmp_path: Path) -> WakeChannel:
    channel = WakeChannel(wake_path(tmp_path))
    channel.open()
    try:
        yield channel
    finally:
        channel.close()


def test_open_creates_fifo(tmp_path: Path):
    channel = WakeChannel(wake_path(tmp_path))
    assert channel.open() is True
    mode = os.stat(channel.path).st_mode
    assert stat.S_ISFIFO(mode)
    channel.close()


def test_open_replaces_leftover_regular_file(tmp_path: Path):
    """Файл с тем же именем от прошлой версии не должен ломать канал."""
    path = wake_path(tmp_path)
    path.write_text("not a fifo", encoding="utf-8")
    channel = WakeChannel(path)
    assert channel.open() is True
    assert stat.S_ISFIFO(os.stat(path).st_mode)
    channel.close()


def test_notify_without_reader_returns_false(tmp_path: Path):
    """Worker не запущен — веб не должен ни падать, ни блокироваться."""
    path = wake_path(tmp_path)
    os.mkfifo(path, 0o666)
    assert ipc.notify(tmp_path) is False


async def test_wait_times_out_without_signal(wake: WakeChannel):
    started = time.monotonic()
    assert await wake.wait(0.05) is False
    assert time.monotonic() - started >= 0.04


async def test_wait_returns_after_notify_from_other_thread(wake: WakeChannel):
    """Веб-процесс пишет в канал из другого потока — чтение в event loop просыпается."""
    threading.Timer(0.05, ipc.notify, args=(wake.path.parent,)).start()
    started = time.monotonic()
    assert await wake.wait(5.0) is True
    assert time.monotonic() - started < 1.0


async def test_wait_returns_on_stop(wake: WakeChannel):
    stop = asyncio.Event()
    asyncio.get_running_loop().call_later(0.05, stop.set)
    assert await wake.wait(5.0, stop) is False


async def test_wait_without_channel_sleeps(wake: WakeChannel):
    """Канал недоступен — ожидание вырождается в sleep, а не в холостой цикл."""
    wake.close()
    started = time.monotonic()
    assert await wake.wait(0.05) is False
    assert time.monotonic() - started >= 0.04


def test_mount_fstype_does_not_raise():
    """Определение ФС не должно падать там, где /proc/mounts нет (не Linux)."""
    value = mount_fstype(Path("/"))
    assert value is None or isinstance(value, str)


def test_is_ram_dir_on_unknown_filesystem(monkeypatch):
    monkeypatch.setattr(config_mod, "mount_fstype", lambda path: None)
    assert is_ram_dir(Path("/")) is None


def test_resolve_ipc_dir_skips_directory_on_disk(tmp_path: Path, monkeypatch):
    """Preferred на диске — берём запасной, если он в RAM."""
    on_disk = tmp_path / "disk-ipc"
    in_ram = tmp_path / "ram-ipc"
    monkeypatch.setattr(config_mod, "FALLBACK_IPC_DIR", str(in_ram))
    monkeypatch.setattr(
        config_mod, "is_ram_dir", lambda path: Path(path).name == "ram-ipc"
    )
    assert resolve_ipc_dir(str(on_disk)) == in_ram


def test_resolve_ipc_dir_uses_preferred_when_in_ram(tmp_path: Path, monkeypatch):
    preferred = tmp_path / "ram-ipc"
    monkeypatch.setattr(config_mod, "FALLBACK_IPC_DIR", str(tmp_path / "fallback"))
    monkeypatch.setattr(config_mod, "is_ram_dir", lambda path: True)
    assert resolve_ipc_dir(str(preferred)) == preferred


def test_resolve_ipc_dir_warns_when_no_ram(tmp_path: Path, monkeypatch, caplog):
    """Нет tmpfs вовсе — работаем, но громко предупреждаем про диски."""
    preferred = tmp_path / "disk-ipc"
    monkeypatch.setattr(config_mod, "FALLBACK_IPC_DIR", str(tmp_path / "fallback"))
    monkeypatch.setattr(config_mod, "is_ram_dir", lambda path: False)
    with caplog.at_level("WARNING"):
        assert resolve_ipc_dir(str(preferred)) == preferred
    assert "не на tmpfs" in caplog.text


def test_resolve_ipc_dir_accepts_unknown_filesystem(tmp_path: Path, monkeypatch):
    """Если тип ФС определить нельзя (не Linux), каталог не отбрасываем."""
    preferred = tmp_path / "ipc"
    monkeypatch.setattr(config_mod, "is_ram_dir", lambda path: None)
    assert resolve_ipc_dir(str(preferred)) == preferred
