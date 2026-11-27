// Package e2e drives a built minimariadb binary end to end: it creates
// .mariadbs, starts and stops servers, and connects to them as an app would.
//
//	make build && (cd .dev/e2e && go test -v)
//
// MINIMARIADB names the binary (default ../../minimariadb). Every test gets
// its own HOME and runtime directory; the unpacked root is shared through
// MINIMARIADB_E2E_CACHE (default $TMPDIR/minimariadb-e2e-cache), so only the
// first test pays for unpacking it.
package e2e

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	_ "github.com/go-sql-driver/mysql"
)

var bin string

func TestMain(m *testing.M) {
	bin = os.Getenv("MINIMARIADB")
	if bin == "" {
		bin = "../../minimariadb"
	}
	abs, err := filepath.Abs(bin)
	if err != nil {
		panic(err)
	}
	bin = abs
	if _, err := os.Stat(bin); err != nil {
		fmt.Fprintf(os.Stderr, "e2e: no minimariadb binary at %s (set MINIMARIADB)\n", bin)
		os.Exit(1)
	}
	os.Exit(m.Run())
}

// env is one test's world: a working directory and the environment
// minimariadb runs in.
type env struct {
	t    *testing.T
	dir  string
	home string
	vars []string
}

func newEnv(t *testing.T) *env {
	t.Helper()
	dir := t.TempDir()
	cache := os.Getenv("MINIMARIADB_E2E_CACHE")
	if cache == "" {
		cache = filepath.Join(os.TempDir(), "minimariadb-e2e-cache")
	}
	home := filepath.Join(dir, "home")
	run := filepath.Join(dir, "run")
	for _, d := range []string{home, run, cache} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	e := &env{t: t, dir: dir, home: home}
	for _, kv := range os.Environ() {
		k, _, _ := strings.Cut(kv, "=")
		switch k {
		case "HOME", "XDG_CACHE_HOME", "XDG_RUNTIME_DIR", "XDG_STATE_HOME", "MINIMARIADB_IDLE":
			continue
		}
		// A database waiting in this shell's environment, as an app's
		// would be, is none of the tests' business.
		if strings.HasPrefix(k, "MARIADB_") || strings.HasPrefix(k, "MYSQL") || k == "DATABASE_URL" {
			continue
		}
		e.vars = append(e.vars, kv)
	}
	e.vars = append(e.vars, "HOME="+home, "XDG_RUNTIME_DIR="+run)
	e.useCache(cache)
	t.Cleanup(e.stopAll)
	return e
}

// useCache points minimariadb's root cache at `dir`: with XDG_CACHE_HOME,
// and on macOS, which ignores it, by making the home's Library/Caches a
// link to it.
func (e *env) useCache(dir string) {
	e.t.Helper()
	e.setVar("XDG_CACHE_HOME=" + dir)
	if runtime.GOOS != "darwin" {
		return
	}
	lib := filepath.Join(e.home, "Library")
	if err := os.MkdirAll(lib, 0o700); err != nil {
		e.t.Fatal(err)
	}
	link := filepath.Join(lib, "Caches")
	os.Remove(link)
	if err := os.Symlink(dir, link); err != nil {
		e.t.Fatal(err)
	}
}

// setVar sets one variable of the environment, replacing any earlier value.
func (e *env) setVar(kv string) {
	k, _, _ := strings.Cut(kv, "=")
	vars := e.vars[:0]
	for _, v := range e.vars {
		if vk, _, _ := strings.Cut(v, "="); vk != k {
			vars = append(vars, v)
		}
	}
	e.vars = append(vars, kv)
}

func (e *env) path(name string) string { return filepath.Join(e.dir, name) }

func (e *env) cmd(stdin string, extra []string, args ...string) *exec.Cmd {
	c := exec.Command(bin, args...)
	c.Dir = e.dir
	c.Env = append(append([]string{}, e.vars...), extra...)
	if stdin != "" {
		c.Stdin = strings.NewReader(stdin)
	}
	return c
}

// run runs minimariadb and returns its stdout, stderr and exit code.
func (e *env) run(args ...string) (string, string, int) {
	return e.runWith("", nil, args...)
}

func (e *env) runWith(stdin string, extra []string, args ...string) (string, string, int) {
	e.t.Helper()
	c := e.cmd(stdin, extra, args...)
	var out, errb bytes.Buffer
	c.Stdout, c.Stderr = &out, &errb
	err := c.Run()
	code := 0
	if err != nil {
		ee, ok := err.(*exec.ExitError)
		if !ok {
			e.t.Fatalf("minimariadb %v: %v", args, err)
		}
		code = ee.ExitCode()
	}
	return out.String(), errb.String(), code
}

// must runs minimariadb and fails the test unless it exits 0.
func (e *env) must(args ...string) string {
	e.t.Helper()
	out, errs, code := e.run(args...)
	if code != 0 {
		e.t.Fatalf("minimariadb %v: exit %d\nstdout: %s\nstderr: %s", args, code, out, errs)
	}
	return out
}

// query runs one statement through the bare form and returns the mariadb
// client's batch output without column names.
func (e *env) query(db, sql string) string {
	e.t.Helper()
	return strings.TrimSpace(e.must("exec", db, "--", "mariadb", "-NB", "-e", sql))
}

func (e *env) url(db string) string {
	e.t.Helper()
	return strings.TrimSpace(e.must("url", db))
}

// dsn turns a mysql:// URL into the MySQL driver's data source name.
func dsn(raw string) (string, error) {
	u, err := url.Parse(raw)
	if err != nil {
		return "", err
	}
	if (u.Scheme != "mysql" && u.Scheme != "mariadb") || u.User == nil {
		return "", fmt.Errorf("%s isn't a mysql://user:password@host:port/database URL", raw)
	}
	password, _ := u.User.Password()
	return fmt.Sprintf("%s:%s@tcp(%s)/%s", u.User.Username(), password, u.Host, strings.TrimPrefix(u.Path, "/")), nil
}

// connect opens a pooled connection to the server at `raw`, a mysql:// URL.
// The pool holds one connection at most, so the server counts one client.
func connect(t *testing.T, raw string) (*sql.DB, error) {
	t.Helper()
	d, err := dsn(raw)
	if err != nil {
		return nil, err
	}
	db, err := sql.Open("mysql", d)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if err := db.PingContext(ctx); err != nil {
		db.Close()
		return nil, err
	}
	return db, nil
}

func (e *env) connect(raw string) *sql.DB {
	e.t.Helper()
	db, err := connect(e.t, raw)
	if err != nil {
		e.t.Fatalf("connect %s: %v", raw, err)
	}
	e.t.Cleanup(func() { db.Close() })
	return db
}

// scalar runs one statement on `db` and scans its single value: NULL for
// SQL NULL.
func scalar(t *testing.T, db *sql.DB, query string) string {
	t.Helper()
	var v sql.NullString
	if err := db.QueryRowContext(context.Background(), query).Scan(&v); err != nil {
		t.Fatalf("%s: %v", query, err)
	}
	if !v.Valid {
		return "NULL"
	}
	return v.String
}

// stopAll stops every server this test's .mariadbs have, so none outlives
// it.
func (e *env) stopAll() {
	entries, _ := os.ReadDir(e.dir)
	for _, de := range entries {
		if strings.HasSuffix(de.Name(), ".mariadb") {
			c := e.cmd("", nil, "stop", de.Name())
			c.Run()
		}
	}
}

type status struct {
	running bool
	port    int
	clients int
}

func (e *env) status(db string) status {
	e.t.Helper()
	out, errs, code := e.run("status", db)
	switch code {
	case 3:
		return status{}
	case 0:
	default:
		e.t.Fatalf("status: exit %d: %s", code, errs)
	}
	s := status{running: true, clients: -1}
	for _, line := range strings.Split(out, "\n") {
		f := strings.Fields(line)
		if len(f) < 2 {
			continue
		}
		switch f[0] {
		case "listen":
			_, p, _ := strings.Cut(f[1], ":")
			s.port, _ = strconv.Atoi(p)
		case "clients":
			s.clients, _ = strconv.Atoi(f[1])
		}
	}
	return s
}

func waitFor(t *testing.T, what string, d time.Duration, f func() bool) {
	t.Helper()
	deadline := time.Now().Add(d)
	for !f() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out after %v waiting for %s", d, what)
		}
		time.Sleep(200 * time.Millisecond)
	}
}

func readToml(t *testing.T, db string) map[string]string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(db, "minimariadb.toml"))
	if err != nil {
		t.Fatal(err)
	}
	m := map[string]string{}
	for _, line := range strings.Split(string(b), "\n") {
		k, v, ok := strings.Cut(line, " = ")
		if ok && !strings.HasPrefix(k, "#") {
			m[k] = strings.Trim(v, `"`)
		}
	}
	return m
}

func TestVersionAndHelp(t *testing.T) {
	e := newEnv(t)
	if out := e.must("-v"); !strings.HasPrefix(out, "minimariadb ") {
		t.Errorf("-v printed %q", out)
	}
	if out := e.must("--help"); !strings.Contains(out, "minimariadb <mariadb>") {
		t.Errorf("--help printed %q", out)
	}
	if _, _, code := e.run("serve"); code != 2 {
		t.Errorf("serve without a .mariadb: exit %d, want 2", code)
	}
}

func TestInit(t *testing.T) {
	e := newEnv(t)
	out := e.must("init", "app.mariadb")
	if !strings.Contains(out, "created app.mariadb") {
		t.Errorf("init printed %q", out)
	}
	for _, f := range []string{"minimariadb.toml", "data/mariadb_upgrade_info"} {
		if _, err := os.Stat(e.path("app.mariadb/" + f)); err != nil {
			t.Errorf("%s: %v", f, err)
		}
	}
	m := readToml(t, e.path("app.mariadb"))
	if m["database"] != "app" || m["user"] != "root" || len(m["password"]) < 16 || m["format"] != "1" {
		t.Errorf("minimariadb.toml: %v", m)
	}
	// The password is in there: keep it out of the failure message.
	if m["mariadb.last_opened"] == "" || m["mariadb.arch"] == "" {
		t.Errorf("minimariadb.toml doesn't record the version and arch: %q, %q", m["mariadb.last_opened"], m["mariadb.arch"])
	}
	if st, err := os.Stat(e.path("app.mariadb/minimariadb.toml")); err == nil && st.Mode().Perm() != 0o600 {
		t.Errorf("minimariadb.toml mode %v, want 0600", st.Mode().Perm())
	}
	if st, err := os.Stat(e.path("app.mariadb")); err == nil && st.Mode().Perm() != 0o700 {
		t.Errorf("app.mariadb mode %v, want 0700", st.Mode().Perm())
	}
	if e.status("app.mariadb").running {
		t.Errorf("init left a server running")
	}
	if _, errs, code := e.run("init", "app.mariadb"); code == 0 || !strings.Contains(errs, "exists") {
		t.Errorf("init on an existing path: exit %d, %q", code, errs)
	}
	// The database is named after the directory, and the server is the one
	// minimariadb.toml records.
	if got := e.query("app.mariadb", "select database()"); got != "app" {
		t.Errorf("database() = %q", got)
	}
	if got := e.query("app.mariadb", "select version()"); !strings.HasPrefix(got, m["mariadb.last_opened"]) {
		t.Errorf("version() = %q, toml says %q", got, m["mariadb.last_opened"])
	}
}

func TestBareFormAndPersistence(t *testing.T) {
	e := newEnv(t)
	// The bare form creates a missing .mariadb.
	_, errs, code := e.run("data.mariadb", "create table t (a int); insert into t values (1), (2)")
	if code != 0 || !strings.Contains(errs, "creating data.mariadb") {
		t.Fatalf("bare form: exit %d\n%s", code, errs)
	}
	// Statements from stdin.
	out, _, code := e.runWith("select sum(a) from t;\n", nil, "data.mariadb")
	if code != 0 || !strings.Contains(out, "3") {
		t.Errorf("stdin: exit %d, %q", code, out)
	}
	// Back-to-back commands share one server.
	s1 := e.status("data.mariadb")
	e.query("data.mariadb", "select 1")
	s2 := e.status("data.mariadb")
	if !s1.running || s1.port != s2.port {
		t.Errorf("status before and after: %+v %+v", s1, s2)
	}
	// Data survives a stop and a fresh server.
	e.must("stop", "data.mariadb")
	if e.status("data.mariadb").running {
		t.Fatal("still running after stop")
	}
	if got := e.query("data.mariadb", "select group_concat(a order by a separator ',') from t"); got != "1,2" {
		t.Errorf("after restart: %q", got)
	}
	// A SQL error is the client's exit code, and it stops the statements
	// after the failing one.
	if _, _, code := e.run("data.mariadb", "select * from nope"); code == 0 {
		t.Errorf("failing statement exited 0")
	}
	_, _, code = e.run("data.mariadb", "insert into t values (3); select * from nope; insert into t values (4)")
	if got := e.query("data.mariadb", "select count(*) from t"); code == 0 || got != "3" {
		t.Errorf("statements after an error: exit %d, %s rows, want exit != 0 and 3", code, got)
	}
}

func TestAppConnection(t *testing.T) {
	e := newEnv(t)
	e.must("init", "app.mariadb")
	url := e.url("app.mariadb")
	if !strings.HasPrefix(url, "mysql://root:") || !strings.HasSuffix(url, "/app") {
		t.Fatalf("url = %q", url)
	}
	// Start the server, then connect as an app with the URL.
	e.query("app.mariadb", "select 1")
	url = e.url("app.mariadb")
	db := e.connect(url)
	if _, err := db.Exec("create table kv (k varchar(64) primary key, v varchar(255))"); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec("insert into kv values ('a', 'b')"); err != nil {
		t.Fatal(err)
	}
	// The server counts the app's connection.
	waitFor(t, "clients = 1", 10*time.Second, func() bool { return e.status("app.mariadb").clients == 1 })
	// A wrong password is refused: a password, not trust.
	bad := strings.Replace(url, "root:", "root:x", 1)
	if c, err := connect(t, bad); err == nil {
		c.Close()
		t.Errorf("connected with a wrong password")
	}
	// MariaDB listens on loopback only, with the settings minimariadb chose.
	if got := scalar(t, db, "select @@bind_address"); got != "127.0.0.1" {
		t.Errorf("@@bind_address = %q", got)
	}
	if got := scalar(t, db, "select @@innodb_use_native_aio"); got != "0" {
		t.Errorf("@@innodb_use_native_aio = %q, want 0", got)
	}
}

func TestExec(t *testing.T) {
	e := newEnv(t)
	e.must("init", "app.mariadb")
	e.query("app.mariadb", "create table t (a int); insert into t values (42)")
	// A tool writes into the caller's directory, and dumps the .mariadb's
	// database without being told which.
	e.must("exec", "app.mariadb", "--", "mariadb-dump", "--result-file=dump.sql")
	b, err := os.ReadFile(e.path("dump.sql"))
	if err != nil || !bytes.Contains(b, []byte("CREATE TABLE `t`")) {
		t.Errorf("dump.sql: %v %q", err, b)
	}
	// -d picks the database; the tool's own arguments pick another.
	if got := strings.TrimSpace(e.must("exec", "app.mariadb", "-d", "mysql", "--", "mariadb", "-NB", "-e", "select database()")); got != "mysql" {
		t.Errorf("exec -d mysql: %q", got)
	}
	if got := strings.TrimSpace(e.must("exec", "app.mariadb", "--", "mariadb", "-NB", "app", "-e", "select database()")); got != "app" {
		t.Errorf("exec with a database by position: %q", got)
	}
	if out := e.must("exec", "app.mariadb", "-d", "mysql", "--", "mariadb-dump", "--no-data"); !strings.Contains(out, "CREATE TABLE `global_priv`") {
		t.Errorf("exec -d mysql -- mariadb-dump: %.200q", out)
	}
	// The connection is in the environment, for scripts.
	want := "root@127.0.0.1:" + strconv.Itoa(e.status("app.mariadb").port) + "/app"
	if got := strings.TrimSpace(e.must("exec", "app.mariadb", "--", "sh", "-c", `echo "$MYSQL_USER@$MYSQL_HOST:$MYSQL_TCP_PORT/$MYSQL_DATABASE"`)); got != want {
		t.Errorf("exec's environment: %q, want %q", got, want)
	}
	if _, _, code := e.run("exec", "app.mariadb", "--", "no-such-tool"); code != 127 {
		t.Errorf("missing tool: exit %d, want 127", code)
	}
	if _, _, code := e.run("exec", "app.mariadb", "--", "sh", "-c", "exit 7"); code != 7 {
		t.Errorf("exit status: %d, want 7", code)
	}
}

// serve starts `minimariadb serve` in the foreground and waits until it's
// ready.
func (e *env) serve(db string, args ...string) (*exec.Cmd, *bytes.Buffer) {
	e.t.Helper()
	c := e.cmd("", nil, append([]string{"serve", db}, args...)...)
	var out bytes.Buffer
	c.Stdout, c.Stderr = &out, &out
	if err := c.Start(); err != nil {
		e.t.Fatal(err)
	}
	e.t.Cleanup(func() {
		c.Process.Signal(syscall.SIGINT)
		c.Wait()
	})
	waitFor(e.t, "serve to be ready", 2*time.Minute, func() bool {
		return strings.Contains(out.String(), "minimariadb: ready")
	})
	return c, &out
}

func TestServe(t *testing.T) {
	e := newEnv(t)
	e.must("init", "app.mariadb")
	port := freePort(t)
	c, out := e.serve("app.mariadb", "-p", strconv.Itoa(port))
	st := e.status("app.mariadb")
	if !st.running || st.port != port {
		t.Errorf("status: %+v, want port %d", st, port)
	}
	// One server per .mariadb.
	if _, errs, code := e.run("serve", "app.mariadb"); code == 0 || !strings.Contains(errs, "already running") {
		t.Errorf("second serve: exit %d %q", code, errs)
	}
	// Clients use the running server.
	if got := e.query("app.mariadb", "select 7"); got != "7" {
		t.Errorf("query: %q", got)
	}
	if logs := e.must("logs", "app.mariadb"); !strings.Contains(logs, "ready on 127.0.0.1") {
		t.Errorf("logs: %q", logs)
	}
	// Ctrl-C: a clean shutdown and exit 0.
	c.Process.Signal(syscall.SIGINT)
	done := make(chan error, 1)
	go func() { done <- c.Wait() }()
	select {
	case err := <-done:
		if err != nil {
			t.Errorf("serve exited: %v\n%s", err, out)
		}
	case <-time.After(45 * time.Second):
		t.Fatal("serve didn't exit after SIGINT")
	}
	if !strings.Contains(out.String(), "mariadbd: Shutdown complete") {
		t.Errorf("no clean shutdown in the log:\n%s", out)
	}
	if e.status("app.mariadb").running {
		t.Errorf("still running")
	}
	// The log outlives the server.
	if logs := e.must("logs", "app.mariadb"); !strings.Contains(logs, "Shutdown complete") {
		t.Errorf("logs after stop: %q", logs)
	}
}

func TestPortFallback(t *testing.T) {
	e := newEnv(t)
	e.must("init", "app.mariadb")
	stored, _ := strconv.Atoi(readToml(t, e.path("app.mariadb"))["port"])
	l, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", stored))
	if err != nil {
		t.Skipf("can't take port %d: %v", stored, err)
	}
	defer l.Close()
	e.query("app.mariadb", "select 1")
	st := e.status("app.mariadb")
	if st.port == stored || st.port == 0 {
		t.Errorf("port %d with %d taken", st.port, stored)
	}
	if !strings.Contains(e.url("app.mariadb"), fmt.Sprintf(":%d/", st.port)) {
		t.Errorf("url doesn't use the running port")
	}
}

// TestListen: `serve --listen ADDR` has MariaDB bind ADDR, and the URL still
// names loopback. There's no `--trust`: MariaDB's accounts always need the
// password, whichever address the server listens on.
func TestListen(t *testing.T) {
	e := newEnv(t)
	e.must("init", "app.mariadb")
	port := freePort(t)
	if _, errs, code := e.run("serve", "app.mariadb", "--listen", "db.example", "-p", strconv.Itoa(port)); code == 0 || !strings.Contains(errs, "--listen takes one IP address") {
		t.Errorf("serve --listen db.example: exit %d %q", code, errs)
	}
	e.serve("app.mariadb", "--listen", "0.0.0.0", "-p", strconv.Itoa(port))
	if st := e.status("app.mariadb"); !st.running || st.port != port {
		t.Errorf("status: %+v, want port %d", st, port)
	}
	url := e.url("app.mariadb")
	if !strings.Contains(url, fmt.Sprintf("@127.0.0.1:%d/", port)) {
		t.Fatalf("url = %q", url)
	}
	db := e.connect(url)
	if got := scalar(t, db, "select @@bind_address"); got != "*" {
		t.Errorf("@@bind_address = %q, want *", got)
	}
	// Still a password.
	if c, err := connect(t, strings.Replace(url, "root:", "root:x", 1)); err == nil {
		c.Close()
		t.Errorf("connected with a wrong password to a server on 0.0.0.0")
	}
}

func TestNotAMariadb(t *testing.T) {
	e := newEnv(t)
	os.Mkdir(e.path("plain"), 0o755)
	if _, errs, code := e.run("status", "plain"); code != 1 || !strings.Contains(errs, "isn't a .mariadb") {
		t.Errorf("status on a plain dir: exit %d %q", code, errs)
	}
	if _, errs, code := e.run("stop", "missing.mariadb"); code != 1 || !strings.Contains(errs, "doesn't exist") {
		t.Errorf("stop on a missing path: exit %d %q", code, errs)
	}
	// A format from the future is refused.
	e.must("init", "app.mariadb")
	toml := e.path("app.mariadb/minimariadb.toml")
	b, _ := os.ReadFile(toml)
	os.WriteFile(toml, bytes.Replace(b, []byte("format = 1"), []byte("format = 99"), 1), 0o600)
	if _, errs, code := e.run("app.mariadb", "select 1"); code == 0 || !strings.Contains(errs, "newer minimariadb") {
		t.Errorf("newer format: exit %d %q", code, errs)
	}
}

func freePort(t *testing.T) int {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	return l.Addr().(*net.TCPAddr).Port
}

// runtimeGlobs lists where a running server's run.json may be: under the
// test's XDG_RUNTIME_DIR, or in $TMPDIR/minimariadb-$UID on macOS, which
// ignores that variable.
func runtimeGlobs(e *env) []string {
	patterns := []string{filepath.Join(e.dir, "run", "minimariadb", "*", "run.json")}
	if runtime.GOOS == "darwin" {
		patterns = append(patterns, filepath.Join(os.TempDir(), fmt.Sprintf("minimariadb-%d", os.Getuid()), "*", "run.json"))
	}
	return patterns
}

// runJSON reads the running server's run.json. Another test run's server
// may be up for a .mariadb of the same name, so the instance's path is
// compared, resolved.
func runJSON(t *testing.T, e *env, db string) map[string]any {
	t.Helper()
	want, err := filepath.EvalSymlinks(e.path(db))
	if err != nil {
		t.Fatal(err)
	}
	for _, pattern := range runtimeGlobs(e) {
		matches, _ := filepath.Glob(pattern)
		for _, m := range matches {
			b, err := os.ReadFile(m)
			if err != nil {
				continue
			}
			var v map[string]any
			if json.Unmarshal(b, &v) == nil && fmt.Sprint(v["instance"]) == want {
				return v
			}
		}
	}
	t.Fatalf("no run.json for %s", db)
	return nil
}

func TestRuntimeFiles(t *testing.T) {
	e := newEnv(t)
	e.must("init", "app.mariadb")
	e.query("app.mariadb", "select 1")
	v := runJSON(t, e, "app.mariadb")
	sock := fmt.Sprint(v["control"])
	if st, err := os.Stat(filepath.Dir(sock)); err != nil || st.Mode().Perm() != 0o700 {
		t.Errorf("runtime dir: %v %v", err, st)
	}
	if v["protocol"] != float64(1) {
		t.Errorf("protocol %v", v["protocol"])
	}
	e.must("stop", "app.mariadb")
	if _, err := os.Stat(sock); err == nil {
		t.Errorf("control socket left behind")
	}
}
