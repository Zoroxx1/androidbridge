# AndroidBridge Lag Doctor Report (`20261205_010410`)

- **Mode:** `QUICK (2 min/test)` (`120s` per active test)
- **Link Topology:** **`PHONE_HOTSPOT (swlan0/ap0)`**
- **Phone Model / OS:** `SM-S921E / 17 / 37`
- **State Restored:** `com.androidbridge` re-enabled = `YES` | `AndroidBridgeMac` restored = `YES`
- **Google Drive Mirror:** `LOCAL_ONLY` — Google Drive Desktop mount not found on this Mac; local report kept in reports/ (and .bridge_snapshots/ if present).

## 1. Auto-Analysis & Verdict

- **`T-USB` Verdict:** `SKIPPED (no USB cable serial connected)`
- **`T-WIFI` Verdict:** `STALLED` — `10` true stalls (`91` raw `<30 fps`, longest `3s`), avg `29.1 fps` (median `25.0 fps`), `73` skipped frames across `10` bursts, `3` ping spikes `>100 ms`. *(source median `25.0 fps` video; true stall cutoff `<16.2 fps` or `+skipped`)*
- **`T-WIFI-APP` Verdict:** `NO_FPS_OUTPUT`
- **`T-WIFI-BRIDGE` Verdict:** `SMOOTH` — `0` true stalls (`6` raw `<30 fps`, longest `0s`), avg `28.6 fps` (median `26.0 fps`), `0` skipped frames across `0` bursts, `1` ping spikes `>100 ms`. *(source median `26.0 fps` video; true stall cutoff `<16.9 fps` or `+skipped`)*

### Most Likely Cause
> Insufficient completed Wi-Fi runs to compare T-WIFI vs T-WIFI-APP (check connected wireless ADB serial).

## 2. A1 Standalone Test Summary Table

| Test | Setup | Status | True Stalls (`<30fps`) | Longest Stall | Avg / Med FPS | Skipped Frames | Ping `>100ms` Spikes | Stall Timestamps |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: | :--- |
| `T-USB` | USB cable | `SKIPPED (no USB cable serial connected)` | — | — | — | — | — | — |
| `T-WIFI` | Wireless (<tcp-serial-3b0ebc>) · Mac app QUIT + Phone app DISABLED | `OK (120.3s)` | **10** (`91`) | `3s` | `29.1` / `25.0` | `73` (10 bursts) | `3/5257` | `01:04:23.129` (3s, min 47fps, +10skip), `01:04:28.129` (1s, min 37fps, +13skip), `01:04:44.134` (2s, min 13fps, +23skip), `01:04:49.134` (1s, min 31fps, +3skip), `01:05:00.134` (2s, min 16fps, +10skip), `01:05:10.143` (1s, min 9fps, +14skip) |
| `T-WIFI-APP` | Wireless (<tcp-serial-3b0ebc>) · Mac app QUIT + Phone app ENABLED | `NO_FPS_OUTPUT` | — | — | — | — | — | — |
| `T-WIFI-BRIDGE` | Wireless (<tcp-serial-3b0ebc>) · Mac app RUNNING + Phone app ENABLED | `OK (11.8s)` | **0** (`6`) | `0s` | `28.6` / `26.0` | `0` (0 bursts) | `1/503` | None |

## 3. Stall-to-Timeline Correlation (`[-2.0s .. +0.5s]` Window)

| Test | Stall Window | Len | Min FPS | `+Skipped` | Preceding / Coincident Events (`<= 2.0s` prior) |
| :--- | :--- | ---: | ---: | ---: | :--- |
| `T-WIFI` | `01:04:23.129..01:04:25.130` | `3s` | `47` | `10` | 01:04:21.584 [CODEC_SCRCPY_LOG] D/AndroidRuntime(28066): Calling main entry com.genymobile.scrcpy.Server<br>01:04:21.586 [CODEC_SCRCPY_LOG] I/scrcpy  (28066): Device: [samsung] samsung SM-S921E (Android 17)<br>01:04:21.762 [CODEC_SCRCPY_LOG] I/adbd    (14542): adbd service requested 'reverse:killforward:localabstract:scrcpy_0d217d9c'<br>01:04:21.784 [CODEC_SCRCPY_LOG] D/AndroidRuntime(28079): Calling main entry com.genymobile.scrcpy.CleanUp<br>01:04:21.883 [CODEC_SCRCPY_LOG] I/MediaCodec(28066): Retry enabled for HDCP failure<br>01:04:21.885 [CODEC_SCRCPY_LOG] I/MediaCodec(28066): Retry enabled for HDCP failure<br>01:04:21.990 [CODEC_SCRCPY_LOG] I/MediaCodec(28066): MediaCodec will operate in async mode<br>01:04:21.990 [CODEC_SCRCPY_LOG] I/MediaCodec(28066): media_quality service unavailable, skipping updatePictureProfile |
| `T-WIFI` | `01:04:28.129..01:04:28.129` | `1s` | `37` | `13` | 01:04:27.015 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_STATION_INFO_SWLAN0 ALL<br>01:04:27.016 [WIFI_RADIO_EVENT] I/hostapd ( 7920): sehSendCommand<br>01:04:27.016 [WIFI_RADIO_EVENT] I/hostapd ( 7920): doDriverCommand<br>01:04:27.016 [WIFI_RADIO_EVENT] I/hostapd ( 7920): IHostapd iface swlan0<br>01:04:27.026 [WIFI_RADIO_EVENT] I/hostapd ( 7920): command is GET_STATION_INFO_SWLAN0 ALL,return value is =251<br>01:04:27.143 [SCREEN_POWER] D/PowerManagerService( 2974): [api] setMasterBrightnessLimit : lowerLimit : -1  upperLimit : 1275  brightnessLimitPeriod : 200 (uid: 1000 pid: 7210)<br>01:04:27.144 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: false groupId=0<br>01:04:27.146 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: true groupId=0 |
| `T-WIFI` | `01:04:44.134..01:04:45.134` | `2s` | `13` | `23` | 01:04:42.502 [SCREEN_POWER] D/PowerManagerService( 2974): UserActivityStateListenerState: 0<br>01:04:42.854 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=12639580<br>01:04:45.545 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] SetWakeLockEnableDisable uid = 10345 , disable= true<br>01:04:45.545 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] can not change uid =  10345 |
| `T-WIFI` | `01:04:49.134..01:04:49.134` | `1s` | `31` | `3` | 01:04:47.244 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] SetWakeLockEnableDisable uid = 10345 , disable= false<br>01:04:47.244 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] can not change uid =  10345<br>01:04:47.245 [SCREEN_POWER] D/PowerManagerService( 2974): [api] setMasterBrightnessLimit : lowerLimit : -1  upperLimit : 357  brightnessLimitPeriod : 200 (uid: 1000 pid: 7210)<br>01:04:47.245 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: false groupId=0<br>01:04:47.246 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: true groupId=0<br>01:04:47.906 [SCREEN_POWER] D/PowerManagerService( 2974): UserActivityStateListenerState: 1<br>01:04:48.021 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : touch displayId=0 eventTime=12644748<br>01:04:48.214 [SCREEN_POWER] D/PowerManagerService( 2974): [api] setPowerBoost(L) boost:0, durationMs:0, caller (uid: 1000 pid: 2974) <- m() in com.android.server.display.DisplayManagerService$BinderService$$ExternalSyntheticOutl |
| `T-WIFI` | `01:05:00.134..01:05:02.129` | `2s` | `16` | `10` | 01:04:59.334 [CODEC_SCRCPY_LOG] I/scrcpy  (28066): Device display turned off<br>01:05:00.979 [WIFI_RADIO_EVENT] I/hostapd ( 7920): nl80211: Vendor event: wiphy=1 vendor_id=0x1374 subcmd=182<br>01:05:01.728 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 28066) displayId=0 eventTime=12658456 |
| `T-WIFI` | `01:05:10.143..01:05:10.143` | `1s` | `9` | `14` | 01:05:09.733 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 28066) displayId=0 eventTime=12666460 |

## 4. A2 Network & Wi-Fi RF Telemetry (No Sudo)

- **Mac Active Interface:** `en0` | IP `10.193.138.xxx` | Gateway `10.193.138.xxx`
- **Phone Cast IP:** `10.193.138.xxx`
- **Mac Power Mode:** `lowpowermode         0`
- **Mac Wi-Fi RF (`SPAirPortDataType`):**
  - `PHY Mode: 802.11ax`
  - `Channel: 149 (5GHz, 80MHz)`
  - `Network Type: Infrastructure`
  - `Security: WPA2/WPA3 Personal`
  - `Signal / Noise: -66 dBm / -93 dBm`
  - `Transmit Rate: 51`
  - `MCS Index: 3`
- **Phone Wi-Fi RF (`cmd wifi status` / `dumpsys wifi`):**
  - `Wifi is disabled`
  - `Wifi scanning is only available when wifi is enabled`
  - `SupportedFeatures: [WIFI_FEATURE_INFRA, WIFI_FEATURE_PASSPOINT, WIFI_FEATURE_P2P, WIFI_FEATURE_MOBILE_HOTSPOT, WIFI_FEATURE_AWARE, WIFI_FEATURE_D2D_RTT, WIFI_FEATURE_D2AP_RTT, WIFI_FEATURE_PNO, WIFI_FEATURE_TDLS, WIFI_FEATURE_TDLS_OFFCHANNEL, WIFI_FEATURE_AP_STA, WIFI_FEATURE_LINK_LAYER_STATS, WIFI_FEATURE_RSSI_MONITOR, WIFI_FEATURE_CONFIG_NDO, WIFI_FEATURE_CONTROL_ROAMING, WIFI_FEATURE_TX_POWER_LIMIT, WIFI_FEATURE_WPA3_SAE, WIFI_FEATURE_WPA3_SUITE_B, WIFI_FEATURE_OWE, WIFI_FEATURE_LOW_LATENCY, WIFI_FEATURE_DPP, WIFI_FEATURE_CONNECTED_RAND_MAC, WIFI_FEATURE_AP_RAND_MAC, WIFI_FEATURE_MBO, WIFI_FEATURE_OCE, WIFI_FEATURE_SAE_PK, WIFI_FEATURE_BRIDGED_AP, WIFI_FEATURE_DPP_ENROLLEE_RESPONDER, WIFI_FEATURE_PASSPOINT_TERMS_AND_CONDITIONS, WIFI_FEATURE_SAE_H2E, WIFI_FEATURE_WFD_R2, WIFI_FEATURE_DECORATED_IDENTITY, WIFI_FEATURE_TRUST_ON_FIRST_USE, WIFI_FEATURE_SET_TLS_MINIMUM_VERSION, WIFI_FEATURE_TLS_V1_3, WIFI_FEATURE_DUAL_BAND_SIMULTANEOUS, WIFI_FEATURE_WEP, WIFI_FEATURE_WPA_PERSONAL]`
  - `rec[0]: time=12-04 21:22:50.074 processed=DefaultState org=DisabledState dest=<null> what=CMD_SATELLITE_MODE_CHANGED 0 0 num ClientModeManagers:0 num SoftApManagers:0`
  - `rec[1]: time=12-04 21:22:49.910 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CAPABILITY 1 0 num ClientModeManagers:0 num SoftApManagers:0 SupportedFeatures=2285 MaximumSupportedClientNumber=10 SupportedChannelListIn24g[] SupportedChannelListIn5g[] SupportedChannelListIn6g[] SupportedChannelListIn60g[] mCountryCodeFromDrivernull`
  - `rec[2]: time=12-04 21:22:50.536 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CAPABILITY 1 0 num ClientModeManagers:0 num SoftApManagers:0 SupportedFeatures=2285 MaximumSupportedClientNumber=10 SupportedChannelListIn24g[] SupportedChannelListIn5g[] SupportedChannelListIn6g[] SupportedChannelListIn60g[] mCountryCodeFromDrivernull`
  - `rec[3]: time=12-04 21:22:52.219 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:0 num SoftApManagers:0 ssid = "<SSID-REDACTED>"`
  - `rec[4]: time=12-04 21:22:52.290 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:0 num SoftApManagers:0 ssid = "<SSID-REDACTED>"`
  - `rec[5]: time=12-04 21:22:52.371 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:0 num SoftApManagers:0 ssid = "<SSID-REDACTED>"`
  - `rec[6]: time=12-04 21:23:24.728 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CAPABILITY 1 0 num ClientModeManagers:0 num SoftApManagers:0 SupportedFeatures=2285 MaximumSupportedClientNumber=10 SupportedChannelListIn24g[] SupportedChannelListIn5g[] SupportedChannelListIn6g[] SupportedChannelListIn60g[] mCountryCodeFromDrivernull`
  - `rec[7]: time=12-04 21:23:24.754 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CAPABILITY 1 0 num ClientModeManagers:0 num SoftApManagers:0 SupportedFeatures=2285 MaximumSupportedClientNumber=10 SupportedChannelListIn24g[] SupportedChannelListIn5g[] SupportedChannelListIn6g[] SupportedChannelListIn60g[] mCountryCodeFromDrivernull`
  - `rec[8]: time=12-04 21:24:53.331 processed=DefaultState org=DisabledState dest=<null> what=CMD_AIRPLANE_TOGGLED 0 0 num ClientModeManagers:0 num SoftApManagers:0`
  - `rec[9]: time=12-04 21:24:53.765 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:0 num SoftApManagers:0 ssid = "<SSID-REDACTED>"`
  - `rec[10]: time=12-04 21:24:53.881 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:0 num SoftApManagers:0 ssid = "<SSID-REDACTED>"`
  - `rec[11]: time=12-04 21:24:58.611 processed=DefaultState org=DisabledState dest=<null> what=CMD_AIRPLANE_TOGGLED 0 0 num ClientModeManagers:0 num SoftApManagers:0`
  - `rec[12]: time=12-04 21:24:58.849 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:0 num SoftApManagers:0 ssid = "<SSID-REDACTED>"`
  - `rec[13]: time=12-04 21:25:01.828 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:0 num SoftApManagers:0 ssid = "<SSID-REDACTED>"`
  - `rec[14]: time=12-04 21:50:34.966 processed=DisabledState org=DisabledState dest=EnabledState what=CMD_WIFI_TOGGLED 0 0 num ClientModeManagers:1 num SoftApManagers:0 WorkSource{10052 com.android.systemui}`
  - `rec[15]: time=12-04 21:50:36.453 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CAPABILITY 1 0 num ClientModeManagers:1 num SoftApManagers:0 SupportedFeatures=2285 MaximumSupportedClientNumber=10 SupportedChannelListIn24g[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] SupportedChannelListIn5g[36, 40, 44, 48, 149, 153, 157, 161, 165] SupportedChannelListIn6g[] SupportedChannelListIn60g[] mCountryCodeFromDriverUS`
  - `rec[16]: time=12-04 21:50:36.453 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CAPABILITY 2 0 num ClientModeManagers:1 num SoftApManagers:0 SupportedFeatures=2285 MaximumSupportedClientNumber=10 SupportedChannelListIn24g[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] SupportedChannelListIn5g[36, 40, 44, 48, 149, 153, 157, 161, 165] SupportedChannelListIn6g[] SupportedChannelListIn60g[] mCountryCodeFromDriverUS`
  - `rec[17]: time=12-04 21:50:36.527 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CAPABILITY 1 0 num ClientModeManagers:1 num SoftApManagers:0 SupportedFeatures=2285 MaximumSupportedClientNumber=10 SupportedChannelListIn24g[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] SupportedChannelListIn5g[36, 40, 44, 48, 149, 153, 157, 161, 165] SupportedChannelListIn6g[1, 5, 9, 13, 17, 21, 25, 29, 33, 37, 41, 45, 49, 53, 57, 61, 65, 69, 73, 77, 81, 85, 89, 93] SupportedChannelListIn60g[] mCountryCodeFromDriverIN`
  - `rec[18]: time=12-04 21:50:36.528 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CAPABILITY 2 0 num ClientModeManagers:1 num SoftApManagers:0 SupportedFeatures=2285 MaximumSupportedClientNumber=10 SupportedChannelListIn24g[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] SupportedChannelListIn5g[36, 40, 44, 48, 149, 153, 157, 161, 165] SupportedChannelListIn6g[1, 5, 9, 13, 17, 21, 25, 29, 33, 37, 41, 45, 49, 53, 57, 61, 65, 69, 73, 77, 81, 85, 89, 93] SupportedChannelListIn60g[] mCountryCodeFromDriverIN`
- **`T-WIFI` Ping Probe (`icmp ping -i 0.02 (20 ms)`):** `3` spikes `>100ms`, `3` timeouts out of `5257` probes. `01:04:21.020` (999ms ICMP_TIMEOUT), `01:04:22.119` (999ms ICMP_TIMEOUT), `01:05:07.746` (999ms ICMP_TIMEOUT)
- **`T-WIFI-BRIDGE` Ping Probe (`icmp ping -i 0.02 (20 ms)`):** `1` spikes `>100ms`, `1` timeouts out of `503` probes. `01:08:19.393` (999ms ICMP_TIMEOUT)

## 5. A3 Phone Thermal, Battery & CPU Health

- **`T-WIFI` (22 samples @ 5s):** max `thermalStatus` = `0` (0=NONE, >=2=THROTTLING), battery temp range = `37.5°C .. 39.0°C`, Battery Saver (`low_power`) = `0`, 1-min loadavg sample = `3.91 -> 4.77`
- **`T-WIFI-APP` (18 samples @ 5s):** max `thermalStatus` = `0` (0=NONE, >=2=THROTTLING), battery temp range = `38.4°C .. 38.7°C`, Battery Saver (`low_power`) = `0`, 1-min loadavg sample = `4.71 -> 4.60`
- **`T-WIFI-BRIDGE` (3 samples @ 5s):** max `thermalStatus` = `0` (0=NONE, >=2=THROTTLING), battery temp range = `38.4°C .. 38.4°C`, Battery Saver (`low_power`) = `0`, 1-min loadavg sample = `4.58 -> 4.58`

## 6. A5 State Drift, Binaries & Process Audit

- **`/etc/sudoers.d/androidbridge-awdl`:** `EXISTS`
- **Initial `awdl0` State:** `awdl0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500 | status: active`
- **ADB Daemon Count in `ps`:** `1` (`>1` indicates duplicate competing ADB servers)
- **ADB Version Mismatch Across Paths:** `NO`
  - `/opt/homebrew/bin/adb` -> `Android Debug Bridge version 1.0.41`
  - `~/Library/Android/sdk/platform-tools/adb` -> `Android Debug Bridge version 1.0.41`
- **`scrcpy` Version Mismatch Across Paths:** `NO`
  - `/opt/homebrew/bin/scrcpy` -> `scrcpy 5.0.1 <https://github.com/Genymobile/scrcpy>`
- **Connected ADB Transports (`adb devices -l`):**
```text
List of devices attached
<tcp-serial-3b0ebc>     device product:e1qxins model:SM_S921E device:e1q transport_id:4
```
- **Phone Settings Drift (`adb shell settings get ...`):**
  - `global.adaptive_wifi_enabled` = `null`
  - `global.ble_scan_always_enabled` = `0`
  - `global.enable_freeform_support` = `1`
  - `global.enable_non_resizable_multi_window` = `1`
  - `global.force_desktop_mode_on_external_displays` = `0`
  - `global.low_power` = `0`
  - `global.sem_wifi_ape_enabled` = `null`
  - `global.stay_on_while_plugged_in` = `7`
  - `global.wifi_scan_always_enabled` = `0`
  - `global.wifi_watchdog_poor_network_test_enabled` = `1`
  - `system.nearby_scanning_enabled` = `0`
  - `system.screen_off_timeout` = `300000`
- **Mac `com.androidbridge.mac` Relevant Preferences:**
  - `"cast_control_bar_origin_x" = 471;`
  - `"cast_control_bar_origin_y" = 791;`
  - `"screen_mirror" = 1;`
  - `"settings_cast_bitrate_mbps" = 8;`
  - `"settings_cast_hid_default" = 0;`
  - `"settings_cast_max_fps" = 60;`
  - `"settings_cast_stay_awake" = 1;`
  - `"settings_default_cast_mode" = mirror;`
  - `"settings_dex_dpi" = 160;`
  - `"settings_dex_resolution" = 1920x1080;`
  - `"settings_dex_turn_screen_off" = 1;`
  - `"settings_mirror_audio_forwarding" = 1;`
  - `"settings_mirror_max_dimension" = 0;`
  - `"settings_mirror_turn_screen_off" = 0;`
  - `"settings_round3_cast_restored_v1" = 1;`
  - `"settings_suppress_awdl_wireless" = 0;`

## 7. A4 Merged Timeline Excerpt (Non-Normal Events)

### `T-WIFI` Events
```text
01:04:20.289 [SCREEN_POWER] D/PowerManagerService( 2974): [api] wakeUp (uid: 1000 pid: 2974) eventTime = 12617008
01:04:20.456 [TEST_START] T-WIFI: scrcpy --video-bit-rate=8M --max-fps=60 --keep-active --print-fps
01:04:20.765 [CODEC_SCRCPY_LOG] I/adbd    (14542): adbd service requested 'reverse:forward:localabstract:scrcpy_0d217d9c;tcp:27183'
01:04:20.790 [CODEC_SCRCPY_LOG] I/adbd    (14542): adbd service requested 'shell,v2,TERM=xterm-256color,raw:CLASSPATH=/data/local/tmp/scrcpy-server.jar app_process / com.genymobile.scrcpy.Server 5.0.1 scid=0d217d9c log_level=info vi
01:04:20.972 [WIFI_RADIO_EVENT] I/hostapd ( 7920): nl80211: Vendor event: wiphy=1 vendor_id=0x1374 subcmd=182
01:04:21.020 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
01:04:21.584 [CODEC_SCRCPY_LOG] D/AndroidRuntime(28066): Calling main entry com.genymobile.scrcpy.Server
01:04:21.586 [CODEC_SCRCPY_LOG] I/scrcpy  (28066): Device: [samsung] samsung SM-S921E (Android 17)
01:04:21.762 [CODEC_SCRCPY_LOG] I/adbd    (14542): adbd service requested 'reverse:killforward:localabstract:scrcpy_0d217d9c'
01:04:21.784 [CODEC_SCRCPY_LOG] D/AndroidRuntime(28079): Calling main entry com.genymobile.scrcpy.CleanUp
01:04:21.883 [CODEC_SCRCPY_LOG] I/MediaCodec(28066): Retry enabled for HDCP failure
01:04:21.885 [CODEC_SCRCPY_LOG] I/MediaCodec(28066): Retry enabled for HDCP failure
01:04:21.990 [CODEC_SCRCPY_LOG] I/MediaCodec(28066): MediaCodec will operate in async mode
01:04:21.990 [CODEC_SCRCPY_LOG] I/MediaCodec(28066): media_quality service unavailable, skipping updatePictureProfile
01:04:22.002 [CODEC_SCRCPY_LOG] D/MediaCodec(28066):   }
01:04:22.010 [CODEC_SCRCPY_LOG] I/MediaCodec(28066): media_quality service unavailable, skipping updatePictureProfile
01:04:22.010 [CODEC_SCRCPY_LOG] D/MediaCodec(28066):     int32_t android._encoding-quality-level = 0
01:04:22.010 [CODEC_SCRCPY_LOG] D/MediaCodec(28066):   }
01:04:22.030 [CODEC_SCRCPY_LOG] D/SurfaceFlinger( 1966): Creating virtual display: scrcpy
01:04:22.031 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): createVirtualDisplay:name(scrcpy) uid(1000) token(0xb40000763dce5b50)
01:04:22.031 [CODEC_SCRCPY_LOG] I/DisplayDeviceRepository( 2974): Display device added: DisplayDeviceInfo{"scrcpy": uniqueId="virtual:com.android.shell,2000,scrcpy,16", 1080 x 2340, modeId 24, renderFrameRate 60.0, hasArrSupport fal
01:04:22.035 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: false groupId=0
01:04:22.036 [SCREEN_POWER] D/PowerManagerService( 2974): onDisplayGroupChanged: groupId=0
01:04:22.037 [CODEC_SCRCPY_LOG] I/DisplayDevice( 2974): [22] Layerstack set to 22 for virtual:com.android.shell,2000,scrcpy,16
01:04:22.037 [CODEC_SCRCPY_LOG] W/DisplayDevice( 2974): setProjectionLocked, orientation=0, layerStackRect=Rect(0, 0 - 1080, 2340), displayRect=Rect(0, 0 - 1080, 2340) for virtual:com.android.shell,2000,scrcpy,16
01:04:22.051 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): id=2216 createSurf, flag=84404, Display 22 name="scrcpy"#2216
01:04:22.059 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): RequestedLayer [Display 22 name="scrcpy"#2216] hidden!! flag from(1) --> to(0) // by pid (2974)
01:04:22.059 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [LayerHierarchy{RequestedLayerState{WindowingLayer:0:36#2208 parentId=2216} 5 children}] reparent to LayerHierarchy{RequestedLayerState{Display 22 name="scrcpy"#2216 layerStac
01:04:22.059 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display 22 name="scrcpy"#2216] attach to parent Root
01:04:22.059 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display Overlays#2217] attach to parent LayerHierarchy{RequestedLayerState{Display 22 name="scrcpy"#2216 layerStack=22} 2 children}
01:04:22.059 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Input Overlays#2219] attach to parent LayerHierarchy{RequestedLayerState{Display 22 name="scrcpy"#2216 layerStack=22} 3 children}
01:04:22.059 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Accessibility Overlays#2221] attach to parent LayerHierarchy{RequestedLayerState{Display 22 name="scrcpy"#2216 layerStack=22} 4 children}
01:04:22.067 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display 0 name="Built-in Screen"#31(MirrorRoot)#2223] attach to parent LayerHierarchy{RequestedLayerState{Display 22 name="scrcpy"#2216 layerStack=22} 3 children}
01:04:22.068 [CODEC_SCRCPY_LOG] D/WindowManager( 2974): onDisplayAdded, displayId=22 display=Display id 22: DisplayInfo{"scrcpy", displayId 22, displayGroupId 0, FLAG_PRIVATE, real 1080 x 2340, largest app 2340 x 2340, smallest app 
01:04:22.071 [CODEC_SCRCPY_LOG] I/MediaCodec(28066): setCodecState state(0), called in 6, domain 1, 0
01:04:22.071 [CODEC_SCRCPY_LOG] I/DisplayPowerController[22]( 2974): BrightnessEvent: brt=0.0(0.0%), nits=-1.0, lux=-1.0, reason=manual, strat=FallbackBrightnessStrategy, state=ON, stateReason=MOTION, policy=BRIGHT, flags=, initBrt=
01:04:22.072 [CODEC_SCRCPY_LOG] D/VirtualDisplayAdapter( 2974): Changing state of virtual display scrcpy from UNKNOWN to ON
01:04:22.072 [CODEC_SCRCPY_LOG] D/VirtualDisplayAdapter( 2974): Requesting power mode for display scrcpy to 2
01:04:22.073 [CODEC_SCRCPY_LOG] I/DisplayDeviceRepository( 2974): Display device changed state: "scrcpy", ON
01:04:22.077 [CODEC_SCRCPY_LOG] E/SurfaceFlinger( 1966): [scrcpy] getUniqueId: Invalid operation on virtual display
01:04:22.079 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: true groupId=0
01:04:22.119 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
01:04:22.177 [CODEC_SCRCPY_LOG] D/MediaCodec(28066): keep callback message for reclaim
01:04:22.207 [CODEC_SCRCPY_LOG] I/MediaCodec(28066): setCodecState state(1), called in 6, domain 1, 0
01:04:22.256 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] SetWakeLockEnableDisable uid = 10345 , disable= false
01:04:22.257 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] can not change uid =  10345
01:04:22.839 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=12619565
01:04:23.129 [SCRCPY_FPS_DIP] 47 fps (+4 skipped)
01:04:24.136 [SCRCPY_FPS_DIP] 57 fps (+4 skipped)
01:04:25.125 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=12621851
01:04:25.130 [SCRCPY_FPS_DIP] 53 fps (+2 skipped)
01:04:25.716 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 28066) displayId=0 eventTime=12622444
01:04:25.974 [WIFI_RADIO_EVENT] I/hostapd ( 7920): nl80211: Vendor event: wiphy=1 vendor_id=0x1374 subcmd=182
01:04:27.015 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_STATION_INFO_SWLAN0 ALL
01:04:27.016 [WIFI_RADIO_EVENT] I/hostapd ( 7920): sehSendCommand
01:04:27.016 [WIFI_RADIO_EVENT] I/hostapd ( 7920): doDriverCommand
01:04:27.016 [WIFI_RADIO_EVENT] I/hostapd ( 7920): IHostapd iface swlan0
01:04:27.026 [WIFI_RADIO_EVENT] I/hostapd ( 7920): command is GET_STATION_INFO_SWLAN0 ALL,return value is =251
01:04:27.143 [SCREEN_POWER] D/PowerManagerService( 2974): [api] setMasterBrightnessLimit : lowerLimit : -1  upperLimit : 1275  brightnessLimitPeriod : 200 (uid: 1000 pid: 7210)
01:04:27.144 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: false groupId=0
01:04:27.146 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: true groupId=0
01:04:28.129 [SCRCPY_FPS_DIP] 37 fps (+13 skipped)
01:04:28.267 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] SetWakeLockEnableDisable uid = 10345 , disable= true
01:04:28.267 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] can not change uid =  10345
01:04:28.456 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=12625182
01:04:28.823 [SCREEN_POWER] D/PowerManagerService( 2974): UserActivityStateListenerState: 1
01:04:29.348 [PHONE_LOG] D/ConnectivityService( 2974): Freezing callbacks for UID 10280
01:04:29.533 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=12626259
01:04:29.717 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 28066) displayId=0 eventTime=12626445
01:04:30.595 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other displayId=0 eventTime=12627321
01:04:30.974 [WIFI_RADIO_EVENT] I/hostapd ( 7920): nl80211: Vendor event: wiphy=1 vendor_id=0x1374 subcmd=182
01:04:31.824 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other displayId=0 eventTime=12628551
01:04:32.083 [SCREEN_POWER] D/PowerManagerService( 2974): UserActivityStateListenerState: 0
01:04:32.255 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] SetWakeLockEnableDisable uid = 10345 , disable= false
01:04:32.255 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] can not change uid =  10345
01:04:32.868 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other displayId=0 eventTime=12629595
01:04:33.556 [SCREEN_POWER] D/PowerManagerService( 2974): UserActivityStateListenerState: 1
01:04:33.718 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 28066) displayId=0 eventTime=12630446
01:04:33.820 [CODEC_SCRCPY_LOG] D/MediaCodec(12432): keep callback message for reclaim
01:04:33.837 [CODEC_SCRCPY_LOG] D/MediaCodec(12432): keep callback message for reclaim
01:04:34.132 [SCRCPY_FPS_DIP] 25 fps (+0 skipped)
01:04:34.902 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=12631630
01:04:35.905 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : touch displayId=0 eventTime=12632632
01:04:35.975 [WIFI_RADIO_EVENT] I/hostapd ( 7920): nl80211: Vendor event: wiphy=1 vendor_id=0x1374 subcmd=182
01:04:36.902 [PHONE_LOG] D/ConnectivityService( 2974): requestNetwork for uid/pid:10400/28256 activeRequest: null callbackRequest: 2619 [NetworkRequest [ REQUEST id=2620, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VC
01:04:36.903 [PHONE_LOG] D/ConnectivityService( 2974):    accepting network in place of null for NetworkRequest [ REQUEST id=2620, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VCN_MANAGED&NOT_BANDWIDTH_CONSTRAINED Uid:
01:04:36.904 [PHONE_LOG] D/ConnectivityService( 2974): requestNetwork for uid/pid:10400/28256 activeRequest: null callbackRequest: 2621 [NetworkRequest [ REQUEST id=2622, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VC
01:04:36.906 [PHONE_LOG] D/ConnectivityService( 2974): Rematched networks [computed 0ms] [applied 2ms] [issued 1]
01:04:36.906 [PHONE_LOG] D/ConnectivityService( 2974): NetworkReassignment :
01:04:36.906 [PHONE_LOG] D/ConnectivityService( 2974):   2620 : null → 102
01:04:36.906 [PHONE_LOG] D/ConnectivityService( 2974):    accepting network in place of null for NetworkRequest [ REQUEST id=2622, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VCN_MANAGED&NOT_BANDWIDTH_CONSTRAINED Uid:
01:04:36.910 [PHONE_LOG] D/ConnectivityService( 2974): Rematched networks [computed 0ms] [applied 1ms] [issued 4]
01:04:36.910 [PHONE_LOG] D/ConnectivityService( 2974): NetworkReassignment :
01:04:36.910 [PHONE_LOG] D/ConnectivityService( 2974):   2622 : null → 102
01:04:37.015 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other displayId=0 eventTime=12633742
01:04:37.028 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_STATION_INFO_SWLAN0 ALL
01:04:37.034 [WIFI_RADIO_EVENT] I/hostapd ( 7920): sehSendCommand
01:04:37.034 [WIFI_RADIO_EVENT] I/hostapd ( 7920): doDriverCommand
01:04:37.034 [WIFI_RADIO_EVENT] I/hostapd ( 7920): IHostapd iface swlan0
01:04:37.041 [WIFI_RADIO_EVENT] I/hostapd ( 7920): command is GET_STATION_INFO_SWLAN0 ALL,return value is =251
01:04:37.192 [SCREEN_POWER] D/PowerManagerService( 2974): [api] setMasterBrightnessLimit : lowerLimit : -1  upperLimit : 663  brightnessLimitPeriod : 200 (uid: 1000 pid: 7210)
01:04:37.193 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: false groupId=0
01:04:37.194 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: true groupId=0
01:04:37.719 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 28066) displayId=0 eventTime=12634447
01:04:37.930 [PHONE_LOG] D/ConnectivityService( 2974):  Removing from current network [102 CELLULAR], leaving 222 requests.
01:04:38.025 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other displayId=0 eventTime=12634752
01:04:38.263 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] SetWakeLockEnableDisable uid = 10345 , disable= true
01:04:38.263 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] can not change uid =  10345
01:04:38.587 [PHONE_LOG] D/ConnectivityService( 2974): requestNetwork for uid/pid:10400/28256 activeRequest: null callbackRequest: 2623 [NetworkRequest [ REQUEST id=2624, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VC
01:04:38.593 [PHONE_LOG] D/ConnectivityService( 2974):    accepting network in place of null for NetworkRequest [ REQUEST id=2624, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VCN_MANAGED&NOT_BANDWIDTH_CONSTRAINED Uid:
01:04:38.599 [PHONE_LOG] D/ConnectivityService( 2974): Rematched networks [computed 0ms] [applied 1ms] [issued 5]
01:04:38.599 [PHONE_LOG] D/ConnectivityService( 2974): NetworkReassignment :
01:04:38.599 [PHONE_LOG] D/ConnectivityService( 2974):   2624 : null → 102
01:04:38.904 [PHONE_LOG] D/ConnectivityService( 2974):  Removing from current network [102 CELLULAR], leaving 222 requests.
01:04:39.028 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=12635755
01:04:39.047 [SCREEN_POWER] D/PowerManagerService( 2974): UserActivityStateListenerState: 0
01:04:39.355 [SCREEN_POWER] D/PowerManagerService( 2974): UserActivityStateListenerState: 1
01:04:39.512 [CODEC_SCRCPY_LOG] D/MediaCodec(12432): keep callback message for reclaim
01:04:39.527 [CODEC_SCRCPY_LOG] D/MediaCodec(12432): keep callback message for reclaim
01:04:39.532 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] SetWakeLockEnableDisable uid = 10345 , disable= false
... (+356 additional events omitted)
```
### `T-WIFI-BRIDGE` Events
```text
01:08:10.560 [SCREEN_POWER] D/PowerManagerService( 2974): [api] wakeUp (uid: 1000 pid: 2974) eventTime = 12847286
01:08:10.702 [TEST_START] T-WIFI-BRIDGE: scrcpy --video-bit-rate=8M --max-fps=60 --keep-active --print-fps
01:08:10.916 [CODEC_SCRCPY_LOG] I/adbd    (14542): adbd service requested 'reverse:forward:localabstract:scrcpy_4fc871ce;tcp:27183'
01:08:10.941 [CODEC_SCRCPY_LOG] I/adbd    (14542): adbd service requested 'shell,v2,TERM=xterm-256color,raw:CLASSPATH=/data/local/tmp/scrcpy-server.jar app_process / com.genymobile.scrcpy.Server 5.0.1 scid=4fc871ce log_level=info vi
01:08:10.987 [WIFI_RADIO_EVENT] I/hostapd ( 7920): nl80211: Vendor event: wiphy=1 vendor_id=0x1374 subcmd=182
01:08:11.138 [CODEC_SCRCPY_LOG] D/AndroidRuntime(30950): Calling main entry com.genymobile.scrcpy.Server
01:08:11.139 [CODEC_SCRCPY_LOG] I/scrcpy  (30950): Device: [samsung] samsung SM-S921E (Android 17)
01:08:11.200 [CODEC_SCRCPY_LOG] I/adbd    (14542): adbd service requested 'reverse:killforward:localabstract:scrcpy_4fc871ce'
01:08:11.212 [CODEC_SCRCPY_LOG] I/MediaCodec(30950): Retry enabled for HDCP failure
01:08:11.213 [CODEC_SCRCPY_LOG] I/MediaCodec(30950): Retry enabled for HDCP failure
01:08:11.244 [CODEC_SCRCPY_LOG] I/MediaCodec(30950): MediaCodec will operate in async mode
01:08:11.244 [CODEC_SCRCPY_LOG] I/MediaCodec(30950): media_quality service unavailable, skipping updatePictureProfile
01:08:11.246 [CODEC_SCRCPY_LOG] D/MediaCodec(30950):   }
01:08:11.273 [CODEC_SCRCPY_LOG] D/MediaCodec(30950): keep callback message for reclaim
01:08:11.273 [CODEC_SCRCPY_LOG] I/MediaCodec(30950): media_quality service unavailable, skipping updatePictureProfile
01:08:11.273 [CODEC_SCRCPY_LOG] D/MediaCodec(30950):     int32_t android._encoding-quality-level = 0
01:08:11.273 [CODEC_SCRCPY_LOG] D/MediaCodec(30950):   }
01:08:11.287 [CODEC_SCRCPY_LOG] D/SurfaceFlinger( 1966): Creating virtual display: scrcpy
01:08:11.288 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): createVirtualDisplay:name(scrcpy) uid(1000) token(0xb40000763dc9d190)
01:08:11.288 [CODEC_SCRCPY_LOG] I/DisplayDeviceRepository( 2974): Display device added: DisplayDeviceInfo{"scrcpy": uniqueId="virtual:com.android.shell,2000,scrcpy,20", 2340 x 1080, modeId 28, renderFrameRate 60.0, hasArrSupport fal
01:08:11.290 [SCREEN_POWER] D/PowerManagerService( 2974): onDisplayGroupChanged: groupId=0
01:08:11.290 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: false groupId=0
01:08:11.291 [CODEC_SCRCPY_LOG] I/DisplayDevice( 2974): [26] Layerstack set to 26 for virtual:com.android.shell,2000,scrcpy,20
01:08:11.291 [CODEC_SCRCPY_LOG] W/DisplayDevice( 2974): setProjectionLocked, orientation=0, layerStackRect=Rect(0, 0 - 2340, 1080), displayRect=Rect(0, 0 - 2340, 1080) for virtual:com.android.shell,2000,scrcpy,20
01:08:11.296 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): id=2309 createSurf, flag=84404, Display 26 name="scrcpy"#2309
01:08:11.304 [CODEC_SCRCPY_LOG] D/WindowManager( 2974): onDisplayAdded, displayId=26 display=Display id 26: DisplayInfo{"scrcpy", displayId 26, displayGroupId 0, FLAG_PRIVATE, real 2340 x 1080, largest app 2340 x 2340, smallest app 
01:08:11.305 [CODEC_SCRCPY_LOG] I/DisplayPowerController[26]( 2974): BrightnessEvent: brt=0.0(0.0%), nits=-1.0, lux=-1.0, reason=manual, strat=FallbackBrightnessStrategy, state=ON, stateReason=MOTION, policy=BRIGHT, flags=, initBrt=
01:08:11.305 [CODEC_SCRCPY_LOG] D/VirtualDisplayAdapter( 2974): Changing state of virtual display scrcpy from UNKNOWN to ON
01:08:11.305 [CODEC_SCRCPY_LOG] D/VirtualDisplayAdapter( 2974): Requesting power mode for display scrcpy to 2
01:08:11.306 [CODEC_SCRCPY_LOG] I/DisplayDeviceRepository( 2974): Display device changed state: "scrcpy", ON
01:08:11.306 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: true groupId=0
01:08:11.314 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): RequestedLayer [Display 26 name="scrcpy"#2309] hidden!! flag from(1) --> to(0) // by pid (2974)
01:08:11.315 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display 26 name="scrcpy"#2309] attach to parent Root
01:08:11.315 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Input Overlays#2312] attach to parent LayerHierarchy{RequestedLayerState{Display 26 name="scrcpy"#2309 layerStack=26} 1 children}
01:08:11.315 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Accessibility Overlays#2314] attach to parent LayerHierarchy{RequestedLayerState{Display 26 name="scrcpy"#2309 layerStack=26} 2 children}
01:08:11.315 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display 0 name="Built-in Screen"#31(MirrorRoot)#2316] attach to parent LayerHierarchy{RequestedLayerState{Display 26 name="scrcpy"#2309 layerStack=26} 3 children}
01:08:11.328 [CODEC_SCRCPY_LOG] I/MediaCodec(30950): setCodecState state(0), called in 6, domain 1, 0
01:08:11.351 [CODEC_SCRCPY_LOG] D/AndroidRuntime(30962): Calling main entry com.genymobile.scrcpy.CleanUp
01:08:11.359 [CODEC_SCRCPY_LOG] E/SurfaceFlinger( 1966): [scrcpy] getUniqueId: Invalid operation on virtual display
01:08:11.426 [CODEC_SCRCPY_LOG] I/MediaCodec(30950): setCodecState state(1), called in 6, domain 1, 0
01:08:12.265 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] SetWakeLockEnableDisable uid = 10345 , disable= false
01:08:12.265 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] can not change uid =  10345
01:08:12.374 [SCRCPY_FPS_DIP] 23 fps (+0 skipped)
01:08:13.011 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 30824) displayId=0 eventTime=12849738
01:08:13.375 [SCRCPY_FPS_DIP] 24 fps (+0 skipped)
01:08:13.420 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=12850144
01:08:14.382 [SCRCPY_FPS_DIP] 23 fps (+0 skipped)
01:08:15.173 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 30950) displayId=0 eventTime=12851899
01:08:15.321 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=12852044
01:08:15.989 [WIFI_RADIO_EVENT] I/hostapd ( 7920): nl80211: Vendor event: wiphy=1 vendor_id=0x1374 subcmd=182
01:08:16.375 [SCRCPY_FPS_DIP] 25 fps (+0 skipped)
01:08:17.012 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 30824) displayId=0 eventTime=12853739
01:08:17.394 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_STATION_INFO_SWLAN0 ALL
01:08:17.394 [WIFI_RADIO_EVENT] I/hostapd ( 7920): sehSendCommand
01:08:17.394 [WIFI_RADIO_EVENT] I/hostapd ( 7920): doDriverCommand
01:08:17.394 [WIFI_RADIO_EVENT] I/hostapd ( 7920): IHostapd iface swlan0
01:08:17.401 [WIFI_RADIO_EVENT] I/hostapd ( 7920): command is GET_STATION_INFO_SWLAN0 ALL,return value is =251
01:08:18.034 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=12854760
01:08:18.277 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] SetWakeLockEnableDisable uid = 10345 , disable= true
01:08:18.277 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] can not change uid =  10345
01:08:18.351 [SCREEN_POWER] D/PowerManagerService( 2974): [api] setMasterBrightnessLimit : lowerLimit : -1  upperLimit : 1275  brightnessLimitPeriod : 200 (uid: 1000 pid: 7210)
01:08:18.371 [SCRCPY_FPS_DIP] 24 fps (+0 skipped)
01:08:19.174 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 30950) displayId=0 eventTime=12855901
01:08:19.393 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
01:08:20.154 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=12856879
01:08:20.372 [SCRCPY_FPS_DIP] 27 fps (+0 skipped)
01:08:20.989 [WIFI_RADIO_EVENT] I/hostapd ( 7920): nl80211: Vendor event: wiphy=1 vendor_id=0x1374 subcmd=182
01:08:21.013 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 30824) displayId=0 eventTime=12857740
01:08:21.454 [PHONE_LOG] D/ConnectivityService( 2974): requestNetwork for uid/pid:10400/28256 activeRequest: null callbackRequest: 2647 [NetworkRequest [ REQUEST id=2648, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VC
01:08:21.454 [PHONE_LOG] D/ConnectivityService( 2974):    accepting network in place of null for NetworkRequest [ REQUEST id=2648, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VCN_MANAGED&NOT_BANDWIDTH_CONSTRAINED Uid:
01:08:21.456 [PHONE_LOG] D/ConnectivityService( 2974): Rematched networks [computed 0ms] [applied 0ms] [issued 1]
01:08:21.456 [PHONE_LOG] D/ConnectivityService( 2974): NetworkReassignment :
01:08:21.456 [PHONE_LOG] D/ConnectivityService( 2974):   2648 : null → 102
01:08:21.831 [PHONE_LOG] D/ConnectivityService( 2974):  Removing from current network [102 CELLULAR], leaving 218 requests.
01:08:22.086 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(30950): [c2.android.opus.encoder#703] MediaCodec discarded an unknown buffer
01:08:22.086 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(30950): [c2.android.opus.encoder#703] MediaCodec discarded an unknown buffer
01:08:22.087 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(30950): [c2.android.opus.encoder#703] MediaCodec discarded an unknown buffer
01:08:22.087 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(30950): [c2.android.opus.encoder#703] MediaCodec discarded an unknown buffer
01:08:22.091 [CODEC_SCRCPY_LOG] I/MediaCodec(30950): Codec shutdown complete
01:08:22.101 [CODEC_SCRCPY_LOG] I/MediaCodec(30950): Codec shutdown complete
01:08:22.102 [CODEC_SCRCPY_LOG] I/MediaCodec(30950): unregistered the codeclooper handler for the codec
01:08:22.103 [CODEC_SCRCPY_LOG] I/MediaCodec(30950): unregistered the looper handler
01:08:22.132 [CODEC_SCRCPY_LOG] E/SurfaceFlinger( 1966): ANativeWindow::dequeueBuffer failed for display [scrcpy] with error: -19
01:08:22.132 [CODEC_SCRCPY_LOG] W/SurfaceFlinger( 1966): Dequeuing buffer for display [scrcpy] failed, bailing out of client composition for this frame
01:08:22.134 [CODEC_SCRCPY_LOG] V/VirtualDisplayAdapter( 2974): Release VirtualDisplay scrcpy
01:08:22.135 [CODEC_SCRCPY_LOG] I/MediaCodec(30950): Codec shutdown complete
01:08:22.135 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): destroyVirtualDisplay:name(scrcpy) uid(1000) token(0xb40000763dc9d190)
01:08:22.135 [CODEC_SCRCPY_LOG] D/SurfaceFlinger( 1966): Destroying virtual display: scrcpy
01:08:22.135 [CODEC_SCRCPY_LOG] I/DisplayDeviceRepository( 2974): Display device removed: DisplayDeviceInfo{"scrcpy": uniqueId="virtual:com.android.shell,2000,scrcpy,20", 2340 x 1080, modeId 28, renderFrameRate 60.0, hasArrSupport f
01:08:22.141 [SCREEN_POWER] D/PowerManagerService( 2974): onDisplayGroupChanged: groupId=0
01:08:22.157 [CODEC_SCRCPY_LOG] I/scrcpy  (30962): Cleaning up
01:08:22.158 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [LayerHierarchy{RequestedLayerState{Display 26 name="scrcpy"#2309 layerStack=26} 2 children}] reparent to OffscreenRoot
01:08:22.158 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [LayerHierarchy{RequestedLayerState{Display 26 name="scrcpy"#2309 layerStack=26} 2 children}] RelativeParent to null
01:08:22.159 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): id=2309 Removed Display 26 name="scrcpy"#2309 (160)
01:08:22.163 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): destroyed Display 26 name="scrcpy"#2309 form LifecycleManager
01:08:22.163 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): id=2309 onLayerDestroyed from LayerHierarchyBuilder(RequestedLayerState{Display 26 name="scrcpy"#2309 !handle layerStack=26})
01:08:22.163 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): id=2309 Destroyed Display 26 name="scrcpy"#2309
```

