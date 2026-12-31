#!/usr/bin/env python3
import asyncio
import json
import logging
import os
import socket
import time
from typing import Any, Dict, List

import aiohttp
from aiohttp import web

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
)
log = logging.getLogger("rachio-bridge")

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
SECRETS_PATH = os.path.join(BASE_DIR, "rachio_secrets.json")

BRIDGE_ID = "wajo357-rachio-bridge"
RACHIO_API_BASE = "https://api.rach" + ".io/1/public"
HTTP_PORT = 5066
UDP_PORT = 5067
CMD_HOLD_SECONDS = 8.0
OFFLINE_THRESHOLD = 6

cmd_semaphore = asyncio.Semaphore(3)
http_session: aiohttp.ClientSession | None = None
device_cache: Dict[str, Dict[str, Any]] = {}
last_cmd_ts: Dict[str, float] = {}
fail_count = 0
bridge_online = False
any_zone_running = False
start_time = time.time()

def load_secrets() -> Dict[str, Any]:
    if not os.path.exists(SECRETS_PATH):
        raise FileNotFoundError(f"Missing {SECRETS_PATH}. Run install.sh first.")
    with open(SECRETS_PATH, "r", encoding="utf-8") as f:
        return json.load(f)

async def rachio_request(method: str, path: str, token: str, payload: Dict[str, Any] | None = None) -> Any:
    assert http_session is not None
    url = f"{RACHIO_API_BASE}{path}"
    headers = {
        "Authorization": f"Bearer {token}",
        "Content-Type": "application/json",
    }
    async with http_session.request(method, url, headers=headers, json=payload, timeout=aiohttp.ClientTimeout(total=10)) as resp:
        if resp.status == 204:
            return {}
        text = await resp.text()
        if resp.status >= 400:
            raise RuntimeError(f"Rachio HTTP {resp.status}: {text[:200]}")
        return json.loads(text) if text else {}

async def sync_rachio_state(secrets: Dict[str, Any], ignore_hold: bool = False) -> None:
    global fail_count, bridge_online, any_zone_running
    token = secrets["api_token"]
    default_minutes = int(secrets.get("default_zone_minutes", 10))
    now = time.time()

    try:
        person_id = secrets.get("person_id")
        if not person_id:
            info = await rachio_request("GET", "/person/info", token)
            person_id = info["id"]
            secrets["person_id"] = person_id
            with open(SECRETS_PATH, "w", encoding="utf-8") as f:
                json.dump(secrets, f, indent=2)

        person = await rachio_request("GET", f"/person/{person_id}", token)
        controllers = person.get("devices", [])
        active_watering = False

        for ctrl in controllers:
            cid = str(ctrl["id"])
            cname = ctrl.get("name") or "Rachio Controller"
            model = ctrl.get("model") or "Rachio 3"
            status_online = str(ctrl.get("status", "ONLINE")).upper() == "ONLINE"
            standby_on = bool(ctrl.get("on", True))
            rain_delay_exp = int(ctrl.get("rainDelayExpirationDate", 0))
            rain_delay_hrs = max(0, min(100, int(round((rain_delay_exp / 1000 - now) / 3600)))) if rain_delay_exp > 0 else 0

            # Fetch current schedule / running zone for this controller
            cur_sched = await rachio_request("GET", f"/device/{cid}/current_schedule", token)
            running_zone_id = str(cur_sched.get("zoneId", "")) if cur_sched and cur_sched.get("status") == "PROCESSING" else ""
            if running_zone_id:
                active_watering = True

            ctrl_key = f"ctrl-{cid}"
            ctrl_entry: Dict[str, Any] = {
                "id": ctrl_key,
                "raw_id": cid,
                "category": "controller",
                "name": cname,
                "model": model,
                "switch": "on" if standby_on else "off",
                "valve": "open" if running_zone_id else "closed",
                "level": rain_delay_hrs,
                "online": status_online,
                "updated_at": now,
            }

            if not ignore_hold and (now - last_cmd_ts.get(ctrl_key, 0.0)) < CMD_HOLD_SECONDS:
                prev = device_cache.get(ctrl_key)
                if prev:
                    ctrl_entry["switch"] = prev["switch"]
                    ctrl_entry["valve"] = prev["valve"]
                    ctrl_entry["level"] = prev["level"]
            device_cache[ctrl_key] = ctrl_entry

            zones = sorted(ctrl.get("zones", []), key=lambda z: int(z.get("zoneNumber", 0)))
            for z in zones:
                if not z.get("enabled", True):
                    continue
                zid = str(z["id"])
                znum = int(z.get("zoneNumber", 0))
                zname = z.get("name") or f"Zone {znum}"
                z_key = f"zone-{zid}"
                is_watering = (zid == running_zone_id)

                prev_z = device_cache.get(z_key)
                run_mins = prev_z.get("level", default_minutes) if prev_z else default_minutes

                z_entry: Dict[str, Any] = {
                    "id": z_key,
                    "raw_id": zid,
                    "controller_id": cid,
                    "zone_number": znum,
                    "category": "zone",
                    "name": f"Zone {znum}: {zname}" if not zname.lower().startswith("zone") else zname,
                    "model": f"{model} Zone",
                    "switch": "on" if is_watering else "off",
                    "valve": "open" if is_watering else "closed",
                    "level": run_mins,
                    "online": status_online,
                    "updated_at": now,
                }

                if not ignore_hold and (now - last_cmd_ts.get(z_key, 0.0)) < CMD_HOLD_SECONDS and prev_z:
                    z_entry["switch"] = prev_z["switch"]
                    z_entry["valve"] = prev_z["valve"]
                    z_entry["level"] = prev_z["level"]
                device_cache[z_key] = z_entry

        any_zone_running = active_watering
        bridge_online = True
        fail_count = 0

    except Exception as exc:
        fail_count += 1
        log.warning("Rachio sync error (fail_count=%d/%d): %s", fail_count, OFFLINE_THRESHOLD, exc)
        if fail_count >= OFFLINE_THRESHOLD:
            bridge_online = False
            for item in device_cache.values():
                item["online"] = False

async def execute_rachio_command(secrets: Dict[str, Any], device_id: str, command: str, value: Any) -> None:
    token = secrets["api_token"]
    default_minutes = int(secrets.get("default_zone_minutes", 10))

    async with cmd_semaphore:
        cached = device_cache.get(device_id)
        if not cached:
            return
        raw_id = cached["raw_id"]
        category = cached["category"]

        for attempt in range(2):
            try:
                if category == "controller":
                    if command == "on":
                        await rachio_request("PUT", "/device/on", token, {"id": raw_id})
                    elif command == "off":
                        await rachio_request("PUT", "/device/off", token, {"id": raw_id})
                    elif command == "close":
                        await rachio_request("PUT", "/device/stop_water", token, {"id": raw_id})
                    elif command == "setLevel":
                        hours = max(0, min(100, int(value)))
                        await rachio_request("PUT", "/device/rain_delay", token, {"id": raw_id, "duration": hours * 3600})
                elif category == "zone":
                    if command in ("on", "open"):
                        mins = int(value) if value is not None and int(value) > 0 else int(cached.get("level") or default_minutes)
                        await rachio_request("PUT", "/zone/start", token, {"id": raw_id, "duration": mins * 60})
                    elif command in ("off", "close"):
                        ctrl_id = cached["controller_id"]
                        await rachio_request("PUT", "/device/stop_water", token, {"id": ctrl_id})
                    elif command == "setLevel":
                        mins = max(1, min(100, int(value)))
                        cached["level"] = mins
                return
            except Exception as exc:
                log.warning("Rachio cmd %s on %s attempt %d failed: %s", command, device_id, attempt + 1, exc)
                await asyncio.sleep(0.5)

async def poll_loop(secrets: Dict[str, Any]) -> None:
    await sync_rachio_state(secrets, ignore_hold=True)
    log.info("Rachio initial sync complete (%d devices/zones loaded).", len(device_cache))
    while True:
        interval = 10.0 if any_zone_running else 60.0
        await asyncio.sleep(interval)
        await sync_rachio_state(secrets, ignore_hold=False)

async def handle_health(request: web.Request) -> web.Response:
    return web.json_response({
        "status": "ok" if bridge_online else "degraded",
        "bridge_id": BRIDGE_ID,
        "rachio_connected": bridge_online,
        "any_zone_running": any_zone_running,
        "fail_count": fail_count,
        "device_count": len(device_cache),
        "uptime_sec": int(time.time() - start_time),
    })

async def handle_devices(request: web.Request) -> web.Response:
    return web.json_response({
        "bridge_id": BRIDGE_ID,
        "online": bridge_online,
        "devices": list(device_cache.values()),
    })

def make_cmd_handler(secrets: Dict[str, Any]):
    async def handle_command(request: web.Request) -> web.Response:
        try:
            payload = await request.json()
        except Exception:
            return web.json_response({"ok": False, "error": "Invalid JSON"}, status=400)

        device_id = str(payload.get("device_id", ""))
        command = str(payload.get("command", ""))
        value = payload.get("value")

        if not device_id or not command:
            return web.json_response({"ok": False, "error": "Missing device_id or command"}, status=400)

        last_cmd_ts[device_id] = time.time()
        cached = device_cache.get(device_id)
        if cached:
            if cached["category"] == "zone":
                if command in ("on", "open"):
                    cached["switch"] = "on"
                    cached["valve"] = "open"
                elif command in ("off", "close"):
                    cached["switch"] = "off"
                    cached["valve"] = "closed"
                elif command == "setLevel" and value is not None:
                    cached["level"] = max(1, min(100, int(value)))
            elif cached["category"] == "controller":
                if command == "on":
                    cached["switch"] = "on"
                elif command == "off":
                    cached["switch"] = "off"
                elif command == "close":
                    cached["valve"] = "closed"
                elif command == "setLevel" and value is not None:
                    cached["level"] = max(0, min(100, int(value)))

        asyncio.create_task(execute_rachio_command(secrets, device_id, command, value))
        return web.json_response({"ok": True, "device_id": device_id, "command": command})
    return handle_command

class UdpDiscoveryProtocol(asyncio.DatagramProtocol):
    def __init__(self, http_port: int):
        self.http_port = http_port
        self.transport = None

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data: bytes, addr):
        msg = data.decode("utf-8", errors="ignore").strip()
        if "DISCOVER_RACHIO_BRIDGE" in msg or "M-SEARCH" in msg:
            reply = json.dumps({
                "service": "rachio-bridge",
                "bridge_id": BRIDGE_ID,
                "http_port": self.http_port,
            }).encode("utf-8")
            self.transport.sendto(reply, addr)

async def main() -> None:
    global http_session
    secrets = load_secrets()
    http_port = int(secrets.get("http_port", HTTP_PORT))
    udp_port = int(secrets.get("udp_port", UDP_PORT))

    http_session = aiohttp.ClientSession()
    loop = asyncio.get_running_loop()

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    sock.bind(("0.0.0.0", udp_port))
    await loop.create_datagram_endpoint(lambda: UdpDiscoveryProtocol(http_port), sock=sock)
    log.info("UDP discovery beacon listening on :%d", udp_port)

    asyncio.create_task(poll_loop(secrets))

    app = web.Application()
    app.router.add_get("/health", handle_health)
    app.router.add_get("/api/devices", handle_devices)
    app.router.add_post("/api/command", make_cmd_handler(secrets))

    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, "0.0.0.0", http_port)
    await site.start()
    log.info("HTTP bridge API listening on :%d", http_port)

    await asyncio.Event().wait()

if __name__ == "__main__":
    asyncio.run(main())
