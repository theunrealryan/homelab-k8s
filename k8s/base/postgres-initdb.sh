#!/bin/sh
set -eu
psql -v ON_ERROR_STOP=1 -v app_password="$TASKS_PASSWORD" --username "$POSTGRES_USER" --dbname postgres <<'SQL'
CREATE ROLE tasks LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD :'app_password';
CREATE DATABASE tasks OWNER tasks;
REVOKE ALL ON DATABASE tasks FROM PUBLIC;
SQL
