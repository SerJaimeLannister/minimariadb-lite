// Drives the web demo in Chromium: serves DIR (default .zig-out/web),
// waits for the shell, runs SQL against a new database, and checks status.
//   node web/test.mjs [DIR] [SCREENSHOT]
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { chromium } from 'playwright';

const dir = path.resolve(process.argv[2] ?? '.zig-out/web');
const shot = process.argv[3];
const types = { '.html': 'text/html', '.js': 'text/javascript', '.mjs': 'text/javascript', '.css': 'text/css', '.wasm': 'application/wasm' };
const server = http.createServer((req, res) => {
  let p = decodeURIComponent(new URL(req.url, 'http://x').pathname);
  if (p.endsWith('/')) p += 'index.html';
  const f = path.join(dir, p);
  if (!f.startsWith(dir + path.sep) || !fs.existsSync(f) || fs.statSync(f).isDirectory()) { res.writeHead(404); res.end(); return; }
  res.writeHead(200, { 'content-type': types[path.extname(f)] ?? 'application/octet-stream', 'content-length': fs.statSync(f).size });
  fs.createReadStream(f).pipe(res);
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const url = `http://127.0.0.1:${server.address().port}/`;

const browser = await chromium.launch();
let ok = false;
try {
  const p = await browser.newPage({ viewport: { width: 1000, height: 700 } });
  p.on('pageerror', (e) => console.log('pageerror:', e.message));
  await p.goto(url);
  const text = () => p.evaluate(() => document.querySelector('.xterm-rows')?.innerText ?? '');
  const until = async (re, ms) => {
    const end = Date.now() + ms;
    while (Date.now() < end) {
      if (re.test(await text())) return;
      await p.waitForTimeout(500);
    }
    throw new Error(`timed out waiting for ${re}; the terminal shows:\n${await text()}`);
  };
  const type = async (s) => { await p.keyboard.type(s, { delay: 5 }); await p.keyboard.press('Enter'); };
  const t0 = Date.now();
  const prompt = /~ #\s*$/;
  await until(prompt, 180000);
  console.log(`shell after ${(Date.now() - t0) / 1000}s`);
  await p.getByRole('button', { name: 'Run demo query' }).click();
  await until(/\|\s*11\.8\.[^|]+\|\s*323\s*\|/, 150000);
  console.log(`MariaDB after ${(Date.now() - t0) / 1000}s`);
  await until(prompt, 60000);
  await type(`minimariadb app.mariadb "CREATE TABLE proof (id INT AUTO_INCREMENT PRIMARY KEY) ENGINE=InnoDB; INSERT INTO proof VALUES (NULL); SELECT id AS proof_id FROM proof"`);
  await until(/\|\s*1\s*\|/, 60000);
  // The result can appear before the client exits and ash takes input again.
  await until(prompt, 60000);
  await type('minimariadb status app.mariadb');
  await until(/app\.mariadb: running/, 60000);
  if (shot) await p.screenshot({ path: shot });
  ok = true;
} catch (e) {
  console.log(e.message);
} finally {
  await browser.close();
  server.close();
}
console.log(ok ? 'web demo: ok' : 'web demo: FAILED');
process.exit(ok ? 0 : 1);
