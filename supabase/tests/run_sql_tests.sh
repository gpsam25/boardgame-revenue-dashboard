#!/usr/bin/env bash
# 在暫時的本機 Postgres（≥15）上跑 migration 與測試；不需要 Supabase。
set -euo pipefail
cd "$(dirname "$0")/.."
PGBIN=${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -1)}
DIR=$(mktemp -d)
trap '"$PGBIN/pg_ctl" -D "$DIR" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT
RUN=(); [ "$(id -u)" = 0 ] && { chown -R postgres "$DIR"; RUN=(runuser -u postgres --); }
"${RUN[@]}" "$PGBIN/initdb" -D "$DIR" -A trust -U postgres >/dev/null
"${RUN[@]}" "$PGBIN/pg_ctl" -D "$DIR" -o "-k $DIR -p 54329 -c listen_addresses=''" -w start >/dev/null
P=(env PGOPTIONS=--client-min-messages=warning psql -h "$DIR" -p 54329 -U postgres -d postgres -v ON_ERROR_STOP=1 -q)
"${P[@]}" <<'SQL'
create role anon nologin; create role authenticated nologin; create role service_role nologin bypassrls;
create schema auth; create table auth.users (id uuid primary key);
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
grant usage on schema auth, public to anon, authenticated, service_role;
grant execute on function auth.uid() to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
SQL
"${P[@]}" -f migrations/20261205000000_self_checkout.sql
"${P[@]}" -f migrations/20261205000000_self_checkout.sql   # 可重複執行
"${P[@]}" -o /dev/null -f tests/checkout_test.sql 2>&1 | sed "s/^psql:[^ ]* NOTICE:  //"
