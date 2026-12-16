use std::net::UdpSocket;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

#[cfg(windows)]
use vigem_client::{Client as VigemClient, TargetId, XButtons, XGamepad, Xbox360Wired};

#[cfg(windows)]
mod win_input {
    use std::mem::size_of;

    pub const INPUT_MOUSE: u32 = 0;
    pub const INPUT_KEYBOARD: u32 = 1;

    pub const MOUSEEVENTF_MOVE: u32 = 0x0001;
    pub const MOUSEEVENTF_LEFTDOWN: u32 = 0x0002;
    pub const MOUSEEVENTF_LEFTUP: u32 = 0x0004;
    pub const MOUSEEVENTF_RIGHTDOWN: u32 = 0x0008;
    pub const MOUSEEVENTF_RIGHTUP: u32 = 0x0010;
    pub const MOUSEEVENTF_MIDDLEDOWN: u32 = 0x0020;
    pub const MOUSEEVENTF_MIDDLEUP: u32 = 0x0040;

    pub const KEYEVENTF_KEYUP: u32 = 0x0002;
    pub const KEYEVENTF_SCANCODE: u32 = 0x0008;

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct MouseInput {
        pub dx: i32,
        pub dy: i32,
        pub mouse_data: u32,
        pub dw_flags: u32,
        pub time: u32,
        pub dw_extra_info: usize,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct KeybdInput {
        pub w_vk: u16,
        pub w_scan: u16,
        pub dw_flags: u32,
        pub time: u32,
        pub dw_extra_info: usize,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct HardwareInput {
        pub u_msg: u32,
        pub w_param_l: u16,
        pub w_param_h: u16,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub union InputUnion {
        pub mi: MouseInput,
        pub ki: KeybdInput,
        pub hi: HardwareInput,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct Input {
        pub r#type: u32,
        pub u: InputUnion,
    }

    #[link(name = "user32")]
    extern "system" {
        fn SendInput(c_inputs: u32, p_inputs: *const Input, cb_size: i32) -> u32;
    }

    #[link(name = "winmm")]
    extern "system" {
        fn timeBeginPeriod(u_period: u32) -> u32;
        fn timeEndPeriod(u_period: u32) -> u32;
    }

    pub fn enable_1ms_timer() {
        unsafe {
            timeBeginPeriod(1);
        }
    }

    pub fn disable_1ms_timer() {
        unsafe {
            timeEndPeriod(1);
        }
    }

    pub fn move_mouse_rel(dx: i32, dy: i32) {
        if dx == 0 && dy == 0 {
            return;
        }
        let inp = Input {
            r#type: INPUT_MOUSE,
            u: InputUnion {
                mi: MouseInput {
                    dx,
                    dy,
                    mouse_data: 0,
                    dw_flags: MOUSEEVENTF_MOVE,
                    time: 0,
                    dw_extra_info: 0,
                },
            },
        };
        unsafe {
            SendInput(1, &inp, size_of::<Input>() as i32);
        }
    }

    pub fn mouse_button(flags: u32) {
        let inp = Input {
            r#type: INPUT_MOUSE,
            u: InputUnion {
                mi: MouseInput {
                    dx: 0,
                    dy: 0,
                    mouse_data: 0,
                    dw_flags: flags,
                    time: 0,
                    dw_extra_info: 0,
                },
            },
        };
        unsafe {
            SendInput(1, &inp, size_of::<Input>() as i32);
        }
    }

    pub fn key_scancode(scan: u16, down: bool) {
        let flags = if down {
            KEYEVENTF_SCANCODE
        } else {
            KEYEVENTF_SCANCODE | KEYEVENTF_KEYUP
        };
        let inp = Input {
            r#type: INPUT_KEYBOARD,
            u: InputUnion {
                ki: KeybdInput {
                    w_vk: 0,
                    w_scan: scan,
                    dw_flags: flags,
                    time: 0,
                    dw_extra_info: 0,
                },
            },
        };
        unsafe {
            SendInput(1, &inp, size_of::<Input>() as i32);
        }
    }
}

#[derive(Default)]
struct MouseAccum {
    target_x: f64,
    target_y: f64,
    rem_x: f64,
    rem_y: f64,
}

#[derive(Default)]
struct XboxSmooth {
    active: bool,
    buttons: u16,
    lt: u8,
    rt: u8,
    lx: i16,
    ly: i16,
    target_rx: f64,
    target_ry: f64,
    smooth_rx: f64,
    smooth_ry: f64,
    last_pkt: Option<Instant>,
}

#[derive(Clone, Copy)]
enum Bind {
    Key(u16),
    Lmb,
    Rmb,
    Mmb,
}

fn parse_bind(name: &str) -> Option<Bind> {
    match name.trim().to_ascii_lowercase().as_str() {
        "lmb" | "left_click" => Some(Bind::Lmb),
        "rmb" | "right_click" => Some(Bind::Rmb),
        "mmb" | "middle_click" => Some(Bind::Mmb),
        "esc" | "escape" => Some(Bind::Key(0x01)),
        "1" => Some(Bind::Key(0x02)), "2" => Some(Bind::Key(0x03)), "3" => Some(Bind::Key(0x04)),
        "4" => Some(Bind::Key(0x05)), "5" => Some(Bind::Key(0x06)), "6" => Some(Bind::Key(0x07)),
        "7" => Some(Bind::Key(0x08)), "8" => Some(Bind::Key(0x09)), "9" => Some(Bind::Key(0x0A)),
        "0" => Some(Bind::Key(0x0B)), "tab" => Some(Bind::Key(0x0F)),
        "q" => Some(Bind::Key(0x10)), "w" => Some(Bind::Key(0x11)), "e" => Some(Bind::Key(0x12)),
        "r" => Some(Bind::Key(0x13)), "t" => Some(Bind::Key(0x14)), "y" => Some(Bind::Key(0x15)),
        "u" => Some(Bind::Key(0x16)), "i" => Some(Bind::Key(0x17)), "o" => Some(Bind::Key(0x18)),
        "p" => Some(Bind::Key(0x19)), "a" => Some(Bind::Key(0x1E)), "s" => Some(Bind::Key(0x1F)),
        "d" => Some(Bind::Key(0x20)), "f" => Some(Bind::Key(0x21)), "g" => Some(Bind::Key(0x22)),
        "h" => Some(Bind::Key(0x23)), "j" => Some(Bind::Key(0x24)), "k" => Some(Bind::Key(0x25)),
        "l" => Some(Bind::Key(0x26)), "shift" | "lshift" => Some(Bind::Key(0x2A)),
        "z" => Some(Bind::Key(0x2C)), "x" => Some(Bind::Key(0x2D)), "c" => Some(Bind::Key(0x2E)),
        "v" => Some(Bind::Key(0x2F)), "b" => Some(Bind::Key(0x30)), "n" => Some(Bind::Key(0x31)),
        "m" => Some(Bind::Key(0x32)), "ctrl" | "lctrl" => Some(Bind::Key(0x1D)),
        "alt" | "lalt" => Some(Bind::Key(0x38)), "space" => Some(Bind::Key(0x39)),
        "f1" => Some(Bind::Key(0x3B)), "f2" => Some(Bind::Key(0x3C)), "f3" => Some(Bind::Key(0x3D)),
        "f4" => Some(Bind::Key(0x3E)), "f5" => Some(Bind::Key(0x3F)), "f6" => Some(Bind::Key(0x40)),
        "f7" => Some(Bind::Key(0x41)), "f8" => Some(Bind::Key(0x42)), "f9" => Some(Bind::Key(0x43)),
        "f10" => Some(Bind::Key(0x44)), "f11" => Some(Bind::Key(0x57)), "f12" => Some(Bind::Key(0x58)),
        _ => None,
    }
}

fn default_binds() -> [Option<Bind>; 32] {
    let mut arr = [None; 32];
    arr[0] = Some(Bind::Key(0x39));  // A -> Space
    arr[1] = Some(Bind::Key(0x2E));  // B -> C
    arr[2] = Some(Bind::Key(0x13));  // X -> R
    arr[3] = Some(Bind::Key(0x12));  // Y -> E
    arr[4] = Some(Bind::Key(0x10));  // LB -> Q
    arr[5] = Some(Bind::Key(0x21));  // RB -> F
    arr[6] = Some(Bind::Rmb);        // LT -> RMB
    arr[7] = Some(Bind::Lmb);        // RT -> LMB
    arr[8] = Some(Bind::Key(0x0F));  // BACK -> Tab
    arr[9] = Some(Bind::Key(0x01));  // START -> Esc
    arr[10] = Some(Bind::Key(0x05)); // UP -> 4
    arr[11] = Some(Bind::Key(0x03)); // DOWN -> 2
    arr[12] = Some(Bind::Key(0x02)); // LEFT -> 1
    arr[13] = Some(Bind::Key(0x22)); // RIGHT -> G
    arr[14] = Some(Bind::Key(0x2A)); // L3 -> Shift
    arr[15] = Some(Bind::Key(0x2F)); // R3 -> V
    arr
}

fn main() {
    #[cfg(windows)]
    win_input::enable_1ms_timer();

    let sock = UdpSocket::bind("0.0.0.0:8445").expect("Failed to bind UDP port 8445");
    println!("============================================================");
    println!("  GYROPAD RUST 1000Hz UDP SERVER (G-SYNC ZERO-JITTER)");
    println!("============================================================");
    println!("  Listening on UDP 0.0.0.0:8445");
    println!("  Run as Administrator if your game runs elevated.");
    println!("  Press Ctrl+C to stop.");
    println!("============================================================");

    let accum = Arc::new(Mutex::new(MouseAccum::default()));
    let accum_thread = Arc::clone(&accum);
    #[cfg(windows)]
    let mut xbox_target: Option<Xbox360Wired<VigemClient>> = match VigemClient::connect() {
        Ok(c) => {
            let mut target = Xbox360Wired::new(c, TargetId::XBOX360_WIRED);
            if target.plugin().is_ok() && target.wait_ready().is_ok() {
                println!("[Input] Virtual Xbox 360 controller initialized (ViGEmBus)!");
                Some(target)
            } else {
                println!("[Input] ViGEmBus plugin failed; Mouse+KB only.");
                None
            }
        }
        Err(_) => {
            println!("[Input] ViGEmBus not found; Mouse+KB only.");
            None
        }
    };

    let xbox_state = Arc::new(Mutex::new(XboxSmooth::default()));
    let xbox_thread = Arc::clone(&xbox_state);

    // 1000Hz (1ms) SendInput + 500Hz ViGEmBus Xbox smoother thread
    thread::spawn(move || {
        let mut next_tick = Instant::now();
        let mut tick_count: u64 = 0;
        loop {
            next_tick += Duration::from_micros(1000);
            tick_count += 1;

            let mut dx_i = 0i32;
            let mut dy_i = 0i32;
            {
                let mut a = accum_thread.lock().unwrap();
                let sx = a.target_x * 0.24;
                let sy = a.target_y * 0.24;
                a.target_x -= sx;
                a.target_y -= sy;
                a.rem_x += sx;
                a.rem_y += sy;

                dx_i = a.rem_x.trunc() as i32;
                dy_i = a.rem_y.trunc() as i32;
                a.rem_x -= dx_i as f64;
                a.rem_y -= dy_i as f64;
            }
            #[cfg(windows)]
            if dx_i != 0 || dy_i != 0 {
                win_input::move_mouse_rel(dx_i, dy_i);
            }

            // Update Virtual Xbox 360 at 500Hz (every 2ms) with smooth EMA + anti-deadzone
            if tick_count % 2 == 0 {
                #[cfg(windows)]
                if let Some(ref mut target) = xbox_target {
                    let mut xs = xbox_thread.lock().unwrap();
                    if xs.active {
                        if let Some(lp) = xs.last_pkt {
                            if lp.elapsed() > Duration::from_millis(80) {
                                xs.target_rx = 0.0;
                                xs.target_ry = 0.0;
                            }
                        }
                        // Smooth EMA interpolation eliminates choppy 0->20000->0 jumps
                        xs.smooth_rx += (xs.target_rx - xs.smooth_rx) * 0.28;
                        xs.smooth_ry += (xs.target_ry - xs.smooth_ry) * 0.28;
                        if xs.smooth_rx.abs() < 40.0 && xs.target_rx == 0.0 { xs.smooth_rx = 0.0; }
                        if xs.smooth_ry.abs() < 40.0 && xs.target_ry == 0.0 { xs.smooth_ry = 0.0; }

                        let gp = XGamepad {
                            buttons: XButtons(xs.buttons),
                            left_trigger: xs.lt,
                            right_trigger: xs.rt,
                            thumb_lx: xs.lx,
                            thumb_ly: xs.ly,
                            thumb_rx: xs.smooth_rx.clamp(-32767.0, 32767.0) as i16,
                            thumb_ry: xs.smooth_ry.clamp(-32767.0, 32767.0) as i16,
                        };
                        let _ = target.update(&gp);
                    }
                }
            }

            let now = Instant::now();
            if next_tick > now {
                thread::sleep(next_tick - now);
            } else {
                next_tick = now;
            }
        }
    });

    let mut buf = [0u8; 64];
    let mut prev_btns: u32 = 0;
    let mut wasd = [false; 4]; // W(0x11), A(0x1E), S(0x1F), D(0x20)
    let wasd_scans: [u16; 4] = [0x11, 0x1E, 0x1F, 0x20];
    let mut pkt_count: u64 = 0;
    let mut last_log = Instant::now();
    let mut phone_xbox_mode = false;
    let mut binds = default_binds();

    loop {
        let (len, _src) = match sock.recv_from(&mut buf) {
            Ok(v) => v,
            Err(_) => continue,
        };
        if len >= 2 && buf[0] == 2 {
            phone_xbox_mode = buf[1] == 1;
            println!(
                "[Mode] Switched to {}.",
                if phone_xbox_mode { "Xbox 360 (ViGEmBus)" } else { "Mouse+KB (1000Hz SendInput)" }
            );
            continue;
        }
        if len >= 3 && buf[0] == 3 {
            let bit = buf[1] as usize;
            if bit < 32 {
                if let Ok(key_str) = std::str::from_utf8(&buf[2..len]) {
                    if let Some(b) = parse_bind(key_str) {
                        binds[bit] = Some(b);
                    }
                }
            }
            continue;
        }
        if len < 2 || buf[0] != 1 {
            continue;
        }
        if len != 14 && len != 16 {
            continue;
        }
        if len == 16 && (buf[13] == 0 || buf[13] == 1) {
            let pkt_xbox = buf[13] == 1;
            if pkt_xbox != phone_xbox_mode {
                phone_xbox_mode = pkt_xbox;
                println!(
                    "[Mode] Synced to {}.",
                    if phone_xbox_mode { "Xbox 360 (ViGEmBus)" } else { "Mouse+KB (1000Hz SendInput)" }
                );
            }
        }

        let lx_raw = i16::from_le_bytes([buf[1], buf[2]]);
        let ly_raw = i16::from_le_bytes([buf[3], buf[4]]);
        let gx_raw = i16::from_le_bytes([buf[5], buf[6]]);
        let gy_raw = i16::from_le_bytes([buf[7], buf[8]]);

        let lx = lx_raw as f64 / 32767.0;
        let ly = ly_raw as f64 / 32767.0;
        let gx = gx_raw as f64 / 100.0;
        let gy = gy_raw as f64 / 100.0;

        if phone_xbox_mode {
            let btns = if len == 14 {
                u16::from_le_bytes([buf[9], buf[10]]) as u32
            } else {
                u32::from_le_bytes([buf[9], buf[10], buf[11], buf[12]])
            };
            let mut xmask: u16 = 0;
            if (btns & (1 << 0)) != 0 { xmask |= 0x1000; }  // A
            if (btns & (1 << 1)) != 0 { xmask |= 0x2000; }  // B
            if (btns & (1 << 2)) != 0 { xmask |= 0x4000; }  // X
            if (btns & (1 << 3)) != 0 { xmask |= 0x8000; }  // Y
            if (btns & (1 << 4)) != 0 { xmask |= 0x0100; }  // LB
            if (btns & (1 << 5)) != 0 { xmask |= 0x0200; }  // RB
            if (btns & (1 << 8)) != 0 { xmask |= 0x0020; }  // BACK
            if (btns & (1 << 9)) != 0 { xmask |= 0x0010; }  // START
            if (btns & (1 << 10)) != 0 { xmask |= 0x0001; } // UP
            if (btns & (1 << 11)) != 0 { xmask |= 0x0002; } // DOWN
            if (btns & (1 << 12)) != 0 { xmask |= 0x0004; } // LEFT
            if (btns & (1 << 13)) != 0 { xmask |= 0x0008; } // RIGHT
            if (btns & (1 << 14)) != 0 { xmask |= 0x0040; } // L3
            if (btns & (1 << 15)) != 0 { xmask |= 0x0080; } // R3

            {
                let mut xs = xbox_state.lock().unwrap();
                xs.active = true;
                xs.buttons = xmask;
                xs.lt = if (btns & (1 << 6)) != 0 { 255 } else { 0 };
                xs.rt = if (btns & (1 << 7)) != 0 { 255 } else { 0 };
                xs.lx = lx_raw;
                xs.ly = ly_raw.saturating_neg();
                xs.target_rx = gx_raw as f64;
                xs.target_ry = gy_raw.saturating_neg() as f64;
                xs.last_pkt = Some(Instant::now());
            }
            pkt_count += 1;
            if last_log.elapsed() >= Duration::from_secs(2) {
                println!("[Live Rust Xbox360] pkts={} stick=({:.2},{:.2}) btns=0x{:04x}", pkt_count, lx, ly, btns);
                last_log = Instant::now();
            }
            continue;
        }

        let btns = if len == 14 {
            u16::from_le_bytes([buf[9], buf[10]]) as u32
        } else {
            u32::from_le_bytes([buf[9], buf[10], buf[11], buf[12]])
        };

        if gx.abs() > 0.005 || gy.abs() > 0.005 {
            let mut a = accum.lock().unwrap();
            a.target_x += gx;
            a.target_y += gy;
        }

        // WASD from left thumbstick
        let next_wasd = [ly < -0.35, lx < -0.35, ly > 0.35, lx > 0.35];
        for i in 0..4 {
            if next_wasd[i] != wasd[i] {
                wasd[i] = next_wasd[i];
                #[cfg(windows)]
                win_input::key_scancode(wasd_scans[i], next_wasd[i]);
            }
        }

        // Action buttons
        let changed = btns ^ prev_btns;
        if changed != 0 {
            for bit in 0..32 {
                let mask = 1u32 << bit;
                if (changed & mask) != 0 {
                    let down = (btns & mask) != 0;
                    if let Some(bind) = binds[bit] {
                        #[cfg(windows)]
                        match bind {
                            Bind::Key(sc) => win_input::key_scancode(sc, down),
                            Bind::Lmb => win_input::mouse_button(if down {
                                win_input::MOUSEEVENTF_LEFTDOWN
                            } else {
                                win_input::MOUSEEVENTF_LEFTUP
                            }),
                            Bind::Rmb => win_input::mouse_button(if down {
                                win_input::MOUSEEVENTF_RIGHTDOWN
                            } else {
                                win_input::MOUSEEVENTF_RIGHTUP
                            }),
                            Bind::Mmb => win_input::mouse_button(if down {
                                win_input::MOUSEEVENTF_MIDDLEDOWN
                            } else {
                                win_input::MOUSEEVENTF_MIDDLEUP
                            }),
                        }
                    }
                }
            }
            prev_btns = btns;
        }

        pkt_count += 1;
        if last_log.elapsed() >= Duration::from_secs(2) {
            println!(
                "[Live Rust 1000Hz] pkts={} stick=({:.2},{:.2}) btns=0x{:04x}",
                pkt_count, lx, ly, btns
            );
            last_log = Instant::now();
        }
    }
}
