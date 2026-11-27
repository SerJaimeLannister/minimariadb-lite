package e2e

// Iteration 2: background-server lifetime, host commands, dumps, database
// admin, password rotation, crash recovery and fetching other majors.

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// resolved is `dir` without symbolic links in its path: what a shell in
// `dir` prints as $PWD.
func resolved(t *testing.T, dir string) string {
	t.Helper()
	r, err := filepath.EvalSymlinks(dir)
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func TestIdleTimeout(t *testing.T) {
	e := newEnv(t)
	e.must("init", "app.mariadb")
	if _, errs, code := e.runWith("", []string{"MINIMARIADB_IDLE=2"}, "app.mariadb", "select 1"); code != 0 {
		t.Fatalf("query: %s", errs)
	}
	if !e.status("app.mariadb").running {
		t.Fatal("no background server after a query")
	}
	waitFor(t, "the idle server to stop", 30*time.Second, func() bool { return !e.status("app.mariadb").running })
	// The next command starts a new one.
	if got := e.query("app.mariadb", "select 2"); got != "2" {
		t.Errorf("query after idle stop: %q", got)
	}
}

func TestEnvAndRun(t *testing.T) {
	e := newEnv(t)
	e.must("init", "app.mariadb")
	out := e.must("env", "app.mariadb")
	if !strings.Contains(out, "export DATABASE_URL='mysql://") || !strings.Contains(out, "export MYSQL_DATABASE='app'") {
		t.Errorf("env: %q", out)
	}
	url := e.url("app.mariadb")
	got := e.must("run", "app.mariadb", "--", "sh", "-c", `echo "$DATABASE_URL|$MYSQL_DATABASE|$PWD"`)
	want := url + "|app|" + resolved(t, e.dir)
	if strings.TrimSpace(got) != want {
		t.Errorf("run: %q, want %q", got, want)
	}
	if _, _, code := e.run("run", "app.mariadb", "--", "sh", "-c", "exit 7"); code != 7 {
		t.Errorf("run's exit code: %d, want 7", code)
	}
	e.must("stop", "app.mariadb")

	// A running command holds the server open past the idle timeout, even
	// without connections.
	c := e.cmd("", []string{"MINIMARIADB_IDLE=1"}, "run", "app.mariadb", "--", "sleep", "6")
	if err := c.Start(); err != nil {
		t.Fatal(err)
	}
	time.Sleep(4 * time.Second)
	if !e.status("app.mariadb").running {
		t.Errorf("server stopped while run held it")
	}
	if err := c.Wait(); err != nil {
		t.Fatalf("run: %v", err)
	}
	waitFor(t, "the server to stop after run", 30*time.Second, func() bool { return !e.status("app.mariadb").running })
}

func TestDumpRestore(t *testing.T) {
	e := newEnv(t)
	e.must("init", "app.mariadb")
	e.query("app.mariadb", "create table t (id int primary key, s varchar(64)); insert into t select seq, md5(seq) from seq_1_to_500")
	sql := e.must("dump", "app.mariadb")
	if !strings.Contains(sql, "CREATE TABLE `t`") {
		t.Fatalf("dump: %.300q", sql)
	}
	os.WriteFile(e.path("d.sql"), []byte(sql), 0o644)
	// The same dump, written by mariadb-dump into the working directory.
	e.must("exec", "app.mariadb", "--", "mariadb-dump", "--result-file=d.dump")
	file, err := os.ReadFile(e.path("d.dump"))
	if err != nil || !strings.Contains(string(file), "CREATE TABLE `t`") {
		t.Fatalf("exec's dump: %v %.300q", err, file)
	}

	for _, c := range []struct {
		db, stdin string
		args      []string
	}{
		{"sqlfile", "", []string{"d.sql"}},
		{"sqlstdin", sql, nil},
		{"filefile", "", []string{"d.dump"}},
		{"filestdin", string(file), nil},
	} {
		e.must("create", "app.mariadb", c.db)
		args := append([]string{"restore", "app.mariadb", "-d", c.db}, c.args...)
		if out, errs, code := e.runWith(c.stdin, nil, args...); code != 0 {
			t.Errorf("%s: exit %d\n%s%s", c.db, code, out, errs)
			continue
		}
		e.must("default", "app.mariadb", c.db)
		if got := e.query("app.mariadb", "select count(*) from t"); got != "500" {
			t.Errorf("%s: %q rows, want 500", c.db, got)
		}
	}
	// A failing statement fails the restore.
	if _, _, code := e.runWith("select * from nope;", nil, "restore", "app.mariadb"); code == 0 {
		t.Errorf("a bad restore exited 0")
	}
}

func TestDatabases(t *testing.T) {
	e := newEnv(t)
	e.must("init", "app.mariadb")
	e.must("create", "app.mariadb", "other")
	out := e.must("dbs", "app.mariadb")
	if !strings.Contains(out, "* app") || !strings.Contains(out, "  other") {
		t.Errorf("dbs: %q", out)
	}
	if got := strings.TrimSpace(e.must("default", "app.mariadb")); got != "app" {
		t.Errorf("default: %q", got)
	}
	e.must("default", "app.mariadb", "other")
	if got := e.query("app.mariadb", "select database()"); got != "other" {
		t.Errorf("after default: %q", got)
	}
	if readToml(t, e.path("app.mariadb"))["database"] != "other" {
		t.Errorf("default not saved")
	}
	if !strings.HasSuffix(e.url("app.mariadb"), "/other") {
		t.Errorf("url doesn't follow the default")
	}
	if _, errs, code := e.run("drop", "app.mariadb", "other"); code == 0 || !strings.Contains(errs, "default") {
		t.Errorf("dropping the default: exit %d %q", code, errs)
	}
	if _, _, code := e.run("default", "app.mariadb", "missing"); code == 0 {
		t.Errorf("default to a missing database succeeded")
	}
	e.must("default", "app.mariadb", "app")
	e.must("drop", "app.mariadb", "other")
	if out := e.must("dbs", "app.mariadb"); strings.Contains(out, "other") {
		t.Errorf("dbs after drop: %q", out)
	}
	// -d picks a database for one command.
	e.must("create", "app.mariadb", "x")
	if got := strings.TrimSpace(e.must("exec", "app.mariadb", "-d", "x", "--", "mariadb", "-NB", "-e", "select database()")); got != "x" {
		t.Errorf("exec -d: %q", got)
	}
}

func TestPasswd(t *testing.T) {
	e := newEnv(t)
	e.must("init", "app.mariadb")
	e.query("app.mariadb", "select 1")
	old := e.url("app.mariadb")
	if db, err := connect(t, old); err != nil {
		t.Fatalf("connect with the first password: %v", err)
	} else {
		db.Close()
	}
	e.must("passwd", "app.mariadb")
	fresh := e.url("app.mariadb")
	if fresh == old {
		t.Fatal("url unchanged after passwd")
	}
	if c, err := connect(t, old); err == nil {
		c.Close()
		t.Errorf("the old password still works")
	}
	if c, err := connect(t, fresh); err != nil {
		t.Fatalf("connect with the new password: %v", err)
	} else {
		c.Close()
	}
	// The server keeps working with the new password: status counts
	// clients, and a restart uses it.
	if st := e.status("app.mariadb"); !st.running || st.clients < 0 {
		t.Errorf("status after passwd: %+v", st)
	}
	e.must("stop", "app.mariadb")
	if got := e.query("app.mariadb", "select 3"); got != "3" {
		t.Errorf("query after restart: %q", got)
	}
}

func TestCrashRecovery(t *testing.T) {
	e := newEnv(t)
	e.must("init", "app.mariadb")
	e.query("app.mariadb", "create table t (id int primary key, s varchar(200)); insert into t select seq, repeat('x', 200) from seq_1_to_20000")
	pid := int(runJSON(t, e, "app.mariadb")["pid"].(float64))
	if err := killServer(pid); err != nil {
		t.Fatalf("kill: %v", err)
	}
	waitFor(t, "the lock to be released", 15*time.Second, func() bool { return !e.status("app.mariadb").running })
	if got := e.query("app.mariadb", "select count(*) from t"); got != "20000" {
		t.Errorf("rows after crash: %q", got)
	}
	// mariadb-check reads every page of the table's data and index.
	if got := e.must("exec", "app.mariadb", "--", "mariadb-check", "--check"); !strings.Contains(got, "app.t") || !strings.Contains(got, "OK") {
		t.Errorf("mariadb-check: %q", got)
	}
	if logs := e.must("logs", "app.mariadb"); !strings.Contains(logs, "Starting crash recovery") {
		t.Logf("no recovery message in the log:\n%s", logs)
	}
}

// TestFetch downloads MariaDB 11.4 from Alpine's package mirror, so it runs
// only with MINIMARIADB_E2E_NET=1.
func TestFetch(t *testing.T) {
	if os.Getenv("MINIMARIADB_E2E_NET") != "1" {
		t.Skip("MINIMARIADB_E2E_NET=1 runs it (downloads from dl-cdn.alpinelinux.org)")
	}
	e := newEnv(t)
	// Its own cache, so prune doesn't touch the shared one.
	cache := e.path("cache")
	os.MkdirAll(cache, 0o700)
	e.useCache(cache)
	if _, errs, code := e.runWith("", []string{"MINIMARIADB_OFFLINE=1"}, "init", "off.mariadb", "--mariadb", "11.4"); code == 0 || !strings.Contains(errs, "offline") {
		t.Errorf("offline init: exit %d %q", code, errs)
	}
	if _, err := os.Stat(e.path("off.mariadb")); err == nil {
		t.Errorf("a failed init left off.mariadb")
	}
	e.must("fetch", "11.4")
	if out := e.must("versions"); !strings.Contains(out, "cached    11.") {
		t.Errorf("versions: %q", out)
	}
	e.must("init", "m114.mariadb", "--mariadb", "11.4")
	if got := e.query("m114.mariadb", "select version()"); !strings.HasPrefix(got, "11.4.") {
		t.Errorf("version() %q", got)
	}
	e.must("stop", "m114.mariadb")
	e.must("prune")
	if out := e.must("versions"); strings.Contains(out, "cached") {
		t.Errorf("versions after prune: %q", out)
	}
	// Opening it again downloads the root on demand.
	if got := e.query("m114.mariadb", "select 1"); got != "1" {
		t.Errorf("query after prune: %q", got)
	}
	matches, _ := filepath.Glob(filepath.Join(cache, "minimariadb", "roots", "sha256-*.json"))
	if len(matches) != 1 {
		t.Errorf("roots after reopening: %v", matches)
	}
}
