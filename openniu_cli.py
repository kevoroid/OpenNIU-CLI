#!/usr/bin/env python3
"""
openniu_cli.py - interactive terminal client for the (unofficial) NIU cloud API.

Made by kevoroid - https://kevoroid.github.io/
Copyright (c) 2026 kevoroid. All rights reserved.
Not affiliated with or endorsed by NIU Technologies.

Usage:
    python3 openniu_cli.py              # interactive menu
    python3 openniu_cli.py status       # run one command and exit
    commands: list, details, status, battery, health, stats, daily, trips,
              notifications, raw, server, verbose, login, logout, about

Servers (pick with menu option "s", or NIU_REGION=eu|us):
    eu  -> account-fk.niu.com / app-api-fk.niu.com   (Europe, Frankfurt)
    us  -> account.niu.com    / app-api.niu.com      (US / global)
    Override hosts with NIU_ACCOUNT_BASE / NIU_API_BASE if NIU changes them.

Other environment variables (optional):
    NIU_EMAIL / NIU_PASSWORD   credentials (otherwise prompted; password is hidden)
    NIU_CACHE                  session file (default ~/.config/niu/session.json, chmod 600)
    NO_COLOR                   disable colours
    NIU_DEBUG=1                print raw HTTP responses (for troubleshooting)
    NIU_APP_UA                 app-like User-Agent used for retries

Endpoints based on community reverse engineering, incl. github.com/bonnee/niu-app-api.
Only Python's standard library is used. The API is unofficial and may change.
"""
import getpass
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime
from pathlib import Path

__version__ = "1.6"
__author__ = "kevoroid"
__url__ = "https://kevoroid.github.io/"
__copyright__ = "Copyright (c) 2026 kevoroid. All rights reserved."

SERVERS = {
    "eu": ("EU (Frankfurt)", "https://account-fk.niu.com", "https://app-api-fk.niu.com"),
    "us": ("US / Global", "https://account.niu.com", "https://app-api.niu.com"),
}
APP_ID = "niu_ktdrr960"
CACHE = Path(os.environ.get("NIU_CACHE", Path.home() / ".config" / "niu" / "session.json"))
UA = f"openniu-cli/{__version__}"
# App-like User-Agent used as a retry for endpoints that reject unknown clients
APP_UA = os.environ.get("NIU_APP_UA", "manager/4.10.4 (android; Pixel 7 14);lang=en-US;clientIdentifier=Overseas;"
                        "timezone=Europe/Berlin;model=Pixel 7;deviceName=Pixel 7;ostype=android")
DEBUG = os.environ.get("NIU_DEBUG") == "1"

KNOWN_STATUS = {
    1131: "token invalid or expired",
    1304: "requires owner permission (check 'You are owner' in option 2)",
    20038: "account does not exist on this server (switch server with option 's')",
}

# ---------- colours ----------
USE_COLOR = sys.stdout.isatty() and "NO_COLOR" not in os.environ


def _c(code, s):
    return f"\033[{code}m{s}\033[0m" if USE_COLOR else str(s)


def bold(s): return _c("1", s)
def dim(s): return _c("2", s)
def green(s): return _c("32", s)
def red(s): return _c("31", s)
def cyan(s): return _c("36", s)
def yellow(s): return _c("33", s)


class NiuError(Exception):
    def __init__(self, msg, status=None):
        super().__init__(msg)
        self.status = status


# ---------- HTTP ----------
def http(method, url, token=None, form=None, js=None, ua=None):
    headers = {"User-Agent": ua or UA, "Accept": "application/json", "Accept-Language": "en-US"}
    data = None
    if token:
        headers["token"] = token
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    elif js is not None:
        data = json.dumps(js).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            body, code = r.read().decode(errors="replace"), r.status
    except urllib.error.HTTPError as e:
        body = e.read().decode(errors="replace")
        if DEBUG:
            print(dim(f"[debug] {method} {url} (UA: {headers['User-Agent']}) -> HTTP {e.code}: {body[:400]}"), file=sys.stderr)
        raise NiuError(f"HTTP {e.code}: {' '.join(body.split())[:160] or '(empty body)'}", -2)
    except urllib.error.URLError as e:
        raise NiuError(f"Network error for {url}: {e.reason}")
    if DEBUG:
        print(dim(f"[debug] {method} {url} (UA: {headers['User-Agent']}) -> HTTP {code}: {body[:400]}"), file=sys.stderr)
    try:
        resp = json.loads(body)
    except json.JSONDecodeError:
        raise NiuError(f"HTTP {code}, non-JSON: {' '.join(body.split())[:160] or '(empty body)'}", -2)
    status = resp.get("status", 0)
    if status not in (0, "0"):
        code = int(status) if str(status).lstrip("-").isdigit() else None
        hint = KNOWN_STATUS.get(code)
        raise NiuError(f"API status {status}: {resp.get('desc')}" + (f" -> {hint}" if hint else ""), code)
    return resp.get("data", resp)


# ---------- session ----------
class Session:
    def __init__(self):
        self.token, self.expires, self.sn, self.name, self.region = "", 0, "", "", ""
        self.user = {}  # profile from the login response
        self.verbose = False
        self.load()
        env_region = os.environ.get("NIU_REGION", "").lower()
        if env_region in SERVERS and env_region != self.region:
            self.set_region(env_region, announce=False)

    # server URLs (env overrides win)
    @property
    def account_base(self):
        return os.environ.get("NIU_ACCOUNT_BASE") or SERVERS[self.region or "eu"][1]

    @property
    def api_base(self):
        return os.environ.get("NIU_API_BASE") or SERVERS[self.region or "eu"][2]

    @property
    def region_label(self):
        return SERVERS[self.region][0] if self.region in SERVERS else "not set"

    def load(self):
        if CACHE.exists():
            try:
                d = json.loads(CACHE.read_text())
                self.token = d.get("access_token", "")
                self.expires = d.get("expires", 0)
                self.sn = d.get("sn", "")
                self.name = d.get("name", "")
                self.region = d.get("region", "")
                self.user = d.get("user") or {}
            except (OSError, json.JSONDecodeError):
                pass

    def save(self):
        CACHE.parent.mkdir(parents=True, exist_ok=True)
        CACHE.write_text(json.dumps({"access_token": self.token, "expires": self.expires,
                                     "sn": self.sn, "name": self.name, "region": self.region,
                                     "user": self.user}))
        os.chmod(CACHE, 0o600)

    def set_region(self, region, announce=True):
        if region != self.region:
            # tokens and scooters are per server
            self.token, self.expires, self.sn, self.name, self.user = "", 0, "", "", {}
        self.region = region
        self.save()
        if announce:
            print(green(f"Server: {self.region_label}  ({self.account_base} | {self.api_base})"))

    def choose_region(self):
        print(bold("\nSelect NIU server:"))
        keys = list(SERVERS)
        for i, k in enumerate(keys, 1):
            label, acc, api = SERVERS[k]
            print(f"  {bold(i)}) {label:<15} {dim(acc + ' | ' + api)}")
        raw = input(f"Choice [1-{len(keys)}] ({keys.index(self.region) + 1 if self.region in keys else 1}): ").strip()
        if raw.isdigit() and 1 <= int(raw) <= len(keys):
            self.set_region(keys[int(raw) - 1])
        elif not self.region:
            self.set_region(keys[0])

    def login(self):
        if not self.region:
            self.choose_region()
        email = os.environ.get("NIU_EMAIL") or input("NIU account (email or phone): ").strip()
        pw = os.environ.get("NIU_PASSWORD") or getpass.getpass("Password: ")
        data = http("POST", f"{self.account_base}/v3/api/oauth2/token", form={
            "account": email,
            "password": hashlib.md5(pw.encode()).hexdigest(),
            "grant_type": "password",
            "scope": "base",
            "app_id": APP_ID,
        })
        tok = data["token"]
        self.token = tok["access_token"]
        exp = int(tok.get("token_expires_in") or 0)
        self.expires = exp if exp > 1_000_000_000 else int(time.time()) + exp
        if isinstance(data.get("user"), dict):
            self.user = data["user"]
        self.save()
        print(green(f"Logged in to {self.region_label}. Token valid until {fmt_ts(self.expires)}"))

    def ensure_token(self):
        if not self.token or (self.expires and time.time() > self.expires):
            self.login()

    def api(self, method, path, **kw):
        self.ensure_token()
        try:
            return http(method, f"{self.api_base}/{path}", token=self.token, **kw)
        except NiuError as e:
            if e.status == 1131:
                print(yellow("Token rejected, logging in again..."))
                self.token = ""
                self.login()
                return http(method, f"{self.api_base}/{path}", token=self.token, **kw)
            raise

    def logout(self):
        self.token, self.expires, self.sn, self.name, self.user = "", 0, "", "", {}
        self.save()
        print(green("Logged out (token, profile and selected scooter removed)."))


# ---------- formatting ----------
def get(d, path):
    for part in path.split("."):
        if isinstance(d, dict) and part in d:
            d = d[part]
        elif isinstance(d, list) and part.isdigit() and int(part) < len(d):
            d = d[int(part)]
        else:
            return None
    return d


def first(d, *paths):
    for p in paths:
        v = get(d, p)
        if v not in (None, ""):
            return v
    return None


def fmt_ts(v):
    if v in (None, 0, "", "0"):
        return None
    try:
        v = float(v)
    except (TypeError, ValueError):
        return str(v)
    if v > 1e11:
        v /= 1000
    return datetime.fromtimestamp(v).strftime("%Y-%m-%d %H:%M:%S")


def yn(v):
    if v is None:
        return None
    if v in (1, True, "1", "true"):
        return green("yes")
    if v in (0, False, "0", "false"):
        return dim("no")
    return str(v)


def unit(v, u):
    return None if v in (None, "") else f"{v} {u}"


def header(title):
    print()
    print(bold(cyan(title)))
    print(dim("─" * max(len(title), 40)))


def print_rows(rows):
    rows = [(k, v) for k, v in rows if v not in (None, "")]
    if not rows:
        return False
    w = max(len(k) for k, _ in rows)
    for k, v in rows:
        print(f"  {bold(k.ljust(w))}  {v}")
    return True


def flatten(obj, prefix=""):
    out = []
    if isinstance(obj, dict):
        for k, v in obj.items():
            out += flatten(v, f"{prefix}.{k}" if prefix else str(k))
    elif isinstance(obj, list):
        for i, v in enumerate(obj):
            out += flatten(v, f"{prefix}.{i}" if prefix else str(i))
    else:
        out.append((prefix, "null" if obj is None else str(obj)))
    return out


def print_table(headers, rows):
    if not rows:
        print(dim("  (no entries)"))
        return
    widths = [max(len(str(h)), *(len(str(r[i])) for r in rows)) for i, h in enumerate(headers)]
    print("  " + "  ".join(bold(str(h).ljust(widths[i])) for i, h in enumerate(headers)))
    print("  " + "  ".join(dim("─" * w) for w in widths))
    for r in rows:
        print("  " + "  ".join(str(c).ljust(widths[i]) for i, c in enumerate(r)))


def show(s, title, data, rows):
    header(title)
    shown = print_rows(rows)
    if not shown or s.verbose:
        if shown:
            print(dim("\n  All fields:"))
        if not print_rows(flatten(data)):
            print(dim("  (empty response)"))


def items_of(d):
    if isinstance(d, list):
        return d
    if isinstance(d, dict):
        return d.get("items") or d.get("list") or []
    return []


def sn_q(s):
    return urllib.parse.quote(s.sn)


def dash(v):
    return "-" if v in (None, "") else v


# ---------- commands ----------
def battery_slot(d, comp):
    """Classify a battery compartment: absent / empty / nodata / disconnected / ok."""
    b = get(d, f"batteries.{comp}")
    if not isinstance(b, dict):
        return "absent", {}
    def num(v):
        try:
            return float(v)
        except (TypeError, ValueError):
            return 0.0
    flag = b.get("isConnected")  # None when the field is missing
    connected = flag in (True, 1, "1", "true")
    disconnected = flag in (False, 0, "0", "false")
    installed = bool(str(b.get("bmsId") or "").strip()) or connected \
        or num(b.get("batteryCharging")) > 0 or bool(str(b.get("gradeBattery") or "").strip())
    if not installed:
        # blank fields only mean "empty" for the 2nd slot; the 1st may just not be reporting
        return ("empty" if comp == "compartmentB" else "nodata"), b
    return ("disconnected" if disconnected else "ok"), b


def slot_text(d, comp):
    state, b = battery_slot(d, comp)
    if state == "absent":
        return dim("not supported (no 2nd slot reported)") if comp == "compartmentB" else dim("not reported")
    if state == "empty":
        return dim("empty (no battery installed, slot available)")
    if state == "nodata":
        return yellow("no live data (scooter offline or battery disconnected)")
    pct = b.get("batteryCharging")
    if state == "disconnected":
        last = f" (last {pct} %)" if pct not in (None, "", 0, "0") else ""
        return yellow(f"installed, not connected{last}")
    return f"{pct} %"


def battery_overview_rows(d):
    rows = [("Battery A", slot_text(d, "compartmentA")), ("Battery B", slot_text(d, "compartmentB"))]
    b_state, _ = battery_slot(d, "compartmentB")
    dual = {"absent": "no", "empty": "supported, 1 battery installed"}.get(b_state, "yes, 2 batteries installed")
    rows.append(("Dual battery", dual))
    return rows


def live_range(d):
    """Estimated range; 0 is a placeholder unless a battery is reporting."""
    v = get(d, "estimatedMileage")
    live = any(battery_slot(d, c)[0] == "ok" for c in ("compartmentA", "compartmentB"))
    return None if not live and v in (0, "0") else unit(v, "km")


def print_profile(s):
    u = s.user or {}
    header(f"Account ({s.region_label})")
    if not u:
        print(dim("  No profile saved yet. Log in again (option 'l') to load it."))
        return
    cc = first(u, "country_code", "countryCode")
    emails = u.get("emails")
    email = first(u, "email") or (emails[0].get("address") if isinstance(emails, list) and emails
                                  and isinstance(emails[0], dict) else None)
    pos = lambda v, sfx: f"{v} {sfx}" if v not in (None, "", 0, "0") else None
    print_rows([
        ("User ID", first(u, "user_id", "uid")),
        ("Nickname", first(u, "nick_name", "nickname")),
        ("Real name", first(u, "real_name", "realname")),
        ("Last name", u.get("last_name")),
        ("Email", email),
        ("Mobile", u.get("mobile")),
        ("Country code", f"+{cc}" if cc else None),
        ("Birthdate", u.get("birthdate")),
        ("Gender (raw)", u.get("gender") if u.get("gender") not in (None, "", 0, "0") else None),
        ("Height", pos(u.get("height"), "cm")),
        ("Weight", pos(u.get("weight"), "kg")),
        ("Signature", u.get("sign")),
        ("Avatar", first(u, "avatar", "headimg")),
    ])


def fetch_scooters(s):
    """v5 list first; fall back to the older motoinfo/list endpoint."""
    try:
        items = items_of(s.api("GET", "v5/scooter/list"))
        if items:
            return items
    except NiuError as e:
        if e.status == 1131:
            raise
    return items_of(s.api("POST", "motoinfo/list", form={"masterOnly": 0}))


def cmd_list(s):
    items = fetch_scooters(s)
    print_profile(s)
    header(f"Your scooters ({s.region_label})")
    rows = [(i, dash(first(it, "scooter_name", "name")), dash(first(it, "sn_id", "sn")),
             dash(first(it, "product_type", "productType", "type")))
            for i, it in enumerate(items, 1)]
    print_table(["#", "Name", "Serial (SN)", "Type"], rows)
    if not rows:
        return
    choice = 1
    if len(rows) > 1:
        raw = input(f"\nSelect scooter [1-{len(rows)}]: ").strip()
        choice = int(raw) if raw.isdigit() and 1 <= int(raw) <= len(rows) else 1
    _, s.name, s.sn, _ = rows[choice - 1]
    s.save()
    print(green(f"\nSelected: {s.name} ({s.sn})"))


def need_sn(s):
    if not s.sn:
        cmd_list(s)
    return bool(s.sn)


def cmd_details(s):
    if not need_sn(s):
        return
    items = items_of(s.api("POST", "motoinfo/list", form={"masterOnly": 0}))
    it = next((x for x in items if first(x, "sn", "sn_id") == s.sn), items[0] if items else {})
    rows = [
        ("Name", first(it, "name", "scooter_name")),
        ("Serial (SN)", first(it, "sn", "sn_id")),
        ("Product type", first(it, "productType", "product_type")),
        ("Type", it.get("type")),
        ("Brand", it.get("brand")),
        ("Special edition", it.get("specialEdition")),
        ("Frame no.", it.get("frameNo")),
        ("Engine no.", it.get("engineNo")),
        ("Vehicle type ID", it.get("vehicleTypeId")),
        ("Dual battery", yn(it.get("isDoubleBattery"))),
        ("Lite model", yn(it.get("isLite"))),
        ("You are owner", yn(it.get("isMaster"))),
        ("Bound users", it.get("bindNum")),
        ("Bound since", fmt_ts(it.get("bindDate"))),
        ("Last GPS update", fmt_ts(it.get("gpsTimestamp"))),
        ("Last info update", fmt_ts(it.get("infoTimestamp"))),
    ]
    show(s, f"Scooter details — {s.name or s.sn}", it, rows)
    feats = it.get("features") or []
    if feats:
        print(bold("\n  Features"))
        print_table(["Feature", "Supported", "Switch"],
                    [(dash(f.get("featureName")), yn(f.get("isSupport")) or "-", dash(f.get("switch_status")))
                     for f in feats])


def drop_unused_slot(s, d):
    """v5 lists a blank 2nd slot even on single-battery models; trust the scooter record."""
    if battery_slot(d, "compartmentB")[0] != "empty":
        return
    try:
        items = items_of(s.api("POST", "motoinfo/list", form={"masterOnly": 0}))
    except NiuError as e:
        if e.status == 1131:
            raise
        return
    it = next((x for x in items if first(x, "sn", "sn_id") == s.sn), {})
    if it.get("isDoubleBattery") in (False, 0, "0", "false"):
        d["batteries"].pop("compartmentB")


def live_info(s):
    """Live status. v5 (needs the app User-Agent) has data where v3 is blank on some models."""
    v3_path = f"v3/motor_data/index_info?sn={sn_q(s)}"
    try:
        d = s.api("GET", f"v5/scooter/motor_data/index_info?sn={sn_q(s)}", ua=APP_UA)
    except NiuError as e:
        if e.status == 1131:
            raise
        d = None
    if not isinstance(d, dict) or not d:
        d = s.api("GET", v3_path)
    elif not get(d, "lastTrack.time"):  # v5 can leave the last trip empty
        try:
            track = get(s.api("GET", v3_path), "lastTrack")
            if track:
                d["lastTrack"] = track
        except NiuError as e:
            if e.status == 1131:
                raise
    drop_unused_slot(s, d)
    return d


def merge_live(d, live):
    """Overlay live values on v3 battery data, which keeps cycles, temperature, faults etc."""
    bats = dict(get(d, "batteries") or {})
    for comp, now in (get(live, "batteries") or {}).items():
        if not isinstance(now, dict):
            continue
        old = dict(bats.get(comp) or {})
        if battery_slot(d, comp)[0] != "ok":  # v3 readings are placeholders then
            for key in ("temperature", "temperatureDesc", "chargedTimes"):
                old.pop(key, None)
        old.update({k: v for k, v in now.items() if v not in (None, "")})
        bats[comp] = old
    out = {**d, "batteries": bats}
    for key in ("isCharging", "estimatedMileage", "centreCtrlBattery"):
        if get(live, key) not in (None, ""):
            out[key] = live[key]
    return out


def cmd_status(s):
    if not need_sn(s):
        return
    d = live_info(s)
    lat = first(d, "position.lat", "postion.lat")
    lng = first(d, "position.lng", "position.lon", "postion.lng", "postion.lon")
    rows = [
        ("Online", yn(get(d, "ss_online_sta"))),
        ("Connected", yn(get(d, "isConnected"))),
        ("Ignition (ACC)", yn(get(d, "isAccOn"))),
        ("Alarm armed", yn(get(d, "isFortificationOn"))),
        ("Lock status (raw)", get(d, "lockStatus")),
        ("Charging", yn(get(d, "isCharging"))),
        *battery_overview_rows(d),
        ("Est. range", live_range(d)),
        ("Time to full", unit(get(d, "leftTime"), "h")),
        ("Speed", unit(get(d, "nowSpeed"), "km/h")),
        ("ECU backup battery", unit(get(d, "centreCtrlBattery"), "%")),
        ("GPS signal", get(d, "gps")),
        ("GPS accuracy (HDOP)", get(d, "hdop")),
        ("GSM signal", get(d, "gsm")),
        ("Position", f"{lat}, {lng}  {dim(f'https://maps.google.com/?q={lat},{lng}')}" if lat and lng else None),
        ("Last trip distance", unit(get(d, "lastTrack.distance"), "m")),
        ("Last trip duration", unit(get(d, "lastTrack.ridingTime"), "s")),
        ("Last trip at", fmt_ts(get(d, "lastTrack.time"))),
        ("ECU protocol version", get(d, "ss_protocol_ver")),
        ("GPS updated", fmt_ts(get(d, "gpsTimestamp"))),
        ("Info updated", fmt_ts(first(d, "infoTimestamp", "time"))),
    ]
    show(s, f"Live status — {s.name or s.sn}", d, rows)


def cmd_battery(s):
    if not need_sn(s):
        return
    d = s.api("GET", f"v3/motor_data/battery_info?sn={sn_q(s)}")
    d = merge_live(d, live_info(s))
    drop_unused_slot(s, d)
    rows = [("Charging", yn(get(d, "isCharging"))),
            *battery_overview_rows(d),
            ("Est. range", live_range(d)),
            ("ECU backup battery", unit(get(d, "centreCtrlBattery"), "%"))]
    for comp, b in (get(d, "batteries") or {}).items():
        state = battery_slot(d, comp)[0]
        if not isinstance(b, dict) or state == "empty":
            continue  # empty slot: already summarised above
        tag = comp[-1]
        live = state == "ok"  # otherwise zeros and temperatures are placeholders
        pct = b.get("batteryCharging")
        rows += [
            (f"[{tag}] Connected", yn(b.get("isConnected"))),
            (f"[{tag}] Charge", unit(pct, "%") if live or pct not in (0, "0") else None),
            (f"[{tag}] Charge cycles", b.get("chargedTimes")),
            (f"[{tag}] Temperature", unit(b.get("temperature"), "°C") if live else None),
            (f"[{tag}] Temperature note", b.get("temperatureDesc") if live else None),
            (f"[{tag}] Grade", b.get("gradeBattery")),
            (f"[{tag}] Total energy", b.get("totalPoint")),
            (f"[{tag}] Battery ID", b.get("bmsId")),
        ]
    show(s, f"Battery details — {s.name or s.sn}", d, rows)


def cmd_health(s):
    if not need_sn(s):
        return
    d = s.api("GET", f"v3/motor_data/battery_info/health?sn={sn_q(s)}")
    d = merge_live(d, live_info(s))
    drop_unused_slot(s, d)
    bats = get(d, "batteries") or {}
    rows = [("Dual battery", yn(first(d, "isDoubleBattery", "batteries.isDoubleBattery")))]
    records = []
    for comp, b in bats.items():
        if not isinstance(b, dict):
            continue
        if battery_slot(d, comp)[0] == "empty":
            rows.append((f"[{comp[-1]}] Slot", dim("empty (no battery installed)")))
            continue
        tag = comp[-1]
        faults = b.get("faults")
        rows += [
            (f"[{tag}] Connected", yn(b.get("isConnected"))),
            (f"[{tag}] Charge", unit(b.get("batteryCharging"), "%")),
            (f"[{tag}] Grade", b.get("gradeBattery")),
            (f"[{tag}] Battery ID", b.get("bmsId")),
            (f"[{tag}] Faults", (red(", ".join(map(str, faults))) if faults else green("none"))
             if faults is not None else None),
        ]
        hr = b.get("healthRecords")
        for r in (hr if isinstance(hr, list) else [hr] if isinstance(hr, dict) else []):
            records.append((tag, fmt_ts(r.get("time")) or "-", dash(r.get("name")),
                            dash(r.get("result")), dash(r.get("chargeCount"))))
    show(s, f"Battery health — {s.name or s.sn}", d, rows)
    if records:
        print(bold("\n  Health records"))
        print_table(["Batt", "Time", "Name", "Result", "Charge count"], records)


def cmd_stats(s):
    if not need_sn(s):
        return
    d = s.api("POST", "motoinfo/overallTally", form={"sn": s.sn})
    rows = [("Total distance (odometer)", unit(get(d, "totalMileage"), "km")),
            ("Days since activation", get(d, "bindDaysCount"))]
    show(s, f"Overall stats — {s.name or s.sn}", d, rows)


def cmd_daily(s):
    if not need_sn(s):
        return
    d = s.api("GET", f"v3/motor_data/cycling_statistics?sn={sn_q(s)}&sortby=1")
    items = items_of(d)
    header(f"Daily riding stats — {s.name or s.sn}")
    print_table(["Date", "Distance", "Riding time", "Max speed", "Avg speed"],
                [(dash(i.get("date")), dash(i.get("everydayMileage")), dash(i.get("ridingTime")),
                  dash(i.get("maxSpeed")), dash(first(i, "AvgSpeed", "avgSpeed"))) for i in items])
    if s.verbose:
        print(dim("\n  Raw:"))
        print(json.dumps(d, indent=2, ensure_ascii=False))


def cmd_trips(s):
    if not need_sn(s):
        return
    # Try request variants in order. A successful call with an empty list just means "no trips".
    # The legacy v3 endpoint (bonnee/niu-app-api, app 3.7.2) is the last resort.
    body = {"index": "0", "pagesize": 10, "sn": s.sn}
    attempts = [
        ("v5 JSON", "v5/track/list/v2", {"js": body}),
        ("v5 JSON (app UA)", "v5/track/list/v2", {"js": body, "ua": APP_UA}),
        ("v5 form", "v5/track/list/v2", {"form": {"index": 0, "pagesize": 10, "sn": s.sn}}),
        ("v3 legacy", "v3/motor_data/track", {"form": {"index": 0, "pagesize": 10, "sn": s.sn, "token": s.token}}),
    ]
    errors, items = [], None
    for label, path, kw in attempts:
        try:
            items = items_of(s.api("POST", path, **kw))
            break
        except NiuError as e:
            if e.status == 1131:
                raise
            errors.append(f"  {bold(label.ljust(17))} {e}")
    if items is None:
        raise NiuError("trips could not be loaded\n" + "\n".join(errors)
                       + dim("\n  Tip: run 'NIU_DEBUG=1 python3 openniu_cli.py trips' to see the raw responses"))
    header(f"Recent trips — {s.name or s.sn}")
    rows = []
    for t in items:
        dist = t.get("distance")
        secs = first(t, "ridingtime", "ridingTime")
        b0, b1 = get(t, "startPoint.battery"), get(t, "lastPoint.battery")
        rows.append((fmt_ts(t.get("startTime")) or dash(t.get("date")),
                     fmt_ts(t.get("endTime")) or "-",
                     f"{int(float(secs)) // 60} min" if secs is not None else "-",
                     f"{float(dist) / 1000:.2f} km" if dist is not None else "-",
                     f"{t.get('avespeed')} km/h" if t.get("avespeed") is not None else "-",
                     f"{b0}→{b1} %" if b0 is not None and b1 is not None else "-"))
    print_table(["Start", "End", "Duration", "Distance", "Avg speed", "Battery"], rows)
    if s.verbose:
        print(dim("\n  Raw:"))
        print(json.dumps(items, indent=2, ensure_ascii=False))


def cmd_notifications(s):
    if not need_sn(s):
        return
    d = s.api("POST", "v3/msg/card_lists", form={"sn": s.sn, "token": s.token})
    items = items_of(d)
    header(f"Notifications — {s.name or s.sn}")
    print_table(["Time", "Title", "Vehicle", "Category"],
                [(fmt_ts(i.get("time")) or "-", dash(i.get("title")), dash(i.get("motorName")),
                  f"{dash(i.get('mainCate'))}/{dash(i.get('subCate'))}") for i in items])
    if s.verbose:
        print(dim("\n  Raw:"))
        print(json.dumps(d, indent=2, ensure_ascii=False))


def cmd_raw(s):
    method = (input("Method [GET/POST] (GET): ").strip() or "GET").upper()
    path = input(f"Path (e.g. v3/motor_data/index_info?sn={s.sn or 'SN'}): ").strip().lstrip("/")
    if not path:
        return
    if method == "POST":
        kind = (input("Body type [form/json] (form): ").strip() or "form").lower()
        raw = input("Body (form: a=1&b=2 | json: {...}, empty for none): ").strip()
        if kind == "json":
            d = s.api("POST", path, js=json.loads(raw) if raw else {})
        else:
            d = s.api("POST", path, form=dict(urllib.parse.parse_qsl(raw)))
    else:
        d = s.api("GET", path)
    header(f"{method} /{path}")
    print(json.dumps(d, indent=2, ensure_ascii=False))


def cmd_server(s):
    s.choose_region()


def cmd_verbose(s):
    s.verbose = not s.verbose
    print(green(f"Show all fields: {'on' if s.verbose else 'off'}"))


def cmd_login(s):
    s.login()


def cmd_logout(s):
    s.logout()


def cmd_about(s):
    header(f"OpenNIU CLI v{__version__}")
    print(f"  Made by {bold(__author__)} - {__url__}")
    print(f"  {__copyright__}")
    print(dim("  Unofficial tool, not affiliated with NIU Technologies."))


MENU = [
    ("1", "list", "Account & scooters / select SN", cmd_list),
    ("2", "details", "Scooter details & features", cmd_details),
    ("3", "status", "Live status", cmd_status),
    ("4", "battery", "Battery details", cmd_battery),
    ("5", "health", "Battery health & faults", cmd_health),
    ("6", "stats", "Overall stats (odometer)", cmd_stats),
    ("7", "daily", "Daily riding stats", cmd_daily),
    ("8", "trips", "Recent trips", cmd_trips),
    ("9", "notifications", "Notifications", cmd_notifications),
    ("0", "raw", "Custom API call", cmd_raw),
    ("s", "server", "Switch server (EU / US)", cmd_server),
    ("v", "verbose", "Toggle 'show all fields'", cmd_verbose),
    ("l", "login", "Log in again", cmd_login),
    ("x", "logout", "Log out (delete saved token)", cmd_logout),
    ("a", "about", "About", cmd_about),
]


def run(s, fn):
    try:
        fn(s)
    except NiuError as e:
        print(red(f"Error: {e}"))
    except (KeyError, TypeError, ValueError, AttributeError) as e:
        print(red(f"Unexpected response format: {e!r}  (try 'v' to show all fields, or the custom call)"))


def main():
    s = Session()
    if len(sys.argv) > 1:
        names = {name: fn for _, name, _, fn in MENU}
        names.update({"version": cmd_about, "--version": cmd_about})
        fn = names.get(sys.argv[1])
        if not fn:
            sys.exit(f"Unknown command '{sys.argv[1]}'. Options: {', '.join(names)}")
        run(s, fn)
        return
    if not s.region:
        s.choose_region()
    keys = {k: fn for k, _, _, fn in MENU}
    while True:
        print()
        print(bold(cyan(f"OpenNIU CLI v{__version__}")) + dim(f"  by {__author__} · {__url__}"))
        print(dim(f"server={s.region_label}  scooter={s.name or s.sn or 'none'}"))
        for k, _, label, _ in MENU:
            print(f"  {bold(k)}) {label}")
        print(f"  {bold('q')}) Quit")
        try:
            ch = input("\nSelect: ").strip().lower()
        except (EOFError, KeyboardInterrupt):
            print()
            break
        if ch in ("q", "quit", "exit"):
            break
        fn = keys.get(ch)
        if fn:
            run(s, fn)
        else:
            print(yellow("Unknown option"))


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print()
