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

const failures = [];

function fail(message) {
  failures.push(message);
  console.error("FAIL: " + message);
}

function chromePath() {
  const candidates = [
    process.env.CHROME_PATH,
    "/usr/bin/google-chrome",
    "/usr/bin/google-chrome-stable",
    "/usr/bin/chromium",
    "/usr/bin/chromium-browser",
    "/usr/local/bin/google-chrome",
  ].filter(Boolean);
  for (const candidate of candidates) {
    if (fs.existsSync(candidate)) return candidate;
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
  args: ["--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage"],
});

try {
  const context = browser.defaultBrowserContext();
  await context.overridePermissions(origin, ["clipboard-read", "clipboard-write"]);

  // --- search: result link and Enter both stay under /gosti/ --------------
  {
    const page = await browser.newPage();
    await page.setViewport({ width: 1280, height: 800 });
    await page.goto(home, { waitUntil: "networkidle0" });
    await page.waitForSelector("#docs-search-input");
    await page.click("#docs-search-input");
    await page.type("#docs-search-input", "Getting started");
    await page.waitForSelector(".docs-search-result-link");
    const hrefs = await page.$$eval(".docs-search-result-link", (links) =>
      links.map((link) => link.getAttribute("href") || ""));
    if (hrefs.length === 0) fail("search for 'Getting started' produced no result links");
    for (const href of hrefs) {
      if (!href.startsWith("/gosti/")) {
        fail("search result link is not under /gosti/: " + href);
      }
    }
    const before = page.url();
    await Promise.all([
      page.waitForNavigation({ waitUntil: "networkidle0" }).catch(() => null),
      page.keyboard.press("Enter"),
    ]);
    const opened = page.url();
    if (opened === before) fail("Enter did not navigate away from the search page");
    if (!opened.includes("/gosti/")) {
      fail("Enter opened an address without /gosti/: " + opened);
    }
    if (failures.filter((f) => f.startsWith("search") || f.startsWith("Enter")).length === 0) {
      console.log("search prefix ok: " + hrefs[0] + " / " + opened);
    }
    await page.close();
  }

  // --- drawer at 400 px ----------------------------------------------------
  {
    const page = await browser.newPage();
    await page.setViewport({ width: 400, height: 800 });
    await page.goto(home, { waitUntil: "networkidle0" });
    const toggle = await page.$(".docs-nav-drawer-toggle");
    const body = await page.$(".docs-nav-drawer-body");
    if (!toggle) fail("built page has no .docs-nav-drawer-toggle");
    else if (!body) fail("built page has no .docs-nav-drawer-body");
    else {
      const initiallyOpen = await page.$eval(".docs-nav-drawer-body",
        (el) => el.getAttribute("data-open") === "true");
      if (initiallyOpen) fail("drawer started open");
      // The published stylesheet can stretch the toggle; click the element
      // itself so the test exercises the wired handler at this viewport.
      await page.$eval(".docs-nav-drawer-toggle", (el) => el.click());
      const opened = await page.$eval(".docs-nav-drawer-body",
        (el) => el.getAttribute("data-open") === "true");
      const expanded = await page.$eval(".docs-nav-drawer-toggle",
        (el) => el.getAttribute("aria-expanded") === "true");
      if (!opened) fail("menu button did not open the drawer at 400px");
      else if (!expanded) fail("menu button did not set aria-expanded=true");
      else {
        await page.$eval(".docs-nav-drawer-toggle", (el) => el.click());
        const closed = await page.$eval(".docs-nav-drawer-body",
          (el) => el.getAttribute("data-open") !== "true");
        if (!closed) fail("menu button did not close the drawer at 400px");
        else console.log("drawer ok at 400px");
      }
    }
    await page.close();
  }

  // --- copy code -----------------------------------------------------------
  {
    // Headless Chrome drops clipboard permission after earlier pages close,
    // so grant it again on a focused page before the copy click.
    await context.overridePermissions(origin, [
      "clipboard-read",
      "clipboard-write",
      "clipboard-sanitized-write",
    ]);
    const page = await browser.newPage();
    await page.bringToFront();
    await page.setViewport({ width: 1280, height: 800 });
    await page.goto(gettingStarted, { waitUntil: "networkidle0" });
    const btn = await page.$(".docs-md-code-copy");
    if (!btn) fail("getting-started page has no .docs-md-code-copy button");
    else {
      const expected = await page.$eval(".docs-md-code-block", (wrapper) => {
        const code = wrapper.querySelector("pre code, pre");
        return code ? code.textContent : "";
      });
      if (!expected) fail("copy button has no code text beside it");
      else {
        await page.$eval(".docs-md-code-copy", (el) => el.click());
        let written = "";
        for (let i = 0; i < 20; i++) {
          written = await page.evaluate(() => navigator.clipboard.readText());
          if (written) break;
          await new Promise((resolve) => setTimeout(resolve, 50));
        }
        if (!written) fail("copy button did not write to the clipboard");
        else if (written !== expected) fail("clipboard text did not match the code block");
        else console.log("copy button ok");
      }
    }
    await page.close();
  }
} finally {
  await browser.close();
  server.close();
}

if (failures.length > 0) process.exit(1);
console.log("built client checks passed");
