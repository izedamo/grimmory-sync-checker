# Grimmory Sync Checker (grimmory_sync_checker.koplugin)

A KOReader plugin that periodically checks a Grimmory (or other
OPDS-compatible) server for books that aren't on this device yet, and
lets you browse and download them from within KOReader.

This does *not* replace a full sync tool — it deliberately only ever
shows books missing locally, and only ever downloads what you tap.

## Features

- Background check on a configurable interval, plus on network
  reconnect and app resume (never more often than every 15 minutes).
- A "New on Grimmory" shelf widget for **Zen UI**'s home screen,
  showing a capped, quick-glance number of missing books (list or
  grid, following KOReader's display-mode setting or a manual
  override).
- A full book-list view (KOReader's core `Menu` widget) for browsing
  everything that's missing, reachable by tapping the shelf or via a
  Dispatcher action.
- Tapping a book opens a scrollable details view — series, genres, and
  description — with a **Download** button.
- Genre, series, publisher, language, ISBN, and description are parsed
  straight from the OPDS feed.
- Optional matching by embedded EPUB metadata (actual `dc:title`/
  `dc:creator`, not just filenames) instead of the default
  filename-based matching.
- Dispatcher actions ("Show new Grimmory books", "Check Grimmory now")
  so either can be bound to a gesture, a quick-settings button, or a
  Zen UI custom bottom-nav tab.

## How it works

- `opds.lua` — OPDS 1.2/Atom client: fetches the catalog, follows
  `<link rel="next">` pagination through the whole thing, and parses
  each entry (title, author, acquisition link, description, genres,
  series, publisher, language, ISBN). HTML in descriptions is cleaned
  up via KOReader's own `util.htmlToPlainTextIfHtml`/
  `util.htmlEntitiesToUtf8`.
- `library.lua` — recursively scans your configured library folder and
  fingerprints filenames (`Author - Title.ext`, or title-only, with
  fuzzy/substring matching) to figure out which catalog entries are
  actually missing. Optionally builds a metadata index from each
  file's real embedded title/author instead, budgeted so it doesn't
  stall a check on a large library.
- `main.lua` — settings, the background scheduler, the KOReader
  main-menu entry, Dispatcher action registration, and the download
  logic. Caches the last "missing books" result to disk so opening the
  Home screen never blocks on network I/O.
- `shelf_widget.lua` — registers the Home shelf with Zen UI
  (`__ZEN_UI_REGISTER_HOME_ITEM`) and builds the full book-list view.
  Every row/tile is a single plain `Button` — no images, no nested
  widget composition — to keep rendering cheap on e-ink hardware.

## Install

1. Copy the `grimmory_sync_checker.koplugin` folder into KOReader's
   `plugins/` directory (same level as `zen_ui.koplugin`):

   | Device        | Plugins directory                          |
   |---------------|---------------------------------------------|
   | Kobo          | `/mnt/onboard/.adds/koreader/plugins/`       |
   | Kindle        | `/mnt/base-us/koreader/plugins/`             |
   | PocketBook    | `/mnt/ext1/applications/koreader/plugins/`   |
   | Android       | `sdcard/koreader/plugins/`                   |
   | Desktop       | `/koreader/plugins/`                         |

2. Restart KOReader.
3. Go to **Tools → More tools → Plugin management** and make sure both
   **Zen UI** and **Grimmory Sync Checker** are enabled.
4. Open the KOReader menu → **Grimmory Sync Checker** → **Configure
   server**, then **Configure library folder** (the same folder your
   file browser/library treats as your book library).
5. Run **Check now** once to populate the list immediately instead of
   waiting for the first scheduled check.
6. On Zen UI's **Home** screen, go to **Home → Widgets** and enable
   **Grimmory Shelf** if you want the Home-screen shelf.

## Configuration

All under **Menu → Grimmory Sync Checker**:

- **Configure server** — server URL. Paste either the bare origin
  (`http://192.168.1.100:6060`) or the full OPDS URL — a full URL is
  split into origin + catalog path automatically.
- **OPDS catalog path** — defaults to `/api/v1/opds` (Grimmory's actual
  OPDS root). Edit this if your server uses a different path (many
  OPDS servers just use `/opds`).
- **Configure library folder** — where your books live, and where new
  downloads are saved.
- **Check interval** — 15 minutes up to 8 hours (15 minutes is the
  floor, to avoid hammering a self-hosted server).
- **Shelf layout** — Auto (follows KOReader's shared
  `filemanager_display_mode` setting) / Always list / Always grid, for
  the Home shelf specifically.
- **Books shown on the Home shelf** — 4/8/12/16, capped regardless of
  how much screen space is technically available.
- **Show all new books** — the full list.
- **Library scan diagnostics** — shows the folder being scanned, how
  many book files were found, a sample of normalized names, and a
  "test a title against this scan" field, for tracking down why a book
  might be matching (or not matching) as already-present.
- **Match using embedded EPUB metadata** — off by default; reads each
  local file's real title/author once (then caches it) instead of
  trusting its filename.
- **Forget download history** — clears the internal "already
  downloaded" manifest (does not delete any files).

## OPDS server compatibility

Written against the general OPDS 1.2/Atom spec, not hardcoded to
Grimmory — but only ever tested against Grimmory in practice.

**Generic, should work with any OPDS 1.2 server:** catalog pagination,
entry parsing (title/author/acquisition/description/genres/series/
publisher/language/ISBN), HTTP Basic Auth, and all of the
local-library diffing/matching logic.

**Grimmory-specific, but configurable:** the OPDS catalog path
defaults to `/api/v1/opds`, editable in settings. Finding the "all
books" link in the root feed tries, in order: an href containing
`/catalog` (Grimmory's endpoint), common English nav-title text ("All
Books", "Catalog", "Publications", "Books"), then falls back to
parsing the root feed itself as a flat book list. A server whose
navigation uses different wording (or a non-English interface) might
need a small tweak to `findAllBooksLink()` in `opds.lua`.

**Real limitations:** auth is Basic-only (no API tokens, OAuth, or
session-cookie login). Cover art (`cover_url`/`thumbnail_url`) is
parsed but unused — the shelf and list render plain text/buttons only.

If trying this against a different server, the practical first step is
changing the OPDS catalog path and running "Check now" — a "could not
find a book catalog link" failure means `findAllBooksLink()` needs
adjusting for that server's navigation wording.

## Binding to a gesture, quick-settings button, or Zen UI nav tab

This plugin registers two Dispatcher actions:

- **"Show new Grimmory books"** — opens the full book list.
- **"Check Grimmory now"** — runs a manual check.

Both can be bound the same way as any other KOReader action: through
the gesture manager, a quick-settings button, or (in forks/patches
that support custom nav-bar tabs bound to Dispatcher actions) a
bottom-nav tab. If your nav-bar customization instead auto-discovers
plugin methods directly, `showFullShelfMenu` and `performBackgroundCheck`
are ordinary public methods on the plugin and should be selectable
that way too.

## Known limitations

- **Matching is filename/fingerprint based by default**, not a hash or
  ID comparison — a locally-saved file with a very different name than
  `Author - Title.ext` (or `Title.ext`) might not be recognized as
  already present. Enable "Match using embedded EPUB metadata" for a
  more reliable (if slower on first pass) alternative.
- Fingerprinting folds common Latin accented characters but otherwise
  only treats ASCII letters/digits as "word" characters, so titles in
  non-Latin scripts will match correctly only when byte-for-byte
  identical between the OPDS title and the filename.
- The full book-list view is a plain text list (KOReader's core `Menu`
  widget) regardless of the Shelf layout setting, which only affects
  the Home shelf.
- No cover art anywhere — every row/tile is plain text, by design (see
  "How it works").
