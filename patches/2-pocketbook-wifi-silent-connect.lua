-- Based on Lomig's PocketBook silent-connect patch.
-- NetConnectSilent can block the InkPad 4 for 20-28 seconds per call.
-- Run the known-network netagent commands in background workers instead.
--
-- On the InkPad 4 every one of 48 connects finished within 8 seconds. A
-- second connect_silent on the same radio session never connected (0 of 14).
-- A new connection after the radio was powered off and on usually did. So a
-- background connect gets two tries of 10 seconds with a radio power cycle in
-- between, instead of waiting on one association.
--
-- connect_silent runs as root and survives a kill from KOReader. While it
-- runs, WiFiPower(1) blocks the UI (18 s seen) and the picker competes with
-- it. So a try that needs the radio on first waits for it to exit.

local Device = require("device")
if not Device:isPocketBook() or not Device:hasWifiToggle() then return end

local DataStorage = require("datastorage")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local time = require("ui/time")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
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
local LOG_LIMIT = 64 * 1024
local now = time.boottime_or_monotonic
local BACKGROUND_TIMEOUT = 10
local INTERACTIVE_TIMEOUT = 15
local BACKGROUND_TRIES = 2
local STARTUP_GRACE = time.s(1)
-- connect_silent exits just before the connection shows up.
local EXIT_GRACE = time.s(1)
-- A failed connect_silent exits 20-29 s after it started.
local ASSOCIATION_EXIT_WAIT = time.s(25)
local POLL_SECONDS = 0.5
local REAP_SECONDS = 2

local originalTurnOn = NetworkMgr.turnOnWifi
local originalTurnOff = NetworkMgr.turnOffWifi
local keepWifiAlive = userpatch.getUpValue(originalTurnOn, "keepWifiAlive")
local workers = {}
local poll_connection
local reaping = false

local function appendLog(...)
    local log = io.open(CONNECT_LOG, "a")
    if not log then return end
    log:write(os.date("[%H:%M:%S] "), table.concat({ ... }, " "), "\n")
    log:close()
end

local function startProcess(command)
    local pid, err = ffiutil.runInSubProcess(function()
        local status = os.execute(command)
        local log = io.open(CONNECT_LOG, "a")
        if log then
            local name = command:match("netagent ([%w_ ]-)%s*>>") or command
            log:write(os.date("[%H:%M:%S] "), name, " exited with status ", tostring(status), "\n")
            log:close()
        end
    end)
    if not pid then logger.warn("PocketBook Wi-Fi: could not start", command, err) end
    return pid
end

local function reapWorkers()
    for args, worker in pairs(workers) do
        if ffiutil.isSubProcessDone(worker.pid) then workers[args] = nil end
    end
    reaping = next(workers) ~= nil
    if reaping then UIManager:scheduleIn(REAP_SECONDS, reapWorkers) end
end

local function track(args, pid)
    workers[args] = { pid = pid }
    if not reaping then
        reaping = true
        UIManager:scheduleIn(REAP_SECONDS, reapWorkers)
    end
end

local function workerRunning(args)
    local worker = workers[args]
    if worker and ffiutil.isSubProcessDone(worker.pid) then
        workers[args] = nil
        return false
    end
    return worker ~= nil
end

local function runningWorkers()
    local names = {}
    for args in pairs(workers) do
        if args ~= "state dump" and workerRunning(args) then table.insert(names, args) end
    end
    return #names > 0 and table.concat(names, ", ") or "none"
end

-- Start a netagent command unless one is still running. net on may stay
-- resident as the agent.
local function ensureWorker(args)
    if workerRunning(args) then return end
    local pid = startProcess("exec " .. NETAGENT .. " " .. args .. LOG_REDIRECT)
    if pid then track(args, pid) end
end

-- Record the network stack and the networks in range while the radio
-- is on. A failed try can have a lease and still not connect. The address,
-- routes, ARP table and a gateway ping show where it stopped.
local function dumpNetworkState()
    local pid = startProcess("{ ps | grep -E 'wpa_supplicant|netagent|udhcpc' | grep -v grep;"
        .. " timeout 5 " .. NETAGENT .. " status;"
        .. " ifconfig eth0; route -n; cat /proc/net/arp;"
        .. " gw=$(route -n | awk '$1 == \"0.0.0.0\" { print $2; exit }');"
        .. " [ -n \"$gw\" ] && timeout 5 ping -c 2 -W 1 \"$gw\";"
        .. " timeout 10 " .. NETAGENT .. " wscanx | head -n 20; }"
        .. LOG_REDIRECT)
    if pid then track("state dump", pid) end
end

local function stopPolling()
    if poll_connection then
        UIManager:unschedule(poll_connection)
        poll_connection = nil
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
    stopPolling()
    local running = runningWorkers()
    if running ~= "none" then
        logger.info("PocketBook Wi-Fi: turning off while netagent is running:", running)
        appendLog("turning off, still running:", running)
    end
    return originalTurnOff(self, ...)
end

function NetworkMgr:turnOnWifi(complete_callback, interactive)
    stopPolling()
    local size = lfs.attributes(CONNECT_LOG, "size")
    if size and size > LOG_LIMIT then os.remove(CONNECT_LOG) end
    appendLog("=== connecting,", interactive and "interactive" or "background",
        "running:", runningWorkers())
    -- Suspend is dispatched after waiting for input. The UI's last tick
    -- can be seconds old by the time the cover event starts a connection.
    local started_at = now()
    local timeout = time.s(interactive and INTERACTIVE_TIMEOUT or BACKGROUND_TIMEOUT)
    local max_tries = interactive and 1 or BACKGROUND_TRIES
    local tries = 0
    local try_started_at, associating_since, exited_at, failed
    local after_association, waiting_since

    local function startTry()
        tries = tries + 1
        associating_since, exited_at, failed = nil, nil, false
        inkview.WiFiPower(1)
        ensureWorker("net on")
        try_started_at = now()
    end

    -- Run action once connect_silent has exited, or after ASSOCIATION_EXIT_WAIT.
    local function afterAssociation(action)
        if not workerRunning("connect_silent") then return action() end
        appendLog("waiting for connect_silent to exit")
        after_association, waiting_since = action, now()
    end

    local function giveUp()
        poll_connection = nil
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

    poll_connection = function()
        -- Check the route as well as association so a missing DHCP lease
        -- cannot turn this into a second, 45-second connectivity wait.
        if self:isConnected() then
            poll_connection = nil
            logger.info("PocketBook Wi-Fi: connected in", time.to_s(now() - started_at), "seconds, try", tries)
            appendLog("connected after", time.to_s(now() - started_at), "seconds, try", tries)
            if keepWifiAlive then keepWifiAlive() end
            if complete_callback then complete_callback() end
            return
        end
        if after_association then
            local waited = now() - waiting_since
            if workerRunning("connect_silent") and waited < ASSOCIATION_EXIT_WAIT then
                UIManager:scheduleIn(POLL_SECONDS, poll_connection)
                return
            end
            appendLog("connect_silent", workerRunning("connect_silent") and "still running" or "exited",
                "after waiting", time.to_s(waited), "seconds")
            local action = after_association
            after_association = nil
            action()
            if poll_connection then UIManager:scheduleIn(POLL_SECONDS, poll_connection) end
            return
        end
        if failed then
            -- Let the state dump finish while the radio is still on.
            if workerRunning("state dump") then
                UIManager:scheduleIn(POLL_SECONDS, poll_connection)
                return
            end
            if tries < max_tries then
                -- Waiting with the radio off costs nothing.
                appendLog("powering the radio off and on for try", tries + 1)
                originalTurnOff(self)
                afterAssociation(startTry)
            elseif interactive then
                afterAssociation(giveUp)
            else
                return giveUp()
            end
            if poll_connection then UIManager:scheduleIn(POLL_SECONDS, poll_connection) end
            return
        end

        local elapsed = now() - try_started_at

        -- net on can stay resident as the agent. Give it time to start and
        -- run association independently of its eventual exit.
        if not associating_since then
            if not self:isWifiOn() and (not workerRunning("net on") or elapsed >= STARTUP_GRACE) then
                associating_since = elapsed
                logger.info("PocketBook Wi-Fi: starting known-network association, try", tries)
                ensureWorker("connect_silent")
            end
        elseif not exited_at and not workerRunning("connect_silent") then
            exited_at = elapsed
        end
        if elapsed >= timeout
                or (exited_at and not self:isWifiOn() and elapsed - exited_at >= EXIT_GRACE) then
            failed = true
            logger.info("PocketBook Wi-Fi: no connection in try", tries, "after", time.to_s(elapsed),
                "seconds, associated =", self:isWifiOn(), "connect_silent exited =", exited_at ~= nil)
            appendLog("no connection in try", tries, "after", time.to_s(elapsed), "seconds, associated =",
                tostring(self:isWifiOn()))
            dumpNetworkState()
        end
        UIManager:scheduleIn(POLL_SECONDS, poll_connection)
    end
    afterAssociation(startTry)
    UIManager:scheduleIn(POLL_SECONDS, poll_connection)
end
