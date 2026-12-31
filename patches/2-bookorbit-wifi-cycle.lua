-- Based on Lomig's BookOrbit lifecycle-outbox patch.
-- A connection belongs to the sync that started it, across Reader and
-- FileManager instances. Closing a book or the cover pushes; opening a book
-- or the cover pulls. Page turns never wake Wi-Fi.

local Device = require("device")
if Device:hasWifiManager() or not Device:hasWifiToggle() then return end

local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local PluginLoader = require("pluginloader")
local UIManager = require("ui/uimanager")
local band = require("bit").band
local logger = require("logger")
local userpatch = require("userpatch")
local _ = require("gettext")

-- Keep the connection this long after a sync settles. Closing the cover or
-- opening a book seconds after a sync used to power the radio down and up
-- again. Those quick reconnects often associated with the weaker AP and got
-- no working connection. A sleep sync still turns Wi-Fi off right away.
local LINGER_SECONDS = 10

local cycle
local finishing_cycle = false
local installed_turn_off = false
local finishWhenIdle, scheduleOff

local function radioIsOn()
    if NetworkMgr:isWifiOn() then return true end
    -- InkView's isWifiOn only sees an association, not a powered radio.
    for _, interface in ipairs({ "eth0", "wlan0" }) do
        local file = io.open("/sys/class/net/" .. interface .. "/flags", "r")
        if file then
            local flags = tonumber(file:read("*l"))
            file:close()
            if flags and band(flags, 1) ~= 0 then return true end
        end
    end
    return false
end

local function completeAction(action, err)
    local callback = action.run
    if err then callback = action.on_error end
    if type(callback) == "function" then
        local ok, callback_err = pcall(callback, err)
        if not ok then logger.warn("BookOrbit Wi-Fi: action failed:", callback_err) end
    end
end

local function closeConnectInfo(current)
    if current.info and UIManager:isWidgetShown(current.info) then UIManager:close(current.info) end
    current.info = nil
end

local function holdStandby(current)
    if current.suspend then return end
    current.suspend = true
    UIManager:preventStandby()
end

local function startCycle(source, owns_wifi)
    cycle = { source = source, owns_wifi = owns_wifi, waiting = {}, coordinators = {} }
    if source == "suspend" then holdStandby(cycle) end
    return cycle
end

local function clearCycle()
    local previous = cycle
    if not previous then return end
    cycle = nil
    UIManager:unschedule(finishWhenIdle)
    if previous.suspend then UIManager:allowStandby() end
    if previous.owns_wifi then NetworkMgr:clearBeforeActionFlag() end
    closeConnectInfo(previous)
    for _, action in ipairs(previous.waiting) do completeAction(action, "offline") end
end

finishWhenIdle = function()
    if not cycle then return end

    if NetworkMgr.pending_connection or NetworkMgr.pending_connectivity_check then
        UIManager:scheduleIn(1, finishWhenIdle)
        return
    end
    for coordinator in pairs(cycle.coordinators) do
        if coordinator:isBusy() then return end
    end
    if not cycle.retried and NetworkMgr:isConnected() then
        -- BookOrbit retries a failed upload after a minute, when Wi-Fi is
        -- already off. Try once more while still connected.
        local plugin = PluginLoader:getPluginInstance("bookorbit")
        if plugin and plugin.getLifecycleOutbox and plugin:getLifecycleOutbox():nextRetryAt() then
            cycle.retried = true
            local last_error = plugin.settings and plugin.settings.last_error
            logger.info("BookOrbit Wi-Fi: sync failed, retrying:", last_error and last_error.code)
            plugin:requestLifecycleOutboxDrain("retry", true)
            scheduleOff()
            return
        end
    end
    if not cycle.suspend and not cycle.lingered then
        cycle.lingered = true
        UIManager:scheduleIn(LINGER_SECONDS, finishWhenIdle)
        return
    end

    -- The radio may still be powered after suspend cleared the core's
    -- before-action flag or after the device lost its association.
    local powered = cycle.owns_wifi and radioIsOn()
    clearCycle()
    if not powered then return end

    logger.info("BookOrbit Wi-Fi: sync settled, applying the Wi-Fi off setting")
    finishing_cycle = true
    NetworkMgr:setBeforeActionFlag()
    local ok, err = pcall(NetworkMgr.afterWifiAction, NetworkMgr)
    finishing_cycle = false
    if not ok then logger.warn("BookOrbit Wi-Fi: could not finish the Wi-Fi action:", err) end
end

scheduleOff = function()
    cycle.lingered = nil
    UIManager:unschedule(finishWhenIdle)
    UIManager:scheduleIn(cycle.suspend and 1 or 2, finishWhenIdle)
end

local function trackCoordinator(coordinator)
    cycle.coordinators[coordinator] = true
    if coordinator._pb_wifi_idle_hook then return end
    coordinator._pb_wifi_idle_hook = true
    local original_idle = coordinator.on_idle
    coordinator.on_idle = function(...)
        -- Leave time for the outbox to enqueue its next entry on the next tick.
        if cycle and cycle.coordinators[coordinator] then scheduleOff() end
        if original_idle then return original_idle(...) end
    end
end

local function installTurnOffHook()
    if installed_turn_off then return end
    installed_turn_off = true
    local original = NetworkMgr.turnOffWifi
    function NetworkMgr:turnOffWifi(...)
        clearCycle()
        return original(self, ...)
    end
end

local function withWifi(source, action)
    if cycle and source == "suspend" then holdStandby(cycle) end
    if NetworkMgr:isConnected() then
        -- Nothing turns off Wi-Fi that the BookOrbit catalog or another
        -- plugin turned on, and KOReader pings it every 30 s. Reading or
        -- sleep takes it over and turns it off after its sync.
        if not cycle and not action then startCycle(source, true) end
        if cycle then scheduleOff() end
        if action then return action.run() end
        return
    end
    if cycle and cycle.connecting then
        if action then table.insert(cycle.waiting, action) end
        return
    end
    if NetworkMgr.pending_connection or NetworkMgr.pending_connectivity_check then
        if action then completeAction(action, "offline") end
        return
    end
    if G_reader_settings:readSetting("wifi_enable_action") ~= "turn_on" then
        if action then return action.run() end
        return
    end

    local owns_wifi = (cycle and cycle.owns_wifi) or not radioIsOn()
    if not owns_wifi and not action then return end
    clearCycle()
    local started = startCycle(source, owns_wifi)
    started.connecting = true
    if action then table.insert(started.waiting, action) end
    logger.info("BookOrbit Wi-Fi: connecting for", source)
    local function connected()
        if cycle ~= started then return end
        started.connecting = false
        closeConnectInfo(started)
        -- Run manual syncs only after the connection is ready. This way
        -- the outbox and the book sync cannot start competing connects.
        local actions = started.waiting
        started.waiting = {}
        for _, waiting in ipairs(actions) do completeAction(waiting) end
        if cycle == started then scheduleOff() end
    end
    if action then
        started.info = InfoMessage:new{ text = _("Connecting to Wi-Fi…") }
        UIManager:show(started.info)
        UIManager:forceRePaint()
        NetworkMgr:enableWifi(connected, true)
    else
        local info = NetworkMgr:beforeWifiAction(connected)
        if cycle == started and started.connecting and type(info) == "table" then started.info = info end
    end
    if cycle == started then scheduleOff() end
end

-- Opening a book or the cover: connect, and BookOrbit's NetworkConnected
-- handler pulls the position and drains the outbox. A put-away cycle that is
-- still connecting keeps its connection for this pull.
local function connectForPull(source)
    if not (cycle and cycle.connecting) then withWifi(source) end
    if cycle then cycle.pull = true end
end

local function showNetworkError(reason)
    if reason == "offline" then
        UIManager:show(InfoMessage:new{ text = _("Error connecting to the network"), timeout = 3 })
    end
end

local function wrapManualAction(plugin, name, requires_book)
    local original = plugin[name]
    local metatable = getmetatable(original)
    -- KOReader wraps on* handlers in callable HandlerSandbox tables.
    if type(original) ~= "function" and (type(metatable) ~= "table" or type(metatable.__call) ~= "function") then
        return
    end
    plugin[name] = function(self, opts)
        local document = self.ui and self.ui.document
        if not self:isLoggedIn() or (requires_book and not document) then
            return original(self, opts)
        end
        local on_done = type(opts) == "table" and opts.on_done or nil
        local function onError(reason)
            if type(on_done) == "function" then
                on_done(reason)
            else
                showNetworkError(reason)
            end
        end
        return withWifi("manual sync", {
            run = function()
                local current_document = self.ui and self.ui.document
                if PluginLoader:getPluginInstance("bookorbit") == self
                        and (not requires_book or current_document == document) then
                    return original(self, opts)
                end
                onError("changed")
            end,
            on_error = onError,
        })
    end
end

local function wrapConfirmedProgress(plugin)
    local original = plugin.pushProgressAfterBookSync
    if type(original) ~= "function" then return end

    function plugin:pushProgressAfterBookSync(digest)
        local function isCurrentBook()
            return PluginLoader:getPluginInstance("bookorbit") == self and self:isLoggedIn()
                and self.ui and self.ui.document and self:getDocumentDigest() == digest
        end
        if not isCurrentBook() then return end

        -- The progress prompt can outlive the snapshot job's Wi-Fi session.
        -- Reconnect on confirmation and track the actual upload in the queue.
        return withWifi("manual progress", {
            run = function()
                if not isCurrentBook() then return end
                return self:submitSyncJob{
                    family = "book_progress_push",
                    label = _("Progress push"),
                    source = "manual",
                    priority = require("bookorbit_sync_coordinator").PRIORITY.manual,
                    run = function()
                        if isCurrentBook() then original(self, digest) end
                    end,
                }
            end,
            on_error = showNetworkError,
        })
    end
end

local function patchPlugin(plugin)
    local original_drain = plugin.requestLifecycleOutboxDrain
    if type(original_drain) ~= "function" then
        logger.warn("BookOrbit Wi-Fi: lifecycle outbox API is unavailable")
        return
    end

    function plugin:requestLifecycleOutboxDrain(source, interactive, ...)
        local result = original_drain(self, source, interactive, ...)
        if not interactive and (source == "close" or source == "suspend") and self:isLoggedIn() then
            withWifi(source)
        end
        return result
    end

    local original_submit = plugin.submitSyncJob
    function plugin:submitSyncJob(job, ...)
        if cycle then trackCoordinator(self:getSyncCoordinator()) end
        return original_submit(self, job, ...)
    end

    function plugin:shouldSkipAutoSyncOffline(event)
        if event == "network_disconnecting" and finishing_cycle then return true end
        local connected = NetworkMgr:isConnected()
        if (event == "reader_ready" or event == "resume") and self:isLoggedIn()
                and self.ui and self.ui.document then
            connectForPull(event)
        end
        return not connected
    end

    -- A pull can be queued while online and run after the radio was turned off.
    local original_pull = plugin.requestProgressPull
    function plugin:requestProgressPull(ensure_networking, interactive, source, ...)
        if source == "reader_ready" or source == "resume" then ensure_networking = false end
        -- A put-away sync has no use for the remote position.
        if source == "network_connected" and cycle and not cycle.pull
                and (cycle.source == "suspend" or cycle.source == "close") then
            return
        end
        return original_pull(self, ensure_networking, interactive, source, ...)
    end
    for _, name in ipairs({ "getProgress", "updateProgress" }) do
        local original = plugin[name]
        if type(original) == "function" then
            plugin[name] = function(self, ensure_networking, interactive, ...)
                if not ensure_networking and not interactive and not NetworkMgr:isConnected() then return end
                return original(self, ensure_networking, interactive, ...)
            end
        end
    end

    wrapManualAction(plugin, "onBookOrbitSyncBook", true)
    wrapManualAction(plugin, "onBookOrbitPushProgress", true)
    wrapManualAction(plugin, "onBookOrbitPullProgress", true)
    wrapManualAction(plugin, "startSweep", false)
    wrapManualAction(plugin, "startMatchRecheck", false)
    wrapConfirmedProgress(plugin)

    local original_suspend = plugin._onSuspend
    if type(original_suspend) == "function" then
        plugin._pb_wifi_original_suspend = original_suspend
        function plugin:_onSuspend(...)
            local stats = self.ui and self.ui.statistics
            if stats and stats.insertDB then pcall(stats.insertDB, stats) end
            -- In the file browser nothing is queued on sleep, but the sync of
            -- the book just closed may still be running.
            if cycle then
                holdStandby(cycle)
                scheduleOff()
            end
            return original_suspend(self, ...)
        end
    end
    plugin._pb_wifi_cycle_patched = true
    logger.info("BookOrbit Wi-Fi: cycle patch loaded")
end

userpatch.registerPatchPluginFunc("bookorbit", function(plugin)
    installTurnOffHook()
    -- KOReader gives the hook the shared class each time it creates a reader
    -- or file manager. Install once, including across rapid book switches.
    if not rawget(plugin, "_pb_wifi_cycle_patched") then patchPlugin(plugin) end

    -- The first instance already bound onSuspend before running this hook.
    local instance = PluginLoader:getPluginInstance("bookorbit")
    local original_suspend = rawget(plugin, "_pb_wifi_original_suspend")
    if instance and original_suspend and instance.onSuspend == original_suspend then
        instance.onSuspend = plugin._onSuspend
    end
end)
