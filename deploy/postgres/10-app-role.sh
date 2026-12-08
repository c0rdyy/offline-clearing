#!/bin/sh
# Выполняется один раз при создании базы (docker-entrypoint-initdb.d).
# Владелец схемы — POSTGRES_USER (clearing_owner): им выполняются миграции.
# Приложение подключается под clearing_app с минимальными правами,
# которые выдает команда «python -m app.cli grant-app-role» после миграций.
set -eu
APP_PASSWORD="$(cat /run/secrets/db_password)"
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
     -v app_password="$APP_PASSWORD" <<'SQL'
CREATE ROLE clearing_app LOGIN PASSWORD :'app_password';
REVOKE ALL ON DATABASE clearing FROM PUBLIC;
GRANT CONNECT ON DATABASE clearing TO clearing_app;
SQL
