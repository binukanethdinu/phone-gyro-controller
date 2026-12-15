import asyncio
import ctypes
import datetime
import ipaddress
import json
import os
import shutil
import socket
import ssl
import struct
import subprocess
import sys
import time
from pathlib import Path

from aiohttp import WSMsgType, web
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import NameOID
import qrcode

from pynput.keyboard import Controller as KeyboardController, Key
from pynput.mouse import Button as MouseButton, Controller as MouseController

try:
    import vgamepad as vg
    HAS_VGAMEPAD = True
except Exception:
    vg = None
    HAS_VGAMEPAD = False


BASE_DIR = Path(__file__).resolve().parent
STATIC_DIR = BASE_DIR / "static"
CERT_FILE = BASE_DIR / "cert.pem"
KEY_FILE = BASE_DIR / "key.pem"
CONFIG_FILE = BASE_DIR / "hud_config.json"
HTTPS_PORT = int(os.environ.get("PORT", "8443"))
USB_HTTP_PORT = int(os.environ.get("USB_PORT", "8444"))
UDP_PORT = int(os.environ.get("UDP_PORT", "8445"))

# 16-byte binary state packet: <BhhhhIBH (supports up to 32 simultaneous buttons)
STATE_STRUCT = struct.Struct("<BhhhhIBH")

BUTTON_BITS = [
    "A", "B", "X", "Y",
    "LB", "RB", "LT", "RT",
    "BACK", "START",
    "UP", "DOWN", "LEFT", "RIGHT",
    "L3", "R3",
] + [f"C{i}" for i in range(16, 32)]

KEY_NAME_MAP = {
    "space": Key.space,
    "shift": Key.shift,
    "ctrl": Key.ctrl,
    "alt": Key.alt,
    "tab": Key.tab,
    "esc": Key.esc,
    "enter": Key.enter,
    "backspace": Key.backspace,
    "caps": Key.caps_lock,
    "up": Key.up,
    "down": Key.down,
    "left": Key.left,
    "right": Key.right,
    "lmb": MouseButton.left,
    "rmb": MouseButton.right,
    "mmb": MouseButton.middle,
    **{f"f{i}": getattr(Key, f"f{i}") for i in range(1, 13)},
}


# ---------------- Windows Raw SendInput Driver (for FPS games) ----------------
IS_WINDOWS = sys.platform == "win32"

if IS_WINDOWS:
    PUL = ctypes.POINTER(ctypes.c_ulong)

    class MOUSEINPUT(ctypes.Structure):
        _fields_ = [
            ("dx", ctypes.c_long),
            ("dy", ctypes.c_long),
            ("mouseData", ctypes.c_ulong),
            ("dwFlags", ctypes.c_ulong),
            ("time", ctypes.c_ulong),
            ("dwExtraInfo", PUL),
        ]

    class KEYBDINPUT(ctypes.Structure):
        _fields_ = [
            ("wVk", ctypes.c_ushort),
            ("wScan", ctypes.c_ushort),
            ("dwFlags", ctypes.c_ulong),
            ("time", ctypes.c_ulong),
            ("dwExtraInfo", PUL),
        ]

    class HARDWAREINPUT(ctypes.Structure):
        _fields_ = [
            ("uMsg", ctypes.c_ulong),
            ("wParamL", ctypes.c_short),
            ("wParamH", ctypes.c_ushort),
        ]

    class _INPUT_UNION(ctypes.Union):
        _fields_ = [("mi", MOUSEINPUT), ("ki", KEYBDINPUT), ("hi", HARDWAREINPUT)]

    class INPUT(ctypes.Structure):
        _fields_ = [("type", ctypes.c_ulong), ("union", _INPUT_UNION)]

    INPUT_MOUSE = 0
    INPUT_KEYBOARD = 1
    MOUSEEVENTF_MOVE = 0x0001
    MOUSEEVENTF_LEFTDOWN = 0x0002
    MOUSEEVENTF_LEFTUP = 0x0004
    MOUSEEVENTF_RIGHTDOWN = 0x0008
    MOUSEEVENTF_RIGHTUP = 0x0010
    MOUSEEVENTF_MIDDLEDOWN = 0x0020
    MOUSEEVENTF_MIDDLEUP = 0x0040
    KEYEVENTF_EXTENDEDKEY = 0x0001
    KEYEVENTF_KEYUP = 0x0002
    KEYEVENTF_SCANCODE = 0x0008

    WIN_VK_MAP = {
        Key.space: 0x20,
        Key.shift: 0xA0,
        Key.ctrl: 0xA2,
        Key.alt: 0xA4,
        Key.tab: 0x09,
        Key.esc: 0x1B,
        Key.enter: 0x0D,
        Key.backspace: 0x08,
        Key.caps_lock: 0x14,
        Key.up: 0x26,
        Key.down: 0x28,
        Key.left: 0x25,
        Key.right: 0x27,
        **{getattr(Key, f"f{i}"): 0x6F + i for i in range(1, 13)},
    }
    EXTENDED_VKS = {0x25, 0x26, 0x27, 0x28}

    _user32 = ctypes.windll.user32

    def win_mouse_move(dx: int, dy: int) -> None:
        if dx == 0 and dy == 0:
            return
        extra = ctypes.c_ulong(0)
        inp = INPUT(
            type=INPUT_MOUSE,
            union=_INPUT_UNION(mi=MOUSEINPUT(dx, dy, 0, MOUSEEVENTF_MOVE, 0, ctypes.pointer(extra))),
        )
        _user32.SendInput(1, ctypes.byref(inp), ctypes.sizeof(inp))

    def win_mouse_btn(btn: MouseButton, down: bool) -> None:
        if btn == MouseButton.left:
            flag = MOUSEEVENTF_LEFTDOWN if down else MOUSEEVENTF_LEFTUP
        elif btn == MouseButton.right:
            flag = MOUSEEVENTF_RIGHTDOWN if down else MOUSEEVENTF_RIGHTUP
        else:
            flag = MOUSEEVENTF_MIDDLEDOWN if down else MOUSEEVENTF_MIDDLEUP
        extra = ctypes.c_ulong(0)
        inp = INPUT(
            type=INPUT_MOUSE,
            union=_INPUT_UNION(mi=MOUSEINPUT(0, 0, 0, flag, 0, ctypes.pointer(extra))),
        )
        _user32.SendInput(1, ctypes.byref(inp), ctypes.sizeof(inp))

    def win_key_event(binding, down: bool) -> None:
        if binding in WIN_VK_MAP:
            vk = WIN_VK_MAP[binding]
        elif isinstance(binding, str) and len(binding) == 1:
            vk = ord(binding.upper())
        else:
            return
        scan = _user32.MapVirtualKeyW(vk, 0)
        flags = KEYEVENTF_SCANCODE
        if vk in EXTENDED_VKS:
            flags |= KEYEVENTF_EXTENDEDKEY
        if not down:
            flags |= KEYEVENTF_KEYUP
        extra = ctypes.c_ulong(0)
        inp = INPUT(
            type=INPUT_KEYBOARD,
            union=_INPUT_UNION(ki=KEYBDINPUT(0, scan, flags, 0, ctypes.pointer(extra))),
        )
        _user32.SendInput(1, ctypes.byref(inp), ctypes.sizeof(inp))


def resolve_pc_key(key_name: str):
    if not key_name:
        return None
    low = key_name.strip().lower()
    if low in KEY_NAME_MAP:
        return KEY_NAME_MAP[low]
    if len(low) == 1:
        return low
    return None


def get_all_local_ips() -> list[str]:
    ips = []
    try:
        hostname = socket.gethostname()
        for info in socket.getaddrinfo(hostname, None, socket.AF_INET):
            ip = info[4][0]
            if ip and not ip.startswith("127.") and ip not in ips:
                ips.append(ip)
    except Exception:
        pass

    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("8.8.8.8", 80))
        primary = s.getsockname()[0]
        if primary and not primary.startswith("127.") and primary not in ips:
            ips.append(primary)
    except Exception:
        pass
    finally:
        s.close()

    def priority(ip: str) -> int:
        if ip.startswith("172.20.10."):
            return 0
        if ip.startswith("192.168."):
            return 1
        if ip.startswith("10."):
            return 2
        return 3

    ips.sort(key=priority)
    return ips or ["127.0.0.1"]


def setup_adb_usb_forward() -> tuple[bool, str]:
    adb = shutil.which("adb")
    if not adb:
        for candidate in (
            BASE_DIR / "platform-tools" / "adb.exe",
            BASE_DIR / "platform-tools" / "adb",
            BASE_DIR / "adb.exe",
            BASE_DIR / "adb",
        ):
            if candidate.exists():
                adb = str(candidate)
                break
    if not adb:
        return False, "adb not found (optional, Android only)"
    try:
        res = subprocess.run(
            [adb, "reverse", f"tcp:{USB_HTTP_PORT}", f"tcp:{USB_HTTP_PORT}"],
            capture_output=True,
            text=True,
            timeout=3,
        )
        if res.returncode == 0:
            return True, f"ADB USB active! Open http://localhost:{USB_HTTP_PORT} on Android"
        err = (res.stderr or res.stdout).strip()
        return False, f"ADB waiting ({err or 'plug in USB + enable USB debugging'})"
    except Exception as exc:
        return False, f"ADB check skipped ({exc})"


def ensure_self_signed_cert(local_ips: list[str]) -> None:
    print("[TLS] Generating self-signed certificate for all local IPs...")
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)

    subject = issuer = x509.Name([
        x509.NameAttribute(NameOID.COMMON_NAME, "PhoneGyroController"),
    ])

    now = datetime.datetime.now(datetime.timezone.utc)
    san_list = [
        x509.DNSName("localhost"),
        x509.IPAddress(ipaddress.ip_address("127.0.0.1")),
    ]
    for ip in local_ips:
        try:
            san_list.append(x509.IPAddress(ipaddress.ip_address(ip)))
        except ValueError:
            pass

    cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(minutes=5))
        .not_valid_after(now + datetime.timedelta(days=3650))
        .add_extension(x509.SubjectAlternativeName(san_list), critical=False)
        .sign(key, hashes.SHA256())
    )

    KEY_FILE.write_bytes(
        key.private_bytes(
            encoding=serialization.Encoding.PEM,
            format=serialization.PrivateFormat.TraditionalOpenSSL,
            encryption_algorithm=serialization.NoEncryption(),
        )
    )
    CERT_FILE.write_bytes(cert.public_bytes(serialization.Encoding.PEM))


class InputMapper:
    """Translates incoming phone controller state to Virtual Xbox 360 or Raw SendInput Mouse+KB."""

    def __init__(self) -> None:
        self.gamepad = None
        if HAS_VGAMEPAD:
            try:
                self.gamepad = vg.VX360Gamepad()
                print("[Input] Virtual Xbox 360 controller initialized (ViGEmBus).")
            except Exception as exc:
                print(f"[Input] ViGEmBus unavailable ({exc}); using Mouse + Keyboard mode.")
                self.gamepad = None
        else:
            print("[Input] vgamepad not available on this OS; using Mouse + Keyboard mode.")

        self.mode = "xbox" if self.gamepad is not None else "mouse_kb"
        self.mouse = MouseController()
        self.keyboard = KeyboardController()
        self.pressed_keys: set = set()
        self.pressed_mouse: set = set()
        self.pressed_xbox: set = set()

        self._mx_rem = 0.0
        self._my_rem = 0.0
        self._target_mx = 0.0
        self._target_my = 0.0
        self.packet_count = 0
        self.last_log_time = time.monotonic()

        if self.gamepad is not None:
            self.xbox_button_map = {
                "A": vg.XUSB_BUTTON.XUSB_GAMEPAD_A,
                "B": vg.XUSB_BUTTON.XUSB_GAMEPAD_B,
                "X": vg.XUSB_BUTTON.XUSB_GAMEPAD_X,
                "Y": vg.XUSB_BUTTON.XUSB_GAMEPAD_Y,
                "LB": vg.XUSB_BUTTON.XUSB_GAMEPAD_LEFT_SHOULDER,
                "RB": vg.XUSB_BUTTON.XUSB_GAMEPAD_RIGHT_SHOULDER,
                "START": vg.XUSB_BUTTON.XUSB_GAMEPAD_START,
                "BACK": vg.XUSB_BUTTON.XUSB_GAMEPAD_BACK,
                "UP": vg.XUSB_BUTTON.XUSB_GAMEPAD_DPAD_UP,
                "DOWN": vg.XUSB_BUTTON.XUSB_GAMEPAD_DPAD_DOWN,
                "LEFT": vg.XUSB_BUTTON.XUSB_GAMEPAD_DPAD_LEFT,
                "RIGHT": vg.XUSB_BUTTON.XUSB_GAMEPAD_DPAD_RIGHT,
                "L3": vg.XUSB_BUTTON.XUSB_GAMEPAD_LEFT_THUMB,
                "R3": vg.XUSB_BUTTON.XUSB_GAMEPAD_RIGHT_THUMB,
            }
        else:
            self.xbox_button_map = {}

        self.kb_button_map = {
            "RT": MouseButton.left,
            "LT": MouseButton.right,
            "A": Key.space,
            "B": "c",
            "X": "r",
            "Y": "e",
            "LB": "q",
            "RB": "f",
            "L3": Key.shift,
            "R3": "v",
            "UP": "1",
            "DOWN": "2",
            "LEFT": "4",
            "RIGHT": "g",
            "START": Key.esc,
            "BACK": Key.tab,
        }

    def update_keymap(self, raw_map: dict) -> None:
        self.release_all()
        for btn_id, key_str in raw_map.items():
            if btn_id in BUTTON_BITS:
                resolved = resolve_pc_key(str(key_str))
                if resolved is not None:
                    self.kb_button_map[btn_id] = resolved

    def set_mode(self, requested_mode: str) -> str:
        self.release_all()
        if requested_mode == "xbox" and self.gamepad is not None:
            self.mode = "xbox"
        else:
            self.mode = "mouse_kb"
        return self.mode

    def _move_mouse_rel(self, dx: float, dy: float) -> None:
        self._target_mx += dx
        self._target_my += dy

    def step_mouse_smoother(self) -> None:
        if self.mode != "mouse_kb":
            self._target_mx = 0.0
            self._target_my = 0.0
            return
        if abs(self._target_mx) < 0.005 and abs(self._target_my) < 0.005:
            return
        step_x = self._target_mx * 0.75
        step_y = self._target_my * 0.75
        self._target_mx -= step_x
        self._target_my -= step_y

        self._mx_rem += step_x
        self._my_rem += step_y
        ix = int(self._mx_rem)
        iy = int(self._my_rem)
        self._mx_rem -= ix
        self._my_rem -= iy
        if ix == 0 and iy == 0:
            return
        if IS_WINDOWS:
            win_mouse_move(ix, iy)
        else:
            self.mouse.move(ix, iy)

    def _set_binding(self, binding, down: bool) -> None:
        if isinstance(binding, MouseButton):
            if down and binding not in self.pressed_mouse:
                if IS_WINDOWS:
                    win_mouse_btn(binding, True)
                else:
                    self.mouse.press(binding)
                self.pressed_mouse.add(binding)
            elif not down and binding in self.pressed_mouse:
                if IS_WINDOWS:
                    win_mouse_btn(binding, False)
                else:
                    self.mouse.release(binding)
                self.pressed_mouse.discard(binding)
        else:
            if down and binding not in self.pressed_keys:
                if IS_WINDOWS:
                    win_key_event(binding, True)
                else:
                    self.keyboard.press(binding)
                self.pressed_keys.add(binding)
            elif not down and binding in self.pressed_keys:
                if IS_WINDOWS:
                    win_key_event(binding, False)
                else:
                    self.keyboard.release(binding)
                self.pressed_keys.discard(binding)

    def release_all(self) -> None:
        for k in list(self.pressed_keys):
            try:
                if IS_WINDOWS:
                    win_key_event(k, False)
                else:
                    self.keyboard.release(k)
            except Exception:
                pass
        self.pressed_keys.clear()

        for b in list(self.pressed_mouse):
            try:
                if IS_WINDOWS:
                    win_mouse_btn(b, False)
                else:
                    self.mouse.release(b)
            except Exception:
                pass
        self.pressed_mouse.clear()

        if self.gamepad is not None:
            for btn in list(self.pressed_xbox):
                try:
                    self.gamepad.release_button(button=btn)
                except Exception:
                    pass
            self.pressed_xbox.clear()
            self.gamepad.left_joystick_float(0.0, 0.0)
            self.gamepad.right_joystick_float(0.0, 0.0)
            self.gamepad.left_trigger_float(0.0)
            self.gamepad.right_trigger_float(0.0)
            self.gamepad.update()

    def apply_binary_state(self, payload: bytes) -> None:
        if len(payload) != STATE_STRUCT.size:
            return
        msg_type, lx_i, ly_i, gx_i, gy_i, btn_mask, gyro_mode_id, _seq = STATE_STRUCT.unpack(payload)
        if msg_type != 1:
            return

        lx = lx_i / 32767.0
        ly = ly_i / 32767.0
        gyro_mode = "steer" if gyro_mode_id == 1 else "aim"

        if self.mode == "xbox" or gyro_mode == "steer":
            gx = gx_i / 32767.0
            gy = gy_i / 32767.0
        else:
            gx = gx_i / 100.0
            gy = gy_i / 100.0

        buttons = {name: bool(btn_mask & (1 << idx)) for idx, name in enumerate(BUTTON_BITS)}
        self._apply(lx, ly, gx, gy, gyro_mode, buttons)

    def apply_json_state(self, data: dict) -> None:
        lx = float(data.get("lx", 0.0))
        ly = float(data.get("ly", 0.0))
        gx = float(data.get("gx", 0.0))
        gy = float(data.get("gy", 0.0))
        gyro_mode = data.get("gyroMode", "aim")
        buttons = data.get("buttons", {})
        self._apply(lx, ly, gx, gy, gyro_mode, buttons)

    def _apply(self, lx: float, ly: float, gx: float, gy: float, gyro_mode: str, buttons: dict) -> None:
        self.packet_count += 1
        now = time.monotonic()
        if now - self.last_log_time >= 2.0:
            active_btns = [k for k, v in buttons.items() if v]
            print(
                f"[Live] mode={self.mode} pkts={self.packet_count} "
                f"L=({lx:+.2f},{ly:+.2f}) R/Look=({gx:+.2f},{gy:+.2f}) btns={active_btns}"
            )
            self.packet_count = 0
            self.last_log_time = now

        if self.mode == "xbox" and self.gamepad is not None:
            if gyro_mode == "steer":
                steer_x = max(-1.0, min(1.0, gx))
                final_lx = steer_x if abs(steer_x) > abs(lx) else lx
                self.gamepad.left_joystick_float(x_value_float=final_lx, y_value_float=-ly)
                self.gamepad.right_joystick_float(x_value_float=0.0, y_value_float=0.0)
            else:
                self.gamepad.left_joystick_float(x_value_float=lx, y_value_float=-ly)
                rx = max(-1.0, min(1.0, gx))
                ry = max(-1.0, min(1.0, -gy))
                self.gamepad.right_joystick_float(x_value_float=rx, y_value_float=ry)

            self.gamepad.left_trigger_float(1.0 if buttons.get("LT") else 0.0)
            self.gamepad.right_trigger_float(1.0 if buttons.get("RT") else 0.0)

            for name, xbox_btn in self.xbox_button_map.items():
                is_down = bool(buttons.get(name, False))
                if is_down and xbox_btn not in self.pressed_xbox:
                    self.gamepad.press_button(button=xbox_btn)
                    self.pressed_xbox.add(xbox_btn)
                elif not is_down and xbox_btn in self.pressed_xbox:
                    self.gamepad.release_button(button=xbox_btn)
                    self.pressed_xbox.discard(xbox_btn)

            self.gamepad.update()
            return

        # Mouse + Keyboard mode
        deadzone = 0.25
        if gyro_mode == "steer":
            self._set_binding("a", gx < -deadzone or lx < -deadzone)
            self._set_binding("d", gx > deadzone or lx > deadzone)
        else:
            self._set_binding("a", lx < -deadzone)
            self._set_binding("d", lx > deadzone)
            if abs(gx) > 0.001 or abs(gy) > 0.001:
                self._move_mouse_rel(gx, gy)

        self._set_binding("w", ly < -deadzone)
        self._set_binding("s", ly > deadzone)

        for name, binding in self.kb_button_map.items():
            self._set_binding(binding, bool(buttons.get(name, False)))


mapper = InputMapper()


def enable_tcp_nodelay(request: web.Request) -> None:
    transport = request.transport
    if transport is not None:
        sock = transport.get_extra_info("socket")
        if sock is not None:
            try:
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except Exception:
                pass


async def index_handler(request: web.Request) -> web.FileResponse:
    return web.FileResponse(STATIC_DIR / "index.html")


async def api_config_get(request: web.Request) -> web.Response:
    if CONFIG_FILE.exists():
        try:
            data = json.loads(CONFIG_FILE.read_text(encoding="utf-8"))
            return web.json_response({"exists": True, "config": data})
        except Exception:
            pass
    return web.json_response({"exists": False})


async def api_config_post(request: web.Request) -> web.Response:
    data = await request.json()
    CONFIG_FILE.write_text(json.dumps(data, indent=2), encoding="utf-8")
    # Also apply keymap immediately
    buttons = data.get("hud", {}).get("buttons", [])
    keymap = {b["id"]: b["key"] for b in buttons if "id" in b and "key" in b}
    mapper.update_keymap(keymap)
    return web.json_response({"ok": True})


async def api_hello_handler(request: web.Request) -> web.Response:
    enable_tcp_nodelay(request)
    return web.json_response({
        "mode": mapper.mode,
        "xboxAvailable": mapper.gamepad is not None,
    })


async def api_state_handler(request: web.Request) -> web.Response:
    enable_tcp_nodelay(request)
    payload = await request.read()
    mapper.apply_binary_state(payload)
    return web.Response(status=204)


async def api_cmd_handler(request: web.Request) -> web.Response:
    enable_tcp_nodelay(request)
    data = await request.json()
    cmd_type = data.get("type")
    if cmd_type == "set_keymap":
        mapper.update_keymap(data.get("keymap", {}))
        return web.json_response({"ok": True})
    if cmd_type == "set_mode":
        new_mode = mapper.set_mode(data.get("mode", "mouse_kb"))
        print(f"[HTTP] Switched mode -> {new_mode}")
        return web.json_response({
            "mode": new_mode,
            "xboxAvailable": mapper.gamepad is not None,
        })
    return web.json_response({"ok": True})


async def ws_handler(request: web.Request) -> web.WebSocketResponse:
    enable_tcp_nodelay(request)
    ws = web.WebSocketResponse(heartbeat=10.0)
    await ws.prepare(request)

    peer = request.remote
    print(f"[WS] Phone connected from {peer} (mode={mapper.mode})")

    await ws.send_json({
        "type": "hello",
        "mode": mapper.mode,
        "xboxAvailable": mapper.gamepad is not None,
    })

    try:
        async for msg in ws:
            if msg.type == WSMsgType.BINARY:
                mapper.apply_binary_state(msg.data)
            elif msg.type == WSMsgType.TEXT:
                try:
                    data = json.loads(msg.data)
                except json.JSONDecodeError:
                    continue

                msg_type = data.get("type")
                if msg_type == "state":
                    mapper.apply_json_state(data)
                elif msg_type == "set_keymap":
                    mapper.update_keymap(data.get("keymap", {}))
                elif msg_type == "set_mode":
                    new_mode = mapper.set_mode(data.get("mode", "mouse_kb"))
                    print(f"[WS] Switched mode -> {new_mode}")
                    await ws.send_json({
                        "type": "mode_changed",
                        "mode": new_mode,
                        "xboxAvailable": mapper.gamepad is not None,
                    })
                elif msg_type == "ping":
                    await ws.send_json({"type": "pong", "t": data.get("t")})
            elif msg.type == WSMsgType.ERROR:
                print(f"[WS] Error: {ws.exception()}")
    finally:
        mapper.release_all()
        print(f"[WS] Phone disconnected ({peer}); released all inputs.")

    return ws


def print_banner(local_ips: list[str], adb_ok: bool, adb_msg: str) -> None:
    primary_ip = local_ips[0]
    https_url = f"https://{primary_ip}:{HTTPS_PORT}"
    usb_url = f"http://localhost:{USB_HTTP_PORT}"
    print("\n" + "=" * 64)
    print("  PHONE GYRO CONTROLLER SERVER (FPS CLAW + USB EDITION)")
    print("=" * 64)
    print(f"  Active Mode    : {'Virtual Xbox 360 (Native XInput)' if mapper.mode == 'xbox' else 'Mouse + Keyboard (Raw SendInput)'}")
    print(f"  USB Cable (ADB): {usb_url}  [{adb_msg}]")
    print(f"  iPhone USB/WiFi: {https_url}")
    print(f"  iOS Native UDP : {primary_ip}:{UDP_PORT}")
    if len(local_ips) > 1:
        print(f"  Other Local IPs: {', '.join(f'https://{ip}:{HTTPS_PORT}' for ip in local_ips[1:])}")
    print("=" * 64)

    qr = qrcode.QRCode(border=1)
    qr.add_data(https_url)
    qr.make(fit=True)
    qr.print_ascii(invert=True)
    print("Press Ctrl+C to stop.\n")


class UdpControllerProtocol(asyncio.DatagramProtocol):
    def datagram_received(self, data: bytes, addr) -> None:
        if len(data) == 2 and data[0] == 2:
            new_mode = mapper.set_mode("xbox" if data[1] == 1 else "mouse_kb")
            print(f"[UDP] Switched mode -> {new_mode} (from {addr[0]})")
            return
        mapper.apply_binary_state(data)


async def run_servers() -> None:
    local_ips = get_all_local_ips()
    ensure_self_signed_cert(local_ips)
    adb_ok, adb_msg = setup_adb_usb_forward()

    ssl_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ssl_ctx.load_cert_chain(certfile=str(CERT_FILE), keyfile=str(KEY_FILE))

    app = web.Application()
    app.router.add_get("/", index_handler)
    app.router.add_get("/ws", ws_handler)
    app.router.add_get("/api/hello", api_hello_handler)
    app.router.add_post("/api/state", api_state_handler)
    app.router.add_post("/api/cmd", api_cmd_handler)
    app.router.add_get("/api/config", api_config_get)
    app.router.add_post("/api/config", api_config_post)

    runner = web.AppRunner(app, access_log=None)
    await runner.setup()

    usb_site = web.TCPSite(runner, "127.0.0.1", USB_HTTP_PORT)
    await usb_site.start()

    https_site = web.TCPSite(runner, "0.0.0.0", HTTPS_PORT, ssl_context=ssl_ctx)
    await https_site.start()

    loop = asyncio.get_running_loop()
    udp_transport, _ = await loop.create_datagram_endpoint(
        UdpControllerProtocol, local_addr=("0.0.0.0", UDP_PORT)
    )

    print_banner(local_ips, adb_ok, adb_msg)

    async def mouse_smooth_loop() -> None:
        while True:
            mapper.step_mouse_smoother()
            await asyncio.sleep(0.002)

    smoother_task = asyncio.create_task(mouse_smooth_loop())
    try:
        while True:
            await asyncio.sleep(3600)
    finally:
        smoother_task.cancel()
        udp_transport.close()
        await runner.cleanup()


if __name__ == "__main__":
    try:
        asyncio.run(run_servers())
    except KeyboardInterrupt:
        mapper.release_all()
        print("\nServer stopped.")
