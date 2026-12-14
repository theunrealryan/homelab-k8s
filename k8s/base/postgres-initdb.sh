#!/bin/sh
set -eu
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres <<'SQL'
\getenv app_password TASKS_PASSWORD
CREATE ROLE tasks LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD :'app_password';
CREATE DATABASE tasks OWNER tasks;
REVOKE ALL ON DATABASE tasks FROM PUBLIC;
SQL
