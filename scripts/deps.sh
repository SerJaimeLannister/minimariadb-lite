#!/bin/sh
# Fetches the hyper9 submodule if needed and applies the MariaDB fixes it
# needs (patches/hyper9-mariadb.patch), unless they're already applied.
# hyper9's Linux personality needs them to run mariadbd; see h9 section in MANUAL.md.
set -eu
cd "$(dirname "$0")/.."

if [ ! -f deps/hyper9/build.zig ]; then
	git submodule update --init deps/hyper9
fi

PATCH=../../patches/hyper9-mariadb.patch
if git -C deps/hyper9 apply --check --reverse "$PATCH" 2>/dev/null; then
	echo "hyper9: MariaDB patch already applied"
else
	git -C deps/hyper9 apply "$PATCH"
	echo "hyper9: applied patches/hyper9-mariadb.patch"
fi
