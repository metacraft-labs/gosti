// SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
// SPDX-License-Identifier: Apache-2.0
//
// Drive the BUILT docs client (the hashed app.js a site build wrote) over the
// built pages in headless Chrome. The Nim test compiles the site under
// `/gosti` and then runs this harness against that output, served at the
// same prefix the published site uses.

import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { createRequire } from "node:module";

const moduleRoot = process.env.PUPPETEER_ROOT;
if (!moduleRoot) {
  console.error("PUPPETEER_ROOT must name the directory that contains node_modules/puppeteer-core");
  process.exit(2);
}
const require = createRequire(path.join(moduleRoot, "package.json"));
const puppeteer = require("puppeteer-core");

const siteDir = process.argv[2];
if (!siteDir) {
  console.error("usage: built_client_dom.mjs <built-site-dir>");
  process.exit(2);
}

const BROWSER_TIMEOUT_MS = 15_000;
const failures = [];

function fail(message) {
  failures.push(message);
  console.error("FAIL: " + message);
}

function withTimeout(promise, ms, label) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => {
      reject(new Error(label + " timed out after " + ms + "ms"));
    }, ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

function isExecutable(file) {
  try {
    fs.accessSync(file, fs.constants.X_OK);
    return fs.statSync(file).isFile();
  } catch {
    return false;
  }
}

function findOnPath(name) {
  const pathEnv = process.env.PATH || "";
  for (const dir of pathEnv.split(path.delimiter)) {
    if (!dir) continue;
    const candidate = path.join(dir, name);
    if (isExecutable(candidate)) return candidate;
  }
  return "";
}

function chromePath() {
  const fromEnv = process.env.CHROME_PATH;
  if (fromEnv && isExecutable(fromEnv)) return fromEnv;

  for (const name of ["chromium", "chromium-browser", "google-chrome", "google-chrome-stable"]) {
    const found = findOnPath(name);
    if (found) return found;
  }

  const usual = [
    "/usr/bin/google-chrome",
    "/usr/bin/google-chrome-stable",
    "/usr/bin/chromium",
    "/usr/bin/chromium-browser",
    "/usr/local/bin/google-chrome",
    "/usr/local/bin/chromium",
    "/snap/bin/chromium",
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
  ];
  for (const candidate of usual) {
    if (isExecutable(candidate)) return candidate;
  }
  return "";
}

function contentType(file) {
  switch (path.extname(file)) {
    case ".html": return "text/html; charset=utf-8";
    case ".js": return "text/javascript; charset=utf-8";
    case ".css": return "text/css; charset=utf-8";
    case ".json": return "application/json; charset=utf-8";
    case ".svg": return "image/svg+xml";
    case ".woff2": return "font/woff2";
    default: return "application/octet-stream";
  }
}

function serveSite(root) {
  const server = http.createServer((req, res) => {
    const url = new URL(req.url || "/", "http://127.0.0.1");
    let rel = decodeURIComponent(url.pathname);
    if (rel === "/gosti") rel = "/";
    else if (rel.startsWith("/gosti/")) rel = rel.slice("/gosti".length);
    let file = path.join(root, rel);
    if (fs.existsSync(file) && fs.statSync(file).isDirectory()) {
      file = path.join(file, "index.html");
    }
    if (!fs.existsSync(file) || !fs.statSync(file).isFile()) {
      res.writeHead(404);
      res.end("missing");
      return;
    }
    res.writeHead(200, { "content-type": contentType(file) });
    res.end(fs.readFileSync(file));
  });
  return new Promise((resolve) => {
    server.listen(0, "127.0.0.1", () => resolve(server));
  });
}

function preparePage(page) {
  page.setDefaultTimeout(BROWSER_TIMEOUT_MS);
  page.setDefaultNavigationTimeout(BROWSER_TIMEOUT_MS);
}

async function realClick(page, selector) {
  const handle = await withTimeout(page.$(selector), BROWSER_TIMEOUT_MS, "query " + selector);
  if (!handle) throw new Error("missing " + selector);
  const box = await withTimeout(handle.boundingBox(), BROWSER_TIMEOUT_MS, "box " + selector);
  if (!box || box.width <= 0 || box.height <= 0) {
    throw new Error(selector + " has no visible box");
  }
  const viewport = page.viewport() || { width: 1280, height: 800 };
  const left = Math.max(box.x, 0);
  const top = Math.max(box.y, 0);
  const right = Math.min(box.x + box.width, viewport.width);
  const bottom = Math.min(box.y + box.height, viewport.height);
  if (right <= left || bottom <= top) {
    throw new Error(selector + " is outside the viewport");
  }
  const x = (left + right) / 2;
  const y = (top + bottom) / 2;
  const hits = await withTimeout(page.evaluate((sel, px, py) => {
    const el = document.querySelector(sel);
    const topEl = document.elementFromPoint(px, py);
    return !!(el && topEl && (topEl === el || el.contains(topEl)));
  }, selector, x, y), BROWSER_TIMEOUT_MS, "hit-test " + selector);
  if (!hits) {
    throw new Error(selector + " is covered at the click point");
  }
  await withTimeout(page.mouse.click(x, y), BROWSER_TIMEOUT_MS, "click " + selector);
}

function selectedSearchHref() {
  const selected = document.querySelector(
    ".docs-search-result-active .docs-search-result-link, li[aria-selected='true'] .docs-search-result-link");
  return selected ? (selected.getAttribute("href") || "") : "";
}

function pathOf(url, base) {
  return new URL(url, base).pathname;
}

const executablePath = chromePath();
if (!executablePath) {
  console.error("FAIL: no Chrome/Chromium binary found for the built-client test");
  process.exit(1);
}

const server = await serveSite(siteDir);
const { port } = server.address();
const origin = "http://127.0.0.1:" + port;
const home = origin + "/gosti/";
const gettingStarted = origin + "/gosti/getting_started/getting-started/";

const browser = await puppeteer.launch({
  executablePath,
  headless: true,
  protocolTimeout: BROWSER_TIMEOUT_MS * 2,
  args: ["--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage"],
});

try {
  const context = browser.defaultBrowserContext();
  await withTimeout(
    context.overridePermissions(origin, ["clipboard-read", "clipboard-write"]),
    BROWSER_TIMEOUT_MS, "clipboard permissions");

  // --- search: result link and Enter both stay under /gosti/ --------------
  {
    const page = await withTimeout(browser.newPage(), BROWSER_TIMEOUT_MS, "new search page");
    preparePage(page);
    await page.setViewport({ width: 1280, height: 800 });
    await page.goto(home, { waitUntil: "networkidle0", timeout: BROWSER_TIMEOUT_MS });
    await page.waitForSelector("#docs-search-input", { timeout: BROWSER_TIMEOUT_MS });
    await realClick(page, "#docs-search-input");
    await page.type("#docs-search-input", "Getting started", { delay: 0 });
    await page.waitForSelector(".docs-search-result-link", { timeout: BROWSER_TIMEOUT_MS });
    const hrefs = await withTimeout(page.$$eval(".docs-search-result-link", (links) =>
      links.map((link) => link.getAttribute("href") || "")), BROWSER_TIMEOUT_MS, "search hrefs");
    if (hrefs.length === 0) fail("search for 'Getting started' produced no result links");
    for (const href of hrefs) {
      if (!href.startsWith("/gosti/")) {
        fail("search result link is not under /gosti/: " + href);
      }
    }
    if (hrefs.length > 1) {
      await withTimeout(page.keyboard.press("ArrowDown"), BROWSER_TIMEOUT_MS, "ArrowDown");
      await page.waitForFunction((previous) => {
        const selected = document.querySelector(
          ".docs-search-result-active .docs-search-result-link, li[aria-selected='true'] .docs-search-result-link");
        const href = selected ? (selected.getAttribute("href") || "") : "";
        return href.length > 0 && href !== previous;
      }, { timeout: BROWSER_TIMEOUT_MS }, hrefs[0]);
    }
    const selectedHref = await withTimeout(
      page.evaluate(selectedSearchHref), BROWSER_TIMEOUT_MS, "selected search href");
    if (!selectedHref) fail("search produced no selected result");
    else if (!selectedHref.startsWith("/gosti/")) {
      fail("selected search result is not under /gosti/: " + selectedHref);
    }
    const before = page.url();
    await Promise.all([
      page.waitForNavigation({ waitUntil: "networkidle0", timeout: BROWSER_TIMEOUT_MS }),
      withTimeout(page.keyboard.press("Enter"), BROWSER_TIMEOUT_MS, "Enter"),
    ]);
    const opened = page.url();
    if (opened === before) fail("Enter did not navigate away from the search page");
    if (selectedHref && pathOf(opened, origin) !== pathOf(selectedHref, origin)) {
      fail("Enter opened " + opened + " instead of the selected result " + selectedHref);
    }
    if (failures.filter((f) => f.startsWith("search") || f.startsWith("Enter") || f.startsWith("selected")).length === 0) {
      console.log("search prefix ok: " + selectedHref + " / " + opened);
    }
    await withTimeout(page.close(), BROWSER_TIMEOUT_MS, "close search page");
  }

  // --- drawer at 400 px ----------------------------------------------------
  {
    const page = await withTimeout(browser.newPage(), BROWSER_TIMEOUT_MS, "new drawer page");
    preparePage(page);
    await page.setViewport({ width: 400, height: 800 });
    await page.goto(home, { waitUntil: "networkidle0", timeout: BROWSER_TIMEOUT_MS });
    const toggle = await withTimeout(page.$(".docs-nav-drawer-toggle"), BROWSER_TIMEOUT_MS, "drawer toggle");
    const body = await withTimeout(page.$(".docs-nav-drawer-body"), BROWSER_TIMEOUT_MS, "drawer body");
    if (!toggle) fail("built page has no .docs-nav-drawer-toggle");
    else if (!body) fail("built page has no .docs-nav-drawer-body");
    else {
      const initiallyOpen = await withTimeout(page.$eval(".docs-nav-drawer-body",
        (el) => el.getAttribute("data-open") === "true"), BROWSER_TIMEOUT_MS, "drawer initial state");
      if (initiallyOpen) fail("drawer started open");
      // A real pointer click at a visible point of the button. The published
      // stylesheet stretches the toggle, so the click uses the intersection of
      // the button with the viewport rather than the off-screen box centre.
      // Closing is Escape: once open, the drawer covers its own button, which
      // is an isonim-docs layout issue and is not worked around here.
      await realClick(page, ".docs-nav-drawer-toggle");
      const opened = await withTimeout(page.$eval(".docs-nav-drawer-body",
        (el) => el.getAttribute("data-open") === "true"), BROWSER_TIMEOUT_MS, "drawer open state");
      const expanded = await withTimeout(page.$eval(".docs-nav-drawer-toggle",
        (el) => el.getAttribute("aria-expanded") === "true"), BROWSER_TIMEOUT_MS, "drawer aria");
      if (!opened) fail("menu button did not open the drawer at 400px");
      else if (!expanded) fail("menu button did not set aria-expanded=true");
      else {
        await withTimeout(page.keyboard.press("Escape"), BROWSER_TIMEOUT_MS, "Escape");
        await page.waitForFunction(() => {
          const drawer = document.querySelector(".docs-nav-drawer-body");
          return drawer && drawer.getAttribute("data-open") !== "true";
        }, { timeout: BROWSER_TIMEOUT_MS });
        const closed = await withTimeout(page.$eval(".docs-nav-drawer-body",
          (el) => el.getAttribute("data-open") !== "true"), BROWSER_TIMEOUT_MS, "drawer closed state");
        if (!closed) fail("Escape did not close the drawer at 400px");
        else console.log("drawer ok at 400px");
      }
    }
    await withTimeout(page.close(), BROWSER_TIMEOUT_MS, "close drawer page");
  }

  // --- copy code -----------------------------------------------------------
  {
    // Headless Chrome drops clipboard permission after earlier pages close,
    // so grant it again on a focused page before the copy click.
    await withTimeout(context.overridePermissions(origin, [
      "clipboard-read",
      "clipboard-write",
      "clipboard-sanitized-write",
    ]), BROWSER_TIMEOUT_MS, "copy permissions");
    const page = await withTimeout(browser.newPage(), BROWSER_TIMEOUT_MS, "new copy page");
    preparePage(page);
    await withTimeout(page.bringToFront(), BROWSER_TIMEOUT_MS, "bring copy page to front");
    await page.setViewport({ width: 1280, height: 800 });
    await page.goto(gettingStarted, { waitUntil: "networkidle0", timeout: BROWSER_TIMEOUT_MS });
    const btn = await withTimeout(page.$(".docs-md-code-copy"), BROWSER_TIMEOUT_MS, "copy button");
    if (!btn) fail("getting-started page has no .docs-md-code-copy button");
    else {
      const expected = await withTimeout(page.$eval(".docs-md-code-block", (wrapper) => {
        const code = wrapper.querySelector("pre code, pre");
        return code ? code.textContent : "";
      }), BROWSER_TIMEOUT_MS, "code block text");
      if (!expected) fail("copy button has no code text beside it");
      else {
        await realClick(page, ".docs-md-code-copy");
        let written = "";
        const deadline = Date.now() + BROWSER_TIMEOUT_MS;
        while (Date.now() < deadline) {
          written = await withTimeout(
            page.evaluate(() => navigator.clipboard.readText()),
            BROWSER_TIMEOUT_MS, "clipboard read");
          if (written) break;
          await new Promise((resolve) => setTimeout(resolve, 50));
        }
        if (!written) fail("copy button did not write to the clipboard");
        else if (written !== expected) fail("clipboard text did not match the code block");
        else console.log("copy button ok");
      }
    }
    await withTimeout(page.close(), BROWSER_TIMEOUT_MS, "close copy page");
  }
} finally {
  await withTimeout(browser.close(), BROWSER_TIMEOUT_MS, "close browser");
  server.close();
}

if (failures.length > 0) process.exit(1);
console.log("built client checks passed");
