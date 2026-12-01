"""Worker в простое: БД не опрашивается, пробуждение — по каналу, статус — по изменению.

Раньше цикл работал каждые 0.5 с и на каждом проходе писал worker_status.json и делал
SELECT по очереди команд. На NAS это ~2 записи и 2 запроса к БД в секунду даже без
клиентов и без работы, а SELECT по mtr_music.db ещё и будил диски. Теперь простой —
это ожидание байта в FIFO worker.wake; таймаут ожидания равен периоду heartbeat.
"""
from __future__ import annotations

import asyncio
import time

from app.worker import ipc, runtime as runtime_mod
from app.worker.ipc import HEARTBEAT_TTL_SEC, HEARTBEAT_WRITE_SEC, worker_alive
from app.worker.runtime import IDLE_WAIT_SEC, POLL_SEC, WorkerRuntime


def _count_writes(monkeypatch):
    calls: list[dict] = []
    real = runtime_mod.write_status

    def spy(path, payload):
        calls.append(payload)
        return real(path, payload)

    monkeypatch.setattr(runtime_mod, "write_status", spy)
    return calls


async def test_idle_loop_uses_long_delay(ctx):
    runtime = WorkerRuntime(ctx)
    assert runtime._is_busy() is False
    assert runtime._next_delay(False) == IDLE_WAIT_SEC > POLL_SEC


async def test_busy_loop_keeps_fast_delay_during_scan(ctx):
    runtime = WorkerRuntime(ctx)
    ctx.scan_state.status = "running"
    assert runtime._is_busy() is True
    assert runtime._next_delay(True) == POLL_SEC


async def test_idle_pause_does_not_read_db(ctx, monkeypatch):
    """Главное требование: в простое нет ни одного запроса к mtr_music.db."""
    runtime = WorkerRuntime(ctx, idle_wait_sec=0.05)
    runtime._wake.open()

    async def forbidden(*args, **kwargs):
        raise AssertionError("простой не должен читать очередь команд из БД")

    monkeypatch.setattr(ctx.music_db, "fetch_all", forbidden)
    await runtime._pause(False, asyncio.Event())
    runtime._wake.close()


async def test_idle_pause_wakes_on_channel(ctx):
    """Команда из веба просыпает worker сразу, а не через таймаут ожидания."""
    runtime = WorkerRuntime(ctx, idle_wait_sec=10.0)
    assert runtime._wake.open()
    loop = asyncio.get_running_loop()
    loop.call_later(0.05, ipc.notify, ctx.settings.ipc_dir)
    started = time.monotonic()
    await runtime._pause(False, asyncio.Event())
    assert time.monotonic() - started < 1.0
    runtime._wake.close()


async def test_idle_pause_returns_on_stop(ctx):
    """Остановка worker-а не ждёт конца таймаута простоя."""
    runtime = WorkerRuntime(ctx, idle_wait_sec=10.0)
    runtime._wake.open()
    stop = asyncio.Event()
    asyncio.get_running_loop().call_later(0.05, stop.set)
    started = time.monotonic()
    await runtime._pause(False, stop)
    assert time.monotonic() - started < 1.0
    runtime._wake.close()


async def test_enqueue_from_web_wakes_worker(ctx):
    """enqueue с ipc_dir будит ожидающего worker-а одним байтом в канал."""
    runtime = WorkerRuntime(ctx, idle_wait_sec=10.0)
    runtime._wake.open()
    waiter = asyncio.create_task(runtime._wake.wait(10.0))
    await asyncio.sleep(0)  # даём ожиданию зарегистрировать читателя
    await ipc.enqueue(ctx.music_db, "reload", {}, ipc_dir=ctx.settings.ipc_dir)
    assert await asyncio.wait_for(waiter, 1.0) is True
    runtime._wake.close()


async def test_status_not_written_when_unchanged(ctx, monkeypatch):
    calls = _count_writes(monkeypatch)
    runtime = WorkerRuntime(ctx)

    assert await runtime.publish_status() is True
    for _ in range(5):
        assert await runtime.publish_status() is False
    assert len(calls) == 1


async def test_status_written_on_change(ctx, monkeypatch):
    calls = _count_writes(monkeypatch)
    runtime = WorkerRuntime(ctx)
    await runtime.publish_status()

    ctx.scan_state.status = "running"
    assert await runtime.publish_status() is True
    assert len(calls) == 2


async def test_heartbeat_refreshed_on_timer_without_change(ctx, monkeypatch):
    calls = _count_writes(monkeypatch)
    runtime = WorkerRuntime(ctx)
    await runtime.publish_status()

    # Имитируем, что с последней записи прошло больше HEARTBEAT_WRITE_SEC.
    runtime._last_status_at = time.monotonic() - HEARTBEAT_WRITE_SEC - 1
    assert await runtime.publish_status() is True
    assert len(calls) == 2


async def test_idle_heartbeat_stays_alive_between_writes(ctx, tmp_path):
    """Между записями в простое heartbeat не должен считаться мёртвым."""
    runtime = WorkerRuntime(ctx, status_file=tmp_path / "worker_status.json")
    await runtime.publish_status()
    status = ipc.read_status(tmp_path / "worker_status.json")
    # Самая длинная пауза между записями в простое: ожидание канала + срок heartbeat.
    worst_gap = IDLE_WAIT_SEC + HEARTBEAT_WRITE_SEC
    assert worker_alive(status, now=status["heartbeat"] + worst_gap)
    assert HEARTBEAT_TTL_SEC > worst_gap


async def test_commands_still_handled_when_idle(ctx):
    """Команды из очереди обрабатываются и в простое, только по сигналу, а не по опросу."""
    runtime = WorkerRuntime(ctx)
    await ipc.enqueue(ctx.music_db, "reload", {}, ipc_dir=ctx.settings.ipc_dir)
    assert await runtime.handle_commands() == 1
