"""Точка входа HTTP-сервера: `python -m app.server`.

Порт берётся из MTR_PORT. Один процесс uvicorn: приложение рассчитано на одного исполнителя,
поэтому число воркеров uvicorn не увеличиваем.
"""

from __future__ import annotations

import uvicorn

from app.config import Settings


def main() -> None:
    settings = Settings.from_env()
    uvicorn.run(
        "app.main:app",
        host="0.0.0.0",
        port=settings.port,
        loop="auto",
        http="auto",
        access_log=False,
    )


if __name__ == "__main__":
    main()
