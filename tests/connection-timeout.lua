-- Run from the repository root with LuaJIT. KOReader's clocks are FTS
-- (microseconds). scheduleIn and the configured durations take seconds.
local open = io.open
io.open = function(path, ...)
    if path == "./wifi-connect.log" then
        return { write = function() end, close = function() end }
    end
    return open(path, ...)
end

local function startAttempt(interactive, resident)
    local state = {
        started_at = 3600000000,
        connected = false,
        associated = false,
        disconnected = 0,
        picker_opened = 0,
        completed = 0,
        commands = {},
        running = {},
        killed = {},
        reaper = nil,
    }
    state.now = state.started_at
    -- Input can be dispatched long after the previous UI frame began.
    state.ui_tick = state.now - 10621918

    local ui = {}
    function ui:getElapsedTimeSinceBoot() return state.ui_tick end
    -- The connection poll runs every half second, the worker reaper less often.
    function ui:scheduleIn(seconds, fn)
        if seconds == 0.5 then state.poll = fn else state.reaper = fn end
    end
    function ui:unschedule(fn)
        if state.poll == fn then state.poll = nil end
    end

    local network = {}
    function network:isConnected() return state.connected end
    function network:isWifiOn() return state.associated or state.connected end
    function network:turnOffWifi() state.disconnected = state.disconnected + 1 end
    function network:_abortWifiConnection() self:turnOffWifi() end
    function network:turnOnWifi(callback)
        state.picker_opened = state.picker_opened + 1
        if callback then callback() end
    end

    package.loaded.device = {
        isPocketBook = function() return true end,
        hasWifiToggle = function() return true end,
        hasSeamlessWifiToggle = function() return true end,
    }
    package.loaded.datastorage = { getDataDir = function() return "." end }
    package.loaded["ui/network/manager"] = network
    package.loaded["ui/uimanager"] = ui
    package.loaded["ui/time"] = {
        boottime_or_monotonic = function() return state.now end,
        s = function(seconds) return math.floor(seconds * 1000000) end,
        to_s = function(fts) return fts / 1000000 end,
    }
    package.loaded["ffi/util"] = {
        runInSubProcess = function(fn)
            local pid = #state.commands + 1
            local execute = os.execute
            os.execute = function(command)
                state.commands[pid] = command:match("^exec /ebrmain/bin/netagent (.-) >> ") or command
                state.running[pid] = resident and resident[state.commands[pid]]
                return 0
            end
            local ok, err = pcall(fn)
            os.execute = execute
            assert(ok, err)
            return pid
        end,
        isSubProcessDone = function(pid) return not state.running[pid] end,
        terminateSubProcess = function(pid)
            state.running[pid] = nil
            state.killed[pid] = true
        end,
    }
    package.loaded["libs/libkoreader-lfs"] = { attributes = function() end }
    package.loaded["ffi/inkview"] = { WiFiPower = function() end }
    package.loaded.logger = { info = function() end, warn = function() end }
    package.loaded.userpatch = { getUpValue = function() end }

    dofile("patches/2-pocketbook-wifi-silent-connect.lua")
    network:turnOnWifi(function() state.completed = state.completed + 1 end, interactive)

    state.network = network
    function state:pollAt(elapsed_us)
        self.now = self.started_at + elapsed_us
        self.ui_tick = self.now
        local poll = assert(self.poll, "connection poll ended prematurely")
        self.poll = nil
        poll()
    end
    return state
end

local joined = startAttempt(false)
joined:pollAt(1787144)
assert(joined.disconnected == 0, "idle time before the cover event must not count towards the deadline")
joined.connected = true
joined:pollAt(2750000)
assert(joined.completed == 1 and joined.disconnected == 0)

local resident = startAttempt(false, { ["net on"] = true, connect_silent = true })
resident:pollAt(500000)
assert(#resident.commands == 1 and resident.commands[1] == "net on")
resident:pollAt(1000000)
assert(resident.running[1] and resident.commands[2] == "connect_silent",
    "association must start even if net on never exits")
resident:pollAt(6000000)
assert(#resident.commands == 2, "do not start a second association while one is running")
resident:pollAt(10000000)
assert(resident.disconnected == 0, "keep waiting while association runs")
assert(resident.commands[3] and resident.commands[3]:find("wscanx", 1, true),
    "dump the network state while the radio is on")
resident:pollAt(30000000)
assert(resident.disconnected == 0)
resident:pollAt(60000000)
assert(resident.disconnected == 1 and resident.running[1] and resident.running[2]
    and next(resident.killed) == nil, "a timeout must not kill netagent")
assert(#resident.commands == 3, "dump once")

-- The next attempt keeps the agent and replaces the leftover association.
resident.now = resident.started_at + 70000000
resident.network:turnOnWifi(nil, false)
resident.started_at = resident.now
assert(resident.killed[2] and not resident.killed[1], "replace the association, never the agent")
resident:pollAt(1000000)
assert(#resident.commands == 4 and resident.commands[4] == "connect_silent")

-- A slow lease outlives the normal budget and connects.
local slow = startAttempt(false, { ["net on"] = true, connect_silent = true })
slow:pollAt(1000000)
slow:pollAt(10000000)
slow:pollAt(20000000)
slow.connected = true
slow:pollAt(20500000)
assert(slow.completed == 1 and slow.disconnected == 0)

-- A failed lease ends the association after about 28 seconds; one retry.
local failed = startAttempt(false, { ["net on"] = true, connect_silent = true })
failed:pollAt(1000000)
failed:pollAt(10000000)
failed.running[2] = nil
failed:pollAt(28000000)
assert(failed.disconnected == 0 and failed.commands[4] == "connect_silent", "retry after a failed lease")
failed:pollAt(40000000)
failed.connected = true
failed:pollAt(40500000)
assert(failed.completed == 1 and failed.disconnected == 0)

-- No retry that could not finish before the cap.
local late = startAttempt(false, { ["net on"] = true, connect_silent = true })
late:pollAt(1000000)
late:pollAt(10000000)
late.running[2] = nil
late:pollAt(45000000)
assert(late.disconnected == 1 and #late.commands == 3, "no retry after LAST_RETRY")

local timed_out = startAttempt(false)
timed_out:pollAt(500000)
assert(timed_out.commands[2] == "connect_silent")
timed_out:pollAt(4499999)
assert(#timed_out.commands == 2)
timed_out:pollAt(4500000)
assert(timed_out.commands[3] == "connect_silent")
timed_out:pollAt(9999999)
assert(timed_out.disconnected == 0 and #timed_out.commands == 3)
timed_out:pollAt(10000000)
assert(timed_out.disconnected == 1 and timed_out.picker_opened == 0 and next(timed_out.killed) == nil)

local awaiting_route = startAttempt(false)
awaiting_route:pollAt(500000)
awaiting_route.associated = true
awaiting_route:pollAt(8000000)
assert(#awaiting_route.commands == 2 and awaiting_route.completed == 0, "allow DHCP time")
awaiting_route.connected = true
awaiting_route:pollAt(9000000)
assert(awaiting_route.completed == 1 and awaiting_route.disconnected == 0)

local cancelled = startAttempt(true)
cancelled:pollAt(500000)
cancelled:pollAt(4500000)
cancelled:pollAt(14999999)
assert(cancelled.picker_opened == 0)
cancelled:pollAt(15000000)
assert(cancelled.picker_opened == 1 and cancelled.disconnected == 1 and cancelled.completed == 0)
io.open = open
print("Connection deadline checks passed")
