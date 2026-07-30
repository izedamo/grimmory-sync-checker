# Non-blocking Grimmory Sync Check — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the Grimmory sync check non-blocking so the KOReader/Zen UI stays responsive while a check runs, with a dismissable progress dialog for user-initiated checks and a net-new/total count in the result.

**Architecture:** Move the heavy work (OPDS fetch, library scan, metadata index, diff) into a forked subprocess via `ffi/util.runInSubProcess`. The child writes the fresh missing-books list to the existing on-disk cache and reports `OK`/`ERR:<msg>` over a pipe; the parent polls `isSubProcessDone` on a light `UIManager` timer and reloads the cache on completion. Where `fork()` is unavailable, it falls back to the current synchronous path.

**Tech Stack:** Lua 5.1 / LuaJIT, KOReader plugin API (`ffi/util`, `UIManager`, `InfoMessage`, `LuaSettings`).

## Global Constraints

- Edits are confined to `grimmory_sync_checker.koplugin/main.lua`. Do **not** change `opds.lua`, `library.lua`, `shelf_widget.lua`, or `_meta.lua`.
- **Do NOT run `git commit` or `git push`.** The maintainer moves changes to another system and commits there. Each "checkpoint" is a review point only.
- No automated test harness exists. Verify each task by static self-review of the changed functions and (when on a device/emulator) the manual steps given. Optional parse check when tooling exists: `luac -p main.lua`.
- Preserve every existing `pcall` guard and all user-facing string wrapping in `_( )` / `T(_( ), …)` — strings are translatable.
- Background checks (scheduler, `onResume`, `onNetworkConnected`) must stay **silent** (no dialog, no popup). Only the "Check now" menu item and the `GrimmorySyncCheckerCheck` dispatcher action show UI.
- New constants: `POLL_INTERVAL_S = 2`, `MAX_CHECK_S = 300`.
- Result message copy (exact): `Found %1 new book(s) (%2 total).` where `%1` = net-new, `%2` = total (`#missing`).

---

### Task 1: Module infra — `ffi/util` handle + timing constants

**Files:**
- Modify: `grimmory_sync_checker.koplugin/main.lua:31` (the `T` require) and `:41-43` (constants block)

**Interfaces:**
- Consumes: nothing.
- Produces: a module-level `ffiutil` local (has `.runInSubProcess`, `.isSubProcessDone`, `.terminateSubProcess`, `.writeToFD`, `.readAllFromFD`, `.template`); constants `POLL_INTERVAL_S`, `MAX_CHECK_S`.

- [ ] **Step 1: Replace the `T` require so the whole `ffi/util` module is available**

Find (line 31):

```lua
local T = require("ffi/util").template
```

Replace with:

```lua
local ffiutil = require("ffi/util")
local T = ffiutil.template
```

- [ ] **Step 2: Add the polling constants next to the existing interval constants**

Find (lines 41-43):

```lua
local DEFAULT_INTERVAL_MIN = 60      -- how often to poll the server
local MIN_INTERVAL_MIN = 15          -- floor, so this can't be misconfigured into a hammer
local DEFAULT_ROOT_PATH = "/api/v1/opds" -- Grimmory's OPDS root, per its own docs
```

Replace with:

```lua
local DEFAULT_INTERVAL_MIN = 60      -- how often to poll the server
local MIN_INTERVAL_MIN = 15          -- floor, so this can't be misconfigured into a hammer
local DEFAULT_ROOT_PATH = "/api/v1/opds" -- Grimmory's OPDS root, per its own docs

local POLL_INTERVAL_S = 2            -- how often the parent polls the async check subprocess
local MAX_CHECK_S = 300              -- give up on (and kill) a stuck check subprocess after this long
```

- [ ] **Step 3: Static self-review**

Confirm `T(...)` is still used unchanged elsewhere (it now resolves via `ffiutil.template`), and that `ffiutil` is spelled identically to what later tasks call. No other lines change.

- [ ] **Step 4: Optional parse check**

If available on your system: run `luac -p grimmory_sync_checker.koplugin/main.lua`
Expected: no output (clean parse). If `luac` is absent, skip.

- [ ] **Step 5: Checkpoint (review only — do NOT commit)**

Plugin still loads and behaves exactly as before; this task only adds a require alias and two constants.

---

### Task 2: Extract `computeMissing()` (pure refactor, no behavior change)

**Files:**
- Modify: `grimmory_sync_checker.koplugin/main.lua` — the body of `performBackgroundCheck` (currently lines ~159-251)

**Interfaces:**
- Consumes: `Opds.fetchCatalog`, `Library.scanFolder`, `Library.buildMetadataIndex`, `Library.diff`, `self:loadMetadataCache`, `self:saveMetadataCache` (all existing).
- Produces: `GrimmorySyncChecker:computeMissing()` → `ok (bool), err (string|nil), missing (table|nil)`. Only side effect is persisting the embedded-metadata cache. Does **not** touch `_check_in_progress`, the missing-books cache, settings, or the shelf.

- [ ] **Step 1: Add the `computeMissing` method**

Insert this method immediately **above** the existing `function GrimmorySyncChecker:performBackgroundCheck(on_done)` (i.e. replacing the comment block at lines ~154-158 that starts with `--- Best-effort cover/thumbnail prefetch…`; that comment is stale — it describes prefetch that no longer happens here — so drop it):

```lua
--- The pure work of a check: fetch the catalog, scan the local library,
--- optionally fold in embedded-metadata fingerprints, and diff. Returns
--- (ok, err, missing).
---
--- The ONLY side effect is persisting the embedded-metadata cache, so its
--- per-run extraction budget carries across checks. It deliberately does
--- NOT touch _check_in_progress, the missing-books cache, settings, or the
--- shelf -- callers own those (see finishCheck). This is what lets the same
--- function run inside a forked subprocess, whose in-memory mutations are
--- discarded when it exits; only its on-disk writes survive.
function GrimmorySyncChecker:computeMissing()
    local ok_fetch, catalog, err = pcall(function()
        return Opds.fetchCatalog{
            server_url = self.server_url,
            username = self.username,
            password = self.password,
            root_path = self.opds_root_path,
        }
    end)
    if not ok_fetch then
        logger.warn("[GrimmorySyncChecker] Check crashed while fetching catalog:", tostring(catalog))
        return false, _("Internal error while fetching the catalog. Check crash.log for [GrimmorySyncChecker].")
    end
    if not catalog then
        logger.warn("[GrimmorySyncChecker] Check failed:", err)
        return false, err
    end

    local ok_scan, fingerprints, _filenames_set, filenames_list = pcall(Library.scanFolder, self.library_path)
    if not ok_scan then
        logger.warn("[GrimmorySyncChecker] Check crashed while scanning local library:", tostring(fingerprints))
        return false, _("Internal error while scanning your library folder. Check crash.log for [GrimmorySyncChecker].")
    end

    if self.use_embedded_metadata then
        -- Best-effort, budgeted so a big library doesn't stall this check:
        -- it catches up across several runs rather than doing everything on
        -- the first one.
        local ok_meta, meta_fingerprints = pcall(function()
            local cache = self:loadMetadataCache()
            local meta_fp, updated_cache, remaining = Library.buildMetadataIndex(self.library_path, cache, 40)
            self:saveMetadataCache(updated_cache)
            if remaining > 0 then
                logger.info(string.format(
                    "[GrimmorySyncChecker] Embedded-metadata index: %d file(s) still to process, will continue next check",
                    remaining))
            end
            return meta_fp
        end)
        if ok_meta and meta_fingerprints then
            for fp in pairs(meta_fingerprints) do
                fingerprints[fp] = true
            end
        else
            logger.warn("[GrimmorySyncChecker] Embedded-metadata matching failed, falling back to filename matching only")
        end
    end

    local ok_run, missing = pcall(function()
        return Library.diff(catalog, fingerprints, filenames_list, self.manifest_ids)
    end)
    if not ok_run then
        logger.warn("[GrimmorySyncChecker] Check failed while matching/prefetching:", tostring(missing))
        return false, _("Internal error while comparing your library. Check crash.log for [GrimmorySyncChecker].")
    end

    logger.info(string.format(
        "[GrimmorySyncChecker] Check complete: %d in catalog, %d missing locally",
        #catalog, #missing))
    return true, nil, missing
end
```

- [ ] **Step 2: Rewrite `performBackgroundCheck` to call `computeMissing` (still synchronous, behavior identical)**

Replace the entire existing `performBackgroundCheck` function (from `function GrimmorySyncChecker:performBackgroundCheck(on_done)` through its closing `end`, lines ~159-251) with:

```lua
function GrimmorySyncChecker:performBackgroundCheck(on_done)
    if not self:isConfigured() then
        if on_done then on_done(false, _("Not configured yet")) end
        return
    end
    if self._check_in_progress then
        if on_done then on_done(false, _("A check is already running")) end
        return
    end
    self._check_in_progress = true

    logger.info("[GrimmorySyncChecker] Starting background check against", self.server_url)

    local ok, err, missing = self:computeMissing()
    if ok then
        pcall(function() self:saveMissingCache(missing) end)
        self.last_check_time = os.time()
        self:saveSettings()
        pcall(function() ShelfWidget.requestRepaint() end)
    end

    self._check_in_progress = false
    if on_done then on_done(ok, err, missing) end
end
```

- [ ] **Step 3: Static self-review**

Verify: `computeMissing` contains all four `pcall` guards from the old body (fetch, scan, metadata, diff) with identical messages; `performBackgroundCheck` no longer references `catalog`/`fingerprints`/`filenames_list` directly; no stray leftover lines from the old body remain; `end` count balances.

- [ ] **Step 4: Optional parse check**

If available: `luac -p grimmory_sync_checker.koplugin/main.lua` → clean parse.

- [ ] **Step 5: Manual verification (on device/emulator, if reachable)**

Menu → Grimmory Sync Checker → **Check now**. Expect identical behavior to before: brief "Checking Grimmory…", then "Found N new book(s).", and the Home shelf updates. (UI still blocks during the check — that's fixed in Task 3.)

- [ ] **Step 6: Checkpoint (review only — do NOT commit)**

Pure refactor; a reviewer confirms behavior is unchanged.

---

### Task 3: Async subprocess engine + synchronous fallback (silent)

**Files:**
- Modify: `grimmory_sync_checker.koplugin/main.lua` — replace the Task-2 `performBackgroundCheck`; add `finishCheck` and `pollCheckSubprocess`

**Interfaces:**
- Consumes: `self:computeMissing()` (Task 2); `ffiutil.runInSubProcess/isSubProcessDone/terminateSubProcess/writeToFD/readAllFromFD` (Task 1); `POLL_INTERVAL_S`, `MAX_CHECK_S` (Task 1); `self:getCachedMissingBooks`, `self:saveMissingCache`, `self:saveSettings`, `ShelfWidget.requestRepaint` (existing).
- Produces:
  - `GrimmorySyncChecker:performBackgroundCheck(on_done)` — non-blocking when fork is available; synchronous fallback otherwise. Snapshots previous missing ids.
  - `GrimmorySyncChecker:finishCheck(ok, err, missing, previous_ids, on_done)` — shared completion; computes `net_new`; calls `on_done(ok, err, missing, net_new)`.
  - `GrimmorySyncChecker:pollCheckSubprocess(pid, fd, started_at, previous_ids, on_done)` — the poll loop.

- [ ] **Step 1: Add `finishCheck` (place it directly below `computeMissing`)**

```lua
--- Shared completion handling for a check, whether it ran in a subprocess
--- or via the synchronous fallback. Persists results, refreshes the shelf,
--- clears the in-progress flag, and reports (ok, err, missing, net_new).
--- net_new = how many of the currently-missing books were NOT in the shelf
--- before this run (their ids weren't in previous_ids); total is #missing.
function GrimmorySyncChecker:finishCheck(ok, err, missing, previous_ids, on_done)
    local net_new = 0
    if ok and missing then
        pcall(function() self:saveMissingCache(missing) end)
        self.last_check_time = os.time()
        self:saveSettings()
        pcall(function() ShelfWidget.requestRepaint() end)

        previous_ids = previous_ids or {}
        for _i, b in ipairs(missing) do
            if not previous_ids[b.id] then
                net_new = net_new + 1
            end
        end
    end

    self._check_in_progress = false
    if on_done then on_done(ok, err, missing, net_new) end
end
```

- [ ] **Step 2: Add `pollCheckSubprocess` (place it directly below `finishCheck`)**

```lua
--- Poll a running check subprocess. When it finishes, read its OK/ERR
--- status from the pipe, reload the fresh list the child wrote to disk, and
--- hand off to finishCheck. A stuck child is killed after MAX_CHECK_S so the
--- scheduler's _check_in_progress guard can never deadlock.
function GrimmorySyncChecker:pollCheckSubprocess(pid, fd, started_at, previous_ids, on_done)
    if ffiutil.isSubProcessDone(pid) then
        local status = ""
        if fd then
            local ok_read, data = pcall(ffiutil.readAllFromFD, fd)
            if ok_read and type(data) == "string" then status = data end
        end

        local ok = status:match("^OK") ~= nil
        local err
        local missing
        if ok then
            -- The child wrote the fresh list to CACHE_FILE; drop the memoized
            -- copy and reload it from disk.
            self.missing_books_cache = nil
            missing = self:getCachedMissingBooks()
        else
            err = status:match("^ERR:(.*)$")
            if not err or err == "" then err = _("The check did not complete.") end
        end

        self:finishCheck(ok, err, missing, previous_ids, on_done)
        return
    end

    if os.time() - started_at >= MAX_CHECK_S then
        logger.warn("[GrimmorySyncChecker] Check subprocess timed out; terminating")
        pcall(ffiutil.terminateSubProcess, pid)
        pcall(ffiutil.isSubProcessDone, pid, true) -- reap so it isn't left a zombie
        if fd then pcall(ffiutil.readAllFromFD, fd) end -- drain + close the pipe
        self:finishCheck(false, _("The check timed out."), nil, previous_ids, on_done)
        return
    end

    UIManager:scheduleIn(POLL_INTERVAL_S, function()
        self:pollCheckSubprocess(pid, fd, started_at, previous_ids, on_done)
    end)
end
```

- [ ] **Step 3: Replace `performBackgroundCheck` with the async version**

Replace the Task-2 `performBackgroundCheck` (whole function) with:

```lua
function GrimmorySyncChecker:performBackgroundCheck(on_done)
    if not self:isConfigured() then
        if on_done then on_done(false, _("Not configured yet")) end
        return
    end
    if self._check_in_progress then
        if on_done then on_done(false, _("A check is already running")) end
        return
    end

    -- Snapshot the currently-cached missing ids BEFORE the check overwrites
    -- the cache, so finishCheck can report how many are net-new this run.
    local previous_ids = {}
    for _i, b in ipairs(self:getCachedMissingBooks()) do
        previous_ids[b.id] = true
    end

    self._check_in_progress = true
    logger.info("[GrimmorySyncChecker] Starting check against", self.server_url)

    -- Run the heavy work in a forked subprocess so the UI stays responsive.
    -- The child writes the fresh missing list to CACHE_FILE and reports
    -- OK / ERR:<msg> back over the pipe.
    local ok_fork, pid, parent_read_fd = pcall(function()
        return ffiutil.runInSubProcess(function(_pid, child_write_fd)
            local ok, err, missing = self:computeMissing()
            if ok then
                self:saveMissingCache(missing)
                ffiutil.writeToFD(child_write_fd, "OK", true)
            else
                ffiutil.writeToFD(child_write_fd, "ERR:" .. (err or "unknown error"), true)
            end
        end, true)
    end)

    if not ok_fork or not pid then
        -- Platform can't fork (returns false) or fork errored: fall back to
        -- the synchronous path. This blocks the UI but stays functional.
        logger.info("[GrimmorySyncChecker] Subprocess unavailable; running check synchronously")
        local ok, err, missing = self:computeMissing()
        self:finishCheck(ok, err, missing, previous_ids, on_done)
        return
    end

    self:pollCheckSubprocess(pid, parent_read_fd, os.time(), previous_ids, on_done)
end
```

- [ ] **Step 4: Static self-review**

Check: `runInSubProcess(func, true)` passes `with_pipe = true`; the child closure writes with `close_fd = true`; on the fallback, `not pid` catches the `false` that `runInSubProcess` returns on unsupported platforms; `pollCheckSubprocess` always reaches a `finishCheck` (done, timeout) or reschedules; the `on_done` arity is now `(ok, err, missing, net_new)` and existing callers that read only the first three still work. Confirm `end` balance across the three functions.

- [ ] **Step 5: Optional parse check**

If available: `luac -p grimmory_sync_checker.koplugin/main.lua` → clean parse.

- [ ] **Step 6: Manual verification (on device/emulator)**

1. With a reachable server, **Check now**. While it runs, immediately try to scroll/tap the UI — it must stay responsive (this is the core fix). When the check finishes, the shelf updates. (The result popup still comes from the old caller `on_done` here — copy is updated in Task 4.)
2. Point the server URL at an unreachable host and **Check now** → after a moment you get a failure message; the shelf and cache are unchanged.
3. Leave it idle past the configured interval / toggle airplane mode to trigger a background check → no dialog or popup appears, UI stays responsive.

- [ ] **Step 7: Checkpoint (review only — do NOT commit)**

Reviewer confirms non-blocking behavior and the synchronous fallback path.

---

### Task 4: Dismissable progress dialog + net-new/total message + rewire user-initiated callers

**Files:**
- Modify: `grimmory_sync_checker.koplugin/main.lua` — add `show_progress`/`opts` threading and dialog helpers; update the "Check now" menu callback (lines ~336-353) and `onGrimmorySyncCheckerCheck` (lines ~748-763)

**Interfaces:**
- Consumes: `InfoMessage` (already required at top); `UIManager` (existing); everything from Task 3.
- Produces:
  - `GrimmorySyncChecker:showProgressDialog()` / `:closeProgressDialog()`.
  - Updated signatures: `performBackgroundCheck(on_done, opts)`, `finishCheck(ok, err, missing, previous_ids, show_progress, on_done)`, `pollCheckSubprocess(pid, fd, started_at, previous_ids, show_progress, on_done)`. `opts.show_progress` (boolean) drives the dialog.
  - When `show_progress` is true, the plugin owns all user-facing messaging (see Global Constraints).

- [ ] **Step 1: Add the dialog helpers (place directly above `computeMissing`)**

```lua
--- A no-timeout "Checking Grimmory…" InfoMessage shown for user-initiated
--- checks. It's tap-to-dismiss (KOReader default); dismissing sets a flag so
--- finishCheck knows not to pop a result over whatever the user moved on to
--- -- the check still finishes and refreshes the shelf in the background.
function GrimmorySyncChecker:showProgressDialog()
    self._progress_dismissed = false
    self._progress_dialog = InfoMessage:new{
        text = _("Checking Grimmory…"),
        dismiss_callback = function() self._progress_dismissed = true end,
    }
    UIManager:show(self._progress_dialog)
end

function GrimmorySyncChecker:closeProgressDialog()
    if self._progress_dialog then
        UIManager:close(self._progress_dialog)
        self._progress_dialog = nil
    end
end
```

- [ ] **Step 2: Replace `finishCheck` with the version that owns messaging when `show_progress`**

```lua
function GrimmorySyncChecker:finishCheck(ok, err, missing, previous_ids, show_progress, on_done)
    local net_new = 0
    if ok and missing then
        pcall(function() self:saveMissingCache(missing) end)
        self.last_check_time = os.time()
        self:saveSettings()
        pcall(function() ShelfWidget.requestRepaint() end)

        previous_ids = previous_ids or {}
        for _i, b in ipairs(missing) do
            if not previous_ids[b.id] then
                net_new = net_new + 1
            end
        end
    end

    self._check_in_progress = false

    if show_progress then
        self:closeProgressDialog()
        -- If the user tapped the dialog away, complete silently -- the shelf
        -- was still refreshed above; we just don't interrupt them.
        if not self._progress_dismissed then
            if ok then
                UIManager:show(InfoMessage:new{
                    text = T(_("Found %1 new book(s) (%2 total)."), net_new, missing and #missing or 0),
                    timeout = 3,
                })
            else
                UIManager:show(InfoMessage:new{
                    text = T(_("Check failed:\n%1"), err or _("unknown error")),
                    timeout = 4,
                })
            end
        end
        self._progress_dismissed = nil
    end

    if on_done then on_done(ok, err, missing, net_new) end
end
```

- [ ] **Step 3: Replace `pollCheckSubprocess` to thread `show_progress`**

```lua
function GrimmorySyncChecker:pollCheckSubprocess(pid, fd, started_at, previous_ids, show_progress, on_done)
    if ffiutil.isSubProcessDone(pid) then
        local status = ""
        if fd then
            local ok_read, data = pcall(ffiutil.readAllFromFD, fd)
            if ok_read and type(data) == "string" then status = data end
        end

        local ok = status:match("^OK") ~= nil
        local err
        local missing
        if ok then
            self.missing_books_cache = nil
            missing = self:getCachedMissingBooks()
        else
            err = status:match("^ERR:(.*)$")
            if not err or err == "" then err = _("The check did not complete.") end
        end

        self:finishCheck(ok, err, missing, previous_ids, show_progress, on_done)
        return
    end

    if os.time() - started_at >= MAX_CHECK_S then
        logger.warn("[GrimmorySyncChecker] Check subprocess timed out; terminating")
        pcall(ffiutil.terminateSubProcess, pid)
        pcall(ffiutil.isSubProcessDone, pid, true)
        if fd then pcall(ffiutil.readAllFromFD, fd) end
        self:finishCheck(false, _("The check timed out."), nil, previous_ids, show_progress, on_done)
        return
    end

    UIManager:scheduleIn(POLL_INTERVAL_S, function()
        self:pollCheckSubprocess(pid, fd, started_at, previous_ids, show_progress, on_done)
    end)
end
```

- [ ] **Step 4: Replace `performBackgroundCheck` to accept `opts` and show the dialog**

```lua
function GrimmorySyncChecker:performBackgroundCheck(on_done, opts)
    opts = opts or {}
    local show_progress = opts.show_progress or false

    if not self:isConfigured() then
        if show_progress then
            UIManager:show(InfoMessage:new{ text = _("Not configured yet"), timeout = 2 })
        end
        if on_done then on_done(false, _("Not configured yet")) end
        return
    end
    if self._check_in_progress then
        if show_progress then
            UIManager:show(InfoMessage:new{ text = _("A check is already running"), timeout = 2 })
        end
        if on_done then on_done(false, _("A check is already running")) end
        return
    end

    local previous_ids = {}
    for _i, b in ipairs(self:getCachedMissingBooks()) do
        previous_ids[b.id] = true
    end

    self._check_in_progress = true
    logger.info("[GrimmorySyncChecker] Starting check against", self.server_url)

    if show_progress then
        self:showProgressDialog()
    end

    local ok_fork, pid, parent_read_fd = pcall(function()
        return ffiutil.runInSubProcess(function(_pid, child_write_fd)
            local ok, err, missing = self:computeMissing()
            if ok then
                self:saveMissingCache(missing)
                ffiutil.writeToFD(child_write_fd, "OK", true)
            else
                ffiutil.writeToFD(child_write_fd, "ERR:" .. (err or "unknown error"), true)
            end
        end, true)
    end)

    if not ok_fork or not pid then
        logger.info("[GrimmorySyncChecker] Subprocess unavailable; running check synchronously")
        local ok, err, missing = self:computeMissing()
        self:finishCheck(ok, err, missing, previous_ids, show_progress, on_done)
        return
    end

    self:pollCheckSubprocess(pid, parent_read_fd, os.time(), previous_ids, show_progress, on_done)
end
```

- [ ] **Step 5: Simplify the "Check now" menu callback to use the dialog**

Find (lines ~335-353):

```lua
            {
                text = _("Check now"),
                callback = function()
                    UIManager:show(InfoMessage:new{ text = _("Checking Grimmory…"), timeout = 1 })
                    self:performBackgroundCheck(function(ok, err, missing)
                        if ok then
                            UIManager:show(InfoMessage:new{
                                text = T(_("Found %1 new book(s)."), #missing),
                                timeout = 2,
                            })
                        else
                            UIManager:show(InfoMessage:new{
                                text = T(_("Check failed:\n%1"), err or _("unknown error")),
                                timeout = 4,
                            })
                        end
                    end)
                end,
            },
```

Replace with:

```lua
            {
                text = _("Check now"),
                callback = function()
                    self:performBackgroundCheck(nil, { show_progress = true })
                end,
            },
```

- [ ] **Step 6: Simplify `onGrimmorySyncCheckerCheck` to use the dialog**

Find (lines ~748-763):

```lua
function GrimmorySyncChecker:onGrimmorySyncCheckerCheck()
    UIManager:show(InfoMessage:new{ text = _("Checking Grimmory…"), timeout = 1 })
    self:performBackgroundCheck(function(ok, err, missing)
        if ok then
            UIManager:show(InfoMessage:new{
                text = T(_("Found %1 new book(s)."), #missing),
                timeout = 2,
            })
        else
            UIManager:show(InfoMessage:new{
                text = T(_("Check failed:\n%1"), err or _("unknown error")),
                timeout = 4,
            })
        end
    end)
end
```

Replace with:

```lua
function GrimmorySyncChecker:onGrimmorySyncCheckerCheck()
    self:performBackgroundCheck(nil, { show_progress = true })
end
```

- [ ] **Step 7: Static self-review**

Confirm: background callers `scheduleNextCheck` (line ~298) and `maybeCheckNow` (line ~308) still call `self:performBackgroundCheck()` with **no** args → `opts` defaults to `{}` → `show_progress` false → silent (no change needed there). The only callers passing `show_progress = true` are the two edited in Steps 5-6. `finishCheck`/`pollCheckSubprocess`/`performBackgroundCheck` signatures agree on argument order `(…, previous_ids, show_progress, on_done)`. No remaining reference to the old `Found %1 new book(s).` (without the total). `end` balance holds.

- [ ] **Step 8: Optional parse check**

If available: `luac -p grimmory_sync_checker.koplugin/main.lua` → clean parse.

- [ ] **Step 9: Manual verification (on device/emulator)**

1. **Check now** → a "Checking Grimmory…" dialog appears while the UI stays responsive; on completion it's replaced by **"Found N new book(s) (T total)."**
2. **Check now** again and **tap the dialog to dismiss it** mid-check → no result popup appears when it finishes, but the Home shelf still refreshes.
3. **Net-new vs total:** run a check and note the total; add a new book on the server; **Check now** again → net-new reflects only the newly-added book(s); total reflects the whole missing list.
4. **Background stays silent:** trigger a scheduled/resume/network check → no dialog, no popup, UI responsive.
5. **Failure:** unreachable server + **Check now** → dialog is replaced by "Check failed: …"; shelf/cache unchanged.

- [ ] **Step 10: Checkpoint (review only — do NOT commit)**

Reviewer confirms the dialog behavior, dismiss semantics, silent background path, and the net-new/total copy.

---

## Self-Review (against the spec)

**Spec coverage:**
- Non-blocking via subprocess → Task 3. ✓
- Silent background checks → Task 4 Step 7 (background callers unchanged, `show_progress` false). ✓
- Dismissable dialog for user-initiated checks → Task 4 (helpers + Steps 5-6). ✓
- Net-new + total in result → Task 3 (`net_new` computed) + Task 4 (message copy). ✓
- Synchronous fallback where `fork()` unavailable → Task 3/4 `not ok_fork or not pid` branch. ✓
- `computeMissing` sole side effect is the metadata cache; no `_check_in_progress`/cache/settings/shelf writes → Task 2. ✓
- Status pipe `OK`/`ERR:<msg>`; cache-file data channel → Task 3/4. ✓
- Timeout kills stuck child, always clears `_check_in_progress` → Task 3/4 `pollCheckSubprocess`. ✓
- Constants `POLL_INTERVAL_S`/`MAX_CHECK_S` → Task 1. ✓

**Placeholder scan:** No TBD/TODO; every code step shows complete code; no "add error handling" hand-waves. ✓

**Type/signature consistency:** `computeMissing() → (ok, err, missing)` used identically in child, fallback, and poll. Final `finishCheck(ok, err, missing, previous_ids, show_progress, on_done)` and `pollCheckSubprocess(pid, fd, started_at, previous_ids, show_progress, on_done)` and `performBackgroundCheck(on_done, opts)` agree across Task 4 Steps 2-6. `on_done` arity `(ok, err, missing, net_new)` is consistent. ✓

**Note on intermediate signatures:** Task 3 defines `finishCheck`/`pollCheckSubprocess` *without* `show_progress`; Task 4 replaces all three functions wholesale to add it. If tasks are executed in order this is consistent at every checkpoint. Do not execute Task 4's caller edits (Steps 5-6) before Task 4's function replacements (Steps 2-4), or the `show_progress` argument would be dropped.
