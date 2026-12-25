#!/bin/bash
# Runs once, when the data directory is first initialized. The migration role
# owns the schema; the runtime roles receive table privileges from migrations.
set -euo pipefail
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" --quiet <<'SQL'
\set owner_password `cat /run/secrets/kyrn/owner-password`
\set api_password `cat /run/secrets/kyrn/api-password`
\set worker_password `cat /run/secrets/kyrn/worker-password`
CREATE ROLE kyrn_owner  LOGIN PASSWORD :'owner_password'  NOSUPERUSER NOCREATEDB NOCREATEROLE;
CREATE ROLE kyrn_api    LOGIN PASSWORD :'api_password'    NOSUPERUSER NOCREATEDB NOCREATEROLE CONNECTION LIMIT 60;
CREATE ROLE kyrn_worker LOGIN PASSWORD :'worker_password' NOSUPERUSER NOCREATEDB NOCREATEROLE CONNECTION LIMIT 20;
ALTER DATABASE :"DBNAME" OWNER TO kyrn_owner;
REVOKE ALL ON DATABASE :"DBNAME" FROM PUBLIC;
GRANT CONNECT ON DATABASE :"DBNAME" TO kyrn_api, kyrn_worker;
GRANT USAGE ON SCHEMA public TO kyrn_api, kyrn_worker;
SQL
