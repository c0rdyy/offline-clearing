#!/bin/sh
# Создает учетную запись приложения. Выполняется один раз при создании базы.
# Права ей выдает команда «python -m app.cli grant-app-role» после миграций. Сами миграции
# выполняет владелец схемы, POSTGRES_USER.
set -eu
APP_PASSWORD="$(cat /run/secrets/db_password)"
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
     -v app_password="$APP_PASSWORD" <<'SQL'
CREATE ROLE clearing_app LOGIN PASSWORD :'app_password';
REVOKE ALL ON DATABASE clearing FROM PUBLIC;
GRANT CONNECT ON DATABASE clearing TO clearing_app;
SQL
