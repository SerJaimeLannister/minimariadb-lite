# Browser demo

The browser demo runs the 386 MariaDB 11.8 root in a worker using hyper9 and
v86. It uses the socket-only Linux build; its files are lost on reload.

```sh
(cd deps/hyper9 && sh scripts/fetch.sh v86)
make web
python3 -m http.server --directory .zig-out/web
```

Open `http://localhost:8000` in Chrome 137 or later with JSPI support.
Click **Run demo query**, or enter `minimariadb app.mariadb "SELECT VERSION()"`
in the terminal. The first call initializes the database.
`web/test.mjs` tests the page with Playwright and Chromium.

## Publish on GitHub Pages

1. Push this repo to GitHub and enable Actions if prompted.
2. Go to **Settings → Pages → Build and deployment** and set **Source** to
   **GitHub Actions**. No `gh-pages` branch is needed.
3. In **Actions → pages**, click **Run workflow** on `main`. Future pushes to
   `main` rebuild and deploy automatically.
4. Open the URL in the deploy job summary. The landing page is at the site
   root and the interactive demo is at `demo/`.

The workflow builds Alpine's 386 root, runs SQL in headless Chromium, and
deploys only on success. To use another static host, publish `.zig-out/web/`
as a directory, not just `index.html`: it needs the WASM, worker, xterm and root
archive files beside it. Serve over HTTP(S), not `file://`.
