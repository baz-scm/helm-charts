#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'HELP'
Sets up PostgreSQL for Baz. Run once, before installing.

  PGHOST=db.example.com PGUSER=postgres ./setup-database.sh

Creates:
  - users      baz, queue, queue_reader, baz_vector (random passwords)
  - databases  baz, pgmq
  - Secret     baz-database, with the connection strings Baz reads

Needs: psql, oc (logged in), openssl, and a PostgreSQL admin user.
The admin password is asked for, or read from PGPASSWORD. It is never stored.

Settings (environment):
  PGHOST      database host, must also work from inside the cluster   required
  PGUSER      admin user                                              required
  PGPORT      database port                                           5432
  PGDATABASE  database the admin connects to                          postgres
  PGSSLMODE   use "disable" only if the server has no TLS             require
  NAMESPACE   where Baz is installed                                  baz

Safe to run again: if the Secret exists, nothing changes.
HELP
}

step() { printf '\n[%s/5] %s\n' "$1" "$2"; }
ok() { printf '  ok    %s\n' "$*"; }
warn() { printf '  WARN  %s\n' "$*" >&2; }
fail() {
  printf '  FAIL  %s\n' "$1" >&2
  [ $# -lt 2 ] || printf '        fix: %s\n' "$2" >&2
  exit 1
}

case "${1:-}" in
  "") ;;
  -h | --help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

printf 'Baz database setup\n'
step 1 "Getting buzy: checking tools and settings"
for tool in psql oc openssl; do
  command -v "$tool" >/dev/null || fail "$tool not found" "install $tool, run again"
done
ok "psql, oc, openssl found"
[ -n "${PGHOST:-}" ] || fail "PGHOST not set" "PGHOST=<database host> PGUSER=<admin user> $0"
[ -n "${PGUSER:-}" ] || fail "PGUSER not set" "PGHOST=<database host> PGUSER=<admin user> $0"
export PGHOST PGUSER PGPORT="${PGPORT:-5432}" PGDATABASE="${PGDATABASE:-postgres}" PGSSLMODE="${PGSSLMODE:-require}"
export PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-10}"
namespace="${NAMESPACE:-baz}"
ok "database $PGHOST:$PGPORT, admin $PGUSER, sslmode $PGSSLMODE"
case "$PGHOST" in
  localhost | 127.* | ::1 | /*) warn "PGHOST is $PGHOST, pods cannot reach that. Use real host name" ;;
esac

step 2 "Saying hi to your cluster"
user=$(oc whoami 2>&1) || fail "oc not logged in: ${user%%$'\n'*}" "oc login <cluster>"
ok "logged in as $user, $(oc whoami --show-server)"
oc get namespace "$namespace" >/dev/null 2>&1 || fail "namespace $namespace missing" "oc new-project $namespace"
ok "namespace $namespace"
existing=$(oc get secret baz-database -n "$namespace" --ignore-not-found -o name) ||
  fail "cannot read Secrets in $namespace" "log in as cluster admin"
if [ -n "$existing" ]; then
  ok "Secret baz-database already there, you are bazzed up already"
  printf '\nNothing changed. New passwords wanted? oc delete secret baz-database -n %s, run again, restart Baz\n' "$namespace"
  exit 0
fi
[ "$(oc auth can-i create secrets -n "$namespace" 2>/dev/null)" = yes ] ||
  fail "$user cannot create Secrets in $namespace" "log in as cluster admin"
ok "can create Secrets"

step 3 "Finding Baz a home: checking your database"
if [ -z "${PGPASSWORD:-}" ] && [ -t 0 ]; then
  read -rsp "  password for $PGUSER (empty = use .pgpass): " PGPASSWORD
  echo
  if [ -n "$PGPASSWORD" ]; then export PGPASSWORD; else unset PGPASSWORD; fi
fi
query() { psql -w -XAtq -c "$1"; }
result=$(query 'SELECT 1' 2>&1) || fail "cannot connect: $result" "check host, port, user, password, TLS"
ok "connected"
version=$(query 'SHOW server_version_num')
[ "$version" -ge 160000 ] || fail "PostgreSQL $(query 'SHOW server_version') too old" "use PostgreSQL 16"
ok "PostgreSQL $(query 'SHOW server_version')"
[ "$(query 'SELECT rolsuper OR (rolcreaterole AND rolcreatedb) FROM pg_roles WHERE rolname = current_user')" = t ] ||
  fail "$PGUSER cannot create users and databases" "use admin user, or: ALTER ROLE \"$PGUSER\" CREATEROLE CREATEDB"
ok "$PGUSER can create users and databases"
connections=$(query 'SHOW max_connections')
if [ "$connections" -ge 300 ]; then
  ok "max_connections $connections"
else
  warn "max_connections $connections, need 300. Raise it and restart PostgreSQL before installing Baz"
fi

step 4 "Bazzing up your database"
baz_password=$(openssl rand -hex 24)
queue_password=$(openssl rand -hex 24)
queue_reader_password=$(openssl rand -hex 24)
baz_vector_password=$(openssl rand -hex 24)

psql -w -Xq <<SQL || fail "database setup stopped, see error above. No Secret created" "fix it, run again. Safe to repeat"
\set ON_ERROR_STOP on

\echo '  ...   setting up users for Baz: baz, queue, queue_reader, baz_vector'
SELECT format('CREATE ROLE %I LOGIN', r)
FROM unnest(ARRAY['baz', 'queue', 'queue_reader', 'baz_vector']) AS r
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r)
\gexec

ALTER ROLE baz PASSWORD '${baz_password}';
ALTER ROLE queue PASSWORD '${queue_password}';
ALTER ROLE queue_reader PASSWORD '${queue_reader_password}';
ALTER ROLE baz_vector PASSWORD '${baz_vector_password}';

SELECT format('GRANT %I TO CURRENT_USER', r)
FROM unnest(ARRAY['baz', 'queue', 'baz_vector']) AS r
\gexec
GRANT queue TO baz;

\echo '  ...   setting up databases for Baz: baz, pgmq'
SELECT format('CREATE DATABASE %I', d)
FROM unnest(ARRAY['baz', 'pgmq']) AS d
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = d)
\gexec

GRANT ALL PRIVILEGES ON DATABASE baz TO baz;
GRANT CONNECT ON DATABASE baz TO baz_vector;
ALTER ROLE baz IN DATABASE baz SET search_path = platform, code_rag, public;
ALTER ROLE baz_vector IN DATABASE baz SET search_path = code_rag, platform, public;

ALTER DATABASE pgmq OWNER TO queue;
REVOKE ALL ON DATABASE pgmq FROM queue_reader;
GRANT CONNECT ON DATABASE pgmq TO queue_reader;

\connect baz
\echo '  ...   setting up schemas and permissions in baz'

CREATE SCHEMA IF NOT EXISTS platform;
CREATE SCHEMA IF NOT EXISTS code_rag;
GRANT ALL PRIVILEGES ON SCHEMA platform, code_rag TO baz;
ALTER SCHEMA code_rag OWNER TO baz_vector;
GRANT USAGE ON SCHEMA platform TO baz_vector;
GRANT SELECT ON ALL TABLES IN SCHEMA platform TO baz_vector;
GRANT ALL ON ALL TABLES IN SCHEMA code_rag TO baz_vector;
GRANT ALL ON ALL SEQUENCES IN SCHEMA code_rag TO baz_vector;
ALTER DEFAULT PRIVILEGES FOR ROLE baz IN SCHEMA code_rag GRANT ALL ON TABLES TO baz_vector;
ALTER DEFAULT PRIVILEGES FOR ROLE baz IN SCHEMA code_rag GRANT ALL ON SEQUENCES TO baz_vector;

\connect pgmq
\echo '  ...   setting up permissions in pgmq'

ALTER SCHEMA public OWNER TO queue;
ALTER DEFAULT PRIVILEGES FOR ROLE queue GRANT USAGE ON SCHEMAS TO queue_reader;
ALTER DEFAULT PRIVILEGES FOR ROLE queue GRANT SELECT ON TABLES TO queue_reader;

SELECT stmt
FROM (VALUES
  ('GRANT USAGE ON SCHEMA pgmq TO queue_reader'),
  ('GRANT SELECT ON ALL TABLES IN SCHEMA pgmq TO queue_reader')
) AS s(stmt)
WHERE EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'pgmq')
\gexec
SQL
ok "database is all bazzed up"

step 5 "Handing Baz the keys: checking logins, creating Secret"
url() { echo "$1://$2:$3@$PGHOST:$PGPORT/$4?sslmode=$PGSSLMODE"; }
login() {
  result=$(PGUSER="$1" PGPASSWORD="$2" PGDATABASE="$3" query 'SELECT 1' 2>&1) ||
    fail "$1 cannot log in to $3: $result" "allow $1 in pg_hba.conf, run again"
  ok "$1 logs in to $3"
}
login baz "$baz_password" baz
login baz_vector "$baz_vector_password" baz
login queue "$queue_password" pgmq
login queue_reader "$queue_reader_password" pgmq

result=$(oc apply --server-side -f - 2>&1 <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: baz-database
  namespace: $namespace
stringData:
  db_connection_string: $(url postgres baz "$baz_password" baz)
  db_queue_connection_string: $(url postgres queue "$queue_password" pgmq)
  bazai_db_connection_string: $(url postgresql+psycopg baz_vector "$baz_vector_password" baz)
  db_queue_reader_connection_string: $(url postgres queue_reader "$queue_reader_password" pgmq)
YAML
) || fail "cannot create Secret: $result" "fix it, run again. Safe to repeat"
ok "Secret baz-database created in $namespace"

printf '\nAll bazzed up! Your database is ready for Baz. Next: install the chart.\n'
