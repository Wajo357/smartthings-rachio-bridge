# SmartThings Rachio Smart Sprinkler LAN Bridge & Edge Driver

> **Disclaimer:** This is an unofficial community integration and is not affiliated with, endorsed by, or supported by Rachio Inc. or Samsung SmartThings.

Control your **Rachio Smart Sprinkler Controller** (`Rachio 3`, `Generation 2`, `Rachio 3e`) and individual watering zones directly through a local Raspberry Pi LAN Bridge + SmartThings Edge Driver—with custom **Run Duration (Minutes)** and **Rain Delay (Hours)** controls, instant zone quick-runs, and zero app UI flicker.

## Quick Links
- **GitHub Repository:** [https://github.com/Wajo357/smartthings-rachio-bridge](https://github.com/Wajo357/smartthings-rachio-bridge)
- **SmartThings Edge Channel Invite:** [Enroll in the Wajo357 Shared Edge Channel](https://smartthings.com/invite/WnllK5ZN382K/invite/WnllK5ZN382K) (Install **Rachio Smart Sprinkler Local Bridge**)
- **Edge Driver Source Code:** [`edge-driver/`](https://github.com/Wajo357/smartthings-rachio-bridge/tree/main/edge-driver)
- **Raspberry Pi Bridge Source Code:** [`bridge/`](https://github.com/Wajo357/smartthings-rachio-bridge/tree/main/bridge)
- **License:** [MIT License](https://github.com/Wajo357/smartthings-rachio-bridge/blob/main/LICENSE)

## Features
- **Controller Control (`Rachio Controller`):**
  - **Active / Standby Switch (`switch`):** Enable (`on`) or place controller into Standby Mode (`off`) inside SmartThings Routines.
  - **Watering Status & Emergency Stop (`valve`):** Shows `open` while actively watering; closing stops all active watering immediately.
  - **Rain Delay Slider (`yellowdrum27443.rainDelay`):** Set `0–168 hours` of rain delay directly from the device card or Routines.
- **Individual Zone Control (`Zone 1–16`):**
  - **Quick-Run Switch & Valve (`switch` + `valve`):** Start or stop individual zones immediately.
  - **Custom Run Duration Slider (`yellowdrum27443.runDuration`):** Adjust zone run duration (`1–180 minutes`) on the fly or per Routine.
- **Smart Rate-Limit Polling & Fast LAN Execution:** Polls every 60s when idle (staying well under Rachio's 1,700 calls/day limit) and automatically switches to 10s fast polling while watering, with `<15 ms` non-blocking command responses and delta-only state emission (`emit_delta`).

## Setup Guide

### 1. Get Your Rachio API Access Token
1. Log into [https://app.rach.io](https://app.rach.io) in a web browser.
2. Click your **Profile icon** (top-right) → **Account Settings** → **GET API KEY** and copy your token.

### 2. Install the Bridge on Raspberry Pi
```bash
git clone https://github.com/Wajo357/smartthings-rachio-bridge.git
cd smartthings-rachio-bridge/bridge
chmod +x install.sh
./install.sh
```
Enter your Rachio API Access Token and default zone quick-run duration when prompted.

### 3. Install the SmartThings Edge Driver
1. Open the [Wajo357 Shared Edge Channel](https://smartthings.com/invite/WnllK5ZN382K/invite/WnllK5ZN382K), enroll your hub, and install **Rachio Smart Sprinkler Local Bridge**.
2. In the SmartThings app, tap **+ → Add device → Scan for nearby devices**.
3. Your primary **Rachio Controller** (which also acts as the LAN bridge host) and all enabled sprinkler zones will appear automatically.

## License
Distributed under the [MIT License](https://github.com/Wajo357/smartthings-rachio-bridge/blob/main/LICENSE).

## Sample SmartThings Routines
- **Rain Sensor Standby:** *If* weather station or soil moisture sensor detects rain → *Then* turn **Off** **Rachio Lawn Controller** (places controller into Standby Mode so scheduled watering is paused) and set **Rain Delay (Hours)** to `24 hr`.
- **Custom Morning Drip Soak:** *If* time is `6:00 AM` on Monday/Wednesday/Friday → *Then* set **Zone 5: Rear Drips** **Run Duration (Minutes)** to `20 min` and turn **On** **Zone 5: Rear Drips**.
- **Backyard Party / Lawn Mowing Pause:** *If* "Backyard Guests" virtual switch turns **On** → *Then* **Close** **Rachio Lawn Controller** valve (immediately stops any active watering) and turn **Off** **Rachio Lawn Controller** (Standby Mode).
- **Motion-Activated Deer Deterrent:** *If* outdoor motion sensor detects motion between `11:00 PM` and `5:00 AM` → *Then* set **Zone 2: Front Rotors** **Run Duration (Minutes)** to `2 min` and turn **On** **Zone 2: Front Rotors**.

## Troubleshooting
- **Bridge not found during scan:** Open **Rachio Local Bridge → Settings (⋮)** in the SmartThings app and enter your Raspberry Pi's static IP (`192.168.68.54`) in **Pi Bridge IP Override**.
- **Check Pi service logs:**
  ```bash
  sudo journalctl -u rachio-bridge.service -n 50 --no-pager
  ```
