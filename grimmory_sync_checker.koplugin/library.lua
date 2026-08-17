--[[
library.lua

Figures out which OPDS catalog entries are NOT already present on the
device, so the shelf only ever shows genuinely new/missing books.

Two signals are combined:

 1. A persisted manifest of items this plugin has already downloaded
    (keyed by the OPDS entry id), so we never re-offer something we
    fetched ourselves even if it was later moved or renamed.

 2. A live recursive scan of the configured library folder(s), matched
    against catalog entries by a normalized "author - title" fingerprint.
    This catches books that were already on the device before this
    plugin was ever installed (synced some other way, side-loaded, etc).
]]--

local logger = require("logger")

local Library = {}

local BOOK_EXTS = {
    epub = true, pdf = true, mobi = true, azw3 = true, azw = true,
    cbz = true, cbr = true, fb2 = true, djvu = true,
}

--- Lowercase, strip diacritics (roughly), collapse punctuation/whitespace.
-- Good enough for fuzzy title/author matching; not meant to be perfect.
-- Lua patterns match single bytes, not whole UTF-8 sequences, so a
-- character class like "[áéí...]" does NOT reliably match accented
-- letters -- it ends up testing individual bytes of the (multi-byte)
-- UTF-8 encoding instead. Sequential plain substitutions, one accented
-- character at a time, work correctly because each is matched and
-- replaced as its full byte sequence.
local ACCENT_FOLDS = {
    { "á", "a" }, { "à", "a" }, { "â", "a" }, { "ä", "a" }, { "ã", "a" },
    { "é", "e" }, { "è", "e" }, { "ê", "e" }, { "ë", "e" },
    { "í", "i" }, { "ì", "i" }, { "î", "i" }, { "ï", "i" },
    { "ó", "o" }, { "ò", "o" }, { "ô", "o" }, { "ö", "o" }, { "õ", "o" },
    { "ú", "u" }, { "ù", "u" }, { "û", "u" }, { "ü", "u" },
    { "ñ", "n" }, { "ç", "c" },
}

function Library.normalize(s)
    if type(s) ~= "string" then return "" end
    s = s:lower()
    for _, pair in ipairs(ACCENT_FOLDS) do
        s = s:gsub(pair[1], pair[2])
    end
    s = s:gsub("[^%w%s]", " ")
    s = s:gsub("%s+", " ")
    -- Parentheses truncate to one value -- string.gsub returns a
    -- (string, count) pair, and without this a caller using
    -- normalize(...) as a final function argument would silently leak
    -- that count as an extra argument (this is exactly what crashed
    -- opds.lua's series_index parsing -- see the note in trim() there).
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function Library.fingerprint(author, title)
    return Library.normalize(author) .. "|" .. Library.normalize(title)
end

--- Recursively scan a folder for e-book files. Returns:
--   fingerprints      -- set of "author|title" / "|title" fingerprints
--   filenames_set     -- set of normalized basenames (for quick lookup)
--   filenames_list    -- the same names as an ordered array (for
--                        substring fallback matching and for the
--                        "library scan diagnostics" menu item)
function Library.scanFolder(root_path)
    local fingerprints = {}
    local filenames_set = {}
    local filenames_list = {}

    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then
        logger.warn("[GrimmorySyncChecker] Cannot load lfs, skipping local scan")
        return fingerprints, filenames_set, filenames_list
    end

    local function walk(path)
        local ok_iter, iter, dir_obj = pcall(lfs.dir, path)
        if not ok_iter then return end
        for entry in iter, dir_obj do
            if entry ~= "." and entry ~= ".." and not entry:match("^%.") then
                local full = path .. "/" .. entry
                local ok_attr, attr = pcall(lfs.attributes, full)
                if ok_attr and attr then
                    if attr.mode == "directory" then
                        walk(full)
                    elseif attr.mode == "file" then
                        local ext = entry:match("%.([%a%d]+)$")
                        if ext and BOOK_EXTS[ext:lower()] then
                            local base = entry:gsub("%.[%a%d]+$", "")
                            local norm_base = Library.normalize(base)
                            if not filenames_set[norm_base] then
                                filenames_set[norm_base] = true
                                filenames_list[#filenames_list + 1] = norm_base
                            end
                            local author, title = base:match("^(.-)%s*-%s*(.+)$")
                            if author and title then
                                fingerprints[Library.fingerprint(author, title)] = true
                            end
                            -- Also index by title alone, since a lot of local
                            -- libraries just use "Title.epub".
                            fingerprints["|" .. norm_base] = true
                        end
                    end
                end
            end
        end
    end

    local ok_attr, attr = pcall(lfs.attributes, root_path)
    if ok_attr and attr and attr.mode == "directory" then
        walk(root_path)
    else
        logger.warn("[GrimmorySyncChecker] Configured library path does not exist:", root_path)
    end

    return fingerprints, filenames_set, filenames_list
end

--- Books can be entered in a catalog as "Title: Subtitle". Local files are
--- very often saved with just the main title. Split that off so we can
--- fingerprint both forms.
local function mainTitle(title)
    return title:match("^(.-)%s*:%s+.+$") or title
end

--- Given the full catalog and the local scan results + download manifest,
--- return the books that are missing on the device.
--- @param local_filenames_list  the ordered array from scanFolder, used
---        for a slower substring-containment fallback when the fast
---        fingerprint lookups don't find an exact match. This catches
---        things like local files saved as "Title (Author).epub",
---        "01 - Title.epub", or with a truncated/expanded subtitle.
--- @param metadata_index_complete  tells us we can trust "file not found"
---        to really mean the file is gone: either the embedded-metadata
---        setting is off (the filename scan is our only signal, no
---        catch-up state), or the metadata index finished its walk this
---        run. Without that guarantee, a manifest-tagged file that was
---        RENAMED (not deleted) may not be fingerprinted yet; we keep
---        trusting the manifest for this cycle to avoid a false-prune
---        that would redownload the same book on the next check.
---
--- Returns (missing, prunable_ids) where prunable_ids is a list of
--- manifest ids whose file is gone. The caller (running in the parent
--- process) is responsible for applying the prune to persisted
--- manifest_ids -- Library.diff is pure so it can also run inside the
--- forked check subprocess whose in-memory mutations are discarded.
function Library.diff(catalog_books, local_fingerprints, local_filenames_list, manifest_ids, metadata_index_complete)
    local missing = {}
    local prunable_ids = {}
    for _, book in ipairs(catalog_books) do
        local in_manifest = manifest_ids[book.id] ~= nil

        local norm_title = Library.normalize(book.title)
        local norm_main_title = Library.normalize(mainTitle(book.title))
        local fp = Library.fingerprint(book.author, book.title)

        local present_locally = local_fingerprints[fp]
            or local_fingerprints["|" .. norm_title]
            or local_fingerprints["|" .. norm_main_title]

        if not present_locally and norm_main_title ~= "" and local_filenames_list then
            -- Slower fallback: does the normalized title appear inside
            -- any local filename, or vice versa? Guard against very
            -- short titles matching almost anything.
            if #norm_main_title >= 4 then
                for _, local_name in ipairs(local_filenames_list) do
                    if local_name:find(norm_main_title, 1, true)
                        or (#local_name >= 4 and norm_main_title:find(local_name, 1, true)) then
                        present_locally = true
                        break
                    end
                end
            end
        end

        if present_locally then
            -- Nothing to do: covered by the manifest, the filesystem, or both.
        elseif in_manifest then
            -- Manifest thinks we downloaded this, but we can't find it locally.
            -- Only treat that as "user deleted it" when our filesystem view
            -- is complete; otherwise hold off pruning until a later cycle.
            if metadata_index_complete then
                prunable_ids[#prunable_ids + 1] = book.id
                missing[#missing + 1] = book
            end
        else
            missing[#missing + 1] = book
        end
    end
    return missing, prunable_ids
end

--- Best-effort: pull real title/author out of a local document's own
--- embedded metadata (EPUB dc:title/dc:creator, etc.) using KOReader's
--- own document-properties API, rather than trusting the filename.
-- This is more expensive than a filename check (it has to open the
-- document briefly), so callers should cache the result -- see
-- Library.buildMetadataIndex below, which only ever does this once per
-- file (keyed on path + mtime + size) and persists the result.
-- Returns { title = ..., author = ... } or nil if extraction failed for
-- any reason. Never throws -- everything is pcall-guarded, since the
-- exact DocumentRegistry API can vary across KOReader versions.
function Library.extractDocProps(path)
    local ok_registry, DocumentRegistry = pcall(require, "document/documentregistry")
    if not ok_registry then return nil end

    local ok_open, document = pcall(function() return DocumentRegistry:openDocument(path) end)
    if not ok_open or not document then return nil end

    local props
    local ok_props, result = pcall(function() return document:getProps() end)
    if ok_props and type(result) == "table" then
        props = {
            title = result.title,
            author = result.authors or result.author,
        }
    end

    pcall(function() document:close() end)

    if not props or not props.title or props.title == "" then
        return nil
    end
    return props
end

--- Build (or extend) a metadata-based fingerprint index for a folder.
-- @param root_path   folder to scan
-- @param cache        a persisted table this function reads from and
--                      writes to: { [path] = { mtime, size, title, author } }
--                      so a file's metadata is only ever extracted once.
-- @param budget       maximum number of NEW extractions to perform in
--                      this call, so a huge library doesn't stall the
--                      background check for minutes on first run --
--                      it just catches up gradually over several checks.
-- @return fingerprints set (same shape as scanFolder's), cache (mutated),
--         remaining (how many un-cached files are still left to do)
function Library.buildMetadataIndex(root_path, cache, budget)
    cache = cache or {}
    budget = budget or 40
    local fingerprints = {}
    local remaining = 0
    local spent = 0

    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then return fingerprints, cache, 0 end

    local function walk(path)
        local ok_iter, iter, dir_obj = pcall(lfs.dir, path)
        if not ok_iter then return end
        for entry in iter, dir_obj do
            if entry ~= "." and entry ~= ".." and not entry:match("^%.") then
                local full = path .. "/" .. entry
                local ok_attr, attr = pcall(lfs.attributes, full)
                if ok_attr and attr then
                    if attr.mode == "directory" then
                        walk(full)
                    elseif attr.mode == "file" then
                        local ext = entry:match("%.([%a%d]+)$")
                        if ext and BOOK_EXTS[ext:lower()] then
                            local cached = cache[full]
                            local unchanged = cached
                                and cached.mtime == attr.modification
                                and cached.size == attr.size
                            if unchanged then
                                if cached.title then
                                    fingerprints[Library.fingerprint(cached.author or "", cached.title)] = true
                                    fingerprints["|" .. Library.normalize(cached.title)] = true
                                end
                            elseif spent < budget then
                                spent = spent + 1
                                local props = Library.extractDocProps(full)
                                cache[full] = {
                                    mtime = attr.modification,
                                    size = attr.size,
                                    title = props and props.title or false,
                                    author = props and props.author or nil,
                                }
                                if props then
                                    fingerprints[Library.fingerprint(props.author or "", props.title)] = true
                                    fingerprints["|" .. Library.normalize(props.title)] = true
                                end
                            else
                                remaining = remaining + 1
                            end
                        end
                    end
                end
            end
        end
    end

    local ok_attr, attr = pcall(lfs.attributes, root_path)
    if ok_attr and attr and attr.mode == "directory" then
        walk(root_path)
    end

    return fingerprints, cache, remaining
end

--- Suggested filename for a downloaded book.
function Library.suggestedFilename(book)
    local author = (book.author ~= "" and book.author) or "Unknown"
    local safe_author = author:gsub('[\\/:*?"<>|]', "_")
    local safe_title = book.title:gsub('[\\/:*?"<>|]', "_")
    return string.format("%s - %s.%s", safe_author, safe_title, book.ext or "epub")
end

return Library
