# KOReader PocketBook Wi-Fi patches

Userpatches for KOReader on PocketBook, tested on an Era (FW6), a Verse
(Vivlio) and an Era Lite (fw 6.10), with KOReader 2026.03 and 2026.07. They fix
[koreader/koreader#12705](https://github.com/koreader/koreader/issues/12705)
plus a couple of things around it:

- `2-pocketbook-wifi-off.lua` — "Wi-Fi off" actually powers the radio down.
  Stock KOReader only calls `NetDisconnect()`, which drops the connection but
  leaves the radio on, draining the battery overnight.
- `2-pocketbook-wifi-silent-connect.lua` — connect to a known network in a
  background worker. Starting the agent and associating are separate so a
  resident `net on` process cannot block the connection. Automatic attempts
  get two tries of 10 seconds with a radio power cycle in between. An
  explicit Wi-Fi toggle or BookOrbit sync gets one 15-second try, then the
  system picker. `wifi-connect.log` keeps the netagent output of recent
  attempts. For each failed try it also records processes, agent status,
  the address, routes, ARP table, a ping of the gateway
  and a scan of the networks in range.
- `2-menu-footer-wifi-icon.lua` — Wi-Fi status icon next to the clock/battery
  in the menu footer, based on the actual radio state.
- `2-pocketbook-net-diag.lua` — throwaway probe that dumps the state of the
  network stack to `wifi-diag.txt`. Not needed by the fixes; kept around
  because it's how the netagent commands below were found.
- `2-bookorbit-wifi-cycle.lua` — manages Wi-Fi for manual BookOrbit syncs, the
  outbox when a book closes or the reader goes to sleep, and the position pull
  when a book or the cover opens. Page turns never turn Wi-Fi on. It holds KOReader
  out of standby while the suspend sync runs and applies the configured Wi-Fi
  action after the queue settles. Except after a sleep sync, it keeps the
  connection 10 more seconds first, so closing the cover or opening a book
  right after a sync reuses it instead of cycling the radio. Wi-Fi that
  something else turned on, such as the BookOrbit catalog, is taken over the
  same way when a book or the cover opens or closes. A failed sync is retried
  once before Wi-Fi goes off. If a gesture opens a position prompt, its
  eventual upload can reconnect when the reader confirms. Pending snapshots
  remain in BookOrbit's outbox if the firmware suspends or shuts down before
  the transfer finishes.
  Requires the lifecycle-outbox API (BookOrbit plugin builds from 2026-08-06 on).

## Install

Copy the `.lua` files to `applications/koreader/patches/` on the device
(create the folder if needed) and restart KOReader. Enable/disable them under
Tools → Patch management. Log output ends up in
`applications/koreader/crash.log`.
The netagent output of recent connection attempts is in
`applications/koreader/wifi-connect.log`.

For BookOrbit-managed Wi-Fi, set **Action when Wi-Fi is off** to **Turn on**
and **Action when done with Wi-Fi** to **Turn off** in KOReader. Enable
BookOrbit auto-sync to queue progress on sleep or book close.

Run the regression tests with `luajit tests/connection-timeout.lua` and
`luajit tests/bookorbit-pull.lua`.

## Notes on the PocketBook network stack

Things that took a while to figure out:

- The Wi-Fi teardown is `NetDisconnect()` → `WiFiPower(0)` →
  `netagent wifi off`. All steps are synchronous. `WiFiPower(0)` sometimes
  takes up to 20 seconds on the InkPad 4, but it cannot be skipped there:
  with `netagent wifi off` alone, wpa_supplicant survived the power cycle and
  no network connected afterwards, not even from the firmware's own picker.
  The last step matters on some units where `WiFiPower(0)` alone leaves
  the radio up (issue #1); on others (e.g. Era Lite, fw 6.10) `WiFiPower(0)`
  triggers it by itself, so there it's a no-op.
- `/ebrmain/bin/netagent` is what actually manages the network (it runs
  wpa_supplicant). Besides `net on`/`net off`/`status` it has undocumented
  `connect_silent` and `essid_silent` commands, found with strings(1) on the
  binary.
- The Era Lite (fw 6.10) uses the same netagent machinery unchanged. One
  visible difference: its netagent echoes every invocation
  (`netagent called with parameters < … >`) to stdout, which ends up in
  crash.log — handy for debugging.
- `NetConnectSilent(NULL)` only works while the agent is running: on a cold
  boot it returns NET_ABORTED (-12), but after `netagent net on` the same
  call connects within a few seconds. The old profile APIs
  (`EnumWirelessNetworks()`, `EnumConnections()`) return nothing here, so
  connecting by profile name isn't an option — but it isn't needed either.
- Never read the stdout of `netagent net on`/`connect_silent` to EOF: they
  can stay around as the resident agent, so the read blocks forever and
  freezes the UI. Spawn them in the background and poll `QueryNetwork()`
  instead. `net off` and `status` print and exit, those are fine.
- A failed `connect_silent` runs for about 28 seconds and exits with status
  11. `last_connection_error` in `netagent status` uses the `NET_E*` codes
  from the SDK's `inkview.h`: -36 is `NET_EDHCP` (no lease), -27 is
  `NET_ETIMEOUT`. On the InkPad 4 a second `connect_silent` on the same
  radio session never connected (0 of 14), so the next try powers the radio
  off and on first. Successful connects took at most 8 seconds (48 of 48).
- `connect_silent` runs as root: a kill from KOReader only reaches the
  wrapper, and netagent keeps running. While it runs, `WiFiPower(1)` blocked
  the UI for 18 seconds. The patch therefore never kills it and waits, up to
  25 seconds, for it to exit before powering the radio on or opening the
  picker.
- `isWifiOn()` on PocketBook means "connected", not "radio powered" — the
  radio can be on with `isWifiOn()` false, which is exactly the bug scenario.
  The footer icon therefore also checks IFF_UP on the interface. The Wi-Fi
  interface is called `eth0` on PocketBook, and it disappears entirely when
  the radio is off.
- The SimpleUI plugin replaces `TouchMenu.updateItems` for its quick-settings
  tab without chaining to the original, so a plain wrap misses that tab.
  `userpatch.registerPatchPluginFunc("simpleui", ...)` re-wraps after the
  plugin loads.
- KOReader 2026.03 has no `ffi/inkview` module yet (use `ffi/inkview_h` +
  `ffi.load("inkview")`) and `TouchMenu:updateItems` has a different
  signature than current master. The patches handle both.

## Upstream

The two fixes map onto `NetworkMgr:turnOffWifi`/`turnOnWifi` in
`frontend/device/pocketbook/device.lua`.
