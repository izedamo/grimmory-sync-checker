--[[
opds.lua

Minimal OPDS 1.2 (Atom) client used by Grimmory Sync Checker.

This intentionally does NOT try to be a general-purpose OPDS/Atom parser.
It covers what Grimmory (and most OPDS servers, including Calibre-Web,
Komga, and BookOrbit/BookLore-derived servers) actually emit:

  * A root catalog document with one or more <entry> "navigation" links,
    one of which points at the full book list (commonly titled
    "All books" / "Catalog" / "Publications").
  * A paginated "acquisition feed" of <entry> elements, each with:
      <title>...</title>
      <author><name>...</name></author>
      <id>...</id>
      <updated>...</updated>
      <link rel="http://opds-spec.org/acquisition..." type="..." href="...">
  * <link rel="next" href="..."> for pagination.

Network + auth follow the same pattern KOReader's own opds.koplugin and
similar community plugins use: LuaSocket/LuaSec + Basic Auth via mime.b64.
]]--

local logger = require("logger")
local _ = require("gettext")

local Opds = {}

-- Acquisition link "rel" values, in the order we prefer them.
local PREFERRED_TYPES = {
    "application/epub+zip",
    "application/x-mobipocket-ebook",
    "application/vnd.amazon.ebook",
    "application/pdf",
    "application/vnd.comicbook+zip",
}

local function trim(s)
    if type(s) ~= "string" then return "" end
    -- Parentheses are load-bearing here: string.gsub returns TWO values
    -- (the result string AND a substitution count). Without wrapping,
    -- that count silently leaks out as a second return value from trim()
    -- whenever trim(...) is the last argument in an enclosing call --
    -- e.g. tonumber(trim(x)) actually became tonumber(string, count),
    -- and when count was 0 that's an invalid base, which is exactly
    -- what crashed the "series_index" parsing below.
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- KOReader's own util module already solves exactly this problem --
-- filemanagerbookinfo.lua (the built-in "Book information" dialog)
-- uses util.htmlToPlainTextIfHtml() for the equivalent EPUB
-- dc:description case. Reusing it instead of a hand-rolled decoder
-- means: no custom entity table to maintain, no custom UTF-8 encoder,
-- and no manual multi-pass decode loop -- it's tested, maintained
-- code from the KOReader project itself, not a guess at the entity
-- set a given OPDS server might use.
local util = require("util")

function Opds.joinUrl(base, href)
    if type(href) == "string" and href:match("^https?://") then
        return href
    end
    base = trim(base or ""):gsub("/+$", "")
    href = tostring(href or "")
    if href:sub(1, 1) ~= "/" then
        href = "/" .. href
    end
    -- Absolute-path href on the same origin. Grimmory always returns
    -- absolute-path hrefs from its own instance, so this covers it.
    local scheme, host = base:match("^(https?://[^/]+)")
    if scheme then
        return scheme .. href
    end
    return base .. href
end

--- Perform an authenticated HTTP GET.
-- @return body, err, status_code
function Opds.httpGet(url, username, password)
    local ok_http, http = pcall(require, "socket.http")
    local ok_https, https = pcall(require, "ssl.https")
    local ok_ltn12, ltn12 = pcall(require, "ltn12")
    if not ok_http or not ok_ltn12 then
        return nil, _("HTTP libraries unavailable on this device")
    end

    local headers = { ["accept"] = "application/atom+xml, application/xml, text/xml, */*" }
    if username and username ~= "" then
        local ok_mime, mime = pcall(require, "mime")
        if ok_mime then
            headers["authorization"] = "Basic " .. mime.b64((username or "") .. ":" .. (password or ""))
        end
    end

    local chunks = {}
    local request = {
        url = url,
        method = "GET",
        headers = headers,
        sink = ltn12.sink.table(chunks),
    }

    local requester = url:match("^https://") and (ok_https and https.request or http.request) or http.request
    local ok, status_code = requester(request)

    if not ok then
        return nil, string.format(_("Connection failed: %s"), tostring(status_code)), status_code
    end
    local status_num = tonumber(status_code)
    if status_num and (status_num < 200 or status_num >= 300) then
        return nil, string.format(_("Server returned HTTP %s"), tostring(status_code)), status_code
    end
    return table.concat(chunks), nil, status_code
end

--- Download an acquisition link straight to a file on disk.
-- @return true, nil  or  false, err
function Opds.downloadToFile(url, username, password, dest_path)
    local ok_http, http = pcall(require, "socket.http")
    local ok_https, https = pcall(require, "ssl.https")
    local ok_ltn12, ltn12 = pcall(require, "ltn12")
    if not ok_http or not ok_ltn12 then
        return false, _("HTTP libraries unavailable on this device")
    end

    local headers = {}
    if username and username ~= "" then
        local ok_mime, mime = pcall(require, "mime")
        if ok_mime then
            headers["authorization"] = "Basic " .. mime.b64((username or "") .. ":" .. (password or ""))
        end
    end

    local tmp_path = dest_path .. ".part"
    local file = io.open(tmp_path, "wb")
    if not file then
        return false, string.format(_("Cannot open file for writing: %s"), tmp_path)
    end

    local request = {
        url = url,
        method = "GET",
        headers = headers,
        sink = ltn12.sink.file(file),
    }
    local requester = url:match("^https://") and (ok_https and https.request or http.request) or http.request
    local ok, status_code = requester(request)

    if not ok then
        os.remove(tmp_path)
        return false, string.format(_("Download failed: %s"), tostring(status_code))
    end
    local status_num = tonumber(status_code)
    if status_num and (status_num < 200 or status_num >= 300) then
        os.remove(tmp_path)
        return false, string.format(_("Server returned HTTP %s"), tostring(status_code))
    end

    -- Sanity check: refuse an empty download.
    local check = io.open(tmp_path, "rb")
    local size = check and check:seek("end") or 0
    if check then check:close() end
    if not size or size == 0 then
        os.remove(tmp_path)
        return false, _("Downloaded file was empty")
    end

    os.remove(dest_path) -- best effort; fine if it doesn't exist
    local renamed, err = os.rename(tmp_path, dest_path)
    if not renamed then
        return false, string.format(_("Could not finalize download: %s"), tostring(err))
    end
    return true, nil
end

--- Find the entry in the OPDS root document that points at the flat
--- "all books" acquisition feed.
local function findAllBooksLink(root_xml)
    -- Strongest signal: an href whose path literally says "catalog" or
    -- "books" (Grimmory exposes /api/v1/opds/catalog for exactly this).
    -- Checking the href avoids depending on a title string that can
    -- vary by server or UI language.
    for link_attrs in root_xml:gmatch("<link([^>]*)/?>") do
        local href = link_attrs:match('href="([^"]+)"') or link_attrs:match("href='([^']+)'")
        if href and (href:match("/catalog/?$") or href:match("/opds/books/?$")) then
            return util.htmlEntitiesToUtf8(href)
        end
    end

    -- Otherwise, fall back to matching on the entry title (works for
    -- Calibre-Web, Komga-derived, and most other OPDS 1.2 servers).
    for entry in root_xml:gmatch("<entry>(.-)</entry>") do
        local title = entry:match("<title>(.-)</title>") or ""
        local is_candidate = title:match("[Aa]ll [Bb]ooks")
            or title:match("^[Bb]ooks$")
            or title:match("[Cc]atalog")
            or title:match("[Pp]ublications")
        if is_candidate then
            for link_attrs in entry:gmatch("<link([^>]*)/?>") do
                local href = link_attrs:match('href="([^"]+)"') or link_attrs:match("href='([^']+)'")
                if href then
                    return util.htmlEntitiesToUtf8(href)
                end
            end
        end
    end
    -- Fallback: first navigation link at all, so we degrade gracefully
    -- instead of failing outright on unusual catalog layouts.
    local href = root_xml:match('<link[^>]-rel="subsection"[^>]-href="([^"]+)"')
    return href and util.htmlEntitiesToUtf8(href) or nil
end

--- Pick the best acquisition href + mimetype out of an <entry> block.
local function pickAcquisitionLink(entry_xml)
    local candidates = {}
    for link_attrs in entry_xml:gmatch("<link([^>]*)/?>") do
        local rel = link_attrs:match('rel="([^"]+)"') or link_attrs:match("rel='([^']+)'") or ""
        if rel:match("^http://opds%-spec%.org/acquisition") then
            local href = link_attrs:match('href="([^"]+)"') or link_attrs:match("href='([^']+)'")
            local mime_type = link_attrs:match('type="([^"]+)"') or link_attrs:match("type='([^']+)'") or ""
            if href then
                candidates[#candidates + 1] = { href = util.htmlEntitiesToUtf8(href), mime_type = mime_type }
            end
        end
    end
    if #candidates == 0 then return nil end
    for _i, wanted in ipairs(PREFERRED_TYPES) do
        for _i, c in ipairs(candidates) do
            if c.mime_type == wanted then
                return c
            end
        end
    end
    return candidates[1]
end

local EXT_BY_MIME = {
    ["application/epub+zip"] = "epub",
    ["application/x-mobipocket-ebook"] = "mobi",
    ["application/vnd.amazon.ebook"] = "azw3",
    ["application/pdf"] = "pdf",
    ["application/vnd.comicbook+zip"] = "cbz",
}

--- Pick an image link (cover or thumbnail) out of an <entry> block.
local function pickImageLink(entry_xml, want_rel_suffix)
    for link_attrs in entry_xml:gmatch("<link([^>]*)/?>") do
        local rel = link_attrs:match('rel="([^"]+)"') or link_attrs:match("rel='([^']+)'") or ""
        if rel:match(want_rel_suffix .. "$") then
            local href = link_attrs:match('href="([^"]+)"') or link_attrs:match("href='([^']+)'")
            if href then return util.htmlEntitiesToUtf8(href) end
        end
    end
    return nil
end

--- Genres/categories can appear either as <category>Name</category> or
--- as a self-closing <category term="..." label="Name"/>. Collect all of
--- them, in order, without duplicates.
local function parseCategories(entry_xml)
    local seen, categories = {}, {}
    for name in entry_xml:gmatch("<category[^>]->%s*(.-)%s*</category>") do
        name = util.htmlEntitiesToUtf8(trim(name))
        if name ~= "" and not seen[name] then
            seen[name] = true
            categories[#categories + 1] = name
        end
    end
    for attrs in entry_xml:gmatch("<category%s([^>]-)/>") do
        local label = attrs:match('label="([^"]+)"') or attrs:match("label='([^']+)'")
        if label then
            label = util.htmlEntitiesToUtf8(trim(label))
            if label ~= "" and not seen[label] then
                seen[label] = true
                categories[#categories + 1] = label
            end
        end
    end
    return categories
end

--- Parse one page of an acquisition feed into a list of book entries,
--- plus the "next page" href if there is one.
local function parseFeedPage(xml, base_url)
    local books = {}
    for entry_xml in xml:gmatch("<entry>(.-)</entry>") do
        local title = util.htmlEntitiesToUtf8(trim(entry_xml:match("<title>(.-)</title>") or ""))
        local author = util.htmlEntitiesToUtf8(trim(
            entry_xml:match("<author>%s*<name>(.-)</name>") or ""
        ))
        local id = trim(entry_xml:match("<id>(.-)</id>") or "")
        local updated = trim(entry_xml:match("<updated>(.-)</updated>") or "")
        local acquisition = pickAcquisitionLink(entry_xml)

        local summary = util.htmlToPlainTextIfHtml(entry_xml:match("<summary[^>]->(.-)</summary>") or "")
        local publisher = util.htmlEntitiesToUtf8(trim(entry_xml:match("<dc:publisher>(.-)</dc:publisher>") or ""))
        local language = util.htmlEntitiesToUtf8(trim(entry_xml:match("<dc:language>(.-)</dc:language>") or ""))
        local identifier = util.htmlEntitiesToUtf8(trim(entry_xml:match("<dc:identifier>(.-)</dc:identifier>") or ""))
        local isbn = identifier:match("isbn:([%d Xx%-]+)")
        local series = util.htmlEntitiesToUtf8(trim(
            entry_xml:match('<meta%s+property="belongs%-to%-collection"[^>]->(.-)</meta>') or ""
        ))
        local series_index = entry_xml:match('<meta%s+property="group%-position"[^>]->(.-)</meta>')
        local categories = parseCategories(entry_xml)

        local cover_href = pickImageLink(entry_xml, "opds%-spec%.org/image")
        local thumb_href = pickImageLink(entry_xml, "opds%-spec%.org/image/thumbnail")

        if title ~= "" and acquisition then
            local ext = EXT_BY_MIME[acquisition.mime_type] or acquisition.href:match("%.([%a%d]+)$") or "epub"
            books[#books + 1] = {
                id = id ~= "" and id or acquisition.href, -- fall back to href as a stable-ish key
                title = title,
                author = author ~= "" and author or _("Unknown author"),
                updated = updated,
                ext = ext,
                download_url = Opds.joinUrl(base_url, acquisition.href),
                -- Parsed but currently unused: the shelf renders plain
                -- text rows/tiles instead of cover art (see
                -- shelf_widget.lua for why).
                cover_url = cover_href and Opds.joinUrl(base_url, cover_href) or nil,
                thumbnail_url = thumb_href and Opds.joinUrl(base_url, thumb_href)
                    or (cover_href and Opds.joinUrl(base_url, cover_href) or nil),
                summary = summary ~= "" and summary or nil,
                genres = #categories > 0 and categories or nil,
                publisher = publisher ~= "" and publisher or nil,
                language = language ~= "" and language or nil,
                isbn = isbn,
                series = series ~= "" and series or nil,
                series_index = series_index and tonumber(trim(series_index)) or nil,
            }
        end
    end

    local next_href = xml:match('<link[^>]-rel="next"[^>]-href="([^"]+)"')
        or xml:match("<link[^>]-rel='next'[^>]-href='([^']+)'")
    return books, next_href and util.htmlEntitiesToUtf8(next_href) or nil
end

--- Fetch the entire catalog (following pagination), returning a flat list
--- of book entries.
-- @param opts { server_url, username, password, max_pages, root_path }
-- @return books_list, err
function Opds.fetchCatalog(opts)
    local server_url = trim(opts.server_url or ""):gsub("/+$", "")
    local root_path = opts.root_path or "/api/v1/opds"
    local max_pages = opts.max_pages or 200

    local root_url = Opds.joinUrl(server_url, root_path)
    local root_xml, err = Opds.httpGet(root_url, opts.username, opts.password)
    if not root_xml then
        return nil, err
    end

    local catalog_href = findAllBooksLink(root_xml)
    local all_books = {}
    local next_url
    local pages = 0

    if not catalog_href then
        -- Some OPDS servers (including some Grimmory configurations)
        -- serve the root document as the acquisition feed itself,
        -- rather than a pure navigation menu pointing at a separate
        -- "All Books" link. Try parsing the root directly before
        -- giving up.
        local root_books, root_next = parseFeedPage(root_xml, server_url)
        if #root_books > 0 then
            all_books = root_books
            next_url = root_next and Opds.joinUrl(server_url, root_next) or nil
            pages = 1
        else
            return nil, _("Could not find a book catalog link in the OPDS root feed, and the root feed itself contained no downloadable entries. Check the OPDS catalog path in settings.")
        end
    else
        next_url = Opds.joinUrl(server_url, catalog_href)
    end

    while next_url and pages < max_pages do
        pages = pages + 1
        logger.dbg("[GrimmorySyncChecker] Fetching OPDS page", pages, next_url)
        local xml, page_err = Opds.httpGet(next_url, opts.username, opts.password)
        if not xml then
            if pages == 1 then
                return nil, page_err
            end
            logger.warn("[GrimmorySyncChecker] Stopped pagination early:", page_err)
            break
        end
        local page_books, next_href = parseFeedPage(xml, server_url)
        for _i, b in ipairs(page_books) do
            all_books[#all_books + 1] = b
        end
        next_url = next_href and Opds.joinUrl(server_url, next_href) or nil
    end

    return all_books, nil
end

return Opds
