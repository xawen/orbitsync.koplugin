--[[
Orbit Sync: two actions for Bookshelf's start menu, a gesture or a profile.

  "BookOrbit: sync now"
  "BookOrbit: sync + download new books"

Each one turns Wi-Fi on if needed, fetches the list behind every BookOrbit shelf
again, runs BookOrbit's "sync all books" and redraws the shelf.
The second one first downloads the books this device doesn't have.

Downloading is done by the official BookOrbit plugin's own bulk download, with
the folder, format and "files already there" choices set in it. This file only
asks the server which books are missing, starts that download and waits for it.
It changes no files of BookOrbit, OrbitShelf or Bookshelf.

It also makes OrbitShelf keep its saved lists for KEEP_LISTS instead of 6 hours:
a list dropped while Wi-Fi is off leaves its shelf blank until Wi-Fi is back.
And it adds OrbitShelf's shelves to Bookshelf before the first draw at start-up.
]]
local ConfirmBox = require("ui/widget/confirmbox")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")

local ASK_ABOVE = 25      -- ask before downloading more books than this
local SYNC_TIMEOUT = 600  -- seconds before a sync that never reports back is given up on
local ONLINE_TRIES = 20   -- seconds to wait for the network after Wi-Fi comes on
local KEEP_LISTS = 90 * 86400 -- seconds OrbitShelf keeps a saved list for use offline
local PAGE_SIZE = 100
local MAX_PAGES = 200

local running = false     -- shared by the library and the reader

local OrbitSync = WidgetContainer:extend{
    name = "orbitsync",
    is_doc_only = false,
}

local function say(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 3 })
end

local function books(n)
    return n == 1 and "1 book" or (tostring(n) .. " books")
end

function OrbitSync:onDispatcherRegisterActions()
    Dispatcher:registerAction("orbitsync_sync_now", {
        category = "none", event = "OrbitSyncNow",
        title = "BookOrbit: sync now", general = true,
    })
    Dispatcher:registerAction("orbitsync_sync_download", {
        category = "none", event = "OrbitSyncDownload",
        title = "BookOrbit: sync + download new books", general = true,
    })
end

-- OrbitShelf drops lists older than its offline_ttl whenever it saves another one.
local function keepLists()
    local O = package.loaded["orbitshelf_core"]
    local cfg = type(O) == "table" and O.cfg
    if type(cfg) == "table" and (tonumber(cfg.offline_ttl) or 0) < KEEP_LISTS then
        cfg.offline_ttl = KEEP_LISTS
    end
end

-- true once BookOrbit is one of Bookshelf's shelf sources
local function addSource()
    local O = package.loaded["orbitshelf_core"]
    if type(O) ~= "table" or type(O.registerSource) ~= "function" then return false end
    if O.spec then return true end
    local ok, added = pcall(O.registerSource)
    return ok and added == true
end

function OrbitSync:init()
    self:onDispatcherRegisterActions()
    keepLists()
    -- KOReader starts every plugin before Bookshelf draws, but OrbitShelf only adds its
    -- shelves to Bookshelf a moment later and doesn't ask for a redraw: a BookOrbit shelf
    -- on screen at start-up was drawn empty and stayed so. Added here first, it isn't.
    local ready = addSource()
    UIManager:nextTick(function()
        keepLists()
        if not ready and addSource() then
            local O = package.loaded["orbitshelf_core"]
            local shelf = O.getBookshelf and O.getBookshelf()
            if shelf and shelf.sourceChanged then pcall(shelf.sourceChanged, shelf, O.SOURCE_ID) end
        end
    end)
end

-- Fetches the list behind every BookOrbit shelf, one after the other. The saved
-- lists are not cleared first: OrbitShelf replaces one only when its fetch works,
-- so a shelf that isn't on screen, or a lost connection, never ends up blank.
local function refreshShelves(O)
    local spec = O.spec
    local ok, tabs = pcall(function() return require("lib/bookshelf_tab_model").load() end)
    if not ok or type(tabs) ~= "table" or type(spec) ~= "table" or type(spec.refresh) ~= "function" then
        logger.warn("OrbitSync: the shelves could not be listed:", tabs)
        return
    end
    local seen = {}
    for _, tab in ipairs(tabs) do
        local source = type(tab) == "table" and tab.enabled ~= false and tab.source
        if type(source) == "table" and source.kind == O.SOURCE_ID then
            local mode = source.mode or "library"
            local id = source.collection_id or source.smart_scope_id or source.library_id
            -- every other kind of shelf is made from the one whole-library list
            local key = id and (mode .. ":" .. tostring(id))
                or ((mode == "recently_added" or mode == "recently_read") and mode or "library")
            if not seen[key] then
                seen[key] = true
                local okR, err = pcall(spec.refresh, source)
                if not okR then logger.warn("OrbitSync: shelf refresh failed:", key, err) end
            end
        end
    end
end

-- The books in BookOrbit that no matched file on this device belongs to.
-- done(list) or done(nil, reason)
local function findMissing(bookorbit, done)
    Trapper:wrap(function()
        local ok, list, reason = pcall(function()
            local Capabilities = require("bookorbit_capabilities")
            local StateManager = require("bookorbit_state_manager")
            local CatalogUtil = require("bookorbit_catalog_util")
            local client = bookorbit:newClient()
            local supported = Capabilities.supports(client, "catalogBooksQuery")
            if supported == nil then return nil, "BookOrbit could not be reached" end
            if not supported then return nil, "this needs BookOrbit 3.10 or newer" end

            local ids = {}
            for id in pairs(StateManager.onDeviceMaps().byBookId) do ids[#ids + 1] = id end
            table.sort(ids, function(a, b) return (tonumber(a) or 0) < (tonumber(b) or 0) end)
            local exclude = #ids > 0 and table.concat(ids, ",") or nil

            local missing, seen = {}, {}
            for page = 1, MAX_PAGES do
                local body, err = client:catalogBooks{
                    sort = "title", page = page, size = PAGE_SIZE, excludeIds = exclude,
                }
                if type(body) ~= "table" then
                    return nil, "the book list could not be loaded (" .. tostring(err) .. ")"
                end
                for _, book in ipairs(body.items or {}) do
                    if book.id and not seen[book.id] then
                        seen[book.id] = true
                        local readable = type(book.formats) ~= "table" or #book.formats == 0
                        for _i, format in ipairs(readable and {} or book.formats) do
                            if CatalogUtil.isSupportedFormat(format) then readable = true break end
                        end
                        if readable then missing[#missing + 1] = book end
                    end
                end
                if body.hasNext ~= true then break end
            end
            return missing
        end)
        if not ok then
            logger.warn("OrbitSync: looking for missing books failed:", list)
            list, reason = nil, "the check for new books failed"
        end
        done(list, reason)
    end)
end

-- Runs BookOrbit's bulk download for these books. done(result):
-- { downloaded, failed, kept, stopped } or { error = "..." }
local function download(bookorbit, list, done)
    local already_open = bookorbit.catalog_browser ~= nil
    if not already_open then bookorbit:openCatalogBrowser() end
    local catalog = bookorbit.catalog_browser
    if not catalog or type(catalog.bulkStart) ~= "function" or type(catalog.startBulkSource) ~= "function"
            or type(catalog.bulkFinish) ~= "function" or type(catalog.bulkAbort) ~= "function" then
        if catalog and not already_open and catalog.close_callback then catalog.close_callback() end
        return done{ error = "this BookOrbit plugin version works differently" }
    end
    if catalog.bulk_running then
        return done{ error = "another download is already running" }
    end

    -- Listen for the end of the run on this one catalog window only.
    local start, finish, abort, closed =
        catalog.startBulkSource, catalog.bulkFinish, catalog.bulkAbort, catalog.onCloseWidget
    local ended = false
    local function stop(result, gone)
        if ended then return end
        ended = true
        catalog.startBulkSource, catalog.bulkFinish, catalog.bulkAbort, catalog.onCloseWidget = nil, nil, nil, nil
        UIManager:nextTick(function()
            if not already_open and not gone and bookorbit.catalog_browser == catalog and catalog.close_callback then
                catalog.close_callback()
            end
            done(result)
        end)
    end
    catalog.startBulkSource = function(this, source)
        local ok, err = pcall(start, this, source)
        if not ok then
            logger.warn("OrbitSync: download could not start:", err)
            stop{ error = "the download could not start" }
        elseif not this.bulk_running then
            stop{ error = "the download could not start" }
        end
    end
    catalog.bulkAbort = function(this, ctx, message)
        abort(this, ctx, message)
        stop{ error = tostring(message or "the download stopped") }
    end
    catalog.bulkFinish = function(this, ctx)
        -- No summary to tap away: the counts go in the message at the end.
        local sheet = ctx.progress_sheet
        if sheet and not sheet.closed then sheet:close() end
        ctx.progress_sheet = { finished = function() end, update = function() end, close = function() end }
        local ok, err = pcall(finish, this, ctx)
        if not ok then logger.warn("OrbitSync: finishing the download failed:", err) end
        local counts = ctx.counts or {}
        stop{
            downloaded = counts.downloaded or 0,
            failed = counts.failed or 0,
            kept = counts.skipped_existing or 0,
            stopped = ctx.cancelled == true,
            error = ctx.enumeration_error and "the book list could not be loaded to the end" or nil,
        }
    end
    catalog.onCloseWidget = function(this)
        local result = closed(this)
        stop({ error = "the download window was closed" }, true)
        return result
    end

    local ids = {}
    for _, book in ipairs(list) do ids[#ids + 1] = book.id end
    UIManager:nextTick(function()
        if ended then return end
        catalog:bulkStart{ kind = "ids", label = "New books", total = #list, ids = ids, books = list }
    end)
end

local function downloadText(result)
    if not result then return nil end
    local parts = {}
    if result.none then parts[#parts + 1] = "No new books." end
    if result.skipped then parts[#parts + 1] = "Download skipped." end
    if (result.downloaded or 0) > 0 then parts[#parts + 1] = books(result.downloaded) .. " downloaded." end
    if (result.failed or 0) > 0 then parts[#parts + 1] = books(result.failed) .. " failed." end
    if (result.kept or 0) > 0 then
        parts[#parts + 1] = books(result.kept) .. " not downloaded: a file with that name was already there."
    end
    if result.stopped then parts[#parts + 1] = "Download stopped early." end
    if result.error then parts[#parts + 1] = "New books: " .. (result.error:gsub("%.+$", "")) .. "." end
    return #parts > 0 and table.concat(parts, " ") or nil
end

function OrbitSync:run(with_download)
    if running then
        say("A sync is already running.")
        return true
    end
    local O = package.loaded["orbitshelf_core"]
    local bookorbit = self.ui and self.ui.bookorbit
    if type(O) ~= "table" or type(O.getBookshelf) ~= "function" then
        say("OrbitShelf isn't loaded, or this version works differently.", 5)
        return true
    end
    if type(bookorbit) ~= "table" or type(bookorbit.startSweep) ~= "function" then
        say("The BookOrbit plugin isn't loaded.", 5)
        return true
    end
    if type(bookorbit.isLoggedIn) == "function" and not bookorbit:isLoggedIn() then
        say("Sign in to BookOrbit first.", 5)
        return true
    end

    local release, give_up, download_result
    local function redraw()
        local shelf = O.getBookshelf()
        if shelf and type(shelf.sourceChanged) == "function" then
            local ok, err = pcall(shelf.sourceChanged, shelf, O.SOURCE_ID)
            if not ok then logger.warn("OrbitSync: redraw failed:", err) end
        end
    end
    local finished = false
    local function finish(text)
        if finished then return end
        finished = true
        running = false
        if give_up then UIManager:unschedule(give_up) end
        if release then pcall(release) end
        redraw()
        local about = downloadText(download_result)
        say((about and (about .. "\n") or "") .. text, about and 6 or 3)
    end

    -- Shelves, then BookOrbit's own library sync.
    local function sync()
        if (download_result and download_result.downloaded or 0) > 0 then
            -- the library folder has new files: Bookshelf's other shelves and the file browser
            pcall(function() require("lib/bookshelf_book_repository").invalidateWalkCache() end)
            pcall(function()
                local FileManager = require("apps/filemanager/filemanager")
                if FileManager.instance then FileManager.instance:onRefresh() end
            end)
        end
        say("Syncing BookOrbit…", 2)
        UIManager:forceRePaint()
        keepLists()
        refreshShelves(O)
        redraw()
        give_up = function() finish("The BookOrbit sync did not finish.") end
        UIManager:scheduleIn(SYNC_TIMEOUT, give_up)
        local ok, err = pcall(bookorbit.startSweep, bookorbit, {
            quiet = true,
            on_done = function(sync_err)
                finish(sync_err and ("Sync stopped: " .. tostring(sync_err)) or "Shelves and BookOrbit synced.")
            end,
        })
        if not ok then
            logger.warn("OrbitSync: sync could not start:", err)
            finish("The BookOrbit sync could not start.")
        end
    end

    local function downloadThenSync()
        say("Checking for new books…", 2)
        findMissing(bookorbit, function(list, reason)
            local function after(result)
                download_result = result
                sync()
            end
            if not list then return after{ error = reason } end
            if #list == 0 then return after{ none = true } end
            local function go()
                local ok, err = pcall(download, bookorbit, list, after)
                if not ok then
                    logger.warn("OrbitSync: download failed to start:", err)
                    after{ error = "the download could not start" }
                end
            end
            if #list <= ASK_ABOVE then return go() end
            UIManager:show(ConfirmBox:new{
                text = books(#list) .. " in BookOrbit are not recognized on this device. Download them all?",
                ok_text = "Download",
                cancel_text = "Just sync",
                ok_callback = go,
                cancel_callback = function() after{ skipped = true } end,
            })
        end)
    end

    local function begin()
        if running then return end
        running = true
        local okW, Wifi = pcall(require, "bookorbit_wifi_session")
        if okW and type(Wifi) == "table" and type(Wifi.hold) == "function" then release = Wifi.hold() end
        if with_download then downloadThenSync() else sync() end
    end

    if NetworkMgr:isConnected() then
        begin()
        return true
    end
    -- BookOrbit's own way of asking for Wi-Fi: it hands the connection back to
    -- KOReader ("Action when done with Wi-Fi") once nothing uses it any more.
    local okW, Wifi = pcall(require, "bookorbit_wifi_session")
    local function connected()
        local tries = 0
        local function check()
            tries = tries + 1
            if tries >= ONLINE_TRIES or NetworkMgr:isOnline() then return begin() end
            UIManager:scheduleIn(1, check)
        end
        check()
    end
    if okW and type(Wifi) == "table" and type(Wifi.runWhenConnected) == "function" then
        Wifi.runWhenConnected(connected, { manual = true })
    else
        NetworkMgr:runWhenConnected(connected)
    end
    return true
end

function OrbitSync:onOrbitSyncNow() return self:run(false) end
function OrbitSync:onOrbitSyncDownload() return self:run(true) end

return OrbitSync
