#!/bin/sh
# root.sh ARCH OUT: build the minimariadb root for linux/ARCH (amd64, arm64
# or 386): Alpine's mariadb and mariadb-client packages, with what they need
# to run and a busybox to run them from, taken from Alpine's own package
# repository and unpacked with tar alone (no apk, no Docker), trimmed of
# what the server and its clients don't use, and written as an
# xz-compressed tarball to OUT. Beside it, OUT with .tar.xz replaced by .json
# records what it is: the Alpine release, the MariaDB version and its major
# (the series: 11.8 in 11.8.10), a digest of the tree, and the root's
# environment and busybox applets, which h9 doesn't read itself. minimariadb
# embeds both and unpacks the tree into its cache on first run, where h9
# serves it as the Linux root.
#
# Needs curl, jq, tar and xz. MARIADB_MAJOR picks a release series: 11.8
# (the default), 11.4, 10.11 or 10.6, each from the newest Alpine release
# that has it; ALPINE names the branch itself instead, such as v3.23 or
# edge.
set -eu
umask 022
export LC_ALL=C TZ=UTC
export COPYFILE_DISABLE=1

ARCH=${1:?usage: root.sh ARCH OUT}
OUT=${2:?usage: root.sh ARCH OUT}
# Trimming changes into the temporary root; keep relative outputs anchored
# to the caller's directory.
case $OUT in /*) ;; *) OUT=$PWD/$OUT ;; esac

die() { echo "root.sh: $*" >&2; exit 1; }
for c in curl jq tar xz; do command -v $c >/dev/null || die "needs $c"; done

case ${MARIADB_MAJOR:-11.8} in
11.8) default_branch=v3.24 ;;
11.4) default_branch=v3.23 ;;
10.11) default_branch=v3.20 ;;
10.6) default_branch=v3.17 ;;
*) die "no Alpine release is known to carry MariaDB $MARIADB_MAJOR; set ALPINE" ;;
esac
branch=${ALPINE:-$default_branch}
mirror=${MIRROR:-https://dl-cdn.alpinelinux.org/alpine}
case $ARCH in
amd64) alpine_arch=x86_64 ;;
arm64) alpine_arch=aarch64 ;;
386) alpine_arch=x86 ;;
*) die "unsupported arch $ARCH (amd64, arm64 or 386)" ;;
esac
repo=$mirror/$branch

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
root=$work/root
mkdir -p "$root"

# The packages to install: the server and its clients, and for each, what it
# depends on, by name (`mariadb-common`, cut from any =version or
# >=version) or by what provides it (`so:libssl.so.3`, `/bin/sh`).
curl -fsSL -o "$work/APKINDEX.tar.gz" "$repo/main/$alpine_arch/APKINDEX.tar.gz"
tar -xzOf "$work/APKINDEX.tar.gz" APKINDEX >"$work/APKINDEX"
printf '%s\n' alpine-baselayout alpine-baselayout-data alpine-release \
	busybox busybox-binsh musl musl-utils mariadb mariadb-client >"$work/want"
awk '
	# The index.
	FNR == NR {
		if ($0 == "") { name = ""; next }
		key = substr($0, 1, 2)
		val = substr($0, 3)
		if (key == "P:") name = val
		else if (key == "V:") version[name] = val
		else if (key == "D:") depends[name] = val
		else if (key == "p:") {
			n = split(val, items, " ")
			for (i = 1; i <= n; i++) {
				eq = index(items[i], "=")
				# Of several providers (busybox-binsh and yash-binsh both
				# give /bin/sh), the first in the index.
				if (!(items[i] in provides))
					provides[eq ? substr(items[i], 1, eq - 1) : items[i]] = name
			}
		}
		next
	}
	# A wanted name, and what it pulls in.
	{ install($0) }
	function install(name,    i, n, dep, items) {
		if (name == "" || name in seen) return
		seen[name] = 1
		if (!(name in version)) { missing = missing " " name; return }
		apks[++count] = name "-" version[name]
		n = split(depends[name], items, " ")
		for (i = 1; i <= n; i++) {
			dep = items[i]
			if (dep ~ /^!/) continue
			sub(/[<>=~].*$/, "", dep)
			if (dep in version) install(dep)
			else if (dep in provides) install(provides[dep])
			else missing = missing " " dep
		}
	}
	END {
		for (i = 1; i <= count; i++) print apks[i] > OUT
		if (missing != "") { print "root.sh: nothing in " BRANCH "/main provides" missing > "/dev/stderr"; exit 1 }
	}' OUT="$work/apklist" BRANCH="$branch" "$work/APKINDEX" "$work/want"

# Install. A package is a tarball of its control files (.PKGINFO, the
# signature, its install scripts) and its files; only the files are
# installed.
while read -r pkg; do
	echo "root.sh: $branch $pkg" >&2
	curl -fsSL -o "$work/pkg.apk" "$repo/main/$alpine_arch/$pkg.apk"
	tar -xzf "$work/pkg.apk" -C "$root" \
		--exclude .PKGINFO --exclude '.SIGN.*' --exclude '.pre-*' --exclude '.post-*' --exclude .trigger
done <"$work/apklist"

# Busybox's applets (ls, sed, tar...) are symlinks to the busybox binary,
# which its package doesn't ship: its install script makes them by running
# busybox, which can't run here. The release's minirootfs, where they were
# made, lists them.
curl -fsSL -o "$work/releases.yaml" "$repo/releases/$alpine_arch/latest-releases.yaml"
read -r rootfs rootfs_sha alpine_version <<EOF
$(awk '
	/^-/ {
		if (flavor == "alpine-minirootfs" && arch == ARCH && file != "") print file, sha256, version
		flavor = arch = file = sha256 = version = ""
		next
	}
	sub(/^[[:space:]]*flavor:[[:space:]]*/, "") { flavor = $0; next }
	sub(/^[[:space:]]*arch:[[:space:]]*/, "") { arch = $0; next }
	sub(/^[[:space:]]*file:[[:space:]]*/, "") { file = $0; next }
	sub(/^[[:space:]]*sha256:[[:space:]]*/, "") { sha256 = $0; next }
	sub(/^[[:space:]]*version:[[:space:]]*/, "") { version = $0; next }
	END {
		if (flavor == "alpine-minirootfs" && arch == ARCH && file != "") print file, sha256, version
	}' ARCH="$alpine_arch" "$work/releases.yaml")
EOF
[ -n "${rootfs:-}" ] || die "$branch has no minirootfs for $alpine_arch"
curl -fsSL -o "$work/rootfs.tar.gz" "$repo/releases/$alpine_arch/$rootfs"
echo "$rootfs_sha  $work/rootfs.tar.gz" | (sha256sum -c - 2>/dev/null || shasum -a 256 -c -) >/dev/null ||
	die "$rootfs doesn't match its published sha256"
tar -tvzf "$work/rootfs.tar.gz" | awk -F ' -> ' '
	$1 ~ /^l/ && $2 == "/bin/busybox" {
		n = split($1, fields, /[ \t]+/)
		sub(/^\.\//, "", fields[n])
		print fields[n]
	}' >"$work/applets"
while read -r applet; do
	mkdir -p "$root/$(dirname "$applet")"
	ln -sf /bin/busybox "$root/$applet"
done <"$work/applets"

# What the mariadb package's install script does: the server's user and group.
grep -q '^mysql:' "$root/etc/group" || echo 'mysql:x:101:' >>"$root/etc/group"
grep -q '^mysql:' "$root/etc/passwd" ||
	echo 'mysql:x:100:101:mysql:/var/lib/mysql:/sbin/nologin' >>"$root/etc/passwd"

# What the server and its clients don't use: Alpine's MariaDB config, whose
# server section has skip-networking (minimariadb gives MariaDB its options
# itself), the embedded server, the test and Galera programs, the example
# and test plugins, the admin scripts for system installs, help in other
# languages, and headers, docs and manuals.
cd "$root"
rm -rf etc/my.cnf etc/my.cnf.d usr/include usr/share/doc usr/share/man \
	usr/share/mariadb/policy
for d in usr/share/mariadb/*/; do
	case $d in */charsets/|*/english/) continue ;; esac
	rm -f "${d}errmsg.sys" && rmdir "$d" 2>/dev/null || true
done
for f in mariadb-embedded mysql_embedded test-connect-t mariadb-ldb mysql_ldb sst_dump \
	aria_s3_copy mariadb-binlog mysqlbinlog myrocks_hotbackup mariadb-slap mysqlslap \
	mariadb-secure-installation mysql_secure_installation mariadb-migrate-config-file \
	mariadb-plugin mysql_plugin msql2mysql mariadb-conv mariadb-waitpid mysql_waitpid \
	resolve_stack_dump myisamlog myisampack aria_ftdump myisam_ftdump aria_dump_log \
	aria_pack aria_read_log mariadb-tzinfo-to-sql mysql_tzinfo_to_sql \
	wsrep_sst_backup wsrep_sst_common wsrep_sst_mariabackup wsrep_sst_mysqldump \
	wsrep_sst_rsync wsrep_sst_rsync_wan galera_new_cluster replace mariadbd-safe mysqld_safe; do
	rm -f "usr/bin/$f"
done
for f in func_test ha_example ha_test_sql_discovery mypluglib type_test test_sql_service \
	auth_test_plugin test_versioning plugin_name_non_ascii plugin_name_ascii dialog_examples \
	adt_null debug_key_management qa_auth_interface qa_auth_server qa_auth_client \
	auth_0x0100 libdaemon_example example_key_management; do
	rm -f "usr/lib/mariadb/plugin/$f.so"
done
rm -rf usr/lib/mariadb/plugin/test_pam_modules usr/lib/mariadb/plugin/daemon_example.ini
# mariadb-install-db looks for mariadb_test_db.sql even with --skip-test-db.
for f in mariadb_test_data_timezone maria_add_gis_sp; do rm -f "usr/share/mariadb/$f.sql"; done
rm -f usr/share/mariadb/mini-benchmark usr/share/mariadb/binary-configure usr/share/mariadb/magic \
	usr/share/mariadb/mysql.server usr/share/mariadb/mysqld_multi.server \
	usr/share/mariadb/mariadb.logrotate usr/share/mariadb/wsrep.cnf usr/share/mariadb/wsrep_notify
for f in $(ls usr/lib/security | grep -E -v '^pam_(unix|permit|deny|rootok|nologin|warn)\.so$'); do
	rm -rf "usr/lib/security/$f"
done
rm -f usr/sbin/pam_namespace_helper usr/sbin/pam_timestamp_check

# Hard links become separate copies, since Zig's tar reader only takes
# files, directories and symlinks. Done in the tree rather than with GNU
# tar's --hard-dereference, which macOS's bsdtar lacks.
find "$root" -type f -links +1 | while IFS= read -r f; do
	cp -p "$f" "$f.copy" && mv -f "$f.copy" "$f"
done
mkdir -p "$(dirname "$OUT")"
# APK contents are the inputs, not local extraction times, user IDs or
# directory order. Pass the sorted list without recursive enumeration.
(
	cd "$root"
	find . -exec touch -h -t 200001010000.00 {} +
	find . -print | sort >"$work/files"
	case $(tar --version) in
		*bsdtar*) tar --format=ustar --uid 0 --gid 0 --uname root --gname root \
			--no-recursion -cf "$work/root.tar" -T "$work/files" ;;
		*) tar --format=ustar --owner=root:0 --group=root:0 \
			--no-recursion -cf "$work/root.tar" -T "$work/files" ;;
	esac
)
xz -9 -T1 -c "$work/root.tar" >"$OUT.tmp"

version=$(sed -n 's/^mariadb-\([0-9].*\)$/\1/p' "$work/apklist" | head -1)
version=${version%-r*}
[ -n "$version" ] || die "can't tell the MariaDB version"
# The major MariaDB names a series by: 11.8 in 11.8.10.
major=${version%.*}
jq -n --arg arch "$ARCH" --arg alpine "$alpine_version" --arg branch "$branch" \
	--arg digest "sha256:$( (sha256sum "$work/root.tar" 2>/dev/null || shasum -a 256 "$work/root.tar") | cut -d' ' -f1)" \
	--arg version "$version" --arg major "$major" \
	--argjson packages "$(sed 's/^/"/; s/$/"/' "$work/apklist" | paste -sd, - | sed 's/^/[/; s/$/]/')" \
	--argjson applets "$(sed 's/^/"/; s/$/"/' "$work/applets" | paste -sd, - | sed 's/^/[/; s/$/]/')" \
	'{arch: $arch, alpine: $alpine, branch: $branch, digest: $digest, version: $version, major: $major,
	  env: ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"], packages: $packages,
	  applets: $applets}' >"${OUT%.tar.xz}.json"
mv "$OUT.tmp" "$OUT"
echo "root.sh: wrote $OUT ($(du -h "$OUT" | cut -f1))" >&2
