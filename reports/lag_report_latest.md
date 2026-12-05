# AndroidBridge Lag Doctor Report (`20261205_201234`)

- **Mode:** `QUICK (2 min/test)` (`120s` per active test)
- **Harness Scope:** Standalone `scrcpy --video-bit-rate=8M --max-fps=60 --keep-active --print-fps` diagnostic probe — does **NOT** test AndroidBridge's app-launched `Auto` profile (`hotspot_fast` / `auto_resilient` / `AwdlGuard` / DeX flags).
- **Link Topology:** **`PHONE_HOTSPOT (swlan0/ap0)`**
- **Phone Model / OS:** `SM-S921E / 17 / 37`
- **Google Drive Mirror:** `LOCAL_ONLY` — Google Drive Desktop mount not found on this Mac; local report kept in reports/ (and .bridge_snapshots/ if present).
- **State Restored:** `com.androidbridge` re-enabled = `YES` | `AndroidBridgeMac` restored = `YES`

## 1. Auto-Analysis & Verdict

- **`T-USB` Verdict:** `SKIPPED (no USB cable serial connected)`
- **`T-WIFI` Verdict:** `STALLED` — `105` true stalls (`96` raw `<30 fps`, longest `97s`), avg `18.4 fps` (median `13.0 fps`), `519` skipped frames across `17` bursts, `1716` ping spikes `>100 ms`.
- **`T-WIFI-APP` Verdict:** `STALLED` — `118` true stalls (`117` raw `<30 fps`, longest `118s`), avg `7.5 fps` (median `9.0 fps`), `8` skipped frames across `3` bursts, `460` ping spikes `>100 ms`.
- **`T-WIFI-BRIDGE` Verdict:** `STALLED` — `118` true stalls (`118` raw `<30 fps`, longest `118s`), avg `8.3 fps` (median `8.0 fps`), `0` skipped frames across `0` bursts, `24` ping spikes `>100 ms`.

### Most Likely Cause
> WIRELESS LINK / MAC AWDL0 / HOTSPOT JITTER PROVEN: Even with BOTH apps off, T-WIFI had 105 true stalls (519 skipped frames, 1716 RTT spikes >100ms; T-WIFI-APP=118, T-WIFI-BRIDGE=118), with 5/6 stall episodes coinciding within 2s of >100ms RTT spikes.

## 2. A1 Standalone Test Summary Table

> Standalone `scrcpy` probe flags above do not exercise AndroidBridge's in-app `Auto` launch profile.

| Test | Setup | Status | True Stalls (`<30fps`) | Longest Stall | Avg / Med FPS | Skipped Frames | Ping `>100ms` Spikes | Stall Timestamps |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: | :--- |
| `T-USB` | USB cable | `SKIPPED (no USB cable serial connected)` | — | — | — | — | — | — |
| `T-WIFI` | Wireless (<tcp-serial-3b0ebc>) · Mac app QUIT + Phone app DISABLED | `OK (120.2s)` | **105** (`96`) | `97s` | `18.4` / `13.0` | `519` (17 bursts) | `1716/5288` | `20:12:46.943` (5s, min 23fps, +10skip), `20:12:55.940` (2s, min 22fps, +3skip), `20:13:02.944` (1s, min 27fps, +0skip), `20:13:05.942` (97s, min 0fps, +506skip) |
| `T-WIFI-APP` | Wireless (<tcp-serial-3b0ebc>) · Mac app QUIT + Phone app ENABLED | `OK (120.3s)` | **118** (`117`) | `118s` | `7.5` / `9.0` | `8` (3 bursts) | `460/5355` | `20:14:49.592` (118s, min 0fps, +8skip) |
| `T-WIFI-BRIDGE` | Wireless (<tcp-serial-3b0ebc>) · Mac app RUNNING + Phone app ENABLED | `OK (120.2s)` | **118** (`118`) | `118s` | `8.3` / `8.0` | `0` (0 bursts) | `24/5245` | `20:16:54.690` (118s, min 0fps, +0skip) |

## 3. Stall-to-Timeline Correlation (`[-2.0s .. +0.5s]` Window)

| Test | Stall Window | Len | Min FPS | `+Skipped` | Preceding / Coincident Events (`<= 2.0s` prior) |
| :--- | :--- | ---: | ---: | ---: | :--- |
| `T-WIFI` | `20:12:46.943..20:12:51.940` | `5s` | `23` | `10` | 20:12:45.039 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)<br>20:12:45.064 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)<br>20:12:45.409 [CODEC_SCRCPY_LOG] D/AndroidRuntime(24167): Calling main entry com.genymobile.scrcpy.Server<br>20:12:45.410 [CODEC_SCRCPY_LOG] I/scrcpy  (24167): Device: [samsung] samsung SM-S921E (Android 17)<br>20:12:45.551 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'reverse:killforward:localabstract:scrcpy_041aa10b'<br>20:12:45.551 [CODEC_SCRCPY_LOG] D/AndroidRuntime(24183): Calling main entry com.genymobile.scrcpy.CleanUp<br>20:12:45.625 [CODEC_SCRCPY_LOG] I/MediaCodec(24167): Retry enabled for HDCP failure<br>20:12:45.625 [CODEC_SCRCPY_LOG] I/MediaCodec(24167): Retry enabled for HDCP failure |
| `T-WIFI` | `20:12:55.940..20:12:56.939` | `2s` | `22` | `3` | 20:12:53.977 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=77437378<br>20:12:54.719 [SCREEN_POWER] D/PowerManagerService( 2974): UserActivityStateListenerState: 1<br>20:12:55.105 [SCREEN_POWER] D/PowerManagerService( 2974): [api] setScreenDimDurationOverrideFromWindowManagerInternal: timeoutMillis: -1<br>20:12:55.135 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=77438535<br>20:12:55.585 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)<br>20:12:55.610 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)<br>20:12:55.635 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)<br>20:12:55.660 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms) |
| `T-WIFI` | `20:13:02.944..20:13:02.944` | `1s` | `27` | `0` | 20:13:01.165 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other displayId=0 eventTime=77444564<br>20:13:01.522 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 24167) displayId=0 eventTime=77444923<br>20:13:01.650 [SCREEN_POWER] D/PowerManagerService( 2974): UserActivityStateListenerState: 0<br>20:13:02.433 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other displayId=0 eventTime=77445832 |
| `T-WIFI` | `20:13:05.942..20:14:43.944` | `97s` | `0` | `506` | 20:13:04.931 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other displayId=0 eventTime=77448330<br>20:13:05.527 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 24167) displayId=0 eventTime=77448928<br>20:13:05.930 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_STATION_INFO_SWLAN0 ALL<br>20:13:05.930 [WIFI_RADIO_EVENT] I/hostapd (29615): sehSendCommand<br>20:13:05.930 [WIFI_RADIO_EVENT] I/hostapd (29615): doDriverCommand<br>20:13:05.930 [WIFI_RADIO_EVENT] I/hostapd (29615): IHostapd iface swlan0<br>20:13:05.931 [WIFI_RADIO_EVENT] I/hostapd (29615): command is GET_STATION_INFO_SWLAN0 ALL,return value is =0<br>20:13:05.931 [WIFI_RADIO_EVENT] E/SemHostapdHalAidlImpl( 2974): IHostapd/ISehHostapd.sendHostapdCommand failed: android.os.ServiceSpecificException: Error GET_STATION_INFO_SWLAN0 (code 1) |
| `T-WIFI-APP` | `20:14:49.592..20:16:46.604` | `118s` | `0` | `8` | 20:14:48.018 [CODEC_SCRCPY_LOG] D/AndroidRuntime(25643): Calling main entry com.genymobile.scrcpy.Server<br>20:14:48.020 [CODEC_SCRCPY_LOG] I/scrcpy  (25643): Device: [samsung] samsung SM-S921E (Android 17)<br>20:14:48.189 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'reverse:killforward:localabstract:scrcpy_35855162'<br>20:14:48.190 [CODEC_SCRCPY_LOG] D/AndroidRuntime(25658): Calling main entry com.genymobile.scrcpy.CleanUp<br>20:14:48.345 [CODEC_SCRCPY_LOG] I/MediaCodec(25643): Retry enabled for HDCP failure<br>20:14:48.345 [CODEC_SCRCPY_LOG] I/MediaCodec(25643): Retry enabled for HDCP failure<br>20:14:48.446 [CODEC_SCRCPY_LOG] I/MediaCodec(25643): MediaCodec will operate in async mode<br>20:14:48.447 [CODEC_SCRCPY_LOG] I/MediaCodec(25643): media_quality service unavailable, skipping updatePictureProfile |
| `T-WIFI-BRIDGE` | `20:16:54.690..20:18:52.690` | `118s` | `0` | `0` | 20:16:52.939 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)<br>20:16:52.994 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'reverse:forward:localabstract:scrcpy_7483b608;tcp:27183'<br>20:16:53.017 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'shell,v2,TERM=xterm-256color,raw:CLASSPATH=/data/local/tmp/scrcpy-server.jar app_process / com.genymobile.scrcpy.Server 5.0.1 scid=7483b608 log_level=info vi<br>20:16:53.378 [CODEC_SCRCPY_LOG] D/AndroidRuntime(27046): Calling main entry com.genymobile.scrcpy.Server<br>20:16:53.380 [CODEC_SCRCPY_LOG] I/scrcpy  (27046): Device: [samsung] samsung SM-S921E (Android 17)<br>20:16:53.523 [CODEC_SCRCPY_LOG] I/MediaCodec(27046): Retry enabled for HDCP failure<br>20:16:53.523 [CODEC_SCRCPY_LOG] I/MediaCodec(27046): Retry enabled for HDCP failure<br>20:16:53.523 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'reverse:killforward:localabstract:scrcpy_7483b608' |

## 4. A2 Network & Wi-Fi RF Telemetry (No Sudo)

- **Mac Active Interface:** `en0` | IP `10.193.138.xxx` | Gateway `10.193.138.xxx`
- **Phone Cast IP:** `10.193.138.xxx`
- **Mac Power Mode:** `lowpowermode         0`
- **Mac Wi-Fi RF (`SPAirPortDataType`):**
  - `PHY Mode: 802.11ax`
  - `Channel: 149 (5GHz, 80MHz)`
  - `Network Type: Infrastructure`
  - `Security: WPA2/WPA3 Personal`
  - `Signal / Noise: -34 dBm / -93 dBm`
  - `Transmit Rate: 1200`
  - `MCS Index: 11`
- **Phone Wi-Fi RF (`cmd wifi status` / `dumpsys wifi`):**
  - `Wifi is disabled`
  - `Wifi scanning is always available`
  - `SupportedFeatures: [WIFI_FEATURE_INFRA, WIFI_FEATURE_PASSPOINT, WIFI_FEATURE_P2P, WIFI_FEATURE_MOBILE_HOTSPOT, WIFI_FEATURE_AWARE, WIFI_FEATURE_D2D_RTT, WIFI_FEATURE_D2AP_RTT, WIFI_FEATURE_PNO, WIFI_FEATURE_TDLS, WIFI_FEATURE_TDLS_OFFCHANNEL, WIFI_FEATURE_AP_STA, WIFI_FEATURE_LINK_LAYER_STATS, WIFI_FEATURE_RSSI_MONITOR, WIFI_FEATURE_CONFIG_NDO, WIFI_FEATURE_CONTROL_ROAMING, WIFI_FEATURE_TX_POWER_LIMIT, WIFI_FEATURE_WPA3_SAE, WIFI_FEATURE_WPA3_SUITE_B, WIFI_FEATURE_OWE, WIFI_FEATURE_LOW_LATENCY, WIFI_FEATURE_DPP, WIFI_FEATURE_CONNECTED_RAND_MAC, WIFI_FEATURE_AP_RAND_MAC, WIFI_FEATURE_MBO, WIFI_FEATURE_OCE, WIFI_FEATURE_SAE_PK, WIFI_FEATURE_BRIDGED_AP, WIFI_FEATURE_DPP_ENROLLEE_RESPONDER, WIFI_FEATURE_PASSPOINT_TERMS_AND_CONDITIONS, WIFI_FEATURE_SAE_H2E, WIFI_FEATURE_WFD_R2, WIFI_FEATURE_DECORATED_IDENTITY, WIFI_FEATURE_TRUST_ON_FIRST_USE, WIFI_FEATURE_SET_TLS_MINIMUM_VERSION, WIFI_FEATURE_TLS_V1_3, WIFI_FEATURE_DUAL_BAND_SIMULTANEOUS, WIFI_FEATURE_WEP, WIFI_FEATURE_WPA_PERSONAL]`
  - `rec[0]: time=12-05 11:18:35.743 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CAPABILITY 1 0 num ClientModeManagers:1 num SoftApManagers:1 SupportedFeatures=2285 MaximumSupportedClientNumber=10 SupportedChannelListIn24g[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] SupportedChannelListIn5g[36, 40, 44, 48, 149, 153, 157, 161, 165] SupportedChannelListIn6g[1, 5, 9, 13, 17, 21, 25, 29, 33, 37, 41, 45, 49, 53, 57, 61, 65, 69, 73, 77, 81, 85, 89, 93] SupportedChannelListIn60g[] mCountryCodeFromDriverIN`
  - `rec[1]: time=12-05 11:18:35.743 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CAPABILITY 2 0 num ClientModeManagers:1 num SoftApManagers:1 SupportedFeatures=2285 MaximumSupportedClientNumber=10 SupportedChannelListIn24g[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] SupportedChannelListIn5g[36, 40, 44, 48, 149, 153, 157, 161, 165] SupportedChannelListIn6g[1, 5, 9, 13, 17, 21, 25, 29, 33, 37, 41, 45, 49, 53, 57, 61, 65, 69, 73, 77, 81, 85, 89, 93] SupportedChannelListIn60g[] mCountryCodeFromDriverIN`
  - `rec[2]: time=12-05 11:18:35.768 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:1 num SoftApManagers:1 ssid = "<SSID-REDACTED>"`
  - `rec[3]: time=12-05 11:18:35.779 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:1 num SoftApManagers:1 ssid = "<SSID-REDACTED>"`
  - `rec[4]: time=12-05 11:18:35.811 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:1 num SoftApManagers:1 ssid = "<SSID-REDACTED>"`
  - `rec[5]: time=12-05 11:18:36.233 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:1 num SoftApManagers:1 ssid = "<SSID-REDACTED>"`
  - `rec[6]: time=12-05 11:18:37.063 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:1 num SoftApManagers:1 ssid = "<SSID-REDACTED>"`
  - `rec[7]: time=12-05 11:20:15.539 processed=DefaultState org=EnabledState dest=<null> what=CMD_AIRPLANE_TOGGLED 0 0 num ClientModeManagers:1 num SoftApManagers:1`
  - `rec[8]: time=12-05 11:20:16.234 processed=EnabledState org=EnabledState dest=<null> what=CMD_SET_AP 0 1 num ClientModeManagers:0 num SoftApManagers:0`
  - `rec[9]: time=12-05 11:20:16.239 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:0 num SoftApManagers:0 ssid = "<SSID-REDACTED>"`
  - `rec[10]: time=12-05 11:20:16.239 processed=EnabledState org=EnabledState dest=DisabledState what=CMD_STA_STOPPED 0 0 num ClientModeManagers:0 num SoftApManagers:0`
  - `rec[11]: time=12-05 11:20:16.240 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:0 num SoftApManagers:0 ssid = "<SSID-REDACTED>"`
  - `rec[12]: time=12-05 11:20:16.248 processed=DefaultState org=DisabledState dest=<null> what=CMD_AP_STOPPED 0 0 num ClientModeManagers:0 num SoftApManagers:0`
  - `rec[13]: time=12-05 11:20:16.250 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:0 num SoftApManagers:0 ssid = "<SSID-REDACTED>"`
  - `rec[14]: time=12-05 11:20:16.255 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:0 num SoftApManagers:0 ssid = "<SSID-REDACTED>"`
  - `rec[15]: time=12-05 11:20:16.417 processed=DefaultState org=DisabledState dest=<null> what=CMD_UPDATE_AP_CONFIG 0 0 num ClientModeManagers:0 num SoftApManagers:0 ssid = "<SSID-REDACTED>"`
  - `rec[16]: time=12-05 11:20:19.225 processed=DefaultState org=DisabledState dest=EnabledState what=CMD_AIRPLANE_TOGGLED 0 0 num ClientModeManagers:1 num SoftApManagers:0`
  - `rec[17]: time=12-05 11:20:19.412 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CAPABILITY 1 0 num ClientModeManagers:1 num SoftApManagers:0 SupportedFeatures=2285 MaximumSupportedClientNumber=10 SupportedChannelListIn24g[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] SupportedChannelListIn5g[36, 40, 44, 48, 149, 153, 157, 161, 165] SupportedChannelListIn6g[1, 5, 9, 13, 17, 21, 25, 29, 33, 37, 41, 45, 49, 53, 57, 61, 65, 69, 73, 77, 81, 85, 89, 93] SupportedChannelListIn60g[] mCountryCodeFromDriverIN`
  - `rec[18]: time=12-05 11:20:19.412 processed=DefaultState org=EnabledState dest=<null> what=CMD_UPDATE_AP_CAPABILITY 2 0 num ClientModeManagers:1 num SoftApManagers:0 SupportedFeatures=2285 MaximumSupportedClientNumber=10 SupportedChannelListIn24g[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] SupportedChannelListIn5g[36, 40, 44, 48, 149, 153, 157, 161, 165] SupportedChannelListIn6g[1, 5, 9, 13, 17, 21, 25, 29, 33, 37, 41, 45, 49, 53, 57, 61, 65, 69, 73, 77, 81, 85, 89, 93] SupportedChannelListIn60g[] mCountryCodeFromDriverIN`
- **`T-WIFI` Ping Probe (`icmp ping -i 0.02 (20 ms)`):** `1716` spikes `>100ms`, `372` timeouts out of `5288` probes. `20:12:45.039` (999ms ICMP_TIMEOUT), `20:12:45.064` (999ms ICMP_TIMEOUT), `20:12:55.585` (999ms ICMP_TIMEOUT), `20:12:55.610` (999ms ICMP_TIMEOUT), `20:12:55.635` (999ms ICMP_TIMEOUT), `20:12:55.660` (999ms ICMP_TIMEOUT), `20:12:55.685` (999ms ICMP_TIMEOUT), `20:12:55.710` (999ms ICMP_TIMEOUT), `20:12:55.718` (204ms ICMP), `20:12:55.718` (179ms ICMP), `20:12:55.718` (158ms ICMP), `20:12:55.718` (133ms ICMP), `20:12:55.718` (108ms ICMP), `20:12:56.252` (107ms ICMP), `20:13:06.569` (150ms ICMP) ... *(+1691 middle spikes)* ... `20:14:34.767` (126ms ICMP), `20:14:34.767` (102ms ICMP), `20:14:35.259` (107ms ICMP), `20:14:35.650` (107ms ICMP), `20:14:35.942` (161ms ICMP), `20:14:35.942` (138ms ICMP), `20:14:35.942` (115ms ICMP), `20:14:36.112` (148ms ICMP), `20:14:36.112` (123ms ICMP), `20:14:36.112` (101ms ICMP)
- **`T-WIFI-APP` Ping Probe (`icmp ping -i 0.02 (20 ms)`):** `460` spikes `>100ms`, `282` timeouts out of `5355` probes. `20:14:49.641` (999ms ICMP_TIMEOUT), `20:14:49.665` (999ms ICMP_TIMEOUT), `20:14:49.690` (999ms ICMP_TIMEOUT), `20:14:55.995` (999ms ICMP_TIMEOUT), `20:14:56.020` (999ms ICMP_TIMEOUT), `20:14:56.040` (999ms ICMP_TIMEOUT), `20:14:56.065` (999ms ICMP_TIMEOUT), `20:14:56.087` (999ms ICMP_TIMEOUT), `20:14:56.109` (999ms ICMP_TIMEOUT), `20:14:56.134` (999ms ICMP_TIMEOUT), `20:14:56.157` (999ms ICMP_TIMEOUT), `20:14:56.178` (999ms ICMP_TIMEOUT), `20:14:56.204` (999ms ICMP_TIMEOUT), `20:14:56.225` (999ms ICMP_TIMEOUT), `20:14:56.250` (999ms ICMP_TIMEOUT) ... *(+435 middle spikes)* ... `20:15:39.021` (333ms ICMP), `20:15:39.021` (308ms ICMP), `20:15:39.021` (283ms ICMP), `20:15:39.021` (260ms ICMP), `20:15:39.021` (235ms ICMP), `20:15:39.021` (209ms ICMP), `20:15:39.021` (184ms ICMP), `20:15:39.021` (160ms ICMP), `20:15:39.021` (136ms ICMP), `20:15:39.021` (111ms ICMP)
- **`T-WIFI-BRIDGE` Ping Probe (`icmp ping -i 0.02 (20 ms)`):** `24` spikes `>100ms`, `8` timeouts out of `5245` probes. `20:16:52.939` (999ms ICMP_TIMEOUT), `20:16:54.306` (999ms ICMP_TIMEOUT), `20:16:57.665` (999ms ICMP_TIMEOUT), `20:16:57.690` (999ms ICMP_TIMEOUT), `20:16:57.697` (107ms ICMP), `20:16:57.913` (109ms ICMP), `20:17:00.268` (108ms ICMP), `20:17:01.086` (999ms ICMP_TIMEOUT), `20:17:01.100` (139ms ICMP), `20:17:01.100` (114ms ICMP), `20:17:01.218` (110ms ICMP), `20:17:01.351` (131ms ICMP), `20:17:01.352` (110ms ICMP), `20:17:01.471` (109ms ICMP), `20:17:01.588` (102ms ICMP), `20:17:01.723` (117ms ICMP), `20:17:02.222` (999ms ICMP_TIMEOUT), `20:17:02.245` (999ms ICMP_TIMEOUT), `20:17:02.270` (999ms ICMP_TIMEOUT), `20:17:02.303` (221ms ICMP), `20:17:02.303` (196ms ICMP), `20:17:02.303` (173ms ICMP), `20:17:02.303` (148ms ICMP), `20:17:02.304` (122ms ICMP)

## 5. A3 Phone Thermal, Battery & CPU Health

- **`T-WIFI` (6 samples @ 5s):** max `thermalStatus` = `0` (0=NONE, >=2=THROTTLING), battery temp range = `37.5°C .. 39.9°C`, Battery Saver (`low_power`) = `0`, 1-min loadavg sample = `2.14 -> 4.40`
- **`T-WIFI-APP` (20 samples @ 5s):** max `thermalStatus` = `0` (0=NONE, >=2=THROTTLING), battery temp range = `39.6°C .. 40.1°C`, Battery Saver (`low_power`) = `0`, 1-min loadavg sample = `4.28 -> 4.32`
- **`T-WIFI-BRIDGE` (22 samples @ 5s):** max `thermalStatus` = `0` (0=NONE, >=2=THROTTLING), battery temp range = `39.5°C .. 39.8°C`, Battery Saver (`low_power`) = `0`, 1-min loadavg sample = `4.40 -> 3.54`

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
<tcp-serial-3b0ebc>     device product:e1qxins model:SM_S921E device:e1q transport_id:3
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
  - `global.wifi_scan_always_enabled` = `1`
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
20:12:43.851 [CODEC_SCRCPY_LOG] D/MediaCodec(24658): keep callback message for reclaim
20:12:44.112 [SCREEN_POWER] D/PowerManagerService( 2974): [api] wakeUp (uid: 1000 pid: 2974) eventTime = 77427507
20:12:44.159 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : touch displayId=0 eventTime=77427559
20:12:44.159 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: false groupId=0
20:12:44.161 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: true groupId=0
20:12:44.251 [TEST_START] T-WIFI: scrcpy --video-bit-rate=8M --max-fps=60 --keep-active --print-fps
20:12:44.261 [SCREEN_POWER] D/PowerManagerService( 2974): [api] acquire WakeLock SCREEN_BRIGHT_WAKE_LOCK           'WindowManager/displayId:0' ON_AFTER_RELEASE (uid=1000 isFrozen=false isAttributedUidCached=false pid=2974 ws=Wor
20:12:44.778 [CODEC_SCRCPY_LOG] I/MediaCodec(24658): setCodecState state(1), called in 6, domain 1, 1
20:12:44.842 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'reverse:forward:localabstract:scrcpy_041aa10b;tcp:27183'
20:12:44.879 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'shell,v2,TERM=xterm-256color,raw:CLASSPATH=/data/local/tmp/scrcpy-server.jar app_process / com.genymobile.scrcpy.Server 5.0.1 scid=041aa10b log_level=info vi
20:12:45.039 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:12:45.064 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:12:45.409 [CODEC_SCRCPY_LOG] D/AndroidRuntime(24167): Calling main entry com.genymobile.scrcpy.Server
20:12:45.410 [CODEC_SCRCPY_LOG] I/scrcpy  (24167): Device: [samsung] samsung SM-S921E (Android 17)
20:12:45.551 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'reverse:killforward:localabstract:scrcpy_041aa10b'
20:12:45.551 [CODEC_SCRCPY_LOG] D/AndroidRuntime(24183): Calling main entry com.genymobile.scrcpy.CleanUp
20:12:45.625 [CODEC_SCRCPY_LOG] I/MediaCodec(24167): Retry enabled for HDCP failure
20:12:45.625 [CODEC_SCRCPY_LOG] I/MediaCodec(24167): Retry enabled for HDCP failure
20:12:45.713 [CODEC_SCRCPY_LOG] I/MediaCodec(24167): MediaCodec will operate in async mode
20:12:45.714 [CODEC_SCRCPY_LOG] I/MediaCodec(24167): media_quality service unavailable, skipping updatePictureProfile
20:12:45.740 [CODEC_SCRCPY_LOG] I/MediaCodec(24167): media_quality service unavailable, skipping updatePictureProfile
20:12:45.740 [CODEC_SCRCPY_LOG] D/MediaCodec(24167):   }
20:12:45.741 [CODEC_SCRCPY_LOG] D/MediaCodec(24167):     int32_t android._encoding-quality-level = 0
20:12:45.741 [CODEC_SCRCPY_LOG] D/MediaCodec(24167):   }
20:12:45.752 [CODEC_SCRCPY_LOG] D/SurfaceFlinger( 1966): Creating virtual display: scrcpy
20:12:45.752 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): createVirtualDisplay:name(scrcpy) uid(1000) token(0xb40000763dcb1550)
20:12:45.753 [CODEC_SCRCPY_LOG] I/DisplayDeviceRepository( 2974): Display device added: DisplayDeviceInfo{"scrcpy": uniqueId="virtual:com.android.shell,2000,scrcpy,28", 1080 x 2340, modeId 36, renderFrameRate 60.0, hasArrSupport fal
20:12:45.755 [CODEC_SCRCPY_LOG] I/DisplayDevice( 2974): [34] Layerstack set to 34 for virtual:com.android.shell,2000,scrcpy,28
20:12:45.755 [CODEC_SCRCPY_LOG] W/DisplayDevice( 2974): setProjectionLocked, orientation=0, layerStackRect=Rect(0, 0 - 1080, 2340), displayRect=Rect(0, 0 - 1080, 2340) for virtual:com.android.shell,2000,scrcpy,28
20:12:45.756 [SCREEN_POWER] D/PowerManagerService( 2974): onDisplayGroupChanged: groupId=0
20:12:45.757 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: false groupId=0
20:12:45.770 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): id=11852 createSurf, flag=84404, Display 34 name="scrcpy"#11852
20:12:45.778 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): RequestedLayer [Display 34 name="scrcpy"#11852] hidden!! flag from(1) --> to(0) // by pid (2974)
20:12:45.778 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [LayerHierarchy{RequestedLayerState{WindowingLayer:0:36#11844 parentId=11852} 2 children}] reparent to LayerHierarchy{RequestedLayerState{Display 34 name="scrcpy"#11852 layerS
20:12:45.778 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display 34 name="scrcpy"#11852] attach to parent Root
20:12:45.778 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display Overlays#11853] attach to parent LayerHierarchy{RequestedLayerState{Display 34 name="scrcpy"#11852 layerStack=34} 2 children}
20:12:45.778 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Input Overlays#11855] attach to parent LayerHierarchy{RequestedLayerState{Display 34 name="scrcpy"#11852 layerStack=34} 3 children}
20:12:45.778 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Accessibility Overlays#11857] attach to parent LayerHierarchy{RequestedLayerState{Display 34 name="scrcpy"#11852 layerStack=34} 4 children}
20:12:45.781 [CODEC_SCRCPY_LOG] D/WindowManager( 2974): onDisplayAdded, displayId=34 display=Display id 34: DisplayInfo{"scrcpy", displayId 34, displayGroupId 0, FLAG_PRIVATE, real 1080 x 2340, largest app 2340 x 2340, smallest app 
20:12:45.786 [CODEC_SCRCPY_LOG] I/DisplayPowerController[34]( 2974): BrightnessEvent: brt=0.0(0.0%), nits=-1.0, lux=-1.0, reason=manual, strat=FallbackBrightnessStrategy, state=ON, stateReason=KEY, policy=BRIGHT, flags=, initBrt=NaN
20:12:45.786 [CODEC_SCRCPY_LOG] D/VirtualDisplayAdapter( 2974): Changing state of virtual display scrcpy from UNKNOWN to ON
20:12:45.786 [CODEC_SCRCPY_LOG] D/VirtualDisplayAdapter( 2974): Requesting power mode for display scrcpy to 2
20:12:45.786 [CODEC_SCRCPY_LOG] I/DisplayDeviceRepository( 2974): Display device changed state: "scrcpy", ON
20:12:45.787 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display 0 name="Built-in Screen"#31(MirrorRoot)#11859] attach to parent LayerHierarchy{RequestedLayerState{Display 34 name="scrcpy"#11852 layerStack=34} 3 children}
20:12:45.791 [CODEC_SCRCPY_LOG] E/SurfaceFlinger( 1966): [scrcpy] getUniqueId: Invalid operation on virtual display
20:12:45.849 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : touch displayId=0 eventTime=77429250
20:12:45.893 [CODEC_SCRCPY_LOG] D/SurfaceFlinger( 1966): Setting power mode 2 on virtual display 11529215048336007091 scrcpy
20:12:45.895 [CODEC_SCRCPY_LOG] I/MediaCodec(24167): setCodecState state(0), called in 6, domain 1, 0
20:12:45.897 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: true groupId=0
20:12:45.922 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_STATION_INFO_SWLAN0 ALL
20:12:45.924 [WIFI_RADIO_EVENT] I/hostapd (29615): sehSendCommand
20:12:45.925 [WIFI_RADIO_EVENT] I/hostapd (29615): doDriverCommand
20:12:45.925 [WIFI_RADIO_EVENT] I/hostapd (29615): IHostapd iface swlan0
20:12:45.925 [WIFI_RADIO_EVENT] I/hostapd (29615): command is GET_STATION_INFO_SWLAN0 ALL,return value is =0
20:12:45.925 [WIFI_RADIO_EVENT] E/SemHostapdHalAidlImpl( 2974): IHostapd/ISehHostapd.sendHostapdCommand failed: android.os.ServiceSpecificException: Error GET_STATION_INFO_SWLAN0 (code 1)
20:12:45.954 [CODEC_SCRCPY_LOG] D/MediaCodec(24167): keep callback message for reclaim
20:12:45.963 [CODEC_SCRCPY_LOG] I/MediaCodec(24167): setCodecState state(1), called in 6, domain 1, 0
20:12:46.059 [PHONE_LOG] D/ConnectivityService( 2974): releasing NetworkRequest [ REQUEST id=7847, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VCN_MANAGED&NOT_BANDWIDTH_CONSTRAINED Uid: 10537 RequestorUid: 10537 Reque
20:12:46.060 [PHONE_LOG] D/ConnectivityService( 2974):  Removing from current network [116 CELLULAR], leaving 221 requests.
20:12:46.071 [PHONE_LOG] D/ConnectivityService( 2974): releasing NetworkRequest [ REQUEST id=7850, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VCN_MANAGED&NOT_BANDWIDTH_CONSTRAINED Uid: 10537 RequestorUid: 10537 Reque
20:12:46.071 [PHONE_LOG] D/ConnectivityService( 2974):  Removing from current network [116 CELLULAR], leaving 219 requests.
20:12:46.082 [PHONE_LOG] D/ConnectivityService( 2974): releasing NetworkRequest [ REQUEST id=7845, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VCN_MANAGED&NOT_BANDWIDTH_CONSTRAINED Uid: 5009 RequestorUid: 5009 Request
20:12:46.082 [PHONE_LOG] D/ConnectivityService( 2974):  Removing from current network [116 CELLULAR], leaving 218 requests.
20:12:46.943 [SCRCPY_FPS_DIP] 51 fps (+4 skipped)
20:12:47.444 [WIFI_RADIO_EVENT] I/hostapd (29615): nl80211: Vendor event: wiphy=1 vendor_id=0x1374 subcmd=10
20:12:48.342 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=77431728
20:12:48.850 [SCREEN_POWER] D/PowerManagerService( 2974): UserActivityStateListenerState: 0
20:12:48.942 [SCRCPY_FPS_DIP] 26 fps (+0 skipped)
20:12:49.519 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 24167) displayId=0 eventTime=77432919
20:12:49.944 [SCRCPY_FPS_DIP] 24 fps (+2 skipped)
20:12:50.051 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=77433451
20:12:50.944 [SCRCPY_FPS_DIP] 26 fps (+0 skipped)
20:12:51.471 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : button displayId=0 eventTime=77434871
20:12:51.940 [SCRCPY_FPS_DIP] 23 fps (+4 skipped)
20:12:52.518 [SCREEN_POWER] D/PowerManagerService( 2974): [api] setScreenDimDurationOverrideFromWindowManagerInternal: timeoutMillis: 100000
20:12:52.558 [SCREEN_POWER] D/PowerManagerService( 2974): [api] setPowerBoost(L) boost:0, durationMs:0, caller (uid: 1000 pid: 2974) <- m() in com.android.server.display.DisplayManagerService$BinderService$$ExternalSyntheticOutl
20:12:52.830 [PHONE_LOG] D/ConnectivityService( 2974): Freezing callbacks for UID 10280
20:12:52.926 [SCREEN_POWER] D/PowerManagerService( 2974): [api] release WakeLock SCREEN_BRIGHT_WAKE_LOCK           'WindowManager/displayId:0' ON_AFTER_RELEASE ACQ=-8s664ms (uid=1000 isFrozen=false isAttributedUidCached=false pi
20:12:52.926 [SCREEN_POWER] D/PowerManagerService( 2974): [api] applyWakeLockFlagsOnReleaseLocked : userActivityNoUpdateLocked is called : SCREEN_BRIGHT_WAKE_LOCK           'WindowManager/displayId:0' ON_AFTER_RELEASE DISABLED (
20:12:52.959 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : button displayId=0 eventTime=77436358
20:12:52.980 [CODEC_SCRCPY_LOG] I/MediaCodec(24658): [c2.qti.vp9.decoder] setting surface generation to 25249804
20:12:52.990 [CODEC_SCRCPY_LOG] D/MediaCodec(24658): keep callback message for reclaim
20:12:53.520 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 24167) displayId=0 eventTime=77436921
20:12:53.530 [CODEC_SCRCPY_LOG] I/MediaCodec(24658): [c2.qti.vp9.decoder] setting surface generation to 25249805
20:12:53.536 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(24658): [c2.qti.vp9.decoder#487] MediaCodec discarded an unknown buffer
20:12:53.536 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(24658): [c2.qti.vp9.decoder#487] MediaCodec discarded an unknown buffer
20:12:53.536 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(24658): [c2.qti.vp9.decoder#487] MediaCodec discarded an unknown buffer
20:12:53.536 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(24658): [c2.qti.vp9.decoder#487] MediaCodec discarded an unknown buffer
20:12:53.536 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(24658): [c2.qti.vp9.decoder#487] MediaCodec discarded an unknown buffer
20:12:53.536 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(24658): [c2.qti.vp9.decoder#487] MediaCodec discarded an unknown buffer
20:12:53.536 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(24658): [c2.qti.vp9.decoder#487] MediaCodec discarded an unknown buffer
20:12:53.536 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(24658): [c2.qti.vp9.decoder#487] MediaCodec discarded an unknown buffer
20:12:53.536 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(24658): [c2.qti.vp9.decoder#487] MediaCodec discarded an unknown buffer
20:12:53.536 [CODEC_SCRCPY_LOG] D/CCodecBufferChannel(24658): [c2.qti.vp9.decoder#487] MediaCodec discarded an unknown buffer
20:12:53.572 [CODEC_SCRCPY_LOG] I/MediaCodec(24658): Codec shutdown complete
20:12:53.712 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_STATION_INFO_SWLAN0 ALL
20:12:53.713 [WIFI_RADIO_EVENT] I/hostapd (29615): sehSendCommand
20:12:53.713 [WIFI_RADIO_EVENT] I/hostapd (29615): doDriverCommand
20:12:53.713 [WIFI_RADIO_EVENT] I/hostapd (29615): IHostapd iface swlan0
20:12:53.715 [SCREEN_POWER] D/PowerManagerService( 2974): [api] setMasterBrightnessLimit : lowerLimit : -1  upperLimit : 561  brightnessLimitPeriod : 200 (uid: 1000 pid: 7210)
20:12:53.715 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: false groupId=0
20:12:53.716 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: true groupId=0
20:12:53.716 [WIFI_RADIO_EVENT] I/hostapd (29615): command is GET_STATION_INFO_SWLAN0 ALL,return value is =0
20:12:53.716 [WIFI_RADIO_EVENT] E/SemHostapdHalAidlImpl( 2974): IHostapd/ISehHostapd.sendHostapdCommand failed: android.os.ServiceSpecificException: Error GET_STATION_INFO_SWLAN0 (code 1)
20:12:53.977 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=77437378
20:12:54.719 [SCREEN_POWER] D/PowerManagerService( 2974): UserActivityStateListenerState: 1
20:12:55.105 [SCREEN_POWER] D/PowerManagerService( 2974): [api] setScreenDimDurationOverrideFromWindowManagerInternal: timeoutMillis: -1
20:12:55.135 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=77438535
20:12:55.585 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:12:55.610 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:12:55.635 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:12:55.660 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:12:55.685 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:12:55.710 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:12:55.713 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_FREQ
20:12:55.714 [WIFI_RADIO_EVENT] I/hostapd (29615): sehSendCommand
20:12:55.714 [WIFI_RADIO_EVENT] I/hostapd (29615): doDriverCommand
20:12:55.714 [WIFI_RADIO_EVENT] I/hostapd (29615): IHostapd iface swlan0
20:12:55.718 [PING_RTT_SPIKE] ICMP RTT=204.1 ms (>100 ms)
20:12:55.718 [PING_RTT_SPIKE] ICMP RTT=179.0 ms (>100 ms)
... (+2053 additional events omitted)
```
### `T-WIFI-APP` Events
```text
20:14:46.990 [SCREEN_POWER] D/PowerManagerService( 2974): [api] wakeUp (uid: 1000 pid: 2974) eventTime = 77550386
20:14:47.139 [TEST_START] T-WIFI-APP: scrcpy --video-bit-rate=8M --max-fps=60 --keep-active --print-fps
20:14:47.344 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'reverse:forward:localabstract:scrcpy_35855162;tcp:27183'
20:14:47.366 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'shell,v2,TERM=xterm-256color,raw:CLASSPATH=/data/local/tmp/scrcpy-server.jar app_process / com.genymobile.scrcpy.Server 5.0.1 scid=35855162 log_level=info vi
20:14:48.018 [CODEC_SCRCPY_LOG] D/AndroidRuntime(25643): Calling main entry com.genymobile.scrcpy.Server
20:14:48.020 [CODEC_SCRCPY_LOG] I/scrcpy  (25643): Device: [samsung] samsung SM-S921E (Android 17)
20:14:48.189 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'reverse:killforward:localabstract:scrcpy_35855162'
20:14:48.190 [CODEC_SCRCPY_LOG] D/AndroidRuntime(25658): Calling main entry com.genymobile.scrcpy.CleanUp
20:14:48.345 [CODEC_SCRCPY_LOG] I/MediaCodec(25643): Retry enabled for HDCP failure
20:14:48.345 [CODEC_SCRCPY_LOG] I/MediaCodec(25643): Retry enabled for HDCP failure
20:14:48.446 [CODEC_SCRCPY_LOG] I/MediaCodec(25643): MediaCodec will operate in async mode
20:14:48.447 [CODEC_SCRCPY_LOG] I/MediaCodec(25643): media_quality service unavailable, skipping updatePictureProfile
20:14:48.469 [CODEC_SCRCPY_LOG] D/MediaCodec(25643):   }
20:14:48.484 [CODEC_SCRCPY_LOG] I/MediaCodec(25643): media_quality service unavailable, skipping updatePictureProfile
20:14:48.485 [CODEC_SCRCPY_LOG] D/MediaCodec(25643):     int32_t android._encoding-quality-level = 0
20:14:48.485 [CODEC_SCRCPY_LOG] D/MediaCodec(25643):   }
20:14:48.499 [CODEC_SCRCPY_LOG] D/SurfaceFlinger( 1966): Creating virtual display: scrcpy
20:14:48.499 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): createVirtualDisplay:name(scrcpy) uid(1000) token(0xb40000763dcbffd0)
20:14:48.499 [CODEC_SCRCPY_LOG] I/DisplayDeviceRepository( 2974): Display device added: DisplayDeviceInfo{"scrcpy": uniqueId="virtual:com.android.shell,2000,scrcpy,29", 1080 x 2340, modeId 37, renderFrameRate 60.0, hasArrSupport fal
20:14:48.503 [SCREEN_POWER] D/PowerManagerService( 2974): onDisplayGroupChanged: groupId=0
20:14:48.504 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: false groupId=0
20:14:48.504 [CODEC_SCRCPY_LOG] I/DisplayDevice( 2974): [35] Layerstack set to 35 for virtual:com.android.shell,2000,scrcpy,29
20:14:48.504 [CODEC_SCRCPY_LOG] W/DisplayDevice( 2974): setProjectionLocked, orientation=0, layerStackRect=Rect(0, 0 - 1080, 2340), displayRect=Rect(0, 0 - 1080, 2340) for virtual:com.android.shell,2000,scrcpy,29
20:14:48.516 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): id=11899 createSurf, flag=84404, Display 35 name="scrcpy"#11899
20:14:48.520 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): RequestedLayer [Display 35 name="scrcpy"#11899] hidden!! flag from(1) --> to(0) // by pid (2974)
20:14:48.520 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [WindowingLayer:0:36#11891] attach to parent LayerHierarchy{RequestedLayerState{Display 35 name="scrcpy"#11899 layerStack=35} 1 children}
20:14:48.520 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display 35 name="scrcpy"#11899] attach to parent Root
20:14:48.520 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display Overlays#11900] attach to parent LayerHierarchy{RequestedLayerState{Display 35 name="scrcpy"#11899 layerStack=35} 2 children}
20:14:48.520 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Input Overlays#11902] attach to parent LayerHierarchy{RequestedLayerState{Display 35 name="scrcpy"#11899 layerStack=35} 3 children}
20:14:48.520 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Accessibility Overlays#11904] attach to parent LayerHierarchy{RequestedLayerState{Display 35 name="scrcpy"#11899 layerStack=35} 4 children}
20:14:48.525 [CODEC_SCRCPY_LOG] D/WindowManager( 2974): onDisplayAdded, displayId=35 display=Display id 35: DisplayInfo{"scrcpy", displayId 35, displayGroupId 0, FLAG_PRIVATE, real 1080 x 2340, largest app 2340 x 2340, smallest app 
20:14:48.528 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display 0 name="Built-in Screen"#31(MirrorRoot)#11906] attach to parent LayerHierarchy{RequestedLayerState{Display 35 name="scrcpy"#11899 layerStack=35} 3 children}
20:14:48.538 [CODEC_SCRCPY_LOG] I/DisplayPowerController[35]( 2974): BrightnessEvent: brt=0.0(0.0%), nits=-1.0, lux=-1.0, reason=manual, strat=FallbackBrightnessStrategy, state=ON, stateReason=KEY, policy=BRIGHT, flags=, initBrt=NaN
20:14:48.539 [CODEC_SCRCPY_LOG] D/VirtualDisplayAdapter( 2974): Changing state of virtual display scrcpy from UNKNOWN to ON
20:14:48.539 [CODEC_SCRCPY_LOG] D/VirtualDisplayAdapter( 2974): Requesting power mode for display scrcpy to 2
20:14:48.539 [CODEC_SCRCPY_LOG] I/DisplayDeviceRepository( 2974): Display device changed state: "scrcpy", ON
20:14:48.541 [CODEC_SCRCPY_LOG] E/SurfaceFlinger( 1966): [scrcpy] getUniqueId: Invalid operation on virtual display
20:14:48.548 [CODEC_SCRCPY_LOG] I/MediaCodec(25643): setCodecState state(0), called in 6, domain 1, 0
20:14:48.616 [CODEC_SCRCPY_LOG] D/MediaCodec(25643): keep callback message for reclaim
20:14:48.639 [CODEC_SCRCPY_LOG] D/SurfaceFlinger( 1966): Setting power mode 2 on virtual display 11529215047048849120 scrcpy
20:14:48.647 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: true groupId=0
20:14:48.697 [CODEC_SCRCPY_LOG] I/MediaCodec(25643): setCodecState state(1), called in 6, domain 1, 0
20:14:48.972 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=77552365
20:14:49.368 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] SetWakeLockEnableDisable uid = 10391 , disable= true
20:14:49.368 [SCREEN_POWER] I/PowerManagerService( 2974): [PWL] can not change uid =  10391
20:14:49.592 [SCRCPY_FPS_DIP] 26 fps (+0 skipped)
20:14:49.641 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:49.665 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:49.690 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:49.982 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=77553377
20:14:50.592 [SCRCPY_FPS_DIP] 28 fps (+0 skipped)
20:14:51.592 [SCRCPY_FPS_DIP] 9 fps (+0 skipped)
20:14:52.158 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 25643) displayId=0 eventTime=77555554
20:14:52.570 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=77555964
20:14:52.587 [SCRCPY_FPS_DIP] 2 fps (+0 skipped)
20:14:53.591 [SCRCPY_FPS_DIP] 29 fps (+0 skipped)
20:14:53.774 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_STATION_INFO_SWLAN0 ALL
20:14:53.774 [WIFI_RADIO_EVENT] I/hostapd (29615): sehSendCommand
20:14:53.775 [WIFI_RADIO_EVENT] I/hostapd (29615): doDriverCommand
20:14:53.775 [WIFI_RADIO_EVENT] I/hostapd (29615): IHostapd iface swlan0
20:14:53.775 [WIFI_RADIO_EVENT] I/hostapd (29615): command is GET_STATION_INFO_SWLAN0 ALL,return value is =0
20:14:53.777 [WIFI_RADIO_EVENT] E/SemHostapdHalAidlImpl( 2974): IHostapd/ISehHostapd.sendHostapdCommand failed: android.os.ServiceSpecificException: Error GET_STATION_INFO_SWLAN0 (code 1)
20:14:54.589 [SCRCPY_FPS_DIP] 9 fps (+0 skipped)
20:14:54.871 [PHONE_LOG] D/ConnectivityService( 2974): Freezing callbacks for UID 10280
20:14:55.124 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=77558517
20:14:55.589 [SCRCPY_FPS_DIP] 21 fps (+1 skipped)
20:14:55.970 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_STATION_INFO_SWLAN0 ALL
20:14:55.971 [WIFI_RADIO_EVENT] I/hostapd (29615): sehSendCommand
20:14:55.971 [WIFI_RADIO_EVENT] I/hostapd (29615): doDriverCommand
20:14:55.971 [WIFI_RADIO_EVENT] I/hostapd (29615): IHostapd iface swlan0
20:14:55.971 [WIFI_RADIO_EVENT] I/hostapd (29615): command is GET_STATION_INFO_SWLAN0 ALL,return value is =0
20:14:55.972 [WIFI_RADIO_EVENT] E/SemHostapdHalAidlImpl( 2974): IHostapd/ISehHostapd.sendHostapdCommand failed: android.os.ServiceSpecificException: Error GET_STATION_INFO_SWLAN0 (code 1)
20:14:55.995 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.020 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.040 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.065 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.087 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.109 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.134 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.157 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.163 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 25643) displayId=0 eventTime=77559560
20:14:56.178 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.204 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.225 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.250 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.275 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.300 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.325 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.350 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.375 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.400 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.426 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.450 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.473 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.497 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.522 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.547 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.573 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.592 [SCRCPY_FPS_DIP] 3 fps (+0 skipped)
20:14:56.595 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.619 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.642 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.664 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.689 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.714 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.736 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.758 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.783 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.808 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.833 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.858 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.883 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.908 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.933 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.958 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:56.981 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:57.002 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:57.027 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:57.049 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:14:57.074 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
... (+749 additional events omitted)
```
### `T-WIFI-BRIDGE` Events
```text
20:16:52.828 [TEST_START] T-WIFI-BRIDGE: scrcpy --video-bit-rate=8M --max-fps=60 --keep-active --print-fps
20:16:52.939 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:16:52.994 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'reverse:forward:localabstract:scrcpy_7483b608;tcp:27183'
20:16:53.017 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'shell,v2,TERM=xterm-256color,raw:CLASSPATH=/data/local/tmp/scrcpy-server.jar app_process / com.genymobile.scrcpy.Server 5.0.1 scid=7483b608 log_level=info vi
20:16:53.378 [CODEC_SCRCPY_LOG] D/AndroidRuntime(27046): Calling main entry com.genymobile.scrcpy.Server
20:16:53.380 [CODEC_SCRCPY_LOG] I/scrcpy  (27046): Device: [samsung] samsung SM-S921E (Android 17)
20:16:53.523 [CODEC_SCRCPY_LOG] I/MediaCodec(27046): Retry enabled for HDCP failure
20:16:53.523 [CODEC_SCRCPY_LOG] I/MediaCodec(27046): Retry enabled for HDCP failure
20:16:53.523 [CODEC_SCRCPY_LOG] I/adbd    (16202): adbd service requested 'reverse:killforward:localabstract:scrcpy_7483b608'
20:16:53.552 [CODEC_SCRCPY_LOG] D/AndroidRuntime(27059): Calling main entry com.genymobile.scrcpy.CleanUp
20:16:53.561 [CODEC_SCRCPY_LOG] I/MediaCodec(27046): MediaCodec will operate in async mode
20:16:53.561 [CODEC_SCRCPY_LOG] I/MediaCodec(27046): media_quality service unavailable, skipping updatePictureProfile
20:16:53.564 [CODEC_SCRCPY_LOG] D/MediaCodec(27046):   }
20:16:53.593 [CODEC_SCRCPY_LOG] I/MediaCodec(27046): media_quality service unavailable, skipping updatePictureProfile
20:16:53.594 [CODEC_SCRCPY_LOG] D/MediaCodec(27046):     int32_t android._encoding-quality-level = 0
20:16:53.594 [CODEC_SCRCPY_LOG] D/MediaCodec(27046):   }
20:16:53.605 [CODEC_SCRCPY_LOG] D/SurfaceFlinger( 1966): Creating virtual display: scrcpy
20:16:53.605 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): createVirtualDisplay:name(scrcpy) uid(1000) token(0xb40000763dce50d0)
20:16:53.606 [CODEC_SCRCPY_LOG] I/DisplayDeviceRepository( 2974): Display device added: DisplayDeviceInfo{"scrcpy": uniqueId="virtual:com.android.shell,2000,scrcpy,30", 1080 x 2340, modeId 38, renderFrameRate 60.0, hasArrSupport fal
20:16:53.608 [SCREEN_POWER] D/PowerManagerService( 2974): onDisplayGroupChanged: groupId=0
20:16:53.608 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: false groupId=0
20:16:53.610 [CODEC_SCRCPY_LOG] I/DisplayDevice( 2974): [36] Layerstack set to 36 for virtual:com.android.shell,2000,scrcpy,30
20:16:53.610 [CODEC_SCRCPY_LOG] I/DisplayPowerController[36]( 2974): BrightnessEvent: brt=0.0(0.0%), nits=-1.0, lux=-1.0, reason=manual, strat=FallbackBrightnessStrategy, state=ON, stateReason=KEY, policy=BRIGHT, flags=, initBrt=NaN
20:16:53.610 [CODEC_SCRCPY_LOG] W/DisplayDevice( 2974): setProjectionLocked, orientation=0, layerStackRect=Rect(0, 0 - 1080, 2340), displayRect=Rect(0, 0 - 1080, 2340) for virtual:com.android.shell,2000,scrcpy,30
20:16:53.613 [CODEC_SCRCPY_LOG] D/VirtualDisplayAdapter( 2974): Changing state of virtual display scrcpy from UNKNOWN to ON
20:16:53.613 [CODEC_SCRCPY_LOG] D/VirtualDisplayAdapter( 2974): Requesting power mode for display scrcpy to 2
20:16:53.613 [CODEC_SCRCPY_LOG] I/DisplayDeviceRepository( 2974): Display device changed state: "scrcpy", ON
20:16:53.615 [SCREEN_POWER] D/PowerManagerService( 2974): displayReady: true groupId=0
20:16:53.618 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): id=11915 createSurf, flag=84404, Display 36 name="scrcpy"#11915
20:16:53.620 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display 36 name="scrcpy"#11915] attach to parent Root
20:16:53.620 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display Overlays#11916] attach to parent LayerHierarchy{RequestedLayerState{Display 36 name="scrcpy"#11915} 1 children}
20:16:53.626 [CODEC_SCRCPY_LOG] D/WindowManager( 2974): onDisplayAdded, displayId=36 display=Display id 36: DisplayInfo{"scrcpy", displayId 36, displayGroupId 0, FLAG_PRIVATE, real 1080 x 2340, largest app 2340 x 2340, smallest app 
20:16:53.628 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): RequestedLayer [Display 36 name="scrcpy"#11915] hidden!! flag from(1) --> to(0) // by pid (2974)
20:16:53.628 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Input Overlays#11918] attach to parent LayerHierarchy{RequestedLayerState{Display 36 name="scrcpy"#11915 layerStack=36} 1 children}
20:16:53.628 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Accessibility Overlays#11920] attach to parent LayerHierarchy{RequestedLayerState{Display 36 name="scrcpy"#11915 layerStack=36} 2 children}
20:16:53.628 [CODEC_SCRCPY_LOG] I/SurfaceFlinger( 1966): [Display 0 name="Built-in Screen"#31(MirrorRoot)#11922] attach to parent LayerHierarchy{RequestedLayerState{Display 36 name="scrcpy"#11915 layerStack=36} 3 children}
20:16:53.638 [CODEC_SCRCPY_LOG] E/SurfaceFlinger( 1966): [scrcpy] getUniqueId: Invalid operation on virtual display
20:16:53.639 [CODEC_SCRCPY_LOG] I/MediaCodec(27046): setCodecState state(0), called in 6, domain 1, 0
20:16:53.673 [CODEC_SCRCPY_LOG] D/MediaCodec(27046): keep callback message for reclaim
20:16:53.725 [CODEC_SCRCPY_LOG] I/MediaCodec(27046): setCodecState state(1), called in 6, domain 1, 0
20:16:53.827 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_STATION_INFO_SWLAN0 ALL
20:16:53.827 [WIFI_RADIO_EVENT] I/hostapd (29615): sehSendCommand
20:16:53.827 [WIFI_RADIO_EVENT] I/hostapd (29615): doDriverCommand
20:16:53.827 [WIFI_RADIO_EVENT] I/hostapd (29615): IHostapd iface swlan0
20:16:53.828 [WIFI_RADIO_EVENT] I/hostapd (29615): command is GET_STATION_INFO_SWLAN0 ALL,return value is =0
20:16:53.828 [WIFI_RADIO_EVENT] E/SemHostapdHalAidlImpl( 2974): IHostapd/ISehHostapd.sendHostapdCommand failed: android.os.ServiceSpecificException: Error GET_STATION_INFO_SWLAN0 (code 1)
20:16:54.306 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:16:54.690 [SCRCPY_FPS_DIP] 10 fps (+0 skipped)
20:16:54.747 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=77678161
20:16:55.690 [SCRCPY_FPS_DIP] 1 fps (+0 skipped)
20:16:56.004 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_STATION_INFO_SWLAN0 ALL
20:16:56.004 [WIFI_RADIO_EVENT] I/hostapd (29615): sehSendCommand
20:16:56.004 [WIFI_RADIO_EVENT] I/hostapd (29615): doDriverCommand
20:16:56.004 [WIFI_RADIO_EVENT] I/hostapd (29615): IHostapd iface swlan0
20:16:56.005 [WIFI_RADIO_EVENT] I/hostapd (29615): command is GET_STATION_INFO_SWLAN0 ALL,return value is =0
20:16:56.005 [WIFI_RADIO_EVENT] E/SemHostapdHalAidlImpl( 2974): IHostapd/ISehHostapd.sendHostapdCommand failed: android.os.ServiceSpecificException: Error GET_STATION_INFO_SWLAN0 (code 1)
20:16:56.690 [SCRCPY_FPS_DIP] 9 fps (+0 skipped)
20:16:57.075 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : other, HOVER displayId=0 eventTime=77680490
20:16:57.496 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 27046) displayId=0 eventTime=77680913
20:16:57.665 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:16:57.687 [SCRCPY_FPS_DIP] 27 fps (+0 skipped)
20:16:57.690 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:16:57.697 [PING_RTT_SPIKE] ICMP RTT=107.0 ms (>100 ms)
20:16:57.913 [PING_RTT_SPIKE] ICMP RTT=109.2 ms (>100 ms)
20:16:58.687 [SCRCPY_FPS_DIP] 19 fps (+0 skipped)
20:16:59.690 [SCRCPY_FPS_DIP] 6 fps (+0 skipped)
20:16:59.872 [PHONE_LOG] D/ConnectivityService( 2974): requestNetwork for uid/pid:10537/27172 activeRequest: null callbackRequest: 7891 [NetworkRequest [ REQUEST id=7892, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VC
20:16:59.873 [PHONE_LOG] D/ConnectivityService( 2974):    accepting network in place of null for NetworkRequest [ REQUEST id=7892, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VCN_MANAGED&NOT_BANDWIDTH_CONSTRAINED Uid:
20:16:59.875 [PHONE_LOG] D/ConnectivityService( 2974): Rematched networks [computed 0ms] [applied 1ms] [issued 1]
20:16:59.875 [PHONE_LOG] D/ConnectivityService( 2974): NetworkReassignment :
20:16:59.875 [PHONE_LOG] D/ConnectivityService( 2974):   7892 : null → 116
20:16:59.876 [PHONE_LOG] D/ConnectivityService( 2974): Rematched networks [computed 0ms] [applied 1ms] [issued 0]
20:16:59.876 [PHONE_LOG] D/ConnectivityService( 2974): NetworkReassignment : no changes
20:16:59.947 [PHONE_LOG] D/ConnectivityService( 2974): requestNetwork for uid/pid:10537/27172 activeRequest: null callbackRequest: 7894 [NetworkRequest [ REQUEST id=7895, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VC
20:16:59.948 [PHONE_LOG] D/ConnectivityService( 2974):    accepting network in place of null for NetworkRequest [ REQUEST id=7895, [ Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VCN_MANAGED&NOT_BANDWIDTH_CONSTRAINED Uid:
20:16:59.949 [PHONE_LOG] D/ConnectivityService( 2974): Rematched networks [computed 0ms] [applied 1ms] [issued 1]
20:16:59.949 [PHONE_LOG] D/ConnectivityService( 2974): NetworkReassignment :
20:16:59.949 [PHONE_LOG] D/ConnectivityService( 2974):   7895 : null → 116
20:17:00.084 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivityFromNative : button displayId=0 eventTime=77683500
20:17:00.268 [PING_RTT_SPIKE] ICMP RTT=107.7 ms (>100 ms)
20:17:00.691 [SCRCPY_FPS_DIP] 12 fps (+0 skipped)
20:17:01.086 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:17:01.100 [PING_RTT_SPIKE] ICMP RTT=138.7 ms (>100 ms)
20:17:01.100 [PING_RTT_SPIKE] ICMP RTT=113.7 ms (>100 ms)
20:17:01.218 [PING_RTT_SPIKE] ICMP RTT=110.5 ms (>100 ms)
20:17:01.351 [PING_RTT_SPIKE] ICMP RTT=131.3 ms (>100 ms)
20:17:01.352 [PING_RTT_SPIKE] ICMP RTT=110.1 ms (>100 ms)
20:17:01.471 [PING_RTT_SPIKE] ICMP RTT=109.1 ms (>100 ms)
20:17:01.497 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 27046) displayId=0 eventTime=77684914
20:17:01.576 [PHONE_LOG] D/ConnectivityService( 2974):  Removing from current network [116 CELLULAR], leaving 224 requests.
20:17:01.588 [PING_RTT_SPIKE] ICMP RTT=102.1 ms (>100 ms)
20:17:01.690 [SCRCPY_FPS_DIP] 5 fps (+0 skipped)
20:17:01.723 [PING_RTT_SPIKE] ICMP RTT=116.7 ms (>100 ms)
20:17:02.222 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:17:02.245 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:17:02.270 [PING_RTT_SPIKE] ICMP Request timeout (>100 ms)
20:17:02.303 [PING_RTT_SPIKE] ICMP RTT=221.2 ms (>100 ms)
20:17:02.303 [PING_RTT_SPIKE] ICMP RTT=196.2 ms (>100 ms)
20:17:02.303 [PING_RTT_SPIKE] ICMP RTT=172.5 ms (>100 ms)
20:17:02.303 [PING_RTT_SPIKE] ICMP RTT=147.5 ms (>100 ms)
20:17:02.304 [PING_RTT_SPIKE] ICMP RTT=122.5 ms (>100 ms)
20:17:02.688 [SCRCPY_FPS_DIP] 28 fps (+0 skipped)
20:17:03.691 [SCRCPY_FPS_DIP] 11 fps (+0 skipped)
20:17:03.829 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_STATION_INFO_SWLAN0 ALL
20:17:03.830 [WIFI_RADIO_EVENT] I/hostapd (29615): sehSendCommand
20:17:03.830 [WIFI_RADIO_EVENT] I/hostapd (29615): doDriverCommand
20:17:03.830 [WIFI_RADIO_EVENT] I/hostapd (29615): IHostapd iface swlan0
20:17:03.831 [WIFI_RADIO_EVENT] I/hostapd (29615): command is GET_STATION_INFO_SWLAN0 ALL,return value is =0
20:17:03.831 [WIFI_RADIO_EVENT] E/SemHostapdHalAidlImpl( 2974): IHostapd/ISehHostapd.sendHostapdCommand failed: android.os.ServiceSpecificException: Error GET_STATION_INFO_SWLAN0 (code 1)
20:17:04.691 [SCRCPY_FPS_DIP] 10 fps (+0 skipped)
20:17:05.499 [SCREEN_POWER] D/PowerManagerService( 2974): [api] userActivity : other (uid: 2000 pid: 27046) displayId=0 eventTime=77688915
20:17:05.690 [SCRCPY_FPS_DIP] 6 fps (+0 skipped)
20:17:06.007 [WIFI_RADIO_EVENT] D/SemHostapdHalAidlImpl( 2974): ISehHostapd command: GET_STATION_INFO_SWLAN0 ALL
20:17:06.007 [WIFI_RADIO_EVENT] I/hostapd (29615): sehSendCommand
20:17:06.008 [WIFI_RADIO_EVENT] I/hostapd (29615): doDriverCommand
20:17:06.008 [WIFI_RADIO_EVENT] I/hostapd (29615): IHostapd iface swlan0
20:17:06.008 [WIFI_RADIO_EVENT] I/hostapd (29615): command is GET_STATION_INFO_SWLAN0 ALL,return value is =0
20:17:06.008 [WIFI_RADIO_EVENT] E/SemHostapdHalAidlImpl( 2974): IHostapd/ISehHostapd.sendHostapdCommand failed: android.os.ServiceSpecificException: Error GET_STATION_INFO_SWLAN0 (code 1)
20:17:06.688 [SCRCPY_FPS_DIP] 7 fps (+0 skipped)
20:17:07.693 [SCRCPY_FPS_DIP] 9 fps (+0 skipped)
... (+298 additional events omitted)
```

