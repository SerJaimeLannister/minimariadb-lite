# minimariadb-lite

[**Try the browser demo**](https://serjaimelannister.github.io/minimariadb-lite/demo/)
· [Manual](MANUAL.md) · [Publish your own demo](web/README.md#publish-on-github-pages)

MariaDB 11.8 LTS as a single executable for Apple Silicon and Linux. The
`minimariadb` executable embeds a trimmed Alpine root assembled from official
APKs. [hyper9](https://github.com/progrium/hyper9) runs the Alpine binaries via
Hypervisor.framework on macOS or KVM on Linux, with a native fallback on
x86-64 Linux. No Docker, OrbStack, or separate database installation.

## Try it

From a local checkout, with Zig 0.16.0, `curl`, `jq`, `tar`, and `xz`:

```sh
make build
MINIMARIADB="$PWD/minimariadb" sh scripts/demo.sh
```

Or keep a database yourself:

```sh
./minimariadb app.mariadb "SELECT VERSION()"
./minimariadb app.mariadb
./minimariadb url app.mariadb
./minimariadb dump app.mariadb > backup.sql
./minimariadb stop app.mariadb
```

The `.mariadb` directory contains the data and credentials. The default
listener is loopback; the URL carries the root password. Treat this as a
development tool and keep backups: hyper9's Linux personality is experimental.

See the [manual](MANUAL.md) for command reference, Zig embedding, database
versions, and troubleshooting; see [web/README.md](web/README.md) for the
browser demo.

## Use cases

- **Try MariaDB SQL in a browser.** Run SQL against real InnoDB, try a MariaDB
  feature, or use the terminal for a tutorial. No backend server is needed.
  The browser demo is socket-only and resets on reload; it is not a JS client
  library or a drop-in equivalent to PGlite's API.
- **Run integration tests without Docker.** Create a fresh `.mariadb` per run,
  apply migrations, and pass your test runner a real `mysql://` connection:
  `./minimariadb run test.mariadb -- go test ./...`. Stop the instance before
  deleting it.
- **Work on a local application.** Run your app with
  `./minimariadb run app.mariadb -- npm start`, or pass the URL to a MySQL driver.
  Check your application's SQL against MariaDB specifically: MariaDB and
  Oracle MySQL aren't interchangeable for every feature.
- **Ship a Zig development tool with a database.** The
  [embedding API](MANUAL.md#embed-from-zig) runs the bundled database without
  requiring a system MariaDB install.

## Why this exists

Inspired by [**anilgulecha**'s Hacker News request](https://news.ycombinator.com/item?id=50651294)
for a “MySQL/mariadb-lite”:
[PGlite](https://pglite.dev/) gives PostgreSQL users an in-browser database and
an option for tests, but the MySQL ecosystem has fewer comparable options.
The comment also called out [litewire](https://github.com/ephpm/litewire).
This project takes a different route: it runs Alpine's actual MariaDB binaries
under hyper9, rather than emulating MariaDB's SQL behavior.

Ported from [minipg](https://github.com/progrium/minipg). The hyper9 submodule
stays pinned at `b27cacd`; `make deps` applies the checked-in MariaDB patch.
