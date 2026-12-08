--[[
Actually power off Wi-Fi on PocketBook (koreader/koreader#12705).

Stock turnOffWifi() only calls NetDisconnect(), which drops the connection
but can leave the radio powered. The InkPad 4 can spend nearly 20 seconds
in the power-off sequence before WiFiPower(0) even reaches netagent.
Call the firmware's wifi off command directly on that model when we can
verify that the kernel removed the wireless interface.

The fallback is NetDisconnect() followed by WiFiPower(0) and netagent wifi off.
The final command matters on units where WiFiPower(0) alone leaves the radio
up (reported by Mark31415 in issue #1). netagent net off disables the network
service globally.
--]]

local Device = require("device")
if not Device:isPocketBook() then return end

local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local time = require("ui/time")
local userpatch = require("userpatch")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")

-- ffi/inkview only exists on master; 2026.03 and older load the lib directly.
local ok, inkview = pcall(require, "ffi/inkview")
if not ok then
    require("ffi/inkview_h")
    inkview = require("ffi").load("inkview")
end

local NETAGENT = "/ebrmain/bin/netagent"
local now = time.boottime_or_monotonic
local is_inkpad4 = Device.model == "PBInkPad4"

-- keepWifiAlive is a local inside the stock initNetworkManager; fish it out
-- so we unschedule the same closure the stock code schedules.
local keepWifiAlive = userpatch.getUpValue(NetworkMgr.turnOnWifi, "keepWifiAlive")

local function hasWifiInterface()
    local ok, present = pcall(function()
        local found = false
        for name in lfs.dir("/sys/class/net") do
            if name == "eth0" or name == "wlan0" then found = true end
        end
        return found
    end)
    if ok then return present end
end

local function netagentWifiOff()
    local started_at = now()
    local status = os.execute(NETAGENT .. " wifi off")
    logger.info("PocketBook Wi-Fi: netagent wifi off completed in", time.to_s(now() - started_at),
        "seconds, status =", status)
    return status == 0 or status == true
end

function NetworkMgr:turnOffWifi(complete_callback)
    if keepWifiAlive then
        UIManager:unschedule(keepWifiAlive)
    end

    local has_netagent = lfs.attributes(NETAGENT, "mode") == "file"
    local try_direct_off = is_inkpad4 and has_netagent and hasWifiInterface() == true
    local started_at = now()
    inkview.NetDisconnect()
    local disconnected_at = now()

    -- Require a successful firmware command and an observed transition.
    -- Losing association alone says nothing about power to the radio.
    local direct_off = try_direct_off and netagentWifiOff()
        and hasWifiInterface() == false and not self:isWifiOn()
    if not direct_off then
        if try_direct_off then
            logger.warn("PocketBook Wi-Fi: direct radio-off unconfirmed, falling back to InkView")
        end
        local power_off_at = now()
        inkview.WiFiPower(0)
        logger.info("PocketBook Wi-Fi: WiFiPower(0) completed in", time.to_s(now() - power_off_at), "seconds")
        if has_netagent then netagentWifiOff() end
    end

    logger.info("PocketBook Wi-Fi: radio-off calls completed in", time.to_s(now() - started_at),
        "seconds, disconnect took", time.to_s(disconnected_at - started_at),
        "seconds, method =", direct_off and "netagent" or "InkView", "QueryNetwork =", inkview.QueryNetwork())

    if complete_callback then
        complete_callback()
    end
end
