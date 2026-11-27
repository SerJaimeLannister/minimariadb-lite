#!/bin/sh
# Run a self-contained native demo without leaving a server or database behind.
set -eu
project=$(cd "$(dirname "$0")/.." && pwd)
bin=${MINIMARIADB:-"$project/zig-out/bin/minimariadb"}
if [ ! -x "$bin" ]; then
    if [ -n "${MINIMARIADB:-}" ]; then
        echo "demo: not an executable: $bin" >&2
        exit 1
    fi
    (cd "$project" && make build OUT="$bin")
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/minimariadb-demo.XXXXXXXX")
db=$work/demo.mariadb
cleanup() {
    [ -d "$db" ] || { rm -rf "$work"; return; }
    "$bin" stop "$db" >/dev/null 2>&1 || return
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

MARIADB_DATABASE=demo "$bin" init "$db"
"$bin" "$db" 'CREATE TABLE items (id INT PRIMARY KEY, name VARCHAR(64) NOT NULL)'
"$bin" "$db" "INSERT INTO items VALUES (1, 'MariaDB on Alpine')"
"$bin" "$db" 'SELECT VERSION() AS version, name FROM items'
"$bin" status "$db"
