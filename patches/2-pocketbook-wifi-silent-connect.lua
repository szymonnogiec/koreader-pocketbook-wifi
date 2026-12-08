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
local BACKGROUND_TIMEOUT = 10
local INTERACTIVE_TIMEOUT = 15
local POLL_SECONDS = 0.5

local originalTurnOn = NetworkMgr.turnOnWifi
local originalTurnOff = NetworkMgr.turnOffWifi
local keepWifiAlive = userpatch.getUpValue(originalTurnOn, "keepWifiAlive")
local worker_pid
local poll_connection

local function reapWorker(pid)
    if not ffiutil.isSubProcessDone(pid) then
        UIManager:scheduleIn(POLL_SECONDS, reapWorker, pid)
    end
end

local function stopConnectionWorker()
    if poll_connection then
        UIManager:unschedule(poll_connection)
        poll_connection = nil
    end
    if worker_pid then
        local pid = worker_pid
        worker_pid = nil
        ffiutil.terminateSubProcess(pid)
        reapWorker(pid)
    end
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
    stopConnectionWorker()
    return originalTurnOff(self, ...)
end

function NetworkMgr:turnOnWifi(complete_callback, interactive)
    stopConnectionWorker()
    local started_at = UIManager:getElapsedTimeSinceBoot()
    local timeout = time.s(interactive and INTERACTIVE_TIMEOUT or BACKGROUND_TIMEOUT)

    inkview.WiFiPower(1)
    local command = "(" .. NETAGENT .. " net on; " .. NETAGENT
        .. " connect_silent) > '" .. CONNECT_LOG:gsub("'", "'\\''") .. "' 2>&1"
    local pid, err = ffiutil.runInSubProcess(function()
        os.execute(command)
    end)
    if not pid then
        logger.warn("PocketBook Wi-Fi: could not start the connection worker:", err)
        poll_connection = function() abortConnection(self) end
        UIManager:nextTick(poll_connection)
        return
    end
    worker_pid = pid

    poll_connection = function()
        local elapsed = UIManager:getElapsedTimeSinceBoot() - started_at
        if worker_pid and ffiutil.isSubProcessDone(worker_pid) then
            worker_pid = nil
        end
        -- Check the route as well as association so a missing DHCP lease
        -- cannot turn this into a second, 45-second connectivity wait.
        if self:isConnected() then
            poll_connection = nil
            logger.info("PocketBook Wi-Fi: connected in", time.to_s(elapsed), "seconds")
            if keepWifiAlive then keepWifiAlive() end
            if complete_callback then complete_callback() end
        elseif elapsed < timeout then
            UIManager:scheduleIn(POLL_SECONDS, poll_connection)
        else
            stopConnectionWorker()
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
                logger.info("PocketBook Wi-Fi: no connection after", time.to_s(elapsed), "seconds, powering down")
                abortConnection(self)
            end
        end
    end
    UIManager:scheduleIn(POLL_SECONDS, poll_connection)
end
