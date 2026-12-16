# Развертывание узла

Узел состоит из четырех контейнеров (`docs/07_Архитектура.md`, раздел 1):
`nginx` (TLS и лимиты), `api` (FastAPI), `scheduler` (клиринг по расписанию,
`docs/10_Автосинхронизация_и_клиринг.md`, п. 4.1) и `postgres` (PostgreSQL 16).
Служебный контейнер `migrate` один раз применяет миграции и выдает права.

## Первый запуск

```sh
cd deploy
./gen-secrets.sh                 # или с адресами Mac для iPhone, см. «HTTPS на устройствах»
docker compose up --build -d
docker compose exec api python -m app.cli create-admin admin   # пароль от 10 символов
docker compose exec api python -m app.seed                     # тестовые данные (по желанию)
```

Веб-интерфейс администратора: <https://localhost/admin/>. Сертификат HTTPS
выдан своим удостоверяющим центром `secrets/ca.crt`; пока он не установлен,
браузер попросит подтвердить исключение.
API клиента: `https://<адрес>/api/v1/node`.

## Клиринг по расписанию

Расписание задается в веб-интерфейсе: «Настройки» → «Клиринг по расписанию»
(выключено, каждые N минут от 5 до 1440 или ежедневно в ЧЧ:ММ). По умолчанию
выключено, сеансы запускаются только кнопкой, как в MVP. Для показа удобно
«каждые 5 минут». Время понимается в часовом поясе `NODE_TZ` (в
`docker-compose.yml` задан `Europe/Moscow` для `api` и `scheduler`).

Контейнер `scheduler` раз в 30 секунд проверяет, не наступил ли слот, и проводит
сеанс, если есть неисполненные транзакции. Сеанс виден на странице «Клиринг»
с пометкой «по расписанию». Неудачная попытка пишется в журнал действий
(`clearing_failed`) и повторяется, не больше трех раз за слот. Тот же процесс
раз в час удаляет вызовы, истекшие больше суток назад.

```sh
docker compose logs -f scheduler     # что делает планировщик
```

## Секреты (Docker Secrets)

`gen-secrets.sh` создает файлы в `deploy/secrets/` (папка в `.gitignore`):

| Файл | Кто читает | Назначение |
|---|---|---|
| `node_key.pem` | api | Ключ узла P-256: подпись сертификатов и квитанций |
| `jwt_secret` | api | Подпись сессий администратора |
| `db_password` | api, scheduler, postgres | Пароль учетной записи приложения `clearing_app` |
| `db_owner_password` | migrate, postgres | Пароль владельца схемы `clearing_owner` |
| `tls.crt`, `tls.key` | nginx | Сертификат HTTPS узла |
| `ca.crt`, `ca.key` | — | Свой удостоверяющий центр, которым подписан `tls.crt`; `ca.crt` устанавливается на устройства |

Секреты монтируются в `/run/secrets/` и не попадают в образ, код и базу.
Файлы доступны на чтение пользователям контейнеров, а от других пользователей
хоста их закрывает папка `secrets` с правами 700.

## HTTPS на устройствах

Приложение обращается к узлу только по HTTPS и проверяет сертификат обычным способом,
поэтому iPhone и Mac должны доверять удостоверяющему центру `secrets/ca.crt`.
`gen-secrets.sh` выпускает его один раз, а сертификат узла `tls.crt` подписывает им
с адресами, по которым к узлу обращаются устройства.

1. **Адреса Mac.** iPhone обращается к Mac по адресу в локальной сети:
   ```sh
   ipconfig getifaddr en0             # например 192.168.1.10
   scutil --get LocalHostName         # например MacBook-Air → MacBook-Air.local
   rm -f secrets/tls.crt && ./gen-secrets.sh 192.168.1.10 MacBook-Air.local
   docker compose restart nginx
   ```
   Имя `*.local` не меняется при смене сети, IP-адрес может меняться.
   Если секреты создавались до этапа C4 (без `ca.crt`), скрипт сам выпустит
   `ca.crt` и новый `tls.crt`; ключ узла и пароли базы не меняются.
2. **Mac.** Надежнее всего одной командой из папки `deploy` (спросит пароль):
   ```sh
   sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain secrets/ca.crt
   curl -sS https://localhost/api/v1/node     # должен вывести JSON без ошибки
   ```
   Вручную: дважды щелкните `secrets/ca.crt` → откройте сертификат «offline-clearing local CA»
   в «Связке ключей» → «Доверие» → «Всегда доверять». Firefox использует собственное
   хранилище и системному доверию не подчиняется, проверяйте в Safari или через `curl`.
3. **iPhone.** Передайте `ca.crt` через AirDrop → Настройки → «Профиль загружен» →
   Установить. Затем Настройки → Основные → Об этом устройстве → Доверие сертификатам →
   включить «offline-clearing local CA».
4. Проверка: Safari на iPhone открывает `https://MacBook-Air.local/api/v1/node`
   без предупреждения. При первом обращении приложение запросит доступ к локальной сети.

## Учетные записи базы

- `clearing_owner` — владелец схемы, им работает только `migrate`.
- `clearing_app` — учетная запись приложения: чтение, добавление и изменение
  строк, без удаления и изменения схемы; таблицы `ledger_entries` и
  `admin_audit_log` только для добавления. Права выдает
  `python -m app.cli grant-app-role clearing_app` после каждой миграции.

## Ограничения частоты (nginx)

| Путь | Лимит |
|---|---|
| `/admin/login` | 5 запросов в минуту с адреса (всплеск до 5) |
| `/api/v1/*` | 60 запросов в минуту с адреса (всплеск до 20) |

Сверх лимита nginx отвечает `429`.

## Шифрование раздела и резервные копии (Ubuntu 24.04)

На сервере том `pgdata` размещается на разделе LUKS: Docker хранит тома в
`/var/lib/docker/volumes`, поэтому этот каталог монтируется с зашифрованного
раздела (`cryptsetup luksFormat`, затем запись в `/etc/crypttab` и `/etc/fstab`).
Ежедневная копия: `docker compose exec postgres pg_dump -U clearing_owner clearing`,
зашифрованная `gpg --symmetric` перед выгрузкой. На Mac для разработки шифрование
диска дает FileVault.

## Тесты узла

Тестам нужна пустая база PostgreSQL:

```sh
docker compose up -d postgres
docker compose exec postgres createdb -U clearing_owner clearing_test
docker compose run --rm --no-deps --user root -v "$PWD/..:/srv" -w /srv \
    -e TEST_DATABASE_URL=postgresql+psycopg://clearing_owner:$(cat secrets/db_owner_password)@postgres/clearing_test \
    api sh -c "pip install -q pytest && python -m pytest"
```

Или локально (Python 3.12+, PostgreSQL 16): `pip install -r server/requirements.txt pytest`
и `TEST_DATABASE_URL=postgresql+psycopg://localhost/clearing_test pytest` из корня репозитория.
