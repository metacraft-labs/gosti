# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## gosti docs -- client JS mount entry.
##
## The compiled `nim js` bundle every docs page loads. It uses isonim-docs'
## shared `docs_client.mountStaticDocsClient` to wire live search, the
## dark/light theme toggle, sidebar collapse, the `<768px` mobile drawer,
## `:::tabs` switching, and `Copy code` clipboard buttons. The search index
## is still built from this site's own content, skipping drafts.

when not defined(js):
  {.error: "main.nim requires the JS backend: nim js -o:app.js src/main.nim".}

import std/[os, tables]
import core/content
import core/content_embed
import core/routes
import core/search_vm
import docs_client

const embeddedContent = embedContentDir(currentSourcePath().parentDir() / "../content")
  ## Every `.md` file under this book's own `content/` dir, embedded at
  ## compile time via the framework's generic `content_embed.embedContentDir`.

proc loadEmbeddedContentEntry(contentPath: string): ContentEntry =
  parseContentEntry(embeddedContent[contentPath], contentPath)

proc siteSearchIndex(): SearchIndex =
  ## The real, site-wide search index built from this book's own embedded
  ## content graph -- the JS-target counterpart to the SSR/SSG search index,
  ## fed from the compile-time `embeddedContent` table instead of a filesystem
  ## walk (a draft page is skipped, exactly like the SSG manifest default).
  var entries: seq[ContentEntry] = @[]
  for contentPath, raw in embeddedContent:
    let entry = parseContentEntry(raw, contentPath)
    if not entry.front.draft:
      entries.add entry
  sortContentEntries(entries)
  buildSearchIndex(buildManifestFromEntries(entries), loadEmbeddedContentEntry)

when isMainModule:
  mountStaticDocsClient(siteSearchIndex())
