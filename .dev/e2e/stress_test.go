//go:build stress

package e2e

// The stress suite: crash and durability, load and soak, resource limits,
// and recovery drills. It's slow, so it only builds with -tags stress:
//
//	make stress                         # builds ./minimariadb, then runs it
//	STRESS_ROUNDS=50 STRESS_SOAK=30m make stress
//
// Knobs (environment):
//
//	STRESS_ROUNDS  crash rounds per kill mode (default 6)
//	STRESS_SOAK    load soak duration (default 2m)
//	STRESS_SCALE   TPC-B scale factor (default 10: a million accounts)
//	STRESS_SEED    random seed, to replay a run (default: the time)
//	STRESS_RUN     a -run pattern, through make (default Stress)
//
// Every check ends with CHECK TABLE over every user table, a look for
// corruption in the server's log, and innochecksum over the stopped
// instance where the root's binaries run on the host (Linux).
//
// MariaDB is one multithreaded process whose clients are threads, not a
// postmaster with a process per client, so there's no killing a backend or
// the WAL writer in place: every kill here is a crash the next start
// recovers from, and the load is TPC-B from Go connections, as the root
// ships no benchmark client.

import (
	"bufio"
	"bytes"
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
	"io"
	"math/rand"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/go-sql-driver/mysql"
)

var stressRand *rand.Rand

func init() {
	seed := time.Now().UnixNano()
	if s := os.Getenv("STRESS_SEED"); s != "" {
		seed, _ = strconv.ParseInt(s, 10, 64)
	}
	fmt.Fprintf(os.Stderr, "stress: STRESS_SEED=%d\n", seed)
	stressRand = rand.New(rand.NewSource(seed))
}

var randMu sync.Mutex

func rnd(n int) int {
	randMu.Lock()
	defer randMu.Unlock()
	return stressRand.Intn(n)
}

func envInt(name string, def int) int {
	if v, err := strconv.Atoi(os.Getenv(name)); err == nil && v > 0 {
		return v
	}
	return def
}

func envDuration(name string, def time.Duration) time.Duration {
	if v, err := time.ParseDuration(os.Getenv(name)); err == nil && v > 0 {
		return v
	}
	return def
}

// stressEnv is an env whose background servers don't stop on their own.
// InnoDB always checksums its pages and syncs its log at every commit.
func stressEnv(t *testing.T) *env {
	e := newEnv(t)
	e.setVar("MINIMARIADB_IDLE=3600")
	return e
}

// start makes sure a background server is running and returns its URL.
func (e *env) start(db string) string {
	e.t.Helper()
	e.query(db, "select 1")
	return e.url(db)
}

func (e *env) serverPid(db string) int {
	e.t.Helper()
	return int(runJSON(e.t, e, db)["pid"].(float64))
}

// serverProcs lists a server's host processes: the minimariadb server
// itself and, on h9's Linux native backend, its stubs (one per guest
// address space, each a child of the server in its own process group),
// by pid, with their names. Zombies are left out.
func serverProcs(server int) map[int]string {
	out := map[int]string{}
	// ps, where there's no /proc: macOS too.
	b, err := exec.Command("ps", "-axo", "pid=,ppid=,pgid=,stat=,comm=").Output()
	if err != nil {
		return out
	}
	for _, l := range strings.Split(string(b), "\n") {
		f := strings.Fields(l)
		if len(f) < 5 {
			continue
		}
		pid, _ := strconv.Atoi(f[0])
		ppid, _ := strconv.Atoi(f[1])
		pgrp, _ := strconv.Atoi(f[2])
		if pid == server || ppid == server || pgrp == server {
			if strings.HasPrefix(f[3], "Z") {
				continue
			}
			out[pid] = strings.Join(f[4:], " ")
		}
	}
	return out
}

func stubs(server int) []int {
	var out []int
	for pid, name := range serverProcs(server) {
		if pid != server && strings.Contains(name, "stub") {
			out = append(out, pid)
		}
	}
	return out
}

// procRSS is a process's resident memory in MB: /proc on Linux, ps
// elsewhere.
func procRSS(pid int) int64 {
	if b, err := os.ReadFile(fmt.Sprintf("/proc/%d/status", pid)); err == nil {
		for _, l := range strings.Split(string(b), "\n") {
			if strings.HasPrefix(l, "VmRSS:") {
				n, _ := strconv.ParseInt(strings.Fields(l)[1], 10, 64)
				return n / 1024
			}
		}
	}
	b, err := exec.Command("ps", "-o", "rss=", "-p", strconv.Itoa(pid)).Output()
	if err != nil {
		return 0
	}
	n, _ := strconv.ParseInt(strings.TrimSpace(string(b)), 10, 64)
	return n / 1024
}

// waitStopped waits for a killed server's lock to be released.
func (e *env) waitStopped(db string, pgid int) {
	e.t.Helper()
	start := time.Now()
	deadline := start.Add(60 * time.Second)
	for {
		_, _, code := e.run("status", db)
		if code == 3 {
			break
		}
		if time.Now().After(deadline) {
			e.t.Fatalf("the lock on %s is still held 60s after the kill; the server's processes: %v", db, serverProcs(pgid))
		}
		time.Sleep(100 * time.Millisecond)
	}
	if left := serverProcs(pgid); len(left) > 0 {
		e.t.Errorf("the lock is free but the server's processes remain: %v", left)
	}
	e.t.Logf("lock released %v after the kill", time.Since(start).Round(time.Millisecond))
}

// check runs the integrity check that works on a running server: CHECK
// TABLE on every user table, which walks each index against its rows and
// verifies the checksum of every page it reads, then a look for corruption
// in the server's log.
func (e *env) check(db string) {
	e.t.Helper()
	tables := e.query(db, "set session group_concat_max_len = 1000000;"+
		" select coalesce(group_concat(concat('`', table_schema, '`.`', table_name, '`')), '')"+
		" from information_schema.tables where table_type = 'base table'"+
		" and table_schema not in ('mysql', 'information_schema', 'performance_schema', 'sys')")
	if tables == "" {
		e.t.Errorf("CHECK TABLE: %s has no user tables", db)
		return
	}
	out := e.query(db, "check table "+tables)
	for _, l := range strings.Split(out, "\n") {
		if f := strings.Fields(l); len(f) < 4 || f[len(f)-1] != "OK" {
			e.t.Errorf("check table:\n%s", out)
			break
		}
	}
	if bad := corruption(e.must("logs", db)); bad != "" {
		e.t.Errorf("the server's log reports corruption:\n%s", bad)
	}
}

// corruption returns the lines of a server's log that report corrupt
// pages or a checksum that didn't match.
func corruption(logs string) string {
	var out []string
	for _, l := range strings.Split(logs, "\n") {
		if l = strings.ToLower(l); strings.Contains(l, "corrupt") || strings.Contains(l, "checksum") {
			out = append(out, l)
		}
	}
	return strings.Join(out, "\n")
}

// innochecksum stops the server and runs innochecksum over the stopped
// instance's tablespaces: every page's checksum, as pg_checksums --check
// does a Postgres cluster's. It runs the root's own binary on the host,
// through the root's musl loader, since minimariadb has no way to run a
// tool without a server; it's skipped where that isn't possible. The
// system tablespace is left out: innochecksum takes its doublewrite
// buffer, copies of other tablespaces' pages, for mismatches.
func (e *env) innochecksum(db string) {
	e.t.Helper()
	e.must("stop", db)
	if runtime.GOOS != "linux" || (runtime.GOARCH != "amd64" && runtime.GOARCH != "arm64") {
		e.t.Logf("innochecksum: the root's binaries don't run on %s/%s; skipped", runtime.GOOS, runtime.GOARCH)
		return
	}
	cache := os.Getenv("MINIMARIADB_E2E_CACHE")
	if cache == "" {
		cache = filepath.Join(os.TempDir(), "minimariadb-e2e-cache")
	}
	loaders, _ := filepath.Glob(filepath.Join(cache, "minimariadb", "roots", "*", "lib", "ld-musl-*.so.1"))
	if len(loaders) == 0 {
		e.t.Logf("innochecksum: no unpacked root with a musl loader under %s; skipped", cache)
		return
	}
	root := filepath.Dir(filepath.Dir(loaders[0]))
	data := e.path(db + "/data")
	files, _ := filepath.Glob(filepath.Join(data, "*", "*.ibd"))
	undo, _ := filepath.Glob(filepath.Join(data, "undo*"))
	files = append(files, undo...)
	if len(files) == 0 {
		e.t.Errorf("innochecksum: no tablespaces under %s", data)
		return
	}
	lib := filepath.Join(root, "lib") + ":" + filepath.Join(root, "usr/lib") + ":" + filepath.Join(root, "usr/lib/mariadb")
	bad := 0
	for _, f := range files {
		out, err := exec.Command(loaders[0], "--library-path", lib, filepath.Join(root, "usr/bin/innochecksum"), f).CombinedOutput()
		if err != nil || len(out) > 0 {
			bad++
			if bad <= 5 {
				e.t.Errorf("innochecksum %s: %v\n%s", f, err, out)
			}
		}
	}
	e.t.Logf("innochecksum: %d tablespaces, %d bad", len(files), bad)
}

// ---------------------------------------------------------------------------
// Crash and durability

// The workload: writers append rows to a log, each in a transaction that
// also moves money between two accounts and counts the row. A writer
// records a sequence number as acknowledged only after COMMIT returns.
// After a crash, every acknowledged row must be there with the right
// contents, at most the one in-flight row past it may be, the log has no
// gaps, the accounts still sum to what they started with, and each
// writer's counter counts its rows. The last is what a copy or a dump
// read at one snapshot shows even without the acknowledgements.
const (
	nAccounts = 100
	startBal  = 1000
)

const crashSchema = `
create table log (writer int, seq bigint, reps int, payload text,
	pmd5 char(32) as (md5(payload)) virtual, primary key (writer, seq), index log_payload (pmd5)) engine=innodb;
create table accounts (id int primary key, balance bigint not null) engine=innodb;
insert into accounts select seq, 1000 from seq_1_to_100;
create table counters (writer int primary key, n bigint not null) engine=innodb;
insert into counters select seq, 0 from seq_0_to_9;
create table bulk (id bigint auto_increment primary key, writer int, data blob) engine=innodb;
`

// logDigest counts the log and digests every row in it, whatever order
// they're read in: the same rows give the same number.
const logDigest = "select count(*), bit_xor(cast(conv(substr(md5(concat_ws(':', writer, seq, reps, payload)), 1, 16), 16, 10) as unsigned)) from log"

type crashWorkload struct {
	writers int
	acked   []atomic.Int64 // per writer: the last acknowledged seq
	errs    []error
}

// run writes until ctx is done or the connection breaks. Each writer
// continues from the seq it finds in the table.
func (w *crashWorkload) run(ctx context.Context, url string) (wait func()) {
	var wg sync.WaitGroup
	w.errs = make([]error, w.writers+1)
	for i := 0; i < w.writers; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			w.errs[id] = w.writer(ctx, url, id)
		}(i)
	}
	// A bulk writer, so kills land during big multi-page writes too.
	// InnoDB checkpoints and flushes pages on its own: there's no
	// checkpoint to ask for.
	wg.Add(1)
	go func() {
		defer wg.Done()
		w.errs[w.writers] = w.bulk(ctx, url)
	}()
	return wg.Wait
}

// bulk writes rows too big for a page, several at a time, and deletes as
// many, so pages split and merge under the writers.
func (w *crashWorkload) bulk(ctx context.Context, url string) error {
	c, err := openClient(url)
	if err != nil {
		return err
	}
	defer c.Close()
	for ctx.Err() == nil {
		time.Sleep(time.Duration(200+rnd(800)) * time.Millisecond)
		// 20 rows of 64 KB each.
		if _, err := c.c.ExecContext(ctx, "insert into bulk (writer, data) select -1, repeat(md5(concat_ws(':', seq, ?)), 2000) from seq_1_to_20", rnd(1<<30)); err != nil {
			return err
		}
		if _, err := c.c.ExecContext(ctx, "delete from bulk order by id limit 10"); err != nil {
			return err
		}
	}
	return nil
}

func (w *crashWorkload) writer(ctx context.Context, url string, id int) error {
	c, err := openClient(url)
	if err != nil {
		return err
	}
	defer c.Close()
	var seq int64
	if err := c.c.QueryRowContext(ctx, "select coalesce(max(seq), 0) from log where writer = ?", id).Scan(&seq); err != nil {
		return err
	}
	w.acked[id].Store(seq)
	for ctx.Err() == nil {
		seq++
		reps := 1 + rnd(4)
		if rnd(20) == 0 {
			reps = 200 + rnd(400) // an off-page row, 6 to 19 KB
		}
		a, b := 1+rnd(nAccounts), 1+rnd(nAccounts)
		if a > b {
			a, b = b, a
		}
		amt := rnd(50)
		tx, err := c.c.BeginTx(ctx, nil)
		if err != nil {
			return err
		}
		defer tx.Rollback()
		if _, err := tx.ExecContext(ctx, "insert into log (writer, seq, reps, payload) values (?, ?, ?, repeat(md5(concat_ws(':', ?, ?)), ?))", id, seq, reps, id, seq, reps); err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, "update accounts set balance = balance - ? where id = ?", amt, a); err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, "update accounts set balance = balance + ? where id = ?", amt, b); err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, "update counters set n = n + 1 where writer = ?", id); err != nil {
			return err
		}
		if err := tx.Commit(); err != nil {
			return err
		}
		w.acked[id].Store(seq)
	}
	return nil
}

// checkErrs fails the test for a writer that stopped for any reason but
// its connection going away.
func (w *crashWorkload) checkErrs(t *testing.T) {
	t.Helper()
	for i, err := range w.errs {
		if err != nil && !connectionLost(err) && !errors.Is(err, context.Canceled) {
			t.Errorf("writer %d stopped with %v", i, err)
		}
	}
}

// connectionLost says whether err is a client's connection breaking, as a
// kill makes it: the server's own lost-connection errors, or none at all.
func connectionLost(err error) bool {
	var me *mysql.MySQLError
	if errors.As(err, &me) {
		// 1053 is a server shutting down; 1150 to 1161 are its network
		// errors (interrupted reads and writes, timeouts, a broken pipe).
		return me.Number == 1053 || (me.Number >= 1150 && me.Number <= 1161)
	}
	var op *net.OpError
	return errors.As(err, &op) || errors.Is(err, driver.ErrBadConn) || errors.Is(err, mysql.ErrInvalidConn) ||
		errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.EPIPE)
}

// verify checks the workload's invariants against the recovered instance:
// what was acknowledged survived, and nothing more than the one write
// that was in flight.
func (w *crashWorkload) verify(t *testing.T, e *env, db string) (rows int64) {
	t.Helper()
	return w.inspect(t, e, db, true)
}

// verifySnapshot checks the invariants a copy of the instance holds at
// any one snapshot, without the acknowledgements: for a dump, taken
// while the writers ran.
func (w *crashWorkload) verifySnapshot(t *testing.T, e *env, db string) (rows int64) {
	t.Helper()
	return w.inspect(t, e, db, false)
}

func (w *crashWorkload) inspect(t *testing.T, e *env, db string, acked bool) (rows int64) {
	t.Helper()
	conn := e.connect(e.start(db))
	ctx := context.Background()
	for id := 0; id < w.writers; id++ {
		var n, max, counter int64
		const q = "select (select count(*) from log where writer = ?), (select coalesce(max(seq), 0) from log where writer = ?), (select n from counters where writer = ?)"
		if err := conn.QueryRowContext(ctx, q, id, id, id).Scan(&n, &max, &counter); err != nil {
			t.Fatal(err)
		}
		if counter != n {
			t.Errorf("writer %d: its counter says %d log rows, the log has %d", id, counter, n)
		}
		if acked {
			got := w.acked[id].Load()
			switch {
			case max < got:
				t.Errorf("LOST COMMITS: writer %d had seq %d acknowledged, but the table ends at %d", id, got, max)
			case max > got+1:
				t.Errorf("writer %d: table has seq %d, but only %d was acknowledged and one was in flight", id, max, got)
			}
		}
		if n != max {
			t.Errorf("writer %d: %d rows for seqs 1..%d (gaps or duplicates)", id, n, max)
		}
		rows += n
	}
	var bad int64
	if err := conn.QueryRowContext(ctx, "select count(*) from log where payload <> repeat(md5(concat_ws(':', writer, seq)), reps)").Scan(&bad); err != nil {
		t.Fatal(err)
	}
	if bad != 0 {
		t.Errorf("%d log rows have the wrong payload", bad)
	}
	// The index agrees with the clustered records, row for row: the
	// index doesn't hold the payload, so each match looks it up.
	var viaIndex int64
	if err := conn.QueryRowContext(ctx, "select count(*) from log force index (log_payload) where pmd5 <> '' and payload <> ''").Scan(&viaIndex); err != nil {
		t.Fatal(err)
	}
	if viaIndex != rows {
		t.Errorf("log_payload index sees %d rows, the writers %d", viaIndex, rows)
	}
	var sum, cnt int64
	if err := conn.QueryRowContext(ctx, "select sum(balance), count(*) from accounts").Scan(&sum, &cnt); err != nil {
		t.Fatal(err)
	}
	if sum != nAccounts*startBal || cnt != nAccounts {
		t.Errorf("accounts: %d rows summing to %d, want %d summing to %d", cnt, sum, nAccounts, nAccounts*startBal)
	}
	return rows
}

// A kill is one way to crash a running server: host kills SIGKILL host
// processes. (A guest kill, of one process inside the machine, is how a
// Postgres backend dies on a real host; MariaDB's clients are threads of
// its one process, so there's none to pick.)
type kill struct {
	name string
	do   func(t *testing.T, e *env, db string, server int) string
}

func hostKill(t *testing.T, pids ...int) string {
	for _, pid := range pids {
		if err := syscall.Kill(pid, syscall.SIGKILL); err != nil {
			t.Logf("kill %d: %v", pid, err)
		}
	}
	return fmt.Sprint(pids)
}

var kills = []kill{
	// The server and every h9 stub at once: everything minimariadb runs
	// dies in the same instant, the closest thing here to a power cut
	// (short of the host's own page cache).
	{"all", func(t *testing.T, e *env, db string, server int) string {
		var pids []int
		for pid := range serverProcs(server) {
			pids = append(pids, pid)
		}
		return hostKill(t, pids...)
	}},
	// Only the minimariadb server process, leaving h9's stubs to notice.
	// Where there are none, it's the same processes as "all".
	{"server", func(t *testing.T, e *env, db string, server int) string {
		return hostKill(t, server)
	}},
}

func TestStressCrash(t *testing.T) {
	rounds := envInt("STRESS_ROUNDS", 6)
	for _, k := range kills {
		t.Run(k.name, func(t *testing.T) {
			e := stressEnv(t)
			e.must("init", "crash.mariadb")
			e.query("crash.mariadb", crashSchema)
			w := &crashWorkload{writers: 8, acked: make([]atomic.Int64, 8)}
			var total int64
			for r := 1; r <= rounds; r++ {
				url := e.start("crash.mariadb")
				server := e.serverPid("crash.mariadb")
				ctx, cancel := context.WithCancel(context.Background())
				wait := w.run(ctx, url)
				time.Sleep(time.Duration(1000+rnd(4000)) * time.Millisecond)
				what := k.do(t, e, "crash.mariadb", server)
				before := total
				// The clients see their connections drop with the
				// server; the next start recovers it.
				e.waitStopped("crash.mariadb", server)
				cancel()
				wait()
				w.checkErrs(t)
				failed := t.Failed()
				total = w.verify(t, e, "crash.mariadb")
				t.Logf("round %d: killed %s %s; %d rows survive (+%d)", r, k.name, what, total, total-before)
				if total == before {
					t.Errorf("round %d: no writes landed", r)
				}
				// Lost or torn data ends the test; a writer's odd error
				// doesn't.
				if t.Failed() && !failed {
					t.Logf("server log:\n%s", tail(e.must("logs", "crash.mariadb"), 60))
					return
				}
			}
			e.check("crash.mariadb")
			e.innochecksum("crash.mariadb")
		})
	}
}

// TestStressIdleClientDeath kills a client that's idle in a transaction,
// holding a row lock, as the host's OOM killer might. MariaDB has to learn
// that the connection is gone, roll the transaction back, and free the
// lock; a disconnect it never notices holds it forever.
func TestStressIdleClientDeath(t *testing.T) {
	e := stressEnv(t)
	e.must("init", "idle.mariadb")
	url := e.start("idle.mariadb")
	e.query("idle.mariadb", "create table r (id int primary key, v int) engine=innodb; insert into r values (1, 0)")
	// This test binary again, as a process of its own to kill.
	holder := exec.Command(os.Args[0], "-test.run=TestLockHolder")
	holder.Env = append(os.Environ(), "MINIMARIADB_E2E_HOLD="+url)
	out, err := holder.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := holder.Start(); err != nil {
		t.Fatal(err)
	}
	defer holder.Process.Kill()
	lines := make(chan string, 64)
	go func() {
		sc := bufio.NewScanner(out)
		for sc.Scan() {
			lines <- sc.Text()
		}
		close(lines)
	}()
	// "held" once the lock is; a dead holder says so and exits instead.
	for l := range lines {
		if l == "held" {
			break
		}
		t.Logf("holder: %s", l)
	}
	if err := holder.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	holder.Wait()
	// Within a minute, someone else can take the lock.
	other := e.connect(url)
	defer other.Close()
	if _, err := other.Exec("set session innodb_lock_wait_timeout = 60"); err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	tx, err := other.Begin()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec("update r set v = v + 1 where id = 1"); err != nil {
		tx.Rollback()
		t.Errorf("the dead client's row lock is still held %v after it was killed: %v", time.Since(start).Round(time.Second), err)
	} else {
		tx.Commit()
		t.Logf("lock freed %v after the kill", time.Since(start).Round(time.Millisecond))
	}
}

// TestLockHolder is the process TestStressIdleClientDeath kills: it opens
// a transaction and holds a row lock in it until it dies. It does nothing
// unless MINIMARIADB_E2E_HOLD names a server's URL.
func TestLockHolder(t *testing.T) {
	url := os.Getenv("MINIMARIADB_E2E_HOLD")
	if url == "" {
		t.Skip("the stress suite runs it as a helper")
	}
	c, err := openClient(url)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	tx, err := c.c.BeginTx(context.Background(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := tx.ExecContext(context.Background(), "update r set v = v + 1 where id = 1"); err != nil {
		t.Fatal(err)
	}
	fmt.Println("held")
	time.Sleep(time.Hour)
}

// TestStressCrashDuringBulkLoad kills the server in the middle of large
// single transactions, which write many redo log records: none of the
// killed transactions may be partly visible, and every committed one must
// be whole.
func TestStressCrashDuringBulkLoad(t *testing.T) {
	e := stressEnv(t)
	e.must("init", "bulk.mariadb")
	e.query("bulk.mariadb", "create table big (batch int, i int, s varchar(120), key (batch, i)) engine=innodb")
	committed := 0
	for r := 1; r <= envInt("STRESS_ROUNDS", 6); r++ {
		url := e.start("bulk.mariadb")
		server := e.serverPid("bulk.mariadb")
		conn := e.connect(url)
		ctx := context.Background()
		// One batch that commits, then one that's killed partway.
		if _, err := conn.ExecContext(ctx, "insert into big select ?, seq, repeat('y', 100) from seq_1_to_200000", r*2); err != nil {
			t.Fatal(err)
		}
		committed++
		done := make(chan error, 1)
		go func() {
			_, err := conn.ExecContext(ctx, "insert into big select ?, seq, repeat('z', 100) from seq_1_to_2000000", r*2+1)
			done <- err
		}()
		time.Sleep(time.Duration(500+rnd(2500)) * time.Millisecond)
		kills[0].do(t, e, "bulk.mariadb", server)
		if err := <-done; err == nil {
			t.Logf("round %d: the big insert finished before the kill", r)
			committed++
		}
		conn.Close()
		e.waitStopped("bulk.mariadb", server)
		got := e.query("bulk.mariadb", "select group_concat(concat(batch, ':', n) order by batch separator ' ') from (select batch, count(*) n from big group by batch) b")
		for _, f := range strings.Fields(got) {
			b, n, _ := strings.Cut(f, ":")
			bi, _ := strconv.Atoi(b)
			want := "200000"
			if bi%2 == 1 {
				want = "2000000"
			}
			if n != want {
				t.Errorf("round %d: batch %s has %s rows, want %s (a torn transaction)", r, b, n, want)
			}
		}
		t.Logf("round %d: %s", r, got)
	}
	e.query("bulk.mariadb", "create index big_batch on big (batch, i)")
	e.check("bulk.mariadb")
	e.innochecksum("bulk.mariadb")
}

// TestStressCrashCopy takes a crash-consistent copy of a .mariadb: after
// a kill, the directory is copied before anything opens it, and the copy
// must open and hold every acknowledged commit, as a filesystem snapshot
// or a backup of a crashed host would.
func TestStressCrashCopy(t *testing.T) {
	e := stressEnv(t)
	e.must("init", "src.mariadb")
	e.query("src.mariadb", crashSchema)
	w := &crashWorkload{writers: 4, acked: make([]atomic.Int64, 4)}
	url := e.start("src.mariadb")
	server := e.serverPid("src.mariadb")
	ctx, cancel := context.WithCancel(context.Background())
	wait := w.run(ctx, url)
	time.Sleep(3 * time.Second)
	kills[0].do(t, e, "src.mariadb", server)
	e.waitStopped("src.mariadb", server)
	cancel()
	wait()
	cpDir(t, e, "src.mariadb", "copy.mariadb")
	rows := w.verify(t, e, "copy.mariadb")
	t.Logf("the copy has %d rows", rows)
	e.check("copy.mariadb")
	// The original and the copy recover to the same thing.
	if a, b := e.query("src.mariadb", logDigest), e.query("copy.mariadb", logDigest); a != b {
		t.Errorf("the original and the copy differ: %s %s", a, b)
	}
}

// cpDir copies a .mariadb, with everything but its access times.
func cpDir(t *testing.T, e *env, from, to string) {
	t.Helper()
	if out, err := exec.Command("cp", "-a", e.path(from), e.path(to)).CombinedOutput(); err != nil {
		t.Fatalf("cp: %v %s", err, out)
	}
}

// ---------------------------------------------------------------------------
// Load and soak

// The load is TPC-B, as pgbench's: a transaction moves a delta between an
// account, a teller and a branch, and notes it in history. The tables
// hold `scale` branches, ten tellers each, and 100,000 accounts each.
type bench struct {
	branches, tellers, accounts int
}

// benchInit loads `scale` factors' worth of the tables.
func (e *env) benchInit(db string, scale int) {
	e.t.Helper()
	e.query(db, fmt.Sprintf(`drop table if exists bench_history, bench_accounts, bench_tellers, bench_branches;
		create table bench_branches (bid int primary key, bbalance bigint) engine=innodb;
		create table bench_tellers (tid int primary key, tbalance bigint) engine=innodb;
		create table bench_accounts (aid int primary key, abalance bigint) engine=innodb;
		create table bench_history (tid int, bid int, aid int, delta int, mtime datetime(6), key (aid)) engine=innodb;
		insert into bench_branches select seq, 0 from seq_1_to_%d;
		insert into bench_tellers select seq, 0 from seq_1_to_%d;
		insert into bench_accounts select seq, 0 from seq_1_to_%d`,
		scale, scale*10, scale*100000))
}

type clientResult struct {
	txs, failed int64
	busy        time.Duration // in transactions
	hung        bool          // stopped by the run's deadline, not its own
	err         error         // why it stopped early, if it did
}

// benchRun runs `clients` connections for `d` against the server at
// `url`: kind "tpcb" runs the transaction back to back on one connection
// each, "select" reads one account at random, and "churn" connects
// afresh for every transaction. A run that outlives its `d` by three
// minutes has hung: the deadline ends its statements, and the caller's
// hang report says what the server's threads were doing.
func benchRun(ctx context.Context, url, kind string, clients int, d time.Duration, b *bench) []*clientResult {
	res := make([]*clientResult, clients)
	var wg sync.WaitGroup
	for i := range res {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			res[i] = benchClient(ctx, url, kind, d, b)
		}(i)
	}
	wg.Wait()
	return res
}

func benchClient(ctx context.Context, url, kind string, d time.Duration, b *bench) *clientResult {
	r := &clientResult{}
	c, err := openClient(url)
	if err != nil {
		r.err = err
		return r
	}
	defer c.Close()
	deadline := time.Now().Add(d)
	for time.Now().Before(deadline) && ctx.Err() == nil {
		if kind == "churn" {
			c.Close()
			if c, err = openClient(url); err != nil {
				r.err = err
				return r
			}
		}
		start := time.Now()
		if err := benchStep(ctx, c, kind, b); err != nil {
			if ctx.Err() != nil {
				r.hung = ctx.Err() == context.DeadlineExceeded
				return r
			}
			r.failed++
			if connectionLost(err) {
				// Reconnect, waiting out a server that's away, as a
				// client would.
				c.Close()
				for {
					if c, err = openClient(url); err == nil {
						break
					}
					if ctx.Err() != nil {
						r.hung = ctx.Err() == context.DeadlineExceeded
						return r
					}
					time.Sleep(200 * time.Millisecond)
				}
			}
			continue
		}
		r.txs++
		r.busy += time.Since(start)
	}
	return r
}

// benchStep runs one transaction of the kind, or a read.
func benchStep(ctx context.Context, c *client, kind string, b *bench) error {
	if kind == "select" {
		var bal int64
		return c.c.QueryRowContext(ctx, "select abalance from bench_accounts where aid = ?", 1+rnd(b.accounts)).Scan(&bal)
	}
	tx, err := c.c.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	aid, tid, bid, delta := 1+rnd(b.accounts), 1+rnd(b.tellers), 1+rnd(b.branches), rnd(10001)-5000
	if _, err := tx.ExecContext(ctx, "update bench_accounts set abalance = abalance + ? where aid = ?", delta, aid); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, "update bench_tellers set tbalance = tbalance + ? where tid = ?", delta, tid); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, "update bench_branches set bbalance = bbalance + ? where bid = ?", delta, bid); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, "insert into bench_history (tid, bid, aid, delta, mtime) values (?, ?, ?, ?, now(6))", tid, bid, aid, delta); err != nil {
		return err
	}
	return tx.Commit()
}

// summary is a run's report, in pgbench's words.
func summary(res []*clientResult, d time.Duration) string {
	var txs, failed int64
	var busy time.Duration
	for _, r := range res {
		txs += r.txs
		failed += r.failed
		busy += r.busy
	}
	s := fmt.Sprintf("number of transactions actually processed: %d\nnumber of failed transactions: %d (%.3f%%)", txs, failed, 100*float64(failed)/float64(txs+failed))
	if txs > 0 {
		s += fmt.Sprintf("\nlatency average = %.3f ms\ntps = %.2f (including connections establishing)",
			float64(busy.Microseconds())/float64(txs)/1000, float64(txs)/d.Seconds())
	}
	return s
}

// hangReport describes a server's client threads and the host's TCP
// sockets on its port, with their unread bytes: data sitting in a socket
// that a waiting thread never reads is a lost wakeup.
func (e *env) hangReport(db string) string {
	var b strings.Builder
	out, _, _ := e.run("exec", db, "--", "mariadb", "-NB", "-e",
		"select id, command, time, left(coalesce(info, ''), 60) from information_schema.processlist")
	b.WriteString(out)
	port := e.status(db).port
	tcp, _ := exec.Command("netstat", "-an", "-p", "tcp").Output()
	fmt.Fprintf(&b, "host TCP sockets on the server's port %d (local remote state rx:tx queues):\n", port)
	for _, l := range strings.Split(string(tcp), "\n") {
		f := strings.Fields(l)
		// tcp  0  0  127.0.0.1:33021  127.0.0.1:52134  ESTABLISHED, with
		// the port after a dot on macOS.
		if len(f) < 6 || !(hasPort(f[3], port) || hasPort(f[4], port)) {
			continue
		}
		fmt.Fprintf(&b, "  %s %s %s %s:%s\n", f[3], f[4], f[5], f[1], f[2])
	}
	return b.String()
}

func hasPort(addr string, port int) bool {
	return strings.HasSuffix(addr, fmt.Sprintf(":%d", port)) || strings.HasSuffix(addr, fmt.Sprintf(".%d", port))
}

// benchConsistent checks TPC-B's own invariant: every transaction adds the
// same delta to one account, one teller, and one branch, so the three sums
// agree, and history has one row per transaction.
func (e *env) benchConsistent(db string) {
	e.t.Helper()
	got := e.query(db, `select concat_ws(' ', (select sum(abalance) from bench_accounts),
		(select sum(tbalance) from bench_tellers), (select sum(bbalance) from bench_branches),
		(select coalesce(sum(delta), 0) from bench_history))`)
	f := strings.Fields(got)
	if len(f) != 4 || f[0] != f[1] || f[1] != f[2] || f[2] != f[3] {
		e.t.Errorf("bench balances disagree (accounts tellers branches history): %s", got)
	}
}

func TestStressSoak(t *testing.T) {
	soak := envDuration("STRESS_SOAK", 2*time.Minute)
	scale := envInt("STRESS_SCALE", 10)
	e := stressEnv(t)
	e.must("init", "soak.mariadb")
	url := e.start("soak.mariadb")
	e.benchInit("soak.mariadb", scale)
	b := &bench{branches: scale, tellers: scale * 10, accounts: scale * 100000}
	// The server's (and its stubs') RSS: its drift over a soak is the
	// signal.
	rss := func() int64 {
		var total int64
		for pid := range serverProcs(e.serverPid("soak.mariadb")) {
			total += procRSS(pid)
		}
		return total
	}
	size := func() string {
		return e.query("soak.mariadb", "select round(sum(data_length + index_length) / 1048576) from information_schema.tables where table_schema = database()")
	}
	t.Logf("before: %s MB, RSS %d MB", size(), rss())
	// Mixed load: the TPC-B transaction, plus select-only clients, with
	// connections churned on a few.
	type run struct {
		kind    string
		clients int
	}
	runs := []run{{"tpcb", 6}, {"select", 4}, {"churn", 2}}
	results := make([][]*clientResult, len(runs))
	hungs := make([]string, len(runs))
	var wg sync.WaitGroup
	for i, r := range runs {
		wg.Add(1)
		go func(i int, r run) {
			defer wg.Done()
			ctx, cancel := context.WithTimeout(context.Background(), soak+3*time.Minute)
			defer cancel()
			results[i] = benchRun(ctx, url, r.kind, r.clients, soak, b)
			for _, c := range results[i] {
				if c.hung {
					hungs[i] = e.hangReport("soak.mariadb")
					break
				}
			}
		}(i, r)
	}
	var peak, sampled int64
	var sampleMu sync.Mutex
	stop := make(chan struct{})
	go func() {
		for {
			select {
			case <-stop:
				return
			case <-time.After(10 * time.Second):
				if r := rss(); r > peak {
					peak = r
				}
				sampleMu.Lock()
				sampled++
				sampleMu.Unlock()
			}
		}
	}()
	wg.Wait()
	close(stop)
	for i, res := range results {
		t.Logf("load %d (%s x%d):\n%s", i, runs[i].kind, runs[i].clients, summary(res, soak))
		for _, c := range res {
			if c.err != nil && !connectionLost(c.err) {
				t.Errorf("load %v: a client stopped with %v", runs[i], c.err)
			}
		}
		if res[0].failed > 0 && len(res) > 0 && hungs[i] != "" {
			t.Errorf("load %v hung (still running after %v)\n%s", runs[i], soak+3*time.Minute, hungs[i])
		} else if hungs[i] != "" {
			t.Errorf("load %v hung (still running after %v)\n%s", runs[i], soak+3*time.Minute, hungs[i])
		}
		if failed := failedOf(res); failed > 0 {
			t.Errorf("load %v: %d transactions failed", runs[i], failed)
		}
	}
	t.Logf("after: %s MB, RSS %d MB (peak %d MB)", size(), rss(), peak)
	e.benchConsistent("soak.mariadb")
	e.check("soak.mariadb")
	// A soak that ends in a crash: kill mid-run and check the balances
	// still agree after recovery.
	server := e.serverPid("soak.mariadb")
	runCtx, cancelRun := context.WithCancel(context.Background())
	runDone := make(chan struct{})
	go func() {
		defer close(runDone)
		ctx, cancel := context.WithTimeout(runCtx, 60*time.Second+3*time.Minute)
		defer cancel()
		benchRun(ctx, url, "tpcb", 6, 60*time.Second, b)
	}()
	time.Sleep(10 * time.Second)
	kills[0].do(t, e, "soak.mariadb", server)
	e.waitStopped("soak.mariadb", server)
	cancelRun()
	<-runDone
	e.benchConsistent("soak.mariadb")
	e.check("soak.mariadb")
	e.innochecksum("soak.mariadb")
}

func failedOf(res []*clientResult) int64 {
	var n int64
	for _, r := range res {
		n += r.failed
	}
	return n
}

// TestStressLostUpdates hammers one row from many connections: every
// increment must land exactly once.
func TestStressLostUpdates(t *testing.T) {
	e := stressEnv(t)
	e.must("init", "ctr.mariadb")
	e.query("ctr.mariadb", "create table ctr (id int primary key, n bigint) engine=innodb; insert into ctr values (1, 0)")
	url := e.start("ctr.mariadb")
	const clients, each = 16, 300
	var wg sync.WaitGroup
	var failed atomic.Int64
	for i := 0; i < clients; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			c, err := openClient(url)
			if err != nil {
				t.Errorf("connect: %v", err)
				failed.Add(each)
				return
			}
			defer c.Close()
			for j := 0; j < each; j++ {
				if _, err := c.c.ExecContext(context.Background(), "update ctr set n = n + 1 where id = 1"); err != nil {
					failed.Add(1)
				}
			}
		}()
	}
	wg.Wait()
	want := clients*each - int(failed.Load())
	if got := e.query("ctr.mariadb", "select n from ctr"); got != strconv.Itoa(want) {
		t.Errorf("counter = %s, want %d (%d failed)", got, want, failed.Load())
	}
	// Serializable transfers between accounts, retried on the deadlocks
	// MariaDB raises where Postgres raises a serialization failure: the
	// total never changes.
	e.query("ctr.mariadb", "create table acct (id int primary key, bal int) engine=innodb; insert into acct select seq, 100 from seq_1_to_10")
	var retries atomic.Int64
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			c, err := openClient(url)
			if err != nil {
				t.Errorf("connect: %v", err)
				return
			}
			defer c.Close()
			ctx := context.Background()
			for j := 0; j < 100; j++ {
				for {
					err := func() error {
						tx, err := c.c.BeginTx(ctx, &sql.TxOptions{Isolation: sql.LevelSerializable})
						if err != nil {
							return err
						}
						defer tx.Rollback()
						a, b := 1+rnd(10), 1+rnd(10)
						var bal int
						if err := tx.QueryRowContext(ctx, "select bal from acct where id = ?", a).Scan(&bal); err != nil {
							return err
						}
						if bal < 5 {
							return nil
						}
						if _, err := tx.ExecContext(ctx, "update acct set bal = bal - 5 where id = ?", a); err != nil {
							return err
						}
						_, err = tx.ExecContext(ctx, "update acct set bal = bal + 5 where id = ?", b)
						return err
					}()
					if err == nil {
						break
					}
					var me *mysql.MySQLError
					if !errors.As(err, &me) || (me.Number != 1213 && me.Number != 1205) {
						t.Errorf("transfer: %v", err)
						return
					}
					retries.Add(1)
				}
			}
		}()
	}
	wg.Wait()
	if got := e.query("ctr.mariadb", "select concat_ws(' ', sum(bal), min(bal)) from acct"); !strings.HasPrefix(got, "1000 ") || strings.HasPrefix(strings.Fields(got)[1], "-") {
		t.Errorf("serializable transfers: sum and min %s, want sum 1000 and nothing negative", got)
	}
	t.Logf("%d serialization retries", retries.Load())
}

// ---------------------------------------------------------------------------
// Resource limits

// TestStressConnections exhausts max_connections: extra clients are
// refused cleanly, and the server keeps serving the ones it has and new
// ones once they leave. (A superuser, as the tests connect, gets the one
// connection MariaDB keeps in reserve as well.)
func TestStressConnections(t *testing.T) {
	e := stressEnv(t)
	e.must("init", "conn.mariadb")
	url := e.start("conn.mariadb")
	max, _ := strconv.Atoi(e.query("conn.mariadb", "select @@max_connections"))
	extra, _ := strconv.Atoi(e.query("conn.mariadb", "select @@extra_max_connections"))
	attempts := max + extra + 20
	var conns []*client
	var mu sync.Mutex
	var wg sync.WaitGroup
	var refused, noThread atomic.Int64
	var other []string
	// Eight at a time: past the limit, not a fork-rate test.
	sem := make(chan struct{}, 8)
	start := time.Now()
	for i := 0; i < attempts; i++ {
		wg.Add(1)
		sem <- struct{}{}
		go func() {
			defer wg.Done()
			defer func() { <-sem }()
			c, err := openClient(url)
			mu.Lock()
			defer mu.Unlock()
			if err != nil {
				switch {
				case strings.Contains(err.Error(), "Too many connections"):
					refused.Add(1)
				case strings.Contains(err.Error(), "Can't create a new thread") || strings.Contains(err.Error(), "Can't create thread"):
					// The server couldn't start a thread for the
					// client, and said so.
					noThread.Add(1)
				default:
					other = append(other, err.Error())
				}
				return
			}
			conns = append(conns, c)
		}()
	}
	wg.Wait()
	t.Logf("%d connection attempts took %v", attempts, time.Since(start).Round(time.Millisecond))
	t.Logf("max_connections %d (+%d in reserve): %d connected, %d refused, %d got no thread", max, extra, len(conns), refused.Load(), noThread.Load())
	if n := noThread.Load(); n > 0 {
		logs := e.must("logs", "conn.mariadb")
		var why string
		for _, l := range strings.Split(logs, "\n") {
			if strings.Contains(l, "thread") {
				why = l
			}
		}
		t.Errorf("the server couldn't start a thread for %d clients with only %d connected, under max_connections %d: %s", n, len(conns), max, why)
	}
	if len(other) > 0 {
		t.Errorf("%d connections failed some other way, first: %s", len(other), other[0])
	}
	if refused.Load() == 0 && noThread.Load() == 0 {
		t.Errorf("no connection was refused past max_connections")
	}
	// Everyone connected can still work.
	for _, c := range conns {
		var one int
		if err := c.c.QueryRowContext(context.Background(), "select 1").Scan(&one); err != nil {
			t.Errorf("a connected client: %v", err)
			break
		}
	}
	for _, c := range conns {
		c.Close()
	}
	waitFor(t, "connections to drain", 30*time.Second, func() bool {
		c, err := openClient(url)
		if err != nil {
			return false
		}
		c.Close()
		return true
	})
	if st := e.status("conn.mariadb"); !st.running {
		t.Errorf("server not running after the connection storm")
	}
}

// TestStressMemory runs queries that want far more memory than their sort
// and temporary-table buffers, so they spill to files, and one that builds
// a 200 MB value in memory.
func TestStressMemory(t *testing.T) {
	e := stressEnv(t)
	e.must("init", "mem.mariadb")
	e.start("mem.mariadb")
	// A sort and a hash aggregate over 5M rows with 1 MB buffers.
	got := lastLine(e.query("mem.mariadb", `set session sort_buffer_size = 1048576;
		select count(*) from (select seq, md5(seq) s from seq_1_to_5000000 order by s) x`))
	if got != "5000000" {
		t.Errorf("spilled sort: %q", got)
	}
	got = lastLine(e.query("mem.mariadb", `set session tmp_table_size = 1048576, max_heap_table_size = 1048576;
		select count(*) from (select md5(seq), count(*) from seq_1_to_3000000 group by 1) x`))
	if got != "3000000" {
		t.Errorf("spilled hash aggregate: %q", got)
	}
	// That they spilled: merge passes past the sort buffer, and a
	// temporary table on disk.
	status := e.query("mem.mariadb", "show global status where variable_name in ('Sort_merge_passes', 'Created_tmp_disk_tables')")
	for _, name := range []string{"Sort_merge_passes", "Created_tmp_disk_tables"} {
		if n := statusValue(status, name); n <= 0 {
			t.Errorf("%s = %d: nothing spilled", name, n)
		}
	}
	// A 200 MB value, stored and read back. The server's limit on a
	// packet, and on a value it builds, is 1 GB once set: for connections
	// made from then on, whose own limit is at least that.
	e.query("mem.mariadb", "set global max_allowed_packet = 1073741824")
	out := e.must("exec", "mem.mariadb", "--", "mariadb", "--max-allowed-packet=1G", "-NB", "-e",
		"create table lob (b longblob) engine=innodb; insert into lob select repeat(md5('x'), 200 * 1024 * 1024 / 32); show warnings")
	if out != "" {
		t.Errorf("a 200 MB value: %q", out)
	}
	if got := e.query("mem.mariadb", "select length(b) from lob"); got != strconv.Itoa(200*1024*1024) {
		t.Errorf("200 MB value: length %q", got)
	}
	// Past the 1 GB limit: NULL and a warning, and a live server.
	if got := e.query("mem.mariadb", "select length(repeat(md5('x'), 40000000))"); got != "NULL" {
		t.Errorf("a 1.2 GB value: %q, want NULL", got)
	}
	if got := e.query("mem.mariadb", "select 1"); got != "1" {
		t.Errorf("server after a failed allocation: %q", got)
	}
	e.check("mem.mariadb")
}

// statusValue reads one counter out of `show status`'s batch output.
func statusValue(status, name string) int64 {
	for _, l := range strings.Split(status, "\n") {
		if f := strings.Fields(l); len(f) == 2 && f[0] == name {
			n, _ := strconv.ParseInt(f[1], 10, 64)
			return n
		}
	}
	return -1
}

// TestStressDiskFull fills the disk under a running server: MariaDB must
// fail cleanly (or crash and recover), never corrupt, and come back once
// there's space. It needs a small filesystem: a tmpfs on Linux, which
// takes root, or a disk image on macOS, which doesn't; it's skipped
// elsewhere.
func TestStressDiskFull(t *testing.T) {
	e := stressEnv(t)
	mnt, unmount := smallFS(t, e.path("small"), 300<<20)
	if mnt == "" {
		t.Skip("needs root for a tmpfs (Linux) or hdiutil (macOS)")
	}
	t.Cleanup(unmount)
	db := "small/full.mariadb"
	e.must("init", db)
	// A stopped server at the end, whatever happened: the filesystem
	// can't go while MariaDB has its files open.
	t.Cleanup(func() { e.cmd("", nil, "stop", db).Run() })
	// Room to restart in, should MariaDB die on the full disk: deleted
	// then, since nothing else can be.
	reserve := e.path("small/reserve")
	if err := os.WriteFile(reserve, bytes.Repeat([]byte{0xff}, 24<<20), 0o644); err != nil {
		t.Fatal(err)
	}
	// What must come back from it.
	e.query(db, "create table keep (i int primary key, s text) engine=innodb; insert into keep select seq, md5(concat('k', seq)) from seq_1_to_10000")
	const keepDigest = "select count(*), bit_xor(cast(conv(substr(md5(concat_ws(':', i, s)), 1, 16), 16, 10) as unsigned)) from keep"
	before := e.query(db, keepDigest)
	e.query(db, "create table fill (s varbinary(8000)) engine=innodb")
	// Fill until it fails: 4 MB a statement.
	var lastErr string
	for i := 0; i < 200; i++ {
		_, errs, code := e.run("exec", db, "--", "mariadb", "-e",
			"insert into fill select repeat(md5(concat_ws(':', seq, "+strconv.Itoa(i)+")), 250) from seq_1_to_500")
		if code != 0 {
			lastErr = errs
			break
		}
	}
	t.Logf("filling failed with: %s", strings.TrimSpace(lastErr))
	if !diskFull(lastErr) {
		t.Errorf("filling the disk didn't fail with a disk-full error: %q", lastErr)
	}
	t.Logf("server log tail:\n%s", tail(e.must("logs", db), 15))
	// Free the space: drop the filler. Should MariaDB be down, it can
	// only come back with the reserve's room first.
	if st := e.status(db); !st.running {
		os.Remove(reserve)
	}
	ok := false
	for i := 0; i < 30 && !ok; i++ {
		_, _, code := e.run("exec", db, "--", "mariadb", "-NB", "-e", "drop table if exists fill")
		ok = code == 0
		if !ok {
			time.Sleep(2 * time.Second)
		}
	}
	if !ok {
		t.Fatalf("the server never came back after the disk filled:\n%s", tail(e.must("logs", db), 30))
	}
	if got := e.query(db, keepDigest); got != before {
		t.Errorf("keep after disk full: %q, was %q", got, before)
	}
	e.check(db)
	e.innochecksum(db)
}

// diskFull says whether a client's error is the disk filling: from
// MariaDB, or from losing it on the way.
func diskFull(err string) bool {
	err = strings.ToLower(err)
	for _, s := range []string{"disk", "no space", "table is full", "lost connection", "server closed", "went away", "can't connect", "starting the server"} {
		if strings.Contains(err, s) {
			return true
		}
	}
	return false
}

// smallFS mounts a filesystem of `size` bytes at `dir`: a tmpfs on Linux,
// which takes root, or a disk image on macOS, which doesn't. It returns
// the mount point and what unmounts it, or "" where neither is possible.
func smallFS(t *testing.T, dir string, size int64) (string, func()) {
	t.Helper()
	noop := func() {}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	switch runtime.GOOS {
	case "linux":
		if os.Geteuid() != 0 {
			return "", noop
		}
		if out, err := exec.Command("mount", "-t", "tmpfs", "-o", fmt.Sprintf("size=%d", size), "tmpfs", dir).CombinedOutput(); err != nil {
			t.Logf("mount tmpfs: %v %s", err, out)
			return "", noop
		}
		return dir, func() { exec.Command("umount", "-l", dir).Run() }
	case "darwin":
		img := dir + ".dmg"
		mib := size >> 20
		if out, err := exec.Command("hdiutil", "create", "-quiet", "-size", fmt.Sprintf("%dm", mib), "-fs", "APFS", "-volname", "minimariadb-stress", img).CombinedOutput(); err != nil {
			t.Logf("hdiutil create: %v %s", err, out)
			return "", noop
		}
		if out, err := exec.Command("hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", dir, img).CombinedOutput(); err != nil {
			t.Logf("hdiutil attach: %v %s", err, out)
			os.Remove(img)
			return "", noop
		}
		return dir, func() {
			exec.Command("hdiutil", "detach", "-quiet", dir).Run()
			os.Remove(img)
		}
	}
	return "", noop
}

// ---------------------------------------------------------------------------
// Recovery drills

// TestStressBackupRestore dumps a .mariadb while writers run, restores the
// dump into a new .mariadb, and checks the restore is one snapshot; then
// copies a stopped .mariadb and opens the copy.
func TestStressBackupRestore(t *testing.T) {
	e := stressEnv(t)
	e.must("init", "live.mariadb")
	e.query("live.mariadb", crashSchema)
	w := &crashWorkload{writers: 4, acked: make([]atomic.Int64, 4)}
	url := e.start("live.mariadb")
	ctx, cancel := context.WithCancel(context.Background())
	wait := w.run(ctx, url)
	time.Sleep(3 * time.Second)
	// One snapshot, under load: minimariadb dump has mariadb-dump read
	// in a repeatable-read transaction instead of locking. The file
	// lands in the working directory, the tool machine's too.
	e.must("dump", "live.mariadb", "--", "--result-file=live.sql")
	time.Sleep(2 * time.Second)
	cancel()
	wait()

	e.must("init", "restored.mariadb")
	if out, errs, code := e.run("restore", "restored.mariadb", "live.sql"); code != 0 {
		t.Fatalf("restore: exit %d\n%s%s", code, out, errs)
	}
	// No dump saw the acknowledgements: only what holds at one snapshot.
	rows := w.verifySnapshot(t, e, "restored.mariadb")
	t.Logf("the dump has %d rows", rows)
	e.check("restored.mariadb")

	// Cold copy of a stopped .mariadb.
	e.must("stop", "live.mariadb")
	cpDir(t, e, "live.mariadb", "cold.mariadb")
	w.verify(t, e, "cold.mariadb")
	e.check("cold.mariadb")
	e.innochecksum("cold.mariadb")
}

// ---------------------------------------------------------------------------
// Connections

// client is one connection to a server. It never reconnects on its own,
// so a writer on it learns when its connection broke, as it must before
// it writes on: a pool would hand it a fresh one behind its back.
type client struct {
	db *sql.DB
	c  *sql.Conn
}

// openClient opens one connection to the server at `raw`, a mysql:// URL.
// It gives up on a server that doesn't answer in five minutes, so a lost
// wakeup in the guest is an error, not a hung test.
func openClient(raw string) (*client, error) {
	d, err := dsn(raw)
	if err != nil {
		return nil, err
	}
	db, err := sql.Open("mysql", d+"?timeout=30s&readTimeout=5m&writeTimeout=5m")
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	c, err := db.Conn(ctx)
	if err != nil {
		db.Close()
		return nil, err
	}
	return &client{db: db, c: c}, nil
}

func (c *client) Close() {
	c.c.Close()
	c.db.Close()
}

// ---------------------------------------------------------------------------

func lastLine(s string) string { return tail(s, 1) }

func tail(s string, n int) string {
	lines := strings.Split(strings.TrimRight(s, "\n"), "\n")
	if len(lines) > n {
		lines = lines[len(lines)-n:]
	}
	return strings.Join(lines, "\n")
}
