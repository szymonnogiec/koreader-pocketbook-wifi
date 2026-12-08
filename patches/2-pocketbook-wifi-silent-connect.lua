-- Based on Lomig's PocketBook silent-connect patch.
-- NetConnectSilent can block the InkPad 4 for 20-28 seconds per call.
-- Run the known-network netagent commands in a cancellable worker instead.

local Device = require("device")
if not Device:isPocketBook() or not Device:hasWifiToggle() then return end

local DataStorage = require("datastorage")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local time = require("ui/time")
local ffiutil = require("ffi/util")
local logger = require("logger")
local userpatch = require("userpatch")

local ok, inkview = pcall(require, "ffi/inkview")
if not ok then
    require("ffi/inkview_h")
    inkview = require("ffi").load("inkview")
end

local NETAGENT = "/ebrmain/bin/netagent"
local CONNECT_LOG = DataStorage:getDataDir() .. "/wifi-connect.log"
local LOG_REDIRECT = " >> '" .. CONNECT_LOG:gsub("'", "'\\''") .. "' 2>&1"
local now = time.boottime_or_monotonic
local BACKGROUND_TIMEOUT = 10
local INTERACTIVE_TIMEOUT = 15
local STARTUP_GRACE = time.s(1)
local RETRY_DELAY = time.s(4)
local POLL_SECONDS = 0.5

local originalTurnOn = NetworkMgr.turnOnWifi
local originalTurnOff = NetworkMgr.turnOffWifi
local keepWifiAlive = userpatch.getUpValue(originalTurnOn, "keepWifiAlive")
local workers = {}
local poll_connection

local function startWorker(args)
    local pid, err = ffiutil.runInSubProcess(function()
        local status = os.execute("exec " .. NETAGENT .. " " .. args .. LOG_REDIRECT)
        local log = io.open(CONNECT_LOG, "a")
        if log then
            log:write(args, " exited with status ", tostring(status), "\n")
            log:close()
        end
    end)
    if pid then
        workers[args] = pid
    else
        logger.warn("PocketBook Wi-Fi: could not start netagent", args, err)
    end
end

local function workerRunning(args)
    local pid = workers[args]
    if pid and ffiutil.isSubProcessDone(pid) then
        workers[args] = nil
        return false
    end
    return pid ~= nil
end

local function reapWorker(pid)
    if not ffiutil.isSubProcessDone(pid) then
        UIManager:scheduleIn(POLL_SECONDS, reapWorker, pid)
    end
end

local function stopConnection()
    if poll_connection then
        UIManager:unschedule(poll_connection)
        poll_connection = nil
    end
    for _, pid in pairs(workers) do
        ffiutil.terminateSubProcess(pid)
        reapWorker(pid)
    end
    workers = {}
end

local function abortConnection(manager)
    -- KOReader already calls turnOffWifi here on the InkPad 4.
    if manager._abortWifiConnection then
        manager:_abortWifiConnection()
        if Device:hasSeamlessWifiToggle() then return end
    else
        manager.pending_connection = false
    end
    manager:turnOffWifi()
end

function NetworkMgr:turnOffWifi(...)
    stopConnection()
    return originalTurnOff(self, ...)
end

function NetworkMgr:turnOnWifi(complete_callback, interactive)
    stopConnection()
    local log = io.open(CONNECT_LOG, "w")
    if log then log:close() end
    -- Suspend is dispatched after waiting for input. The UI's last tick
    -- can be seconds old by the time the cover event starts a connection.
    local started_at = now()
    local timeout = time.s(interactive and INTERACTIVE_TIMEOUT or BACKGROUND_TIMEOUT)

    inkview.WiFiPower(1)
    startWorker("net on")
    local attempts = 0
    local retry_at

    poll_connection = function()
        local elapsed = now() - started_at
        local starting_agent = workerRunning("net on")
        local associating = workerRunning("connect_silent")
        -- Check the route as well as association so a missing DHCP lease
        -- cannot turn this into a second, 45-second connectivity wait.
        if self:isConnected() then
            poll_connection = nil
            logger.info("PocketBook Wi-Fi: connected in", time.to_s(elapsed), "seconds")
            if keepWifiAlive then keepWifiAlive() end
            if complete_callback then complete_callback() end
        elseif elapsed < timeout then
            -- net on can stay resident as the agent. Give it time to start
            -- and run association independently of its eventual exit.
            local ready = attempts == 0 and (not starting_agent or elapsed >= STARTUP_GRACE)
            local retry = attempts == 1 and not associating and elapsed >= retry_at
            if (ready or retry) and not self:isWifiOn() then
                attempts = attempts + 1
                retry_at = elapsed + RETRY_DELAY
                logger.info("PocketBook Wi-Fi: starting known-network association, attempt", attempts)
                startWorker("connect_silent")
            end
            UIManager:scheduleIn(POLL_SECONDS, poll_connection)
        else
            logger.info("PocketBook Wi-Fi: no connection after", time.to_s(elapsed), "seconds,",
                "associated =", self:isWifiOn(), "net on running =", starting_agent,
                "connect_silent running =", associating, "attempts =", attempts)
            stopConnection()
            if interactive then
                logger.info("PocketBook Wi-Fi: opening the system network picker")
                originalTurnOn(self, function()
                    -- The PocketBook backend also calls back when the picker
                    -- was cancelled. In that case skip the connectivity wait.
                    if not self:isWifiOn() then
                        abortConnection(self)
                    elseif complete_callback then
                        complete_callback()
                    end
                end, interactive)
            else
                abortConnection(self)
            end
        end
    end
    UIManager:scheduleIn(POLL_SECONDS, poll_connection)
end
