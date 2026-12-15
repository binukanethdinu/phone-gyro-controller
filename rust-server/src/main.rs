use std::net::UdpSocket;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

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

#[derive(Clone, Copy)]
enum Bind {
    Key(u16),
    Lmb,
    Rmb,
}

// Button bit indices matching iOS app & web app (0..15)
fn bit_to_bind(bit: usize) -> Option<Bind> {
    match bit {
        0 => Some(Bind::Key(0x39)),  // A -> Space (Jump)
        1 => Some(Bind::Key(0x2E)),  // B -> C (Crouch)
        2 => Some(Bind::Key(0x13)),  // X -> R (Reload)
        3 => Some(Bind::Key(0x12)),  // Y -> E (Weapon)
        4 => Some(Bind::Key(0x10)),  // LB -> Q (Skill 2)
        5 => Some(Bind::Key(0x21)),  // RB -> F (Skills)
        6 => Some(Bind::Rmb),        // LT -> Right Click (Aim)
        7 => Some(Bind::Lmb),        // RT -> Left Click (Fire)
        8 => Some(Bind::Key(0x0F)),  // BACK -> Tab
        9 => Some(Bind::Key(0x01)),  // START -> Esc (Menu)
        10 => Some(Bind::Key(0x05)), // D-UP -> 4 (Meds)
        11 => Some(Bind::Key(0x03)), // D-DN -> 2 (Emote)
        12 => Some(Bind::Key(0x02)), // D-L -> 1 (Inspect)
        13 => Some(Bind::Key(0x22)), // D-R -> G (Throw)
        14 => Some(Bind::Key(0x2A)), // L3 -> LShift (Sprint)
        15 => Some(Bind::Key(0x2F)), // R3 -> V (Mark)
        _ => None,
    }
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

    // 1000Hz (1ms) SendInput mouse smoother thread
    thread::spawn(move || {
        let mut next_tick = Instant::now();
        loop {
            next_tick += Duration::from_micros(1000);
            let mut dx_i = 0i32;
            let mut dy_i = 0i32;
            {
                let mut a = accum_thread.lock().unwrap();
                let sx = a.target_x * 0.78;
                let sy = a.target_y * 0.78;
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

    loop {
        let (len, _src) = match sock.recv_from(&mut buf) {
            Ok(v) => v,
            Err(_) => continue,
        };
        if len < 2 || buf[0] != 1 {
            continue;
        }
        if len != 14 && len != 16 {
            continue;
        }

        let lx = i16::from_le_bytes([buf[1], buf[2]]) as f64 / 32767.0;
        let ly = i16::from_le_bytes([buf[3], buf[4]]) as f64 / 32767.0;
        let gx = i16::from_le_bytes([buf[5], buf[6]]) as f64 / 100.0;
        let gy = i16::from_le_bytes([buf[7], buf[8]]) as f64 / 100.0;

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
            for bit in 0..16 {
                let mask = 1u32 << bit;
                if (changed & mask) != 0 {
                    let down = (btns & mask) != 0;
                    if let Some(bind) = bit_to_bind(bit) {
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
