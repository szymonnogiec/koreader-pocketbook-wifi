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
        aborted = 0,
        power_on = 0,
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
    function network:_abortWifiConnection()
        state.aborted = state.aborted + 1
        self:turnOffWifi()
    end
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
    package.loaded["ffi/inkview"] = {
        WiFiPower = function(on) if on == 1 then state.power_on = state.power_on + 1 end end,
    }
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

-- Neither netagent command ever exits: two tries with a power cycle between.
local resident = startAttempt(false, { ["net on"] = true, connect_silent = true })
resident:pollAt(500000)
assert(#resident.commands == 1 and resident.commands[1] == "net on")
resident:pollAt(1000000)
assert(resident.running[1] and resident.commands[2] == "connect_silent",
    "association must start even if net on never exits")
resident:pollAt(6000000)
assert(#resident.commands == 2, "do not start a second association while one is running")
resident:pollAt(10000000)
assert(resident.commands[3]:find("wscanx", 1, true) and resident.disconnected == 0,
    "dump the network state while the radio is still on")
resident:pollAt(10500000)
assert(resident.disconnected == 1 and resident.power_on == 1, "radio off, then wait for connect_silent")
resident:pollAt(35000000)
assert(resident.power_on == 1, "the radio stays off while connect_silent runs")
resident:pollAt(35500000)
assert(resident.power_on == 2 and resident.aborted == 0, "power on after ASSOCIATION_EXIT_WAIT at the latest")
resident:pollAt(45400000)
assert(resident.aborted == 0, "the second try gets its full budget")
resident:pollAt(45500000)
assert(resident.commands[#resident.commands]:find("wscanx", 1, true))
resident:pollAt(46000000)
assert(resident.aborted == 1 and resident.disconnected == 2 and resident.picker_opened == 0,
    "give up after the second try")
assert(next(resident.killed) == nil, "never kill netagent")

-- connect_silent exits without a connection: the second try starts right away.
local early = startAttempt(false)
early:pollAt(500000)
assert(early.commands[2] == "connect_silent")
early:pollAt(1000000)
early:pollAt(1999999)
assert(#early.commands == 2, "allow a moment for the connection to show up")
early:pollAt(2000000)
assert(early.commands[3]:find("wscanx", 1, true))
early:pollAt(2500000)
assert(early.disconnected == 1 and early.power_on == 2)
early:pollAt(3000000)
assert(early.commands[4] == "net on" and early.commands[5] == "connect_silent")
early.connected = true
early:pollAt(3500000)
assert(early.completed == 1 and early.aborted == 0)

-- Associated and waiting for a route: no early end, the full budget.
local awaiting_route = startAttempt(false)
awaiting_route:pollAt(500000)
awaiting_route.associated = true
awaiting_route:pollAt(8000000)
awaiting_route:pollAt(9500000)
assert(awaiting_route.disconnected == 0 and #awaiting_route.commands == 2, "allow DHCP time")
awaiting_route.connected = true
awaiting_route:pollAt(9900000)
assert(awaiting_route.completed == 1 and awaiting_route.disconnected == 0)

-- An association left over from an interrupted attempt delays the next
-- power-on until it exits.
local leftover = startAttempt(false, { ["net on"] = true, connect_silent = true })
leftover:pollAt(1000000)
leftover.network:turnOffWifi()
leftover.network:turnOnWifi(nil, false)
assert(leftover.power_on == 1, "do not power on while connect_silent runs")
leftover.running[2] = nil
leftover:pollAt(5000000)
assert(leftover.power_on == 2 and next(leftover.killed) == nil)

-- A manual sync gets one 15-second try, then the picker once connect_silent
-- has exited.
local cancelled = startAttempt(true, { ["net on"] = true, connect_silent = true })
cancelled:pollAt(1000000)
cancelled:pollAt(14999999)
assert(cancelled.picker_opened == 0)
cancelled:pollAt(15000000)
cancelled:pollAt(15500000)
assert(cancelled.picker_opened == 0, "no picker while connect_silent runs")
cancelled.running[2] = nil
cancelled:pollAt(16000000)
assert(cancelled.picker_opened == 1 and cancelled.power_on == 1 and cancelled.completed == 0)
assert(cancelled.aborted == 1, "a cancelled picker turns Wi-Fi off")
io.open = open
print("Connection deadline checks passed")
