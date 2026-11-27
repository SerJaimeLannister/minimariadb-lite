#!/bin/sh
# Builds the web demo into OUT (default .zig-out/web): h9's browser host,
# the page, and a trimmed 386 Alpine root with MariaDB and minimariadb.
#
# Needs assets/root-386.tar.xz (make root ARCH=386), zig, npm (for
# xterm.js), and a browser with JSPI support.
set -eu
cd "$(dirname "$0")/.."
OUT=${OUT:-.zig-out/web}
H9=${H9:-deps/hyper9}
work=.zig-cache/web
rm -rf "$work" && mkdir -p "$work/full" "$OUT"

echo "web: h9's browser host" >&2
(cd "$H9" && zig build web)

echo "web: minimariadb for 386 Linux" >&2
zig build -Dhost=linux -Dtarget=x86-linux-musl -Doptimize=ReleaseSmall -Dversion="${VERSION:-dev}" -p "$work/app"

tar -xJf assets/root-386.tar.xz -C "$work/full"
echo "web: the root" >&2
sh web/trim.sh "$work/full" "$work/root"
mkdir -p "$work/root/usr/local/bin" "$work/root/etc/profile.d"
cp "$work/app/bin/minimariadb" "$work/root/usr/local/bin/minimariadb"
cp web/profile.sh "$work/root/etc/profile.d/minimariadb.sh"
# Every top-level entry whole, and the mount points h9 needs, empty.
{ (cd "$work/root" && ls -A); printf '%s\n' 9/ mnt/term/cwd/; } >"$work/list"
zig run -OReleaseSafe "$H9/tools/webroot.zig" -- "$work/root" "$work/list" "$work/minimariadb.h9a"
gzip -9 -c "$work/minimariadb.h9a" >"$OUT/minimariadb.h9a.gz.tmp"
mv "$OUT/minimariadb.h9a.gz.tmp" "$OUT/minimariadb.h9a.gz"

for f in h9-web.js worker.js wasi-mem.js h9.wasm v86.wasm LICENSE.v86; do
	cp "$H9/zig-out/web/$f" "$OUT/$f"
done
cp web/index.html "$OUT/index.html"
# xterm.js, the page's terminal, from npm.
(cd "$work" && npm pack --silent @xterm/xterm@5.5.0 @xterm/addon-fit@0.10.0 >/dev/null)
mkdir -p "$work/xterm" "$OUT/xterm"
for t in "$work"/*.tgz; do tar -xzf "$t" -C "$work/xterm"; mv "$work/xterm/package" "$work/xterm/$(basename "$t" .tgz)"; done
cp "$work"/xterm/xterm-xterm-*/lib/xterm.js "$work"/xterm/xterm-xterm-*/css/xterm.css \
	"$work"/xterm/xterm-addon-fit-*/lib/addon-fit.js "$work"/xterm/xterm-xterm-*/LICENSE "$OUT/xterm/"
echo "web: wrote $OUT ($(du -h "$OUT/minimariadb.h9a.gz" | cut -f1) root)" >&2
