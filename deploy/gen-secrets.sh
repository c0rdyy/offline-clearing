#!/bin/sh
# Создает файлы секретов узла в deploy/secrets/ (один раз перед первым запуском).
# Секреты не попадают в git, образ и базу: docker compose монтирует их в /run/secrets/.
#
#   ./gen-secrets.sh                 сертификат TLS для localhost
#   ./gen-secrets.sh 192.168.1.10    добавить адрес Mac в локальной сети (для iPhone)
set -eu
cd "$(dirname "$0")"
mkdir -p secrets
umask 077

[ -f secrets/node_key.pem ] || openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out secrets/node_key.pem
[ -f secrets/jwt_secret ] || openssl rand -hex 32 > secrets/jwt_secret
[ -f secrets/db_password ] || openssl rand -hex 24 > secrets/db_password
[ -f secrets/db_owner_password ] || openssl rand -hex 24 > secrets/db_owner_password

if [ ! -f secrets/tls.crt ]; then
    SAN="DNS:localhost,IP:127.0.0.1"
    [ $# -ge 1 ] && SAN="$SAN,IP:$1"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 825 \
        -keyout secrets/tls.key -out secrets/tls.crt \
        -subj "/CN=offline-clearing node" -addext "subjectAltName=$SAN" 2>/dev/null
fi
# Контейнеры читают файлы от своих пользователей (postgres, node, nginx), поэтому файлы
# доступны на чтение, а закрывает их от других пользователей хоста сама папка secrets (700).
chmod 700 secrets
chmod 644 secrets/*

echo "Секреты готовы в deploy/secrets/: $(ls secrets | tr '\n' ' ')"
