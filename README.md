# Phone Gyro Controller for PC (Low-Latency USB Cable Edition)

Turn your phone into a **native Xbox 360 controller** with **< 5–10 ms latency** over a USB cable—no phone app install required.

## How It Achieves < 5–10 ms Latency & Full Game Compatibility
1. **14-Byte Binary WebSocket Protocol + `TCP_NODELAY`**: Sends compact binary frames immediately on every touch/gyro event (no JSON parsing overhead, no Nagle buffering delay).
2. **USB Cable Transport (1–3 ms)**:
   - **Android (ADB Reverse)**: Automatically tunnels `http://localhost:8444` over your USB cable with zero Wi-Fi jitter and no HTTPS certificate warning.
   - **Android / iPhone (USB Tethering)**: Plug in via USB, enable USB Tethering (or Personal Hotspot via USB on iOS), and open the `https://...` URL shown in the terminal.
3. **Native Virtual Xbox 360 Controller (Windows)**: Uses `vgamepad` + ViGEmBus so games (Steam, Xbox, Epic, Forza, COD, Rocket League, etc.) detect a real hardware Xbox 360 controller natively.

## Setup in VS Code

1. Extract this folder and open `phone-gyro-controller` in **VS Code**.
2. Install Python dependencies in the VS Code terminal:
   ```bash
   pip install -r requirements.txt
   ```
3. **For games to register it as a real Xbox 360 controller (Windows)**:
   Install the free [ViGEmBus driver](https://github.com/nefarius/ViGEmBus/releases) once.
   *(Without ViGEmBus, it automatically falls back to Mouse + Keyboard mode.)*
4. **Connect via USB Cable**:
   - **Android (Recommended — fastest)**:
     1. Enable **USB Debugging** on your phone (Settings → Developer Options).
     2. Install [Android Platform Tools (`adb`)](https://developer.android.com/tools/releases/platform-tools) on your PC (or add `adb` to PATH).
     3. Plug in your USB cable and run `python server.py` (it automatically runs `adb reverse tcp:8444 tcp:8444`).
     4. Open `http://localhost:8444` in Chrome on your phone!
   - **iPhone or Android without ADB**:
     1. Plug in your USB cable and turn on **USB Tethering** (Android) or **Personal Hotspot** (iPhone).
     2. Run `python server.py` and open the `https://<ip>:8443` URL shown in the terminal (accept the self-signed certificate warning once).
5. Check the live **`-- ms`** badge in the top bar—over USB cable it typically reads **1–4 ms**.
