#!/bin/sh
# Создает файлы секретов узла в deploy/secrets/ (один раз перед первым запуском).
# Секреты не попадают в git, образ и базу: docker compose монтирует их в /run/secrets/.
#
#   ./gen-secrets.sh                                сертификат HTTPS для localhost
#   ./gen-secrets.sh 192.168.1.10 MacBook-Air.local добавить адреса Mac в локальной сети (для iPhone)
#
# Чтобы выпустить сертификат HTTPS заново (например, сменился адрес Mac), удалите
# secrets/tls.crt и запустите скрипт с новыми адресами. ca.crt при этом не меняется,
# и устанавливать его на устройства повторно не нужно.
set -eu
cd "$(dirname "$0")"
mkdir -p secrets
umask 077

[ -f secrets/node_key.pem ] || openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out secrets/node_key.pem
[ -f secrets/jwt_secret ] || openssl rand -hex 32 > secrets/jwt_secret
[ -f secrets/db_password ] || openssl rand -hex 24 > secrets/db_password
[ -f secrets/db_owner_password ] || openssl rand -hex 24 > secrets/db_owner_password

# HTTPS: свой удостоверяющий центр (ca.crt) и сертификат узла, подписанный им.
# Устройства доверяют ca.crt (установка описана в README), а сертификат узла
# отвечает требованиям Apple: subjectAltName, extendedKeyUsage serverAuth, срок 825 дней.
if [ ! -f secrets/ca.crt ]; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 825 \
        -keyout secrets/ca.key -out secrets/ca.crt -subj "/CN=offline-clearing local CA" \
        -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
    rm -f secrets/tls.crt secrets/tls.key
fi
if [ ! -f secrets/tls.crt ]; then
    SAN="DNS:localhost,IP:127.0.0.1"
    for host in "$@"; do
        case "$host" in
            *[!0-9.]*) SAN="$SAN,DNS:$host" ;;
            *) SAN="$SAN,IP:$host" ;;
        esac
    done
    EXT=$(mktemp)
    printf '%s\n' "subjectAltName=$SAN" "extendedKeyUsage=serverAuth" "basicConstraints=critical,CA:FALSE" \
        "keyUsage=critical,digitalSignature" > "$EXT"
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout secrets/tls.key \
        -out secrets/tls.csr -subj "/CN=offline-clearing node" 2>/dev/null
    openssl x509 -req -in secrets/tls.csr -CA secrets/ca.crt -CAkey secrets/ca.key -set_serial "0x$(openssl rand -hex 16)" \
        -days 825 -sha256 -extfile "$EXT" -out secrets/tls.crt 2>/dev/null
    rm -f secrets/tls.csr "$EXT"
    echo "Сертификат HTTPS выдан для: $SAN"
fi
# Контейнеры читают файлы от своих пользователей (postgres, node, nginx), поэтому файлы
# доступны на чтение, а закрывает их от других пользователей хоста сама папка secrets (700).
chmod 700 secrets
chmod 644 secrets/*

echo "Секреты готовы в deploy/secrets/: $(ls secrets | tr '\n' ' ')"
