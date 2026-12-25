#!/usr/bin/env bash
# Liderde calisir: DCS dinamik ayarlarini config.yaml ile esitler, uygulama rolu ve veritabanini olusturur.
set -euo pipefail

: "${PG_VERSION:?}" "${LAB_DCS_SET:?}"
PGBIN="/usr/pgsql-${PG_VERSION}/bin"
PCTL=(sudo -u postgres /usr/local/bin/patronictl -c /etc/patroni/patroni.yml)
cd /tmp

# --- Dinamik ayarlar (DCS /config). bootstrap.dcs sadece ilk kurulumda yazilir; sonraki degisiklikler buradan.
args=()
while IFS= read -r kv; do [ -n "${kv}" ] && args+=(-s "${kv}"); done <<< "${LAB_DCS_SET}"
while IFS= read -r kv; do [ -n "${kv}" ] && args+=(-p "${kv}"); done <<< "${LAB_DCS_PG:-}"
"${PCTL[@]}" edit-config --force --quiet "${args[@]}" >/dev/null
echo "DCS ayarlari esitlendi"

pending="$("${PCTL[@]}" list -f json | jq -r '[.[] | select(."Pending restart" != null and ."Pending restart" != "")] | map(.Member) | join(", ")')"
if [ -n "${pending}" ]; then
  echo "UYARI: restart bekleyen node'lar: ${pending}"
  echo "       ./lab.py patronictl restart ${SCOPE:-<scope>} --pending --force"
fi

# --- Uygulama rolu ve veritabani (lider uzerinde, unix socket)
if [ -n "${APP_DB:-}" ] && [ -n "${APP_USER:-}" ]; then
  # synchronous_commit=local: senkron replika yokken provision beklemesin
  sudo -u postgres env PGOPTIONS='-c synchronous_commit=local' "${PGBIN}/psql" -X -q -v ON_ERROR_STOP=1 -d postgres \
    -v app_db="${APP_DB}" -v app_user="${APP_USER}" -v app_pw="${APP_PASSWORD}" <<'SQL'
SELECT format('CREATE ROLE %I LOGIN', :'app_user')
 WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'app_user')
\gexec
SELECT format('ALTER ROLE %I PASSWORD %L', :'app_user', :'app_pw')
\gexec
SELECT format('CREATE DATABASE %I OWNER %I', :'app_db', :'app_user')
 WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'app_db')
\gexec
SQL
  echo "uygulama: db=${APP_DB} kullanici=${APP_USER}"
fi

"${PCTL[@]}" list
