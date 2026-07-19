--[[
shelf_widget.lua

Builds the "New on Grimmory" shelf shown on Zen UI's Home screen, and
registers it through Zen UI's external-widget hook:

    __ZEN_UI_REGISTER_HOME_ITEM(id, builder, options)

Zen UI calls `builder(ctx)` whenever it lays out the home screen, where
`ctx` gives us the pixel box we're allowed to fill (ctx.width / ctx.height).
We must return a ready-to-show KOReader widget sized to that box -- we do
NOT do any network I/O here. The background check in main.lua refreshes
the cached "missing books" list; this file only ever reads that cache so
opening the home screen stays instant.

Deliberately no images, no monograms, no decorative composition: two
earlier attempts (cover-image fetching, then bordered monogram tiles)
both ran into real problems on actual e-ink hardware -- images never
rendered reliably, and even pure-text monogram tiles (each one several
nested widgets: InputContainer + FrameContainer + CenterContainer +
TextBoxWidget) turned out to be enough combined CPU/memory pressure to
crash when many were built at once on a single-core Kindle. Every item
here is now the single cheapest KOReader widget for a tappable row:
one `Button` with one line of text. Nothing nested, nothing composed.

The other real lever, independent of what's drawn per item, is simply
building fewer items at once -- so both the Home shelf and the full
page cap how many items get constructed per render/page rather than
computing "however many technically fit", which is what let the full
page balloon to 30-40+ items in one synchronous pass.

Layout notes:
  1. Content is measured and clamped to ctx.height/ctx.width up front --
     we compute how many rows fit and never hand Zen UI a group taller
     than the box it gave us.
  2. The Home shelf hard-caps item count (plugin.shelf_max_items)
     regardless of available space, since per-render widget count is
     the main cost driver. The full page (showFullPage, below) no
     longer builds any custom layout at all -- it uses KOReader's own
     core Menu widget, which handles its own pagination/scrolling and
     doesn't share this cost profile.
  3. "Grid" mode is a plain multi-column arrangement of the same
     text-only buttons, not a different (heavier) widget -- just
     several Buttons per row instead of one. List vs. grid follows
     KOReader's shared `filemanager_display_mode` setting by default,
     with a manual override under Menu -> Grimmory Sync Checker -> Shelf
     layout, since Zen UI doesn't publish a getter for its own
     (possibly separate) display-mode preference.
]]--

local FrameContainer = require("ui/widget/container/framecontainer")
local VerticalGroup = require("ui/widget/verticalgroup")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local TextWidget = require("ui/widget/textwidget")
local Button = require("ui/widget/button")
local VerticalSpan = require("ui/widget/verticalspan")
local Font = require("ui/font")
local Size = require("ui/size")
local Screen = require("device").screen
local UIManager = require("ui/uimanager")
local _ = require("gettext")
local T = require("ffi/util").template

local unpack = table.unpack or unpack -- luacheck: ignore 113 (LuaJIT exposes one or the other)

local WIDGET_ID = "grimmory_sync_checker.new_books"

-- Rough per-row pixel budget used to compute how much actually fits in
-- ctx.height, so we never overflow the box Zen UI gave us. Estimate
-- only (font metrics vary by device/DPI); deliberately rounds down.
local HEADER_H = (Size.item and Size.item.height_default) or 40
local ROW_H = (Size.item and Size.item.height_default) or 44
local TILE_MIN_W = 190
local TILE_MARGIN = (Size.margin and Size.margin.small) or 6

local ShelfWidget = {}

-- Set by main.lua so we can call back into the plugin (details/download,
-- refresh, full list).
ShelfWidget.plugin = nil

local function truncate(text, max_chars)
    text = text or ""
    if #text <= max_chars then return text end
    return text:sub(1, max_chars - 1) .. "…"
end

--- Figure out whether the shelf should render as a list or a grid.
--- A manual override (Menu -> Grimmory Sync Checker -> Shelf layout) always
--- wins, since auto-detection can't be verified against Zen UI's own
--- (possibly separate) display-mode setting.
-- Returns "list" or "grid".
local function currentDisplayMode(plugin)
    local override = plugin and plugin.shelf_layout
    if override == "list" or override == "grid" then
        return override
    end

    local ok, G_reader_settings = pcall(function() return _G.G_reader_settings end)
    local mode = ok and G_reader_settings and G_reader_settings:readSetting("filemanager_display_mode")
    mode = mode or "list_text"
    if mode:find("mosaic") then
        return "grid"
    end
    return "list"
end

--- One tappable row: plain text, single line, nothing nested. This is
--- the cheapest widget KOReader has for a tappable row.
local function buildListRow(book, width, plugin, row_h)
    local label = truncate(
        (book.author and book.author ~= "")
            and (book.title .. " — " .. book.author)
            or book.title,
        46
    )
    return Button:new{
        text = label,
        text_font_face = "cfont",
        text_font_size = 16,
        width = width,
        height = row_h,
        bordersize = 0,
        margin = 0,
        padding_h = Size.padding.small,
        padding_v = Size.padding.small,
        align = "left",
        callback = function() plugin:showBookDetails(book) end,
    }
end

--- One tappable grid cell: same plain Button, just narrower and with a
--- shorter truncation limit, plus a border so it reads as a tile.
local function buildGridTile(book, tile_w, tile_h, plugin)
    local label = truncate(
        (book.author and book.author ~= "")
            and (book.title .. " — " .. book.author)
            or book.title,
        24
    )
    return Button:new{
        text = label,
        text_font_face = "cfont",
        text_font_size = 14,
        width = tile_w,
        height = tile_h,
        bordersize = Size.border.thin,
        margin = TILE_MARGIN,
        padding = Size.padding.small,
        callback = function() plugin:showBookDetails(book) end,
    }
end

local function buildHeader(count, plugin)
    return Button:new{
        text = count > 0
            and T(_("New on Grimmory (%1) ›"), count)
            or _("New on Grimmory"),
        text_font_size = 18,
        text_font_bold = true,
        bordersize = 0,
        margin = 0,
        padding = 0,
        align = "left",
        callback = function() plugin:showFullShelfMenu() end,
    }
end

--- The builder function handed to Zen UI. Must be synchronous and cheap,
--- and must never hand back something taller/wider than ctx allows.
function ShelfWidget.build(ctx)
    local plugin = ShelfWidget.plugin
    local width = (ctx and ctx.width) or Screen:getWidth()
    local height = (ctx and ctx.height) or 200

    local books = plugin and plugin:getCachedMissingBooks() or {}
    local mode = currentDisplayMode(plugin)

    local children = {}
    table.insert(children, buildHeader(#books, plugin))
    table.insert(children, VerticalSpan:new{ width = Size.span.vertical_default })

    local content_h = math.max((height - HEADER_H - Size.span.vertical_default) * 0.9, 0)
    local shelf_cap = (plugin and plugin.shelf_max_items) or 8

    if #books == 0 then
        table.insert(children, TextWidget:new{
            text = _("You're all caught up."),
            face = Font:getFace("cfont", 15),
        })
    elseif mode == "grid" then
        local columns = math.max(1, math.floor(width / TILE_MIN_W))
        local tile_w = math.floor(width / columns) - (2 * TILE_MARGIN)
        local rows_that_fit = math.max(1, math.floor(content_h / (ROW_H + 2 * TILE_MARGIN)))
        local max_items = math.min(math.max(columns, columns * rows_that_fit), shelf_cap)

        local current_row = {}
        for i, book in ipairs(books) do
            if i > max_items then break end
            table.insert(current_row, buildGridTile(book, tile_w, ROW_H, plugin))
            if #current_row == columns then
                table.insert(children, HorizontalGroup:new{ unpack(current_row) })
                current_row = {}
            end
        end
        if #current_row > 0 then
            table.insert(children, HorizontalGroup:new{ unpack(current_row) })
        end
        if #books > max_items then
            table.insert(children, Button:new{
                text = T(_("+ %1 more…"), #books - max_items),
                bordersize = 0,
                text_font_size = 14,
                callback = function() plugin:showFullShelfMenu() end,
            })
        end
    else
        local rows_that_fit = math.min(math.max(1, math.floor(content_h / ROW_H)), shelf_cap)
        for i, book in ipairs(books) do
            if i > rows_that_fit then break end
            table.insert(children, buildListRow(book, width, plugin, ROW_H))
        end
        if #books > rows_that_fit then
            table.insert(children, Button:new{
                text = T(_("+ %1 more…"), #books - rows_that_fit),
                bordersize = 0,
                text_font_size = 14,
                callback = function() plugin:showFullShelfMenu() end,
            })
        end
    end

    return FrameContainer:new{
        width = width,
        height = height,
        padding = Size.padding.default,
        bordersize = 0,
        VerticalGroup:new{
            align = "left",
            unpack(children),
        },
    }
end

--- Register (or re-register) the widget with Zen UI.
function ShelfWidget.register(plugin)
    ShelfWidget.plugin = plugin
    local register = rawget(_G, "__ZEN_UI_REGISTER_HOME_ITEM")
    if not register then
        return false
    end
    register(WIDGET_ID, ShelfWidget.build, {
        label = _("Grimmory Shelf"),
        size = {
            preferred_pct = 0.28,
            min_pct = 0.14,
            max_pct = 0.55,
        },
    })
    return true
end

function ShelfWidget.unregister()
    local unregister = rawget(_G, "__ZEN_UI_UNREGISTER_HOME_ITEM")
    if unregister then
        unregister(WIDGET_ID)
    end
end

--- Ask Zen UI to redraw the home screen if it's currently showing, so a
--- freshly finished background check (or a completed download) is
--- reflected immediately. Zen UI doesn't publish a dedicated "repaint
--- external widgets" call, so we just poke the whole UI; this is cheap
--- and only happens right after a check/download completes, not on a
--- timer.
function ShelfWidget.requestRepaint()
    UIManager:setDirty("all", "ui")
end

--- Full list of missing books. Uses KOReader's own core Menu widget --
--- the same one every plugin's settings screen and the file browser
--- itself are built from -- rather than a custom full-screen layout.
--- Two custom-widget attempts at this view crashed on real hardware
--- (once with a log we could diagnose, once without), so this trades
--- away grid/tiles specifically on this view for something about as
--- close to crash-proof as KOReader has. The Home shelf keeps its
--- plain-Button grid/list rendering; only this full-page view changed.
function ShelfWidget.showFullPage(plugin)
    local Menu = require("ui/widget/menu")
    local books = plugin:getCachedMissingBooks()

    local items = {}
    for i = 1, #books do
        local book = books[i]
        table.insert(items, {
            text = book.title,
            -- "mandatory" is Menu's own built-in right-aligned secondary
            -- field (the same mechanism the file browser uses for file
            -- size/date) -- safe, since it's core Menu behavior, not
            -- anything custom-composed.
            mandatory = (book.author and book.author ~= "") and book.author or nil,
            callback = function() plugin:showBookDetails(book) end,
        })
    end
    if #items == 0 then
        table.insert(items, { text = _("No new books right now."), enabled = false })
    end

    UIManager:show(Menu:new{
        title = T(_("New on Grimmory (%1)"), #books),
        item_table = items,
        is_borderless = true,
        is_popout = false,
    })
end

return ShelfWidget
