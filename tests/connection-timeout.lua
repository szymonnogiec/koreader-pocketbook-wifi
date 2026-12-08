-- Run from the repository root with LuaJIT. KOReader's elapsed clock is FTS
-- (microseconds). scheduleIn and the configured durations take seconds.
local function startAttempt(interactive)
    local state = {
        started_at = 3600000000,
        connected = false,
        disconnected = 0,
        picker_opened = 0,
        completed = 0,
    }
    state.now = state.started_at

    local ui = {}
    function ui:getElapsedTimeSinceBoot() return state.now end
    function ui:scheduleIn(_, fn) state.poll = fn end
    function ui:unschedule(fn)
        if state.poll == fn then state.poll = nil end
    end

    local network = {}
    function network:isConnected() return state.connected end
    function network:isWifiOn() return state.connected end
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
        s = function(seconds) return math.floor(seconds * 1000000) end,
        to_s = function(fts) return fts / 1000000 end,
    }
    package.loaded["ffi/util"] = {
        runInSubProcess = function() return 1 end,
        isSubProcessDone = function() return true end,
        terminateSubProcess = function() end,
    }
    package.loaded["ffi/inkview"] = { WiFiPower = function() end }
    package.loaded.logger = { info = function() end, warn = function() end }
    package.loaded.userpatch = { getUpValue = function() end }

    dofile("patches/2-pocketbook-wifi-silent-connect.lua")
    network:turnOnWifi(function() state.completed = state.completed + 1 end, interactive)

    function state:pollAt(elapsed_us)
        self.now = self.started_at + elapsed_us
        local poll = assert(self.poll, "connection poll ended prematurely")
        self.poll = nil
        poll()
    end
    return state
end

local joined = startAttempt(false)
joined:pollAt(1787144)
assert(joined.disconnected == 0, "a 1.8-second wait is inside the background timeout")
joined.connected = true
joined:pollAt(2750000)
assert(joined.completed == 1 and joined.disconnected == 0)

local timed_out = startAttempt(false)
timed_out:pollAt(9999999)
assert(timed_out.disconnected == 0)
timed_out:pollAt(10000000)
assert(timed_out.disconnected == 1 and timed_out.picker_opened == 0)

local cancelled = startAttempt(true)
cancelled:pollAt(14999999)
assert(cancelled.picker_opened == 0)
cancelled:pollAt(15000000)
assert(cancelled.picker_opened == 1 and cancelled.disconnected == 1 and cancelled.completed == 0)
print("Connection deadline checks passed")
