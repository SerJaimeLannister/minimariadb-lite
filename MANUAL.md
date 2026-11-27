# minimariadb manual

## Build and test

Use Zig 0.16.0. `make build` fetches the hyper9 submodule, applies
`patches/hyper9-mariadb.patch`, assembles the root when absent, and builds a
ReleaseSafe binary. On macOS the build signs it with the hypervisor entitlement.
`make root ARCH=amd64`, `ARCH=arm64`, and `ARCH=386` assemble the corresponding
Alpine roots without running guest binaries. The 386 root is used by the
browser build. The root archives normalize metadata; repeat builds require
the same mirror content because Alpine branch indexes change over time.
`MARIADB_MAJOR`, `ALPINE`, and `MIRROR` control the build-time source.

```sh
make test
make e2e
STRESS_ROUNDS=1 STRESS_RUN=TestStressCrash make stress
```

The stress suite is opt-in and exercises crash recovery, concurrent writes,
resource limits, and backup/restore. The hyper9 patch includes shared-file
sync, and rejects unsupported synchronous mappings so InnoDB does not mistake
the host filesystem for persistent memory. Process-kill tests do not simulate
host power loss. There is no production durability guarantee.

## Embed from Zig

Use this checkout as a local Zig dependency. First run `make deps root`
in it for the target architecture. In your project's build:

```zig
const dep = b.dependency("minimariadb", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("minimariadb", dep.module("minimariadb"));
```

Call `@import("minimariadb").dispatch(init, args)` with your
`std.process.Init` and arguments without the executable name. This embeds the
root and runs the command in-process. Background startup re-execs the host
binary with `serve --background ...`; route that invocation to `dispatch` as
well. Sign your application with [`h9.entitlements`](h9.entitlements) on macOS.
Use a MySQL driver for application queries over the endpoint that `url` reports.

For a minimal app that delegates all its arguments:

```zig
const std = @import("std");
const minimariadb = @import("minimariadb");

pub fn main(init: std.process.Init) !u8 {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    return minimariadb.dispatch(init, argv[1..]);
}
```

## Instances and connections

`app.mariadb` is a directory containing `data/`, `minimariadb.toml`, and a server
lock. The config records the root series, architecture and digest, the root
credential, the default database, and a preferred port. Keep that file private
and use CLI commands rather than editing credentials by hand. Most commands
start a server if necessary; an idle background server exits after 60 seconds
by default. Get the actual port with `url`, not from the config.

`env` and `run` expose `DATABASE_URL` (`mysql://`), `MYSQL_HOST`,
`MYSQL_TCP_PORT`, `MYSQL_USER`, `MYSQL_PWD`, and `MYSQL_DATABASE`. Socket-only
builds use `MYSQL_UNIX_PORT` in place of the TCP endpoint. These settings include
the root password. Not every client reads every variable: MariaDB CLI tools
ignore `MYSQL_DATABASE`, so `exec` supplies the database using tool-specific
arguments. MySQL 9.x's CLI cannot authenticate to the default
`mysql_native_password` account; use the bundled MariaDB client or a compatible
driver.

## Command reference

| Command | Purpose |
| --- | --- |
| `minimariadb PATH [SQL]` | Open the bundled shell, or execute SQL; creates a missing instance. |
| `init PATH [--port N] [--mariadb SERIES]` | Create an instance without leaving a server running. |
| `shell PATH_OR_URL [-d DB] [SQL]` | Connect locally or to a compatible MySQL URL. |
| `serve PATH [-p PORT] [--listen ADDR] [--log FILE] [--idle SEC] [-- SERVER_ARGS]` | Run in the foreground. Keep the default loopback bind unless deliberately exposing the server. Linux-in-root builds support `--listen none`. There is no `--trust` option. |
| `stop PATH`, `status PATH`, `logs PATH [-f]` | Stop, inspect, or follow a server. |
| `url PATH [-d DB]`, `env PATH [-d DB]` | Print connection information. |
| `run PATH [-d DB] -- CMD [ARGS]` | Run a host command with the connection environment. |
| `exec PATH [-d DB] -- TOOL [ARGS]` | Run a bundled tool. `mariadb-check` needs a database; `mariadb-show` may list all databases. |
| `dump PATH [-d DB] [ARGS]`, `restore PATH [-d DB] [FILE]` | Stream SQL out or restore from a file or stdin. |
| `dbs PATH`, `create PATH NAME`, `drop PATH NAME` | List, create, or drop a database. |
| `default PATH [NAME]`, `passwd PATH` | Show or set the default database, or rotate the root password. |
| `versions`, `fetch SERIES`, `prune` | List roots, prefetch a series, or remove downloaded roots. |

Use a logical dump while a server is running. For transactional tables,
`minimariadb dump app.mariadb --single-transaction` can take a consistent
snapshot. For a raw copy, stop the server first. For migration between
architectures or MariaDB series, prefer a logical dump and restore.

## Versions and environment

11.8 ships in the binary. `init --mariadb 11.4`, `10.11`, or `10.6` selects another
series, fetched on demand where the official packages are still available.
The default branches are Alpine v3.24, v3.23, v3.20, and v3.17 respectively.
Downloads trust the configured HTTPS mirror; APK signatures are not verified.

| Variable | Effect |
| --- | --- |
| `MARIADB_ROOT_PASSWORD` | Initial root password; otherwise generated. |
| `MARIADB_DATABASE` | Initial database; otherwise named after the instance. |
| `MINIMARIADB_IDLE` | Background idle timeout, in seconds. |
| `MINIMARIADB_OFFLINE` | When set, disallow fetching additional roots. |
| `MINIMARIADB_MIRROR` | HTTPS base of an Alpine mirror, normally ending in `/alpine`. |
| `MINIMARIADB_ALPINE` | Override the Alpine release branch for downloads. |

Cached roots are under `~/Library/Caches/minimariadb` on macOS and the XDG cache
directory on Linux. If startup fails, inspect `logs`; a stopped instance yields
exit code 3 from `status`. If macOS refuses VM creation, verify the executable
has the hypervisor entitlement. On arm64 Linux, make `/dev/kvm` accessible to
your user. Avoid using a host or guest filesystem you do not trust.
