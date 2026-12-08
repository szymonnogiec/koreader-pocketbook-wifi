--[[
Actually power off Wi-Fi on PocketBook (koreader/koreader#12705).

Stock turnOffWifi() only calls NetDisconnect(), which drops the connection
but can leave the radio powered. Disconnect, call WiFiPower(0) and run
netagent wifi off.

Do not skip WiFiPower(0). On an InkPad 4 (fw 6.11), `netagent wifi off`
alone left wpa_supplicant running across the power cycle. After that no
network connected, including from the firmware's own network picker.

The final `netagent wifi off` matters on units where WiFiPower(0) alone can
leave the radio up (reported by Mark31415 in issue #1); on others (e.g. Era
Lite, fw 6.10) WiFiPower(0) already triggers it, so it's a harmless no-op.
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

-- keepWifiAlive is a local inside the stock initNetworkManager; fish it out
-- so we unschedule the same closure the stock code schedules.
local keepWifiAlive = userpatch.getUpValue(NetworkMgr.turnOnWifi, "keepWifiAlive")

function NetworkMgr:turnOffWifi(complete_callback)
    if keepWifiAlive then
        UIManager:unschedule(keepWifiAlive)
    end

    local started_at = now()
    inkview.NetDisconnect()
    local disconnected_at = now()
    inkview.WiFiPower(0)
    if lfs.attributes(NETAGENT, "mode") == "file" then
        os.execute(NETAGENT .. " wifi off")
    end

    logger.info("PocketBook Wi-Fi: radio-off calls completed in", time.to_s(now() - started_at),
        "seconds, disconnect took", time.to_s(disconnected_at - started_at),
        "seconds, QueryNetwork =", inkview.QueryNetwork())

    if complete_callback then
        complete_callback()
    end
end
