-- Based on Lomig's PocketBook silent-connect patch.
-- NetConnectSilent can block the InkPad 4 for 20-28 seconds per call.
-- Run the known-network netagent commands in background workers instead.
--
-- A pending association is left running when an attempt ends. The next
-- attempt replaces it: it was started before the radio was powered off and
-- on again, and a leftover one blocked a manual sync for its whole budget.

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
-- udhcpc runs with -t 4 -T 3, so a slow lease alone can take over 12 seconds.
-- When no lease comes, connect_silent gives up after about 28 seconds with
-- NET_EDHCP (-36 in inkview.h). The next DHCP attempt usually got one, so a
-- background attempt retries once if that can still start by LAST_RETRY.
local ASSOCIATION_TIMEOUT = time.s(60)
local LAST_RETRY = time.s(40)
local STARTUP_GRACE = time.s(1)
local RETRY_DELAY = time.s(4)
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

-- Record the network stack and the networks in range while the radio is on.
-- A failed attempt can have a lease and still not connect. The address,
-- routes, ARP table and a gateway ping show where it stopped.
local function dumpNetworkState()
    local pid = startProcess("{ ps | grep -E 'wpa_supplicant|netagent|udhcpc' | grep -v grep;"
        .. " timeout 5 " .. NETAGENT .. " status; timeout 5 wpa_cli status;"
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

    if workerRunning("connect_silent") then
        logger.info("PocketBook Wi-Fi: replacing the association of an earlier attempt")
        appendLog("killing connect_silent of an earlier attempt")
        ffiutil.terminateSubProcess(workers.connect_silent.pid)
        workers.connect_silent = nil
    end
    inkview.WiFiPower(1)
    ensureWorker("net on")
    local attempts = 0
    local retry_at
    local dumped = false

    poll_connection = function()
        local elapsed = now() - started_at
        local starting_agent = workerRunning("net on")
        local associating = workerRunning("connect_silent")
        -- Check the route as well as association so a missing DHCP lease
        -- cannot turn this into a second, 45-second connectivity wait.
        if self:isConnected() then
            poll_connection = nil
            logger.info("PocketBook Wi-Fi: connected in", time.to_s(elapsed), "seconds")
            appendLog("connected after", time.to_s(elapsed), "seconds")
            if keepWifiAlive then keepWifiAlive() end
            if complete_callback then complete_callback() end
        -- Nobody waits on a background connection. Past its budget, keep
        -- waiting while an association runs or its retry can still start.
        elseif elapsed < timeout or (not interactive and elapsed < ASSOCIATION_TIMEOUT
                and (associating or (attempts == 1 and elapsed < LAST_RETRY))) then
            if elapsed >= timeout and not dumped then
                dumped = true
                dumpNetworkState()
            end
            -- net on can stay resident as the agent. Give it time to start
            -- and run association independently of its eventual exit.
            local ready = attempts == 0 and (not starting_agent or elapsed >= STARTUP_GRACE)
            local retry = attempts == 1 and not associating and elapsed >= retry_at
                and elapsed < LAST_RETRY
            if (ready or retry) and not self:isWifiOn() then
                attempts = attempts + 1
                retry_at = elapsed + RETRY_DELAY
                logger.info("PocketBook Wi-Fi: starting known-network association, attempt", attempts)
                ensureWorker("connect_silent")
            end
            UIManager:scheduleIn(POLL_SECONDS, poll_connection)
        else
            poll_connection = nil
            logger.info("PocketBook Wi-Fi: no connection after", time.to_s(elapsed), "seconds,",
                "associated =", self:isWifiOn(), "net on running =", starting_agent,
                "connect_silent running =", associating, "attempts =", attempts)
            appendLog("no connection after", time.to_s(elapsed), "seconds, associated =",
                tostring(self:isWifiOn()))
            if not dumped then dumpNetworkState() end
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
