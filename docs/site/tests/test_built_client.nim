# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## gosti docs -- the BUILT client over the BUILT site, under `/gosti`.
##
## Builds the real `content/` with `src/build.nim` (the same recipe `just
## build` runs: SSG plus the compiled `src/main.nim` bundle) and then drives
## that bundle in headless Chrome: a search result's link and the address
## Enter opens stay under `/gosti/`, the menu button opens and closes the
## drawer at a 400 px viewport, and a copy-code button writes the block to
## the clipboard.
##
## The search assertion is the one today's hand-written `src/main.nim` fails:
## it navigates with the bare route and never prefixes `/gosti`.
##
## Run from the site package root:
## `nim c -r --hints:off tests/test_built_client.nim`.

import std/[os, osproc, strutils, unittest]

proc siteRoot(): string =
  currentSourcePath().parentDir().parentDir()

proc puppeteerRoot(): string =
  ## puppeteer-core is a test-time Node module, not a committed site
  ## dependency. Prefer a cache directory outside the repository.
  let cache = getTempDir() / "gosti-docs-puppeteer"
  let cached = cache / "node_modules" / "puppeteer-core"
  if dirExists(cached): return cache
  createDir(cache)
  let npm = findExe("npm")
  if npm.len == 0:
    raise newException(IOError, "npm is required to install puppeteer-core for the built-client test")
  let (output, code) = execCmdEx(npm & " install --prefix " & quoteShell(cache) &
    " --no-fund --no-audit puppeteer-core")
  if code != 0:
    raise newException(IOError, "npm install puppeteer-core failed:\n" & output)
  if not dirExists(cached):
    raise newException(IOError, "puppeteer-core did not install into " & cached)
  cache

suite "gosti docs built client under /gosti":
  setup:
    setCurrentDir(siteRoot())

  test "search links, Enter, the phone menu and copy-code work on the built site":
    let (buildOut, buildCode) = execCmdEx("nim c -r --hints:off -o:build/build src/build.nim")
    checkpoint buildOut
    require buildCode == 0
    require fileExists("public" / "index.html")
    require fileExists("public" / "getting_started" / "getting-started" / "index.html")

    let home = readFile("public" / "index.html")
    check "href=\"/gosti/" in home

    let moduleRoot = puppeteerRoot()
    let node = findExe("node")
    check node.len > 0
    let harness = siteRoot() / "tests" / "built_client_dom.mjs"
    let cmd = "PUPPETEER_ROOT=" & quoteShell(moduleRoot) & " " & quoteShell(node) &
      " " & quoteShell(harness) & " " & quoteShell(siteRoot() / "public")
    let (domOut, domCode) = execCmdEx(cmd)
    checkpoint domOut
    check domCode == 0
    check "search prefix ok" in domOut
    check "drawer ok at 400px" in domOut
    check "copy button ok" in domOut
