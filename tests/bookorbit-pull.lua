-- Run from the repository root with LuaJIT.
-- Checks when the BookOrbit cycle connects to pull the remote position.
local open = io.open
io.open = function(path, ...)
    if path:find("^/sys/class/net/") then return nil end
    return open(path, ...)
end

local tasks = {}
local function runTasks()
    local due = tasks
    tasks = {}
    for _, task in ipairs(due) do
        if not task.cancelled then task.fn(unpack(task.args)) end
    end
end

local ui = {}
function ui:scheduleIn(_, fn, ...)
    table.insert(tasks, { fn = fn, args = { ... } })
end
function ui:unschedule(fn)
    for _, task in ipairs(tasks) do
        if task.fn == fn then task.cancelled = true end
    end
end
function ui:show() end
function ui:close() end
function ui:isWidgetShown() return false end
function ui:forceRePaint() end
local standby_holds = 0
function ui:preventStandby() standby_holds = standby_holds + 1 end
function ui:allowStandby() standby_holds = standby_holds - 1 end

local net = { connected = false, connects = 0, offs = 0 }
function net:isConnected() return self.connected end
function net:isWifiOn() return self.connected end
function net:beforeWifiAction(callback)
    self.connects = self.connects + 1
    self.on_connected = callback
end
function net:enableWifi(callback) self:beforeWifiAction(callback) end
function net:setBeforeActionFlag() end
function net:clearBeforeActionFlag() end
function net:afterWifiAction()
    self.offs = self.offs + 1
    self.connected = false
end
function net:turnOffWifi() end
function net:connect()
    self.connected = true
    self.on_connected()
end

local hook
G_reader_settings = { readSetting = function() return "turn_on" end }
package.loaded.device = {
    hasWifiManager = function() return false end,
    hasWifiToggle = function() return true end,
}
package.loaded["ui/widget/infomessage"] = { new = function(_, t) return t end }
package.loaded["ui/network/manager"] = net
package.loaded["ui/uimanager"] = ui
package.loaded.logger = { info = function() end, warn = function() end }
package.loaded.gettext = function(text) return text end
package.loaded.userpatch = { registerPatchPluginFunc = function(_, fn) hook = fn end }

local coordinator = { busy = false }
function coordinator:isBusy() return self.busy end

local pulls = {}
local plugin = {}
function plugin:isLoggedIn() return true end
function plugin:submitSyncJob(job) job.run() end
function plugin:getSyncCoordinator() return coordinator end
function plugin:requestProgressPull(_, _, source)
    table.insert(pulls, source)
    self:submitSyncJob{ run = function() end }
end
function plugin:getProgress() end
function plugin:updateProgress() end
local outbox = {}
function outbox:nextRetryAt() return self.retry_at end
function plugin:getLifecycleOutbox() return outbox end
function plugin:_onSuspend() end
local drains = {}
function plugin:requestLifecycleOutboxDrain(source, interactive)
    if interactive then table.insert(drains, source) end
end
package.loaded.pluginloader = { getPluginInstance = function() return plugin end }

dofile("patches/2-bookorbit-wifi-cycle.lua")
hook(plugin)
plugin.ui = { document = {} }

-- Opening the cover while offline connects, pulls and turns Wi-Fi off again.
assert(plugin:shouldSkipAutoSyncOffline("resume") == true)
assert(net.connects == 1, "connect to pull on wake")
net:connect()
plugin:requestProgressPull(false, false, "network_connected")
assert(pulls[1] == "network_connected")
coordinator.on_idle()
runTasks()
assert(net.offs == 0, "keep the connection for a moment after the pull")
runTasks()
assert(net.offs == 1, "turn Wi-Fi off after the pull")

-- Closing the cover only pushes.
plugin:requestLifecycleOutboxDrain("suspend", false)
assert(net.connects == 2)
net:connect()
plugin:requestProgressPull(false, false, "network_connected")
assert(#pulls == 1, "no pull for a put-away sync")
runTasks()
assert(net.offs == 2)

-- Opening the cover while the put-away sync is connecting reuses it and pulls.
plugin:requestLifecycleOutboxDrain("suspend", false)
assert(plugin:shouldSkipAutoSyncOffline("resume") == true)
assert(net.connects == 3, "reuse the pending connection")
net:connect()
assert(plugin:shouldSkipAutoSyncOffline("resume") == false)
plugin:requestProgressPull(false, false, "network_connected")
assert(pulls[2] == "network_connected")
runTasks()
assert(net.offs == 3)

-- Opening a book pulls too; the file browser does not.
assert(plugin:shouldSkipAutoSyncOffline("reader_ready") == true and net.connects == 4)
net:connect()
runTasks()
assert(net.offs == 3, "still connected while lingering")

-- Closing the cover right after reuses the connection and then turns it off.
plugin:requestLifecycleOutboxDrain("suspend", false)
assert(net.connects == 4, "no reconnect for a sleep sync seconds later")
runTasks()
assert(net.offs == 4, "a sleep sync turns Wi-Fi off without lingering")

-- The BookOrbit catalog leaves Wi-Fi on. Opening a book pulls over that
-- connection and then turns it off.
net.connected = true
assert(plugin:shouldSkipAutoSyncOffline("reader_ready") == false)
assert(net.connects == 4, "no reconnect while connected")
runTasks()
assert(net.offs == 4, "linger after the pull")
runTasks()
assert(net.offs == 5, "turn off a connection opened elsewhere after opening a book")

-- Closing the cover with such a connection pushes over it and turns it off.
net.connected = true
plugin:requestLifecycleOutboxDrain("suspend", false)
assert(net.connects == 4)
runTasks()
assert(net.offs == 6, "turn off a connection opened elsewhere on sleep")

-- A sleep sync that failed is retried once before Wi-Fi goes off.
outbox.retry_at = 1
plugin:requestLifecycleOutboxDrain("suspend", false)
assert(net.connects == 5)
net:connect()
runTasks()
assert(#drains == 1 and net.offs == 6, "retry a failed sync while still connected")
runTasks()
assert(#drains == 1 and net.offs == 7, "retry only once")
outbox.retry_at = nil

plugin.ui = { document = nil }
assert(plugin:shouldSkipAutoSyncOffline("resume") == true and net.connects == 5)

-- Closing the cover in the file browser keeps the device awake for the sync
-- of the book that was just closed.
plugin:requestLifecycleOutboxDrain("close", false)
assert(net.connects == 6)
plugin:_onSuspend()
assert(standby_holds == 1, "hold standby for a running close sync")
net:connect()
runTasks()
assert(net.offs == 8 and standby_holds == 0, "turn off without lingering and allow sleep")

io.open = open
print("BookOrbit pull checks passed")
