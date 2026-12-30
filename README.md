# OpenNIU CLI

An interactive terminal client for the **NIU cloud API**. It shows your NIU e-scooter's live status, battery health, trips, odometer and more as clean tables in your terminal.

It comes in two versions with the same features:

- **`openniu_cli.sh`** is the Bash version. It needs `curl`, `jq` and `column`.
- **`openniu_cli.py`** is the Python version. It needs only Python 3, with no extra packages.

> ⚠️ **Unofficial project.** This tool is not affiliated with, endorsed by or supported by NIU Technologies. It uses the same private API as the official NIU app. That API is undocumented and may change or stop working at any time.

---

## Features

- 🔐 **Login once.** The session is saved locally (readable only by you) and you're logged in again automatically when the token expires.
- 🌍 **EU and US / Global servers**, selectable in the menu.
- 👤 **Account profile:** nickname, name, email, mobile, user ID (from the login response).
- 🛵 **Scooter details:** model, frame number (VIN), owner status, supported features.
- 📡 **Live status:** online, ignition, alarm, charging, battery %, range, speed, GPS position (with a Google Maps link), signal strength, last trip.
- 🔋 **Battery details and health:** charge, cycles, temperature, grade, fault list, health records. Shows each slot's state: battery connected, installed but not connected, empty slot, or no second slot at all.
- 📈 **Odometer and daily riding stats.**
- 🗺️ **Recent trips:** start and end time, duration, distance, average speed, battery used.
- 🔔 **Notifications** from NIU.
- 🧪 **Custom API calls** for exploring endpoints, plus a **show all fields** mode and a **debug mode** that prints raw responses.
- Every menu option can also be run as a single command, which makes it easy to use in scripts or cron jobs.

## Example

```
OpenNIU CLI v1.6  by kevoroid · https://kevoroid.github.io/
server=EU (Frankfurt)  scooter=My NQiX

Live status — My NQiX
────────────────────────────────────────
  Online                yes
  Ignition (ACC)        no
  Alarm armed           yes
  Charging              no
  Battery A             82 %
  Battery B             empty (no battery installed, slot available)
  Dual battery          supported, 1 battery installed
  Est. range            54 km
  ECU backup battery    100 %
  GPS signal            4
  GSM signal            21
  Position              48.1, 11.5  https://maps.google.com/?q=48.1,11.5
  Last trip distance    5230 m
  Last trip at          2026-12-17 10:33:20
```

## Requirements

| Version | Needs |
|---|---|
| Bash (`openniu_cli.sh`) | Bash 3.2+, `curl`, `jq` 1.6+, `column` (works on Linux and macOS) |
| Python (`openniu_cli.py`) | Python 3.8+ (standard library only) |

You also need a **NIU account** with your scooter added to it in the official NIU app.

Install `jq` if you don't have it:

```bash
# macOS
brew install jq
# Debian / Ubuntu
sudo apt install jq curl
```

## Getting started

```bash
git clone https://github.com/kevoroid/OpenNIU-CLI.git
cd OpenNIU-CLI
chmod +x openniu_cli.sh openniu_cli.py

./openniu_cli.sh          # Bash version
python3 openniu_cli.py    # Python version
```

On first run you'll be asked to:

1. **Pick a server:** EU or US / Global. See [Servers](#servers).
2. **Log in** with the email (or phone number) and password of your NIU app account. The password is hidden as you type.
3. **Select your scooter.** If your account has only one, it's selected automatically.

## Menu

| Key | Option | What it shows |
|---|---|---|
| `1` | Account & scooters / select SN | Your NIU profile and the scooters on your account; pick the active one |
| `2` | Scooter details & features | Model, frame number / VIN, owner status, date added, features |
| `3` | Live status | Online, ignition, alarm, charging, battery %, range, speed, GPS, last trip |
| `4` | Battery details | Charge, cycles, temperature, grade, battery ID |
| `5` | Battery health & faults | Fault list and health records per battery |
| `6` | Overall stats | Odometer (km) and days since activation |
| `7` | Daily riding stats | Distance, riding time, max and average speed per day |
| `8` | Recent trips | Last 10 trips with duration, distance, speed, battery used |
| `9` | Notifications | Alerts from NIU |
| `0` | Custom API call | Send any GET or POST request to the API and print the JSON |
| `s` | Switch server | Change between EU and US / Global (switching clears the saved token, profile and selected scooter, so you log in again) |
| `v` | Show all fields | Also print every field the API returned |
| `l` | Log in again | Get a fresh token |
| `x` | Log out | Remove the saved token, profile and selected scooter (the server choice is kept) |
| `a` | About | Version and author |
| `q` | Quit | |

### Running a single command

Every menu option can also be run directly:

```bash
./openniu_cli.sh status
python3 openniu_cli.py battery
```

Available commands: `list`, `details`, `status`, `battery`, `health`, `stats`, `daily`, `trips`, `notifications`, `raw`, `server`, `verbose`, `login`, `logout`, `about` (also `version` / `--version`). The Bash version also accepts the menu keys, for example `./openniu_cli.sh 3`.

`list` and `raw` still ask questions (which scooter, which request), and `verbose` only toggles a setting for the current run, so it does nothing useful on its own. The other commands print their output and exit.

## Servers

NIU keeps accounts on separate regional servers. Your account only exists on the one where you registered.

| Option | Login server | API server |
|---|---|---|
| **EU (Frankfurt)** | `account-fk.niu.com` | `app-api-fk.niu.com` |
| **US / Global** | `account.niu.com` | `app-api.niu.com` |

If login fails with `20038 账号不存在` ("account does not exist"), switch servers with `s`.

If NIU changes its hosts, you can override them:

```bash
NIU_ACCOUNT_BASE=https://account-xx.niu.com NIU_API_BASE=https://app-api-xx.niu.com ./openniu_cli.sh
```

## Configuration

All settings are optional environment variables:

| Variable | Description |
|---|---|
| `NIU_REGION` | `eu` or `us`; skips the server prompt. If it differs from the saved server, the saved token, profile and scooter are cleared |
| `NIU_EMAIL` / `NIU_PASSWORD` | Log in without prompts (useful for cron jobs; don't leave these in your shell history) |
| `NIU_CACHE` | Session file location (default: `~/.config/niu/session.json`) |
| `NIU_ACCOUNT_BASE` / `NIU_API_BASE` | Override the server addresses |
| `NIU_DEBUG=1` | Print the raw HTTP response (first 400 characters) of every API request to stderr. |
| `NIU_APP_UA` | App-like User-Agent used for one retry of the trips request, in case the server rejects unknown clients |
| `NO_COLOR` | Turn off coloured output |

## Where your data is stored

Both scripts share one session file: **`~/.config/niu/session.json`**.

- It contains the access token, its expiry time, your account profile from the login response, the selected scooter's serial number and name, and the chosen server.
- **Your password is never saved.** It's only used to log in, sent as an MD5 hash as the official app does.
- The file is readable only by your user account (`chmod 600`).
- Log out with `x`, or delete the file to reset everything.

## Troubleshooting

| Error | Meaning | Fix |
|---|---|---|
| `20038 账号不存在` | Account does not exist on this server | Switch server with `s` |
| `1131` | Token invalid or expired | Handled automatically; or use `l` to log in again |
| `1304 此操作需车主权限` | This operation needs owner permission | Check **You are owner** in option `2`; some data is only available to the scooter's owner |
| `HTTP 404` (Bash: `HTTP 404, non-JSON`) | The endpoint doesn't exist (anymore) on this server | Run with `NIU_DEBUG=1` and open an issue |
| Option `1` says "No profile saved yet" | Your session is from before v1.4 | Log in again with `l` |
| Battery shows "no live data" | The scooter is offline, or the battery is disconnected | Switch the scooter on where it has mobile signal and check again |
| Battery shows "installed, not connected" | The battery is removed, or the scooter was asleep at its last report | Check again after riding or charging |
| An option shows few or no values | Your model uses different field names | Press `v` to show all fields (for tables such as trips it prints the raw JSON), or use option `0` |

Debug example:

```bash
NIU_DEBUG=1 ./openniu_cli.sh trips
```

> When sharing debug output in an issue, **replace your token, serial number, frame number and GPS coordinates** with `xxx`.

## How it works

1. **Login:** `POST {account}/v3/api/oauth2/token` with your account and an MD5 hash of your password returns an access token.
2. **Requests:** every API call sends the token in a `token` HTTP header, for example:
   - `GET  /v5/scooter/list`: your scooters (falls back to `POST /motoinfo/list`)
   - `POST /motoinfo/list`: scooter details and features
   - `GET  /v5/scooter/motor_data/index_info?sn=…`: live status, sent with an app-like User-Agent (falls back to `/v3/motor_data/index_info`, which also supplies the last trip if v5 has none)
   - `GET  /v3/motor_data/battery_info?sn=…`: battery details, with charge, grade, ID and range taken from the live status
   - `GET  /v3/motor_data/battery_info/health?sn=…`: faults and health records, with the battery values taken from the live status
   - `POST /motoinfo/overallTally`: odometer
   - `POST /v5/track/list/v2`: trips (tries JSON, JSON with an app-like User-Agent, then form data, then the older `POST /v3/motor_data/track`)
3. **Display:** responses are turned into aligned tables. Times are converted to your local time and units are added.

The data comes from NIU's cloud, which your scooter's onboard computer (ECU) reports to over its mobile connection. So it isn't real-time; it's as fresh as the last update the scooter sent.

## Security notes

- Your access token gives anyone who has it access to your scooter's data and **location**. Never post it publicly.
- If a token leaks, change your NIU password in the app to cancel it.
- The built-in views only **read** data. They do not lock, unlock or change any scooter settings.
- The **custom API call** (option `0`) sends whatever request you type, including POST requests, so it could change data if you point it at the wrong endpoint. Use it with care.

## Tested with

- NIU NQiX 150 (2026), EU server

Other models should work too, but some fields may be named differently. Reports and pull requests for other models are welcome.

## Author

Made by **kevoroid**: [https://kevoroid.github.io/](https://kevoroid.github.io/)

*NIU is a trademark of NIU Technologies. This project is not affiliated with NIU Technologies.*
