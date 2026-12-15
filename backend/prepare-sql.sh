#!/bin/sh
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for file in migrations/*.sql; do sqlite3 -bail "$tmp/check.sqlite" < "$file"; done
mkdir -p "$tmp/cache" .sqlx
# Force SQLx macros to run even when only the database schema changed.
cargo clean -p media-server
SQLX_OFFLINE=false DATABASE_URL="sqlite://$tmp/check.sqlite" SQLX_OFFLINE_DIR="$tmp/cache" cargo check -p media-server
test -n "$(find "$tmp/cache" -name 'query-*.json' -print -quit)"
rm -f .sqlx/query-*.json
cp "$tmp"/cache/query-*.json .sqlx/
