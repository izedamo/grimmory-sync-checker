# Non-blocking Grimmory Sync Check — Design

Date: 2026-07-30
Component: `grimmory_sync_checker.koplugin` (main.lua, with helpers from opds.lua / library.lua unchanged)

## Problem

`GrimmorySyncChecker:performBackgroundCheck` runs entirely on KOReader's single UI
thread. The work it does is blocking and can take many seconds:

- `Opds.fetchCatalog` performs **synchronous** HTTP GETs via LuaSocket, following
  pagination up to 200 pages. A slow server stalls the whole event loop.
- `Library.scanFolder` does a recursive filesystem walk of the library folder.
- When "Match using embedded EPUB metadata" is on, `Library.buildMetadataIndex`
  opens up to 40 documents per run to read their embedded title/author.
- `Library.diff` is CPU-bound, including an O(n·m) substring fallback.

While any of this runs, KOReader cannot process input, so the UI freezes. The check
is triggered from five places, all of which currently block:

- the periodic scheduler (`scheduleNextCheck`)
- `onResume` and `onNetworkConnected` (via `maybeCheckNow`)
- the "Check now" main-menu item
- the `GrimmorySyncCheckerCheck` dispatcher action

KOReader is single-threaded Lua, so the idiomatic fix for non-blocking network +
filesystem work is a **forked subprocess** (`ffi/util.runInSubProcess`) — the same
mechanism KOReader's own OPDS and newsdownloader plugins use.

## Goals

1. A sync check never freezes the UI on platforms where `fork()` is available.
2. Background checks (scheduler / resume / network-connect) run **silently**.
3. User-initiated checks ("Check now" menu item, dispatcher action) show a
   **dismissable** progress dialog.
4. The post-check result message reports **net-new** and **total** counts, not just
   the full missing count.
5. On platforms without a working `fork()`, behavior degrades gracefully to today's
   synchronous path (still blocking, but functional).

## Non-goals

- No change to the OPDS/Atom parsing (`opds.lua`) or the diff/scan logic
  (`library.lua`) beyond what is needed to call them from a subprocess.
- No incremental/streaming download UI. This is about the *check*, not per-book
  downloads (which already report their own progress).
- No change to settings, the shelf widget rendering, or the manifest format.

## Verified platform API (KOReader `ffi/util`)

Confirmed to exist against KOReader's `ffi/util.lua`:

- `runInSubProcess(func, with_pipe, double_fork)` → `pid[, fd]`. Returns `false`
  when the platform cannot fork.
- `isSubProcessDone(pid, wait)` → boolean (also reaps the zombie).
- `terminateSubProcess(pid)` → SIGKILL to the process group.
- `writeToFD(fd, data, close_fd)` / `readAllFromFD(fd)` / `getNonBlockingReadSize(fd)`
  for the status pipe.

## Approach

A single async engine built on `runInSubProcess`, with a synchronous fallback.
Rejected alternatives:

- **Chunking on the main thread** (`nextTick`/`scheduleIn(0)`): a single blocking
  HTTP GET can't be yielded mid-request, so the UI still freezes for that request.
- **`Trapper:dismissableRunInSubprocess`**: the battle-tested version of the
  dismissable dialog, but it *always* shows a dialog (so the silent background poll
  couldn't share it) and its coroutine-`wrap` model would duplicate the child logic
  into a second subprocess path. One engine is cleaner to maintain.

### Data channel

The child writes the computed missing-books list to the existing on-disk
`CACHE_FILE` (already a `LuaSettings` store), so **no Lua-table serialization across
the pipe is needed**. The pipe carries only a short status string:

- `"OK"` on success (the cache file now holds the fresh list), or
- `"ERR:<message>"` on failure (the cache file is left untouched).

This lets the parent distinguish success from "wrote an empty list" without
clobbering a good cache on failure.

### Refactor of `performBackgroundCheck`

Split today's monolithic method into three parts:

1. **`performBackgroundCheck(on_done, opts)`** — entry point.
   - `opts.show_progress` (boolean): whether to show the dismissable dialog.
   - Keeps the existing guards: `isConfigured()` and the `_check_in_progress` flag.
   - Snapshots the **previous** missing ids (`self:getCachedMissingBooks()`) into a
     set *before* anything overwrites the cache — needed for the net-new count.
   - Tries `runInSubProcess`; if it returns `false`, calls the synchronous fallback.

2. **`computeMissing()`** — the pure work extracted from today's method body:
   fetch catalog → scan folder → optional metadata index (still writes the metadata
   cache so the extraction budget persists across runs) → `Library.diff`. Returns
   `(ok, err, missing)`. No side effects other than the metadata-cache write. Called
   by **both** the child and the synchronous fallback, so the logic lives in one
   place. All the existing `pcall` guards move into this function unchanged.

3. **`finishCheck(ok, err, missing, previous_ids, show_progress, on_done)`** —
   shared completion handling:
   - On success: invalidate `self.missing_books_cache`, set `self.last_check_time`,
     `saveSettings()`, `ShelfWidget.requestRepaint()`.
   - Compute `net_new` = count of books in `missing` whose `id` is not in
     `previous_ids`. `total` = `#missing`.
   - Clear `_check_in_progress`.
   - Manage the progress dialog (see below) and fire
     `on_done(ok, err, missing, net_new)`.

### Child process

```
local pid, fd = ffiutil.runInSubProcess(function(_pid, child_write_fd)
    local ok, err, missing = self:computeMissing()
    if ok then
        self:saveMissingCache(missing)          -- writes CACHE_FILE
        ffiutil.writeToFD(child_write_fd, "OK", true)
    else
        ffiutil.writeToFD(child_write_fd, "ERR:" .. (err or "unknown error"), true)
    end
end, true)   -- with_pipe = true
```

The child only *reads* `self` (copy-on-write from the fork) and *writes* the cache
and metadata-cache files. It never writes the settings file, so there is no write
race with the parent (the parent owns `last_check_time` / `saveSettings`).

If `runInSubProcess` returns `false`, run `computeMissing()` inline and call
`finishCheck` directly — today's blocking behavior, preserved.

### Parent poll

A light `UIManager:scheduleIn(POLL_INTERVAL_S, poll)` loop (≈2 s):

- If `isSubProcessDone(pid)`: read the pipe status via `readAllFromFD(fd)`, map it to
  `(ok, err)`, reload the fresh missing list from cache (`self.missing_books_cache =
  nil; self:getCachedMissingBooks()`), and call `finishCheck`.
- Else if elapsed time exceeds `MAX_CHECK_S` (e.g. 300 s): `terminateSubProcess(pid)`,
  treat as failure (`ok = false, err = "timed out"`), and call `finishCheck` so
  `_check_in_progress` is always cleared and the scheduler can't deadlock.
- Else: reschedule the poll.

New constants: `POLL_INTERVAL_S = 2`, `MAX_CHECK_S = 300`.

### Dismissable progress dialog

Only when `opts.show_progress` is true (the two user-initiated paths).

- On start: show a no-timeout `InfoMessage{ text = _("Checking Grimmory…") }`, stored
  as `self._progress_dialog`, with a `dismiss_callback` that sets
  `self._progress_dismissed = true`. KOReader's `InfoMessage` is tap-to-dismiss by
  default.
- In `finishCheck`, if `show_progress`:
  - If the dialog is still up (`not self._progress_dismissed`): close it and show the
    result info — `T(_("Found %1 new book(s) (%2 total)."), net_new, #missing)` on
    success, or `T(_("Check failed:\n%1"), err)` on failure.
  - If the user already dismissed it: the check has continued in the background; the
    shelf is refreshed via `requestRepaint()` but **no** result popup fires, so
    nothing interrupts whatever the user moved on to.
  - Clear `self._progress_dialog` / `self._progress_dismissed`.

On the synchronous-fallback path, `show_progress` still shows the plain
"Checking Grimmory…" info before and the result after (no meaningful "dismiss",
since the call blocks) — matching today's behavior.

### Callers

- `scheduleNextCheck`, `maybeCheckNow` (resume / network) → call
  `performBackgroundCheck(nil, { show_progress = false })`. Unchanged otherwise.
- "Check now" menu item and `onGrimmorySyncCheckerCheck` → call
  `performBackgroundCheck(nil, { show_progress = true })`.

**Messaging ownership (one rule, no double popups):** when `show_progress` is true,
the plugin owns *all* user-facing messaging — the "Checking Grimmory…" dialog is shown
at start (uniformly, async or sync fallback) and `finishCheck` shows the result. This
is true regardless of whether the run went async or fell back to synchronous, so the
two menu callbacks pass no `on_done` and rely entirely on the dialog/`finishCheck`.
`on_done(ok, err, missing, net_new)` remains available for any programmatic caller that
wants the raw values, but it is never used to show a popup when `show_progress` is true.

### Concurrency

`_check_in_progress` is set when the check starts (fork or sync) and cleared **only**
in `finishCheck` (success, error, or timeout). The existing scheduler and
`maybeCheckNow` guards keep working and now also prevent overlapping *async* checks.

## Data flow (async, happy path)

```
performBackgroundCheck(on_done, {show_progress})
  ├─ guards: isConfigured / _check_in_progress
  ├─ previous_ids = ids(getCachedMissingBooks())
  ├─ [show_progress] show dismissable "Checking Grimmory…"
  ├─ _check_in_progress = true
  ├─ pid,fd = runInSubProcess(child)         child: computeMissing → saveMissingCache → writeToFD("OK")
  └─ scheduleIn(2s, poll)
        poll:
          isSubProcessDone? ── no ──> reschedule (until MAX_CHECK_S → terminate+fail)
                    │ yes
          status = readAllFromFD(fd)
          reload missing from CACHE_FILE
          finishCheck(ok, err, missing, previous_ids, show_progress, on_done)
            ├─ [ok] invalidate cache field, last_check_time, saveSettings, requestRepaint
            ├─ net_new = count(missing.id ∉ previous_ids); total = #missing
            ├─ _check_in_progress = false
            ├─ [show_progress & not dismissed] close dialog, show "Found N new (T total)"
            └─ on_done(ok, err, missing, net_new)
```

## Error handling

- Fork unavailable → synchronous fallback (functional, blocking).
- Child crash / non-zero exit → pipe yields no `"OK"`; parent treats as failure,
  cache untouched, `_check_in_progress` cleared.
- Stuck child → `MAX_CHECK_S` timeout terminates it; failure reported.
- All existing `pcall` guards inside `computeMissing` are preserved, so a failure in
  fetch/scan/metadata/diff returns `(false, err)` rather than crashing the child.

## Testing

KOReader plugins have no unit-test harness in this repo; verification is manual on a
device / in the emulator:

1. **Non-blocking background:** configure a reachable server; trigger a scheduled or
   resume check; confirm the UI stays responsive (can scroll/tap) while it runs, and
   the shelf updates when it completes.
2. **Dismissable dialog:** "Check now" → dialog appears → (a) let it finish, see
   "Found N new book(s) (T total)."; (b) repeat and tap to dismiss mid-check → no
   popup on completion, but shelf still refreshes.
3. **Net-new vs total:** run a check, note total; add a new book to the server; run
   again → net-new reflects only the newly-added book, total reflects the full list.
4. **Failure path:** point at an unreachable server → "Check failed: …", cache and
   shelf unchanged.
5. **Sync fallback:** exercised implicitly on any platform where `runInSubProcess`
   returns false (or temporarily force it) → plain checking/result messages, no crash.
```
