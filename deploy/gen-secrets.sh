#!/bin/sh
# Создает файлы секретов узла в deploy/secrets/ (один раз перед первым запуском).
# Секреты не попадают в git, образ и базу: docker compose монтирует их в /run/secrets/.
set -eu
cd "$(dirname "$0")"
mkdir -p secrets
umask 077

[ -f secrets/node_key.pem ] || openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out secrets/node_key.pem
[ -f secrets/jwt_secret ] || openssl rand -hex 32 > secrets/jwt_secret
[ -f secrets/db_password ] || openssl rand -hex 24 > secrets/db_password

echo "Секреты готовы: $(ls secrets | tr '\n' ' ')"
