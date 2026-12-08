-- Run from the repository root with LuaJIT.
local function turnOff(opts)
    local calls = {}
    local elapsed = 0
    local interface_present = opts.initial_interface ~= false
    local associated = interface_present
    local has_netagent = opts.has_netagent ~= false
    local used_inkview = false
    local direct_attempted = false
    local network = { isWifiOn = function() return associated end }
    local keepWifiAlive = function() end

    package.loaded.device = {
        model = opts.model or "PBInkPad4",
        isPocketBook = function() return true end,
    }
    package.loaded["libs/libkoreader-lfs"] = {
        attributes = function(path, attr)
            assert(path == "/ebrmain/bin/netagent" and attr == "mode")
            return has_netagent and "file" or nil
        end,
        dir = function(path)
            assert(path == "/sys/class/net")
            if opts.unknown_after_command and direct_attempted then error("sysfs unavailable") end
            return coroutine.wrap(function()
                coroutine.yield(".")
                coroutine.yield("..")
                coroutine.yield("lo")
                if interface_present then coroutine.yield(opts.interface or "eth0") end
            end)
        end,
    }
    package.loaded["ui/network/manager"] = network
    package.loaded["ui/uimanager"] = {
        unschedule = function(_, fn)
            assert(fn == keepWifiAlive)
            table.insert(calls, "cancel keepalive")
        end,
    }
    package.loaded["ui/time"] = {
        boottime_or_monotonic = function() return elapsed end,
        to_s = function(fts) return fts / 1000000 end,
    }
    package.loaded["ffi/inkview"] = {
        NetDisconnect = function()
            table.insert(calls, "disconnect")
            elapsed = elapsed + 1218621
            associated = opts.stale_association == true
        end,
        WiFiPower = function(on)
            assert(on == 0)
            table.insert(calls, "InkView off")
            elapsed = elapsed + 18633996
            used_inkview = true
            if not has_netagent then interface_present = false end
        end,
        QueryNetwork = function() return associated and 3843 or 3 end,
    }
    package.loaded.logger = { info = function() end, warn = function() end }
    package.loaded.userpatch = { getUpValue = function() return keepWifiAlive end }

    local execute = os.execute
    os.execute = function(command)
        assert(has_netagent and command == "/ebrmain/bin/netagent wifi off")
        table.insert(calls, "netagent off")
        elapsed = elapsed + 100000
        if used_inkview then
            interface_present = false
            associated = false
            return 0
        end
        direct_attempted = true
        if not opts.interface_stays then interface_present = false end
        return opts.direct_status or 0
    end
    local ok, err = pcall(function()
        dofile("patches/2-pocketbook-wifi-off.lua")
        network:turnOffWifi(function()
            assert(not interface_present and not associated, "callback occurred with radio still on")
            table.insert(calls, "callback")
        end)
    end)
    os.execute = execute
    assert(ok, err)
    return table.concat(calls, ", "), elapsed
end

local fast, elapsed = turnOff{}
assert(fast == "cancel keepalive, disconnect, netagent off, callback" and elapsed < 2000000,
    "InkPad 4 should bypass the slow InkView call only after verified radio-off")
assert(turnOff{ interface = "wlan0" } == fast)

local fallback = "cancel keepalive, disconnect, InkView off, netagent off, callback"
local tried_then_fallback = "cancel keepalive, disconnect, netagent off, InkView off, netagent off, callback"
assert(turnOff{ direct_status = 256 } == tried_then_fallback, "failed command requires fallback")
assert(turnOff{ interface_stays = true } == tried_then_fallback, "a live interface requires fallback")
assert(turnOff{ stale_association = true } == tried_then_fallback, "an associated link requires fallback")
assert(turnOff{ unknown_after_command = true } == tried_then_fallback, "unreadable sysfs requires fallback")
assert(turnOff{ model = "PBInkPadColor3" } == fallback, "other models keep the existing power-off sequence")
assert(turnOff{ initial_interface = false } == fallback, "unknown starting state requires fallback")
assert(turnOff{ has_netagent = false } == "cancel keepalive, disconnect, InkView off, callback")

print("PocketBook radio-off checks passed")
