--[[
main.lua

Grimmory Sync Checker — periodically checks a Grimmory OPDS server for books
that aren't on this device yet, and shows them as a "New on Grimmory"
shelf on the Zen UI home screen.

Responsibilities of this file:
  * Settings (server URL, credentials, library path, check interval)
  * A small on-disk manifest of "already handled" OPDS ids, so a book
    doesn't reappear on the shelf right after you download or dismiss it
  * The periodic background check (OPDS fetch -> local diff -> cache)
  * The regular KOReader main-menu entry (manual refresh / configure /
    dismiss all / clear manifest)
  * Wiring the cached "missing books" list into shelf_widget.lua, which
    is what actually renders inside Zen UI

Everything network-related lives in opds.lua; all "is this book already
on the device" logic lives in library.lua. This file is glue + UI.
]]--

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox = require("ui/widget/confirmbox")
local InputDialog = require("ui/widget/inputdialog")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")
local logger = require("logger")
local _ = require("gettext")
local ffiutil = require("ffi/util")
local T = ffiutil.template

local Opds = require("opds")
local Library = require("library")
local ShelfWidget = require("shelf_widget")

local SETTINGS_FILE = DataStorage:getSettingsDir() .. "/grimmory_sync_checker.lua"
local CACHE_FILE = DataStorage:getSettingsDir() .. "/grimmory_sync_checker_cache.lua"
local METADATA_CACHE_FILE = DataStorage:getSettingsDir() .. "/grimmory_sync_checker_doc_metadata.lua"

local DEFAULT_INTERVAL_MIN = 60      -- how often to poll the server
local MIN_INTERVAL_MIN = 15          -- floor, so this can't be misconfigured into a hammer
local DEFAULT_ROOT_PATH = "/api/v1/opds" -- Grimmory's OPDS root, per its own docs

local POLL_INTERVAL_S = 2            -- how often the parent polls the async check subprocess
local MAX_CHECK_S = 300              -- give up on (and kill) a stuck check subprocess after this long

local function trimPath(s)
    s = (s or ""):gsub("^%s+", ""):gsub("%s+$", ""):gsub("/+$", "")
    if s ~= "" and s:sub(1, 1) ~= "/" then
        s = "/" .. s
    end
    return s
end

local GrimmorySyncChecker = WidgetContainer:extend{
    name = "grimmorysynchecker",
    is_doc_only = false,
}

-- ---------------------------------------------------------------------
-- Settings
-- ---------------------------------------------------------------------

function GrimmorySyncChecker:loadSettings()
    self.settings = LuaSettings:open(SETTINGS_FILE)
    self.server_url = self.settings:readSetting("server_url") or ""
    self.username = self.settings:readSetting("username") or ""
    self.password = self.settings:readSetting("password") or ""
    self.opds_root_path = self.settings:readSetting("opds_root_path") or DEFAULT_ROOT_PATH
    self.library_path = self.settings:readSetting("library_path") or ""
    self.check_interval_min = tonumber(self.settings:readSetting("check_interval_min")) or DEFAULT_INTERVAL_MIN
    self.manifest_ids = self.settings:readSetting("manifest_ids") or {}
    self.last_check_time = tonumber(self.settings:readSetting("last_check_time")) or 0
    self.use_embedded_metadata = self.settings:readSetting("use_embedded_metadata") or false
    -- "auto" tries to detect KOReader's list/grid setting; if that isn't
    -- tracking what you actually see (e.g. Zen UI manages its own,
    -- separate display preference), force it here instead of guessing.
    self.shelf_layout = self.settings:readSetting("shelf_layout") or "auto"
    -- A shelf widget should be a quick glance, not a mini library
    -- browser -- cap it regardless of how much space Zen UI offers,
    -- and point people at "Show all new books" for the rest.
    self.shelf_max_items = tonumber(self.settings:readSetting("shelf_max_items")) or 8
end

function GrimmorySyncChecker:saveSettings()
    self.settings:saveSetting("server_url", self.server_url)
    self.settings:saveSetting("username", self.username)
    self.settings:saveSetting("password", self.password)
    self.settings:saveSetting("opds_root_path", self.opds_root_path)
    self.settings:saveSetting("library_path", self.library_path)
    self.settings:saveSetting("check_interval_min", self.check_interval_min)
    self.settings:saveSetting("manifest_ids", self.manifest_ids)
    self.settings:saveSetting("last_check_time", self.last_check_time)
    self.settings:saveSetting("use_embedded_metadata", self.use_embedded_metadata)
    self.settings:saveSetting("shelf_layout", self.shelf_layout)
    self.settings:saveSetting("shelf_max_items", self.shelf_max_items)
    self.settings:flush()
end

function GrimmorySyncChecker:isConfigured()
    return self.server_url ~= "" and self.library_path ~= ""
end

-- ---------------------------------------------------------------------
-- Cache of the last computed "missing books" list (read by the widget)
-- ---------------------------------------------------------------------

function GrimmorySyncChecker:saveMissingCache(books, prunable_ids)
    local cache = LuaSettings:open(CACHE_FILE)
    cache:saveSetting("books", books)
    cache:saveSetting("prunable_ids", prunable_ids or {})
    cache:saveSetting("checked_at", os.time())
    cache:flush()
    self.missing_books_cache = books
end

function GrimmorySyncChecker:getCachedMissingBooks()
    if self.missing_books_cache then
        return self.missing_books_cache
    end
    local cache = LuaSettings:open(CACHE_FILE)
    local books = cache:readSetting("books") or {}
    self.missing_books_cache = books
    return books
end

--- Read (and CLEAR) the manifest ids that the last check found to have no
--- corresponding local file. Cleared on read so a prune is applied exactly
--- once even if finishCheck runs more than once for the same result. Used
--- to carry the prune list across the check-subprocess boundary: the child
--- writes it into CACHE_FILE, the parent picks it up here.
function GrimmorySyncChecker:takePendingPrunes()
    local cache = LuaSettings:open(CACHE_FILE)
    local ids = cache:readSetting("prunable_ids") or {}
    if #ids > 0 then
        cache:saveSetting("prunable_ids", {})
        cache:flush()
    end
    return ids
end

-- ---------------------------------------------------------------------
-- The actual check: fetch catalog, diff against local library, cache it
-- ---------------------------------------------------------------------

function GrimmorySyncChecker:ensureDir(path)
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs or type(path) ~= "string" or path == "" then return false end
    local current = ""
    for part in path:gmatch("[^/]+") do
        current = current .. "/" .. part
        if not lfs.attributes(current) then
            lfs.mkdir(current)
        end
    end
    return true
end

--- Load/save the small persisted cache of {path -> {mtime,size,title,author}}
--- used by the optional "match by embedded EPUB metadata" setting.
function GrimmorySyncChecker:loadMetadataCache()
    local store = LuaSettings:open(METADATA_CACHE_FILE)
    return store:readSetting("cache") or {}
end

function GrimmorySyncChecker:saveMetadataCache(cache)
    local store = LuaSettings:open(METADATA_CACHE_FILE)
    store:saveSetting("cache", cache)
    store:flush()
end

--- A no-timeout "Checking Grimmory…" InfoMessage shown for user-initiated
--- checks. It's tap-to-dismiss (KOReader default); dismissing sets a flag so
--- finishCheck knows not to pop a result over whatever the user moved on to
--- -- the check still finishes and refreshes the shelf in the background.
function GrimmorySyncChecker:showProgressDialog()
    self._progress_dismissed = false
    self._progress_dialog = InfoMessage:new{
        text = _("Checking Grimmory…"),
        dismiss_callback = function()
            self._progress_dismissed = true
            -- Drop the ref so a later closeProgressDialog() is a no-op rather
            -- than closing an already-closed widget.
            self._progress_dialog = nil
        end,
    }
    UIManager:show(self._progress_dialog)
end

function GrimmorySyncChecker:closeProgressDialog()
    if self._progress_dialog then
        UIManager:close(self._progress_dialog)
        self._progress_dialog = nil
    end
end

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

    -- Filename-only mode has no catch-up state, so our filesystem view is
    -- always "complete" for prune decisions. Embedded-metadata mode may
    -- still be indexing new files; we only trust "not present" once that
    -- walk has finished.
    local metadata_index_complete = true
    if self.use_embedded_metadata then
        metadata_index_complete = false
        local ok_meta, meta_fingerprints = pcall(function()
            local cache = self:loadMetadataCache()
            local meta_fp, updated_cache, remaining = Library.buildMetadataIndex(self.library_path, cache, 40)
            self:saveMetadataCache(updated_cache)
            if remaining > 0 then
                logger.info(string.format(
                    "[GrimmorySyncChecker] Embedded-metadata index: %d file(s) still to process, will continue next check",
                    remaining))
            else
                metadata_index_complete = true
            end
            return meta_fp
        end)
        if ok_meta and meta_fingerprints then
            for fp in pairs(meta_fingerprints) do
                fingerprints[fp] = true
            end
        else
            logger.warn("[GrimmorySyncChecker] Embedded-metadata matching failed, falling back to filename matching only")
            -- The index couldn't run at all -- filename scan is our only
            -- signal, same as filename-only mode, so treat it as complete.
            metadata_index_complete = true
        end
    end

    local ok_run, missing, prunable_ids = pcall(function()
        return Library.diff(catalog, fingerprints, filenames_list, self.manifest_ids, metadata_index_complete)
    end)
    if not ok_run then
        logger.warn("[GrimmorySyncChecker] Check failed while matching/prefetching:", tostring(missing))
        return false, _("Internal error while comparing your library. Check crash.log for [GrimmorySyncChecker].")
    end

    logger.info(string.format(
        "[GrimmorySyncChecker] Check complete: %d in catalog, %d missing locally, %d manifest prune(s) pending",
        #catalog, #missing, prunable_ids and #prunable_ids or 0))
    return true, nil, missing, prunable_ids or {}
end

--- Shared completion handling for a check, whether it ran in a subprocess
--- or via the synchronous fallback. Persists results, refreshes the shelf,
--- clears the in-progress flag, and reports (ok, err, missing, net_new).
--- net_new = how many of the currently-missing books were NOT in the shelf
--- before this run (their ids weren't in previous_ids); total is #missing.
function GrimmorySyncChecker:finishCheck(ok, err, missing, prunable_ids, previous_ids, show_progress, on_done)
    local net_new = 0
    if ok and missing then
        pcall(function() self:saveMissingCache(missing, prunable_ids) end)

        -- Apply any manifest prunes surfaced by the check. In the subprocess
        -- path the child persisted them via saveMissingCache and we recover
        -- them here through takePendingPrunes; in the synchronous fallback
        -- they came in as a direct argument. Either way manifest_ids is
        -- mutated exactly once, in the parent, so subprocess isolation holds.
        local prunes = prunable_ids
        if not prunes or #prunes == 0 then
            prunes = self:takePendingPrunes()
        end
        if prunes and #prunes > 0 then
            for _, id in ipairs(prunes) do
                self.manifest_ids[id] = nil
            end
            logger.info(string.format(
                "[GrimmorySyncChecker] Pruned %d id(s) from download manifest (files no longer present)",
                #prunes))
        end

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
        -- Capture the dismissed flag BEFORE closing: closeProgressDialog()
        -- closes the widget, whose onCloseWidget fires the same
        -- dismiss_callback -- so reading the flag after closing would always
        -- look "dismissed". A true value here therefore means the *user*
        -- tapped the dialog away earlier, in which case we complete silently
        -- (the shelf was still refreshed above; we don't interrupt them).
        local user_dismissed = self._progress_dismissed
        self:closeProgressDialog()
        if not user_dismissed then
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

--- Poll a running check subprocess. When it finishes, read its OK/ERR
--- status from the pipe, reload the fresh list the child wrote to disk, and
--- hand off to finishCheck. A stuck child is killed after MAX_CHECK_S so the
--- scheduler's _check_in_progress guard can never deadlock.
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
            -- The child wrote the fresh list to CACHE_FILE; drop the memoized
            -- copy and reload it from disk.
            self.missing_books_cache = nil
            missing = self:getCachedMissingBooks()
        else
            err = status:match("^ERR:(.*)$")
            if not err or err == "" then err = _("The check did not complete.") end
        end

        -- prunable_ids arrives via CACHE_FILE (takePendingPrunes inside
        -- finishCheck); nothing to pass through directly.
        self:finishCheck(ok, err, missing, nil, previous_ids, show_progress, on_done)
        return
    end

    if os.time() - started_at >= MAX_CHECK_S then
        logger.warn("[GrimmorySyncChecker] Check subprocess timed out; terminating")
        pcall(ffiutil.terminateSubProcess, pid)
        pcall(ffiutil.isSubProcessDone, pid, true) -- reap so it isn't left a zombie
        if fd then pcall(ffiutil.readAllFromFD, fd) end -- drain + close the pipe
        self:finishCheck(false, _("The check timed out."), nil, nil, previous_ids, show_progress, on_done)
        return
    end

    UIManager:scheduleIn(POLL_INTERVAL_S, function()
        self:pollCheckSubprocess(pid, fd, started_at, previous_ids, show_progress, on_done)
    end)
end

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

    -- Snapshot the currently-cached missing ids BEFORE the check overwrites
    -- the cache, so finishCheck can report how many are net-new this run.
    local previous_ids = {}
    for _i, b in ipairs(self:getCachedMissingBooks()) do
        previous_ids[b.id] = true
    end

    self._check_in_progress = true
    logger.info("[GrimmorySyncChecker] Starting check against", self.server_url)

    if show_progress then
        self:showProgressDialog()
    end

    -- Run the heavy work in a forked subprocess so the UI stays responsive.
    -- The child writes the fresh missing list to CACHE_FILE and reports
    -- OK / ERR:<msg> back over the pipe.
    local ok_fork, pid, parent_read_fd = pcall(function()
        return ffiutil.runInSubProcess(function(_pid, child_write_fd)
            local ok, err, missing, prunable_ids = self:computeMissing()
            if ok then
                self:saveMissingCache(missing, prunable_ids)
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
        local ok, err, missing, prunable_ids = self:computeMissing()
        self:finishCheck(ok, err, missing, prunable_ids, previous_ids, show_progress, on_done)
        return
    end

    self:pollCheckSubprocess(pid, parent_read_fd, os.time(), previous_ids, show_progress, on_done)
end

-- ---------------------------------------------------------------------
-- Downloading a single book from the shelf
-- ---------------------------------------------------------------------

function GrimmorySyncChecker:downloadBook(book, on_done)
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs then
        local attr = lfs.attributes(self.library_path)
        if not attr then
            lfs.mkdir(self.library_path)
        end
    end

    local dest = self.library_path .. "/" .. Library.suggestedFilename(book)
    local ok, err = Opds.downloadToFile(book.download_url, self.username, self.password, dest)

    if ok then
        self.manifest_ids[book.id] = os.time()
        self:saveSettings()
        -- Drop it from the in-memory/cached shelf immediately so the UI
        -- doesn't wait for the next scheduled check to catch up.
        local remaining = {}
        for _i, b in ipairs(self:getCachedMissingBooks()) do
            if b.id ~= book.id then remaining[#remaining + 1] = b end
        end
        self:saveMissingCache(remaining)
    end

    if on_done then on_done(ok, err) end
end

function GrimmorySyncChecker:refreshShelfIfVisible()
    ShelfWidget.requestRepaint()
end

-- ---------------------------------------------------------------------
-- Scheduler: periodic check + check-on-reconnect
-- ---------------------------------------------------------------------

function GrimmorySyncChecker:scheduleNextCheck()
    if self._check_scheduled then return end
    local interval_s = math.max(self.check_interval_min or DEFAULT_INTERVAL_MIN, MIN_INTERVAL_MIN) * 60
    self._check_scheduled = true
    UIManager:scheduleIn(interval_s, function()
        self._check_scheduled = false
        self:performBackgroundCheck()
        self:scheduleNextCheck()
    end)
end

function GrimmorySyncChecker:maybeCheckNow()
    -- Called on resume / network-reconnect. Avoid hammering the server:
    -- only run early if we're overdue relative to the configured interval.
    local interval_s = math.max(self.check_interval_min or DEFAULT_INTERVAL_MIN, MIN_INTERVAL_MIN) * 60
    if os.time() - (self.last_check_time or 0) >= interval_s then
        self:performBackgroundCheck()
    end
end

function GrimmorySyncChecker:onResume()
    self:maybeCheckNow()
end

function GrimmorySyncChecker:onNetworkConnected()
    self:maybeCheckNow()
end

-- Zen UI broadcasts this once it has finished initializing, in case a
-- plugin (like this one) loaded before it did.
function GrimmorySyncChecker:onZenUIReady()
    ShelfWidget.register(self)
end

-- ---------------------------------------------------------------------
-- KOReader main menu (manual controls, live alongside the Zen UI shelf)
-- ---------------------------------------------------------------------

function GrimmorySyncChecker:addToMainMenu(menu_items)
    menu_items.grimmory_sync_checker = {
        text = _("Grimmory Sync Checker"),
        sorting_hint = "search",
        sub_item_table = {
            {
                text = _("Check now"),
                callback = function()
                    self:performBackgroundCheck(nil, { show_progress = true })
                end,
            },
            {
                text = _("Configure server"),
                callback = function() self:showServerUrlDialog() end,
            },
            {
                text = _("OPDS catalog path"),
                callback = function() self:showOpdsPathDialog() end,
            },
            {
                text = _("Configure library folder"),
                callback = function() self:showLibraryPathDialog() end,
            },
            {
                text = _("Check interval"),
                sub_item_table_func = function() return self:getIntervalMenu() end,
            },
            {
                text = _("Show all new books"),
                callback = function() self:showFullShelfMenu() end,
            },
            {
                text = _("Library scan diagnostics"),
                callback = function() self:showLibraryScanDiagnostics() end,
            },
            {
                text = _("Match using embedded EPUB metadata"),
                checked_func = function() return self.use_embedded_metadata end,
                keep_menu_open = true,
                callback = function()
                    self.use_embedded_metadata = not self.use_embedded_metadata
                    self:saveSettings()
                    UIManager:show(InfoMessage:new{
                        text = self.use_embedded_metadata
                            and _("Enabled. This reads each local book's actual title/author once (cached afterward), which is more reliable than filenames but slower on the first pass over a large library.")
                            or _("Disabled. Matching will use filenames only."),
                        timeout = 5,
                    })
                end,
            },
            {
                text = _("Shelf layout"),
                sub_item_table_func = function() return self:getShelfLayoutMenu() end,
            },
            {
                text = _("Books shown on the Home shelf"),
                sub_item_table_func = function() return self:getShelfMaxItemsMenu() end,
            },
            {
                text = _("Forget download history"),
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = _("This makes previously-downloaded books eligible to reappear on the shelf if a matching file isn't found locally. Continue?"),
                        ok_text = _("Forget"),
                        ok_callback = function()
                            self.manifest_ids = {}
                            self:saveSettings()
                            UIManager:show(InfoMessage:new{ text = _("Download history cleared."), timeout = 2 })
                        end,
                    })
                end,
            },
        },
    }
end

function GrimmorySyncChecker:getShelfLayoutMenu()
    local options = {
        { id = "auto", label = _("Auto (follow KOReader's list/grid setting)") },
        { id = "list", label = _("Always list") },
        { id = "grid", label = _("Always grid") },
    }
    local items = {}
    for _i, opt in ipairs(options) do
        table.insert(items, {
            text = opt.label,
            checked_func = function() return (self.shelf_layout or "auto") == opt.id end,
            callback = function()
                self.shelf_layout = opt.id
                self:saveSettings()
                ShelfWidget.requestRepaint()
            end,
        })
    end
    return items
end

function GrimmorySyncChecker:getShelfMaxItemsMenu()
    local options = { 4, 8, 12, 16 }
    local items = {}
    for _i, count in ipairs(options) do
        table.insert(items, {
            text = T(_("%1 books"), count),
            checked_func = function() return (self.shelf_max_items or 8) == count end,
            callback = function()
                self.shelf_max_items = count
                self:saveSettings()
                ShelfWidget.requestRepaint()
            end,
        })
    end
    return items
end

function GrimmorySyncChecker:getIntervalMenu()
    local options = { 15, 30, 60, 120, 240, 480 }
    local items = {}
    for _i, minutes in ipairs(options) do
        table.insert(items, {
            text = minutes < 60
                and T(_("Every %1 minutes"), minutes)
                or T(_("Every %1 hour(s)"), minutes / 60),
            checked_func = function() return self.check_interval_min == minutes end,
            callback = function()
                self.check_interval_min = minutes
                self:saveSettings()
            end,
        })
    end
    return items
end

function GrimmorySyncChecker:showLibraryScanDiagnostics()
    local fingerprints, filenames_set, filenames_list = Library.scanFolder(self.library_path)
    local count = 0
    for _ in pairs(filenames_set) do count = count + 1 end

    local sample = {}
    for i, name in ipairs(filenames_list) do
        if i > 12 then break end
        sample[#sample + 1] = name
    end

    local body = T(
        _("Folder scanned:\n%1\n\nBook files found: %2\n\nFirst few (normalized for matching):\n%3\n\nIf your folder doesn't show the file you expect, double-check \"Configure library folder\" against wherever your OPDS browser actually saves downloads."),
        self.library_path,
        count,
        #sample > 0 and table.concat(sample, "\n") or _("(none)")
    )

    local dialog
    dialog = InputDialog:new{
        title = _("Library scan diagnostics"),
        description = body,
        input = "",
        input_hint = _("Type a title to test it against this scan…"),
        buttons = {{
            { text = _("Close"), callback = function() UIManager:close(dialog) end },
            { text = _("Test title"), callback = function()
                local query = dialog:getInputText()
                local norm_query = Library.normalize(query)
                local hit = fingerprints["|" .. norm_query]
                if not hit and #norm_query >= 4 then
                    for _i, name in ipairs(filenames_list) do
                        if name:find(norm_query, 1, true) then
                            hit = true
                            break
                        end
                    end
                end
                UIManager:show(InfoMessage:new{
                    text = hit and _("Would be treated as already present.")
                              or _("Would be treated as new/missing."),
                    timeout = 3,
                })
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function GrimmorySyncChecker:showFullShelfMenu()
    ShelfWidget.showFullPage(self)
end

--- Show genre/description (already parsed from the OPDS feed) before
--- committing to a download, instead of downloading on first tap.
function GrimmorySyncChecker:showBookDetails(book)
    local TextViewer = require("ui/widget/textviewer")

    local meta_lines = {}
    if book.series then
        meta_lines[#meta_lines + 1] = book.series_index
            and T(_("Series: %1 #%2"), book.series, book.series_index)
            or T(_("Series: %1"), book.series)
    end
    if book.author and book.author ~= "" then
        meta_lines[#meta_lines + 1] = T(_("By %1"), book.author)
    end
    if book.genres and #book.genres > 0 then
        meta_lines[#meta_lines + 1] = table.concat(book.genres, ", ")
    end

    local body_parts = {}
    if #meta_lines > 0 then
        body_parts[#body_parts + 1] = table.concat(meta_lines, "\n")
    end
    if book.summary and book.summary ~= "" then
        -- Still a sanity cap (some feeds have very long summaries), but
        -- generous enough that this is a safety net, not a display
        -- limit -- TextViewer scrolls, so most descriptions show in full.
        local summary = book.summary
        if #summary > 4000 then summary = summary:sub(1, 3999) .. "…" end
        body_parts[#body_parts + 1] = summary
    end
    local body = table.concat(body_parts, "\n\n")

    local function startDownload(viewer)
        UIManager:close(viewer)
        UIManager:show(InfoMessage:new{ text = _("Downloading…"), timeout = 1 })
        self:downloadBook(book, function(ok, err)
            UIManager:show(InfoMessage:new{
                text = ok and T(_("Downloaded \"%1\"."), book.title)
                          or T(_("Failed: %1"), err or _("unknown error")),
                timeout = 3,
            })
        end)
    end

    local viewer
    viewer = TextViewer:new{
        title = book.title,
        text = body,
        buttons_table = {
            {
                {
                    text = _("Close"),
                    callback = function() UIManager:close(viewer) end,
                },
                {
                    text = _("Download"),
                    callback = function() startDownload(viewer) end,
                },
            },
        },
    }
    UIManager:show(viewer)
end

-- ---------------------------------------------------------------------
-- Setup dialogs
-- ---------------------------------------------------------------------

function GrimmorySyncChecker:showServerUrlDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("Grimmory server URL"),
        description = _("Either the bare server address (http://host:port) or the full OPDS catalog URL — if you paste a full URL, the catalog path will be split out automatically."),
        input = self.server_url,
        input_hint = "http://192.168.1.100:6060",
        buttons = {{
            { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
            { text = _("Next"), callback = function()
                local raw = dialog:getInputText()
                local origin, path = raw:match("^(https?://[^/]+)(/.+)$")
                if origin and path then
                    self.server_url = origin
                    self.opds_root_path = path
                else
                    self.server_url = raw:gsub("/+$", "")
                end
                UIManager:close(dialog)
                self:showUsernameDialog()
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function GrimmorySyncChecker:showUsernameDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("OPDS username (optional)"),
        input = self.username,
        buttons = {{
            { text = _("Back"), callback = function() UIManager:close(dialog); self:showServerUrlDialog() end },
            { text = _("Next"), callback = function()
                self.username = dialog:getInputText()
                UIManager:close(dialog)
                self:showPasswordDialog()
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function GrimmorySyncChecker:showPasswordDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("OPDS password (optional)"),
        input = self.password,
        text_type = "password",
        buttons = {{
            { text = _("Back"), callback = function() UIManager:close(dialog); self:showUsernameDialog() end },
            { text = _("Save"), callback = function()
                self.password = dialog:getInputText()
                self:saveSettings()
                UIManager:close(dialog)
                UIManager:show(InfoMessage:new{ text = _("Saved. Set your library folder next."), timeout = 2 })
                if self.library_path == "" then self:showLibraryPathDialog() end
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function GrimmorySyncChecker:showLibraryPathDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("Local library folder"),
        input = self.library_path,
        input_hint = "/mnt/onboard/Books",
        buttons = {{
            { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
            { text = _("Save"), callback = function()
                self.library_path = dialog:getInputText()
                self:saveSettings()
                UIManager:close(dialog)
                UIManager:show(InfoMessage:new{ text = _("Saved."), timeout = 2 })
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function GrimmorySyncChecker:showOpdsPathDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("OPDS catalog path"),
        description = _("The path portion of your server's OPDS URL. Grimmory's default is /api/v1/opds — check Settings → OPDS in Grimmory if you're not sure, or look at the URL your other reading app uses."),
        input = self.opds_root_path,
        input_hint = DEFAULT_ROOT_PATH,
        buttons = {{
            { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
            { text = _("Reset to default"), callback = function()
                self.opds_root_path = DEFAULT_ROOT_PATH
                self:saveSettings()
                UIManager:close(dialog)
                UIManager:show(InfoMessage:new{ text = T(_("Reset to %1"), DEFAULT_ROOT_PATH), timeout = 2 })
            end },
            { text = _("Save"), callback = function()
                local value = trimPath(dialog:getInputText())
                self.opds_root_path = value ~= "" and value or DEFAULT_ROOT_PATH
                self:saveSettings()
                UIManager:close(dialog)
                UIManager:show(InfoMessage:new{ text = _("Saved."), timeout = 2 })
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- ---------------------------------------------------------------------
-- Lifecycle
-- ---------------------------------------------------------------------

-- ---------------------------------------------------------------------
-- Dispatcher actions: lets "Show new Grimmory books" / "Check Grimmory now"
-- be bound to a gesture, a quick-settings button, or -- per Zen UI's
-- own credited lineage from qewer33/koreader-patches -- a custom
-- bottom-nav tab. This is the standard, documented KOReader mechanism
-- for exposing a plugin action; Dispatcher broadcasts the named event
-- to every widget, and whichever one defines a matching onEventName
-- method handles it (see onGrimmorySyncCheckerOpen / onGrimmorySyncCheckerCheck
-- below).
-- ---------------------------------------------------------------------

function GrimmorySyncChecker:onDispatcherRegisterActions()
    local Dispatcher = require("dispatcher")
    Dispatcher:registerAction("grimmoryshelf_open", {
        category = "none",
        event = "GrimmorySyncCheckerOpen",
        title = _("Show new Grimmory books"),
        general = true,
        filemanager = true,
    })
    Dispatcher:registerAction("grimmoryshelf_check", {
        category = "none",
        event = "GrimmorySyncCheckerCheck",
        title = _("Check Grimmory now"),
        general = true,
        filemanager = true,
    })
end

function GrimmorySyncChecker:onGrimmorySyncCheckerOpen()
    self:showFullShelfMenu()
end

function GrimmorySyncChecker:onGrimmorySyncCheckerCheck()
    self:performBackgroundCheck(nil, { show_progress = true })
end

function GrimmorySyncChecker:init()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end

    local ok_dispatch, err_dispatch = pcall(function() self:onDispatcherRegisterActions() end)
    if not ok_dispatch then
        logger.warn("[GrimmorySyncChecker] Could not register Dispatcher actions:", tostring(err_dispatch))
    end

    self:loadSettings()

    -- Zen UI may load before or after us depending on plugin ordering.
    -- Try registering immediately; if the hook isn't there yet, we'll
    -- pick it up via the ZenUIReady event handler above.
    ShelfWidget.register(self)

    self:scheduleNextCheck()

    -- Kick an initial check shortly after startup rather than immediately,
    -- so we don't compete with KOReader's own startup work.
    if self:isConfigured() then
        UIManager:scheduleIn(10, function() self:maybeCheckNow() end)
    end
end

return GrimmorySyncChecker
