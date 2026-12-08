# offline-clearing

Программный комплекс автономных взаиморасчетов и клиринга (дипломный проект).

| Папка | Содержимое |
|---|---|
| `docs/` | Проектные документы 00–08 и материалы отчета |
| `protocol/` | Эталонная реализация протокола на Python |
| `server/` | Узел: FastAPI + PostgreSQL (этап B) |
| `client/` | Клиент SwiftUI для iOS и macOS (этап C) |
| `test-vectors/` | Общие тестовые векторы для Python и Swift |
| `deploy/` | docker-compose, nginx, скрипт тестовых данных (этап B) |

## Протокол

Требуется Python 3.12+ и библиотека `cryptography` (44 и новее).

```sh
pip install -e ".[test]"   # или просто наличие cryptography и pytest
pytest                     # все тесты протокола
python -m protocol.vectors # пересоздать тестовые векторы
```
