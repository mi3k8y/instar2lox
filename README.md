# instar2lox - INSTAR Full HD cameras for LoxBerry / Loxone

LoxBerry plugin to monitor, manage and integrate INSTAR Full HD (1080p) IP cameras with a Loxone Miniserver.

> **Tested on INSTAR Full HD 9 series cameras** (IN-9008 Full HD, firmware V4.1.2.48, WebUI 3.3),
> running 10 cameras in parallel. Other INSTAR Full HD models use the same HTTP API and should work,
> but are not tested. 2K+ / 4K cameras are **not** supported.
>
> **Works with MQTT:** camera alarms are received through the LoxBerry MQTT broker
> (`instar/#`) and forwarded to Loxone as UDP pulses. The plugin configures the MQTT settings
> in all cameras for you. Requires the LoxBerry MQTT broker (MQTT Gateway).

## Features

- **Camera discovery** - scans the LoxBerry subnet and adds all INSTAR cameras that accept the common login.
- **Overview** - model, firmware / WebUI version, uptime, SD card state, reboot plan, last alarm.
- **Monitoring** - offline detection (with grace period after reboots) and firmware currency
  (per-model target version, or the newest version found among your own cameras).
- **Reboots** - manual (single / all) and scheduled per camera: daily, weekly or monthly.
- **Bulk settings** - change settings on many cameras at once without touching CGI commands:
  alarm schedule (e.g. night only), alarm actions, motion zones and sensitivity, PIR, sound detection,
  SD card recording / auto-delete / format, e-mail and FTP, INSTAR Cloud upload, IR / day-night mode,
  image, OSD, status LEDs, NTP, time zone, UPnP, P2P. A matrix shows the current values of all cameras
  and highlights differences.
- **MQTT alarms** - writes the LoxBerry broker settings into the cameras, listens on `instar/#`,
  maps each camera by MQTT ID, client ID or MAC, and forwards alarms to Loxone as UDP pulses
  with a per-camera cool-down. Per camera you choose which alarm areas are forwarded (e.g. a road area
  used only for licence plate recordings in the cloud does not raise an alarm in Loxone). The Cameras tab
  shows the areas active in each camera and warns when they differ from the forwarded areas. Shows broker connection state, client IDs and duplicate IDs.
- **Cloud AI (object detection)** - optional. Reads the INSTAR Cloud analysis of uploaded alarm videos
  and sends `instar2lox.<id>.person` (and/or `.vehicle`, `.animal`) only for verified objects; cloud
  false alarms (wind, rain, light) are never forwarded. Polls the cloud API, so no port forwarding is
  needed. Arrives after upload and analysis (typically 20-60 s). Requires an INSTAR Cloud account.
  Polling is adaptive (60 s idle, 3 s after an alarm of an assigned camera) to keep API calls low.
  **Licence plates:** a list of watched plates (`1AB2345 = tesla`) gives one Loxone input per car,
  `instar2lox.plate.tesla`, pulsed when the cloud recognises that plate (needs plate recognition in the
  INSTAR Cloud tariff). If the cloud ignores the plate filter, nothing is sent.
- **Local AI (object detection on LoxBerry)** - optional, no cloud. After an MQTT alarm the plugin fetches up to
  five still images from the camera and looks for persons, vehicles and animals with a bundled detector
  (NanoDet-m on ncnn, static binary, no extra packages). Sends `instar2lox.<id>.local_person` (and/or
  `.local_vehicle`, `.local_animal`) with the confidence in % only when an object is found - typically 1-5 s after
  the alarm. Per camera on/off, minimum confidence, **Test now** with the analysed image and boxes in the web UI.
  A **change check** against a reference image of the camera ignores things that are always there (a shrub or a
  chair that the network takes for a person).
  Less accurate than the INSTAR Cloud, weaker in infrared night images and for distant objects.
- **Loxone** - generated Virtual UDP Input template. UDP is sent only on change; 0 always means OK.

## UDP commands (Virtual UDP Input, default port 7088)

| Command | Meaning |
|---|---|
| `instar2lox.<id>.offline` | 1 = camera not reachable |
| `instar2lox.<id>.outdated` | 1 = firmware outdated |
| `instar2lox.<id>.alarm` | alarm pulse, value = trigger (1-4 zone, 5 PIR, 6 sound, 7-10 zone + PIR) |
| `instar2lox.<id>.person` | pulse 1 = INSTAR Cloud detected a person (also `.vehicle`, `.animal` if enabled) |
| `instar2lox.<id>.local_person` | pulse, value = confidence in % that LoxBerry found a person in the camera image (also `.local_vehicle`, `.local_animal` if enabled) |
| `instar2lox.plate.<name>` | pulse 1 = INSTAR Cloud recognised a watched licence plate |
| `instar2lox.offline_count` | number of offline cameras |
| `instar2lox.outdated_count` | number of cameras with outdated firmware |

## Installation

1. Download the ZIP from the latest release.
2. LoxBerry -> Plugin Management -> Install.
3. Settings: enter the common camera login and choose the Miniserver.
4. Cameras: **Search network for cameras** -> **Add all**.
5. MQTT & Alarms: **Configure all cameras** (requires the LoxBerry MQTT broker).
6. Loxone: download the VIU template, import it in Loxone Config.
7. Optional: set up Cloud AI (see below).

## Cloud AI (optional)

1. Add the cameras in your INSTAR Cloud account; enable False-Alarm-Detection
   ("Enabled incl. Rain-Detection" for outdoor cameras) and object detection.
2. Bulk settings -> Notifications -> **Alarm video to INSTAR Cloud** = on.
3. Cloud AI tab: enter the INSTAR Cloud login, choose Person / Vehicle / Animal, add watched licence
   plates (`1AB2345 = car`), save, then **Test connection**.
4. Assign every cloud camera to its plugin camera and download the new VIU template.

The cloud result arrives after upload and analysis (typically 20-60 s); use `.alarm` (MQTT) for the
immediate tablet pop-up and `.person` / `.plate.<name>` where a verified result matters.
An area used only for licence plate recordings can be excluded from `.alarm` under
Cameras -> Edit -> **Alarms to Loxone**.

## Local AI (optional)

1. Local AI tab: **Self-test** - shows that the detector runs on your LoxBerry and how long one analysis takes.
2. Press **Test now** for a camera while somebody stands in its view; the analysed image is shown with a box
   around everything the detector found.
3. Enable local object detection, choose the objects and the cameras, save, then download the new VIU template.

**Change check.** A small network sometimes sees a person in a shrub, a stone or a garden chair - always in the
same place. Every few minutes (default 5) the plugin therefore takes a reference image of each selected camera
while the camera has been quiet for 45 s, and an object counts only if at least 25 % of its box differs from that
reference. Brightness and contrast are matched first, so daylight and exposure do not count as a change. The
reference images are kept in memory (`/dev/shm/instar2lox`), not on the SD card; the newest one is used only if it
is at least 20 s older than the analysed image, otherwise the one before it, so the person who triggered the alarm
is never part of the reference. Without a usable reference every object counts. To try it: **Take reference
images** with nobody in view, wait 20 s, walk in, **Test now**.

The analysis is started by the camera's MQTT alarm (only for the alarm areas forwarded to Loxone), so the alarm
listener must be enabled. The whole image is analysed first and then six overlapping tiles, which finds persons
that are far away; switch "Detail" to the whole image only if your LoxBerry is too slow. Images are fetched from
`/tmpfs/snap.jpg` with the camera login; the last analysed image per camera is kept in the plugin data folder only.

Supported CPUs: ARMv7 and ARM64 (Raspberry Pi 2 / 3 / 4 / 5) and x86-64. The binaries in `bin/detect/` are built
from `detector/detect.cpp` with `detector/build.sh`; see `THIRD_PARTY_NOTICES.md` for the bundled components.

## Watched plates from Loxone (HTTP API)

Virtual Output with address `http://<loxberry-ip>`, one Virtual Output Command per action:

| Command for ON | Effect |
|---|---|
| `/plugins/instar2lox/api.cgi?plate=mini&value=EL858CY` | set / replace the plate of `mini` |
| `/plugins/instar2lox/api.cgi?plate=mini&action=remove` | remove `mini` |
| `/plugins/instar2lox/api.cgi?action=list` | list all, send every plate again |

Name: a-z, 0-9, `_` (max 32). Plate: upper case, spaces and dashes removed, then 2-10 characters
A-Z / 0-9. Answers `OK ...` or `ERROR ...` (HTTP 400/403); errors are logged in the `api` log.
After each call the current plate is sent by UDP (default port 55557) as
`instar2lox.plate.<name>.number=<PLATE>` (empty after remove). Who may call the API is set on the
Cloud AI tab: Miniserver only (default), any LAN device, or disabled.

## Remote access (Tailscale, optional)

The Loxone app loads camera video directly from the camera; Loxone Remote Connect does not tunnel it.
The **Remote access** tab turns LoxBerry into a Tailscale subnet router:

1. **Install Tailscale** (official repository) and **Connect** - sign in via the shown login link
   (or use an auth key).
2. Approve the home network route (e.g. `192.168.0.0/24`) for machine `loxberry` in the Tailscale
   admin console.
3. Install the Tailscale app on phones/laptops with the same account (iOS: VPN On Demand).
4. In Loxone Config use the camera's **LAN address as internal and external** stream URL - the tab
   lists MJPEG and still image URLs per camera (optionally with a separate "guest" stream login).

No port forwarding, no DDNS, works behind CGNAT. The web UI controls Tailscale through a small
root helper (`/usr/local/sbin/instar2lox-tailscale`, installed by `postroot.sh`, allowed in
`sudoers/sudoers`) that only accepts fixed, validated actions. Tailscale is not installed unless
you click Install, and stays installed if the plugin is removed.

## Files

- Config: `$LBPCONFIG/instar2lox/instar2lox.json` (mode 600, contains camera and INSTAR Cloud passwords)
- State: `$LBPDATA/instar2lox/`
- Logs: `$LBPLOG/instar2lox/` (worker, alarmd, cloudd, webui)
- Local AI: detector `$LBPBIN/instar2lox/detect/`, last analysed images `$LBPDATA/instar2lox/local/`

## Notes

- All commands follow the public INSTAR 1080p CGI documentation. The INSTAR Cloud alarm action is
  not documented for Full HD; the plugin probes for it read-only and only writes where the camera answers.
- INSTAR is a trademark of INSTAR Deutschland GmbH. This is an independent community plugin,
  not affiliated with or endorsed by INSTAR.

## Changelog

- **1.1.1** - Local AI: change check against a reference image of the camera. Objects that are also in the
  reference image (things that are always there and only look like a person) are ignored; the analysed image
  shows them as "unchanged".
- **1.1.0** - New tab "Local AI": object detection on LoxBerry itself, without any cloud. After an MQTT alarm the
  plugin analyses still images of the camera with a bundled detector (NanoDet-m on ncnn, static binary for ARMv7,
  ARM64 and x86-64) and sends `instar2lox.<id>.local_person` / `.local_vehicle` / `.local_animal` with the confidence
  in % to Loxone. Per camera on/off, minimum confidence, self-test and "Test now" with the analysed image.
- **1.0.4** - Watched licence plates can be set, removed and listed from Loxone through an HTTP API
  (`/plugins/instar2lox/api.cgi`, Miniserver virtual output, no LoxBerry login, access limited to the
  Miniserver by default). Input is normalised and validated, invalid requests are rejected and logged.
  The current plate per name is sent back by UDP (port 55557) as `instar2lox.plate.<name>.number=<PLATE>`.
- **1.0.3** - Cloud AI polls adaptively: every 60 s when idle, every 3 s for 4 minutes after an MQTT alarm of an
  assigned camera and while the cloud is analysing; licence plates are only queried around vehicle alarms.
  Far fewer API calls, result in Loxone a few seconds after the cloud has it. API calls per day shown on the tab.
  New tab "Remote access": Tailscale subnet router on LoxBerry for remote camera streams in the Loxone app
  without port forwarding or DDNS; MJPEG / still image URLs per camera for the Loxone Intercom.
- **1.0.2** - New tab "Cloud AI": person / vehicle / animal detection and watched licence plates from the INSTAR Cloud forwarded to Loxone, cloud false alarms filtered out.
  New bulk setting "Link PIR with areas" (alarm only when PIR and a motion area trigger together).
  Sensitivity can now also be set to 1 % and 5 %. Per camera: choose which alarm areas are sent to Loxone.
- **1.0.1** - Alarms arriving right after a LoxBerry/broker restart are no longer reported as "unknown camera ID"; stale entries are hidden and the list can be cleared.
- **1.0.0** - First public release.

## License

MIT
