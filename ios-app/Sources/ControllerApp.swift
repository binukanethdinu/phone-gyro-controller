import CoreMotion
import Network
import SwiftUI
import UIKit

// 16-bit button bitmask matching server.py BUTTON_BITS
enum PadBit: Int {
    case a = 0, b, x, y
    case lb, rb, lt, rt
    case back, start
    case up, down, left, right
    case l3, r3
}

struct HudButtonSpec {
    let bit: PadBit
    let title: String
    let xboxTag: String
    let kbTag: String
    let xPct: CGFloat
    let yPct: CGFloat
    let size: CGFloat
    let isRect: Bool
    let borderColor: UIColor
}

final class UdpControllerClient: ObservableObject {
    @Published var isConnected = false
    @Published var pcIP: String = UserDefaults.standard.string(forKey: "pc_ip") ?? "172.20.10.14"
    @Published var pcPort: String = "8445"
    @Published var useXboxMode: Bool = false
    @Published var gyroEnabled: Bool = true
    @Published var touchLookEnabled: Bool = true
    @Published var gyroSpeed: Double = UserDefaults.standard.object(forKey: "gyro_speed") as? Double ?? 20.0 {
        didSet { UserDefaults.standard.set(gyroSpeed, forKey: "gyro_speed") }
    }
    @Published var swipeSpeed: Double = UserDefaults.standard.object(forKey: "swipe_speed") as? Double ?? 50.0 {
        didSet { UserDefaults.standard.set(swipeSpeed, forKey: "swipe_speed") }
    }
    @Published var invertGyroY: Bool = UserDefaults.standard.object(forKey: "invert_gyro_y") as? Bool ?? true {
        didSet { UserDefaults.standard.set(invertGyroY, forKey: "invert_gyro_y") }
    }

    private var connection: NWConnection?
    private let motion = CMMotionManager()
    private let queue = DispatchQueue(label: "udp.controller.queue", qos: .userInteractive)
    private var seq: UInt16 = 0

    var lx: Float = 0
    var ly: Float = 0
    var pendingTouchX: Float = 0
    var pendingTouchY: Float = 0
    var pendingGyroX: Float = 0
    var pendingGyroY: Float = 0
    var buttonMask: UInt16 = 0

    private var timer: DispatchSourceTimer?

    func connect() {
        UserDefaults.standard.set(pcIP, forKey: "pc_ip")
        let portNum = UInt16(pcPort) ?? 8445
        let host = NWEndpoint.Host(pcIP)
        let port = NWEndpoint.Port(rawValue: portNum) ?? 8445

        connection?.cancel()
        let conn = NWConnection(host: host, port: port, using: .udp)
        conn.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                if case .ready = state {
                    self?.isConnected = true
                    self?.sendModePacket()
                }
            }
        }
        conn.start(queue: queue)
        connection = conn

        startMotion()
        startSendLoop()
    }

    func disconnect() {
        timer?.cancel()
        timer = nil
        motion.stopDeviceMotionUpdates()
        connection?.cancel()
        connection = nil
        isConnected = false
    }

    func sendModePacket() {
        var bytes: [UInt8] = [2, useXboxMode ? 1 : 0]
        let data = Data(bytes: &bytes, count: 2)
        connection?.send(content: data, completion: .contentProcessed { _ in })
    }

    private func startMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 200.0
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, self.gyroEnabled, let rr = data?.rotationRate else { return }
            // Convert rad/s -> deg/s
            let radToDeg: Double = 180.0 / .pi
            let yaw = rr.z * radToDeg
            let pitch = rr.x * radToDeg
            let dz = 1.0
            let cleanYaw = abs(yaw) > dz ? yaw : 0
            let cleanPitch = abs(pitch) > dz ? pitch : 0

            let mult = self.gyroSpeed / 50.0
            if self.useXboxMode {
                self.pendingGyroX = Float(max(-1.0, min(1.0, (-cleanYaw / 120.0) * mult)))
                let ySign = self.invertGyroY ? 1.0 : -1.0
                self.pendingGyroY = Float(max(-1.0, min(1.0, (ySign * cleanPitch / 120.0) * mult)))
            } else {
                self.pendingGyroX += Float(-cleanYaw * 0.14 * mult)
                let ySign = self.invertGyroY ? 1.0 : -1.0
                self.pendingGyroY += Float(ySign * cleanPitch * 0.14 * mult)
            }
            self.sendNow()
        }
    }

    func sendNow() {
        queue.async { [weak self] in
            self?.flushPacket()
        }
    }

    private func startSendLoop() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(4)) // 250Hz over USB UDP
        t.setEventHandler { [weak self] in
            self?.flushPacket()
        }
        t.resume()
        timer = t
    }

    private func flushPacket() {
        guard let connection else { return }

        let gx = (gyroEnabled ? pendingGyroX : 0) + (touchLookEnabled ? pendingTouchX : 0)
        let gy = (gyroEnabled ? pendingGyroY : 0) + (touchLookEnabled ? pendingTouchY : 0)

        if !useXboxMode {
            pendingGyroX = 0
            pendingGyroY = 0
            pendingTouchX = 0
            pendingTouchY = 0
        } else {
            pendingTouchX *= 0.55
            pendingTouchY *= 0.55
            if abs(pendingTouchX) < 0.01 { pendingTouchX = 0 }
            if abs(pendingTouchY) < 0.01 { pendingTouchY = 0 }
        }

        func clamp16(_ v: Float) -> Int16 {
            Int16(max(-32767, min(32767, Int(v.rounded()))))
        }

        var packet = Data(capacity: 14)
        var msgType: UInt8 = 1
        var lx16 = clamp16(lx * 32767).littleEndian
        var ly16 = clamp16(ly * 32767).littleEndian
        var gx16: Int16
        var gy16: Int16

        if useXboxMode {
            gx16 = clamp16(max(-1, min(1, gx)) * 32767).littleEndian
            gy16 = clamp16(max(-1, min(1, gy)) * 32767).littleEndian
        } else {
            gx16 = clamp16(gx * 100).littleEndian
            gy16 = clamp16(gy * 100).littleEndian
        }

        var mask = buttonMask.littleEndian
        var gyroMode: UInt8 = 0
        var s = seq.littleEndian
        seq &+= 1

        packet.append(&msgType, count: 1)
        withUnsafeBytes(of: &lx16) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &ly16) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &gx16) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &gy16) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &mask) { packet.append(contentsOf: $0) }
        packet.append(&gyroMode, count: 1)
        withUnsafeBytes(of: &s) { packet.append(contentsOf: $0) }

        connection.send(content: packet, completion: .contentProcessed { _ in })
    }
}

final class HudButtonView: UIView {
    let spec: HudButtonSpec
    private let titleLbl = UILabel()
    private let badgeLbl = UILabel()
    var activeTouches = Set<ObjectIdentifier>()

    init(spec: HudButtonSpec) {
        self.spec = spec
        super.init(frame: .zero)
        backgroundColor = UIColor(red: 0.08, green: 0.11, blue: 0.16, alpha: 0.88)
        layer.borderWidth = 2
        layer.borderColor = spec.borderColor.cgColor
        layer.cornerRadius = spec.isRect ? 12 : spec.size / 2

        titleLbl.text = spec.title
        titleLbl.font = .boldSystemFont(ofSize: max(7, min(20, spec.size * 0.18)))
        titleLbl.textColor = .white
        titleLbl.textAlignment = .center
        titleLbl.isHidden = spec.size < 26

        badgeLbl.text = spec.kbTag
        badgeLbl.font = .boldSystemFont(ofSize: max(6, min(14, spec.size * 0.13)))
        badgeLbl.textColor = UIColor(red: 0.58, green: 0.77, blue: 0.99, alpha: 1)
        badgeLbl.textAlignment = .center
        badgeLbl.isHidden = spec.size < 38

        let stack = UIStackView(arrangedSubviews: [titleLbl, badgeLbl])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func updateMode(useXbox: Bool) {
        badgeLbl.text = useXbox ? spec.xboxTag : spec.kbTag
    }

    func setPressed(_ pressed: Bool) {
        backgroundColor = pressed
            ? spec.borderColor.withAlphaComponent(0.38)
            : UIColor(red: 0.08, green: 0.11, blue: 0.16, alpha: 0.88)
        transform = pressed ? CGAffineTransform(scaleX: 0.92, y: 0.92) : .identity
    }
}

final class GamepadCanvasView: UIView {
    private let client: UdpControllerClient
    private let stickOuter = UIView()
    private let stickKnob = UIView()
    private var buttonViews: [HudButtonView] = []
    private var stickTouch: ObjectIdentifier?
    private var lookTouch: ObjectIdentifier?
    private let haptics = UIImpactFeedbackGenerator(style: .light)

    private let specs: [HudButtonSpec] = [
        .init(bit: .rt,    title: "FIRE",    xboxTag: "RT",   kbTag: "LMB",   xPct: 0.21, yPct: 0.20, size: 215, isRect: true,  borderColor: .systemRed),
        .init(bit: .lt,    title: "AIM",     xboxTag: "LT",   kbTag: "RMB",   xPct: 0.75, yPct: 0.21, size: 200, isRect: true,  borderColor: .systemOrange),
        .init(bit: .a,     title: "JUMP",    xboxTag: "A",    kbTag: "SPACE", xPct: 0.93, yPct: 0.52, size: 165, isRect: false, borderColor: .systemGreen),
        .init(bit: .b,     title: "CROUCH",  xboxTag: "B",    kbTag: "C",     xPct: 0.81, yPct: 0.83, size: 140, isRect: false, borderColor: .systemRed),
        .init(bit: .l3,    title: "SPRINT",  xboxTag: "L3",   kbTag: "SHIFT", xPct: 0.16, yPct: 0.53, size: 56,  isRect: true,  borderColor: .systemBlue),
        .init(bit: .left,  title: "INSPECT", xboxTag: "D-L",  kbTag: "1",     xPct: 0.55, yPct: 0.19, size: 46,  isRect: true,  borderColor: .darkGray),
        .init(bit: .lb,    title: "SKILL 2", xboxTag: "LB",   kbTag: "Q",     xPct: 0.61, yPct: 0.34, size: 72,  isRect: false, borderColor: .systemBlue),
        .init(bit: .rb,    title: "SKILLS",  xboxTag: "RB",   kbTag: "F",     xPct: 0.70, yPct: 0.48, size: 62,  isRect: false, borderColor: .systemBlue),
        .init(bit: .x,     title: "RELOAD",  xboxTag: "X",    kbTag: "R",     xPct: 0.49, yPct: 0.74, size: 52,  isRect: false, borderColor: .systemBlue),
        .init(bit: .y,     title: "WEAPON",  xboxTag: "Y",    kbTag: "E",     xPct: 0.49, yPct: 0.88, size: 112, isRect: true,  borderColor: .systemYellow),
        .init(bit: .up,    title: "MEDS",    xboxTag: "D-UP", kbTag: "4",     xPct: 0.37, yPct: 0.86, size: 50,  isRect: true,  borderColor: .darkGray),
        .init(bit: .right, title: "THROW",   xboxTag: "D-R",  kbTag: "G",     xPct: 0.61, yPct: 0.86, size: 50,  isRect: true,  borderColor: .darkGray),
        .init(bit: .start, title: "MENU",    xboxTag: "MENU", kbTag: "ESC",   xPct: 0.50, yPct: 0.86, size: 40,  isRect: true,  borderColor: .darkGray),
        .init(bit: .down,  title: "EMOTE",   xboxTag: "D-DN", kbTag: "2",     xPct: 0.36, yPct: 0.36, size: 16,  isRect: false, borderColor: .darkGray),
        .init(bit: .r3,    title: "MARK",    xboxTag: "R3",   kbTag: "V",     xPct: 0.40, yPct: 0.31, size: 24,  isRect: false, borderColor: .systemBlue),
    ]

    init(client: UdpControllerClient) {
        self.client = client
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = UIColor(red: 0.035, green: 0.05, blue: 0.08, alpha: 1)

        stickOuter.backgroundColor = UIColor(red: 0.09, green: 0.13, blue: 0.21, alpha: 0.85)
        stickOuter.layer.borderWidth = 2
        stickOuter.layer.borderColor = UIColor(white: 0.28, alpha: 1).cgColor
        stickOuter.layer.cornerRadius = 76
        stickOuter.isUserInteractionEnabled = false
        addSubview(stickOuter)

        stickKnob.backgroundColor = UIColor(white: 0.35, alpha: 1)
        stickKnob.layer.cornerRadius = 30
        stickKnob.isUserInteractionEnabled = false
        addSubview(stickKnob)

        for spec in specs {
            let bv = HudButtonView(spec: spec)
            bv.isUserInteractionEnabled = false
            bv.updateMode(useXbox: client.useXboxMode)
            addSubview(bv)
            buttonViews.append(bv)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func refreshModeBadges() {
        buttonViews.forEach { $0.updateMode(useXbox: client.useXboxMode) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        stickOuter.frame = CGRect(x: w * 0.15 - 76, y: h * 0.74 - 76, width: 152, height: 152)
        if stickTouch == nil {
            stickKnob.center = stickOuter.center
            stickKnob.bounds = CGRect(x: 0, y: 0, width: 60, height: 60)
        }
        for bv in buttonViews {
            let bh = bv.spec.isRect ? bv.spec.size * 0.68 : bv.spec.size
            bv.frame = CGRect(
                x: w * bv.spec.xPct - bv.spec.size / 2,
                y: h * bv.spec.yPct - bh / 2,
                width: bv.spec.size,
                height: bh
            )
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            let id = ObjectIdentifier(t)
            let pt = t.location(in: self)

            if let bv = buttonViews.last(where: { $0.frame.contains(pt) }) {
                bv.activeTouches.insert(id)
                bv.setPressed(true)
                client.buttonMask |= UInt16(1 << bv.spec.bit.rawValue)
                haptics.impactOccurred()
                continue
            }

            if stickTouch == nil && stickOuter.frame.insetBy(dx: -16, dy: -16).contains(pt) {
                stickTouch = id
                updateStick(at: pt)
                continue
            }

            if lookTouch == nil && client.touchLookEnabled {
                lookTouch = id
            }
        }
        client.sendNow()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let sMult = Float(client.swipeSpeed / 50.0)
        for t in touches {
            let id = ObjectIdentifier(t)
            let samples = event?.coalescedTouches(for: t) ?? [t]

            if id == stickTouch {
                if let last = samples.last {
                    updateStick(at: last.location(in: self))
                }
            } else if client.touchLookEnabled && (id == lookTouch || buttonViews.contains(where: { $0.activeTouches.contains(id) })) {
                for sample in samples {
                    let pt = sample.location(in: self)
                    let prev = sample.previousLocation(in: self)
                    let dx = Float(pt.x - prev.x)
                    let dy = Float(pt.y - prev.y)
                    if client.useXboxMode {
                        client.pendingTouchX = max(-1, min(1, (dx / 12) * sMult))
                        client.pendingTouchY = max(-1, min(1, (dy / 12) * sMult))
                    } else {
                        client.pendingTouchX += dx * 2.2 * sMult
                        client.pendingTouchY += dy * 2.2 * sMult
                    }
                }
            }
        }
        client.sendNow()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        endTouches(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        endTouches(touches)
    }

    private func endTouches(_ touches: Set<UITouch>) {
        for t in touches {
            let id = ObjectIdentifier(t)
            if id == stickTouch {
                stickTouch = nil
                stickKnob.center = stickOuter.center
                client.lx = 0
                client.ly = 0
            }
            if id == lookTouch {
                lookTouch = nil
                client.pendingTouchX = 0
                client.pendingTouchY = 0
            }
            for bv in buttonViews where bv.activeTouches.contains(id) {
                bv.activeTouches.remove(id)
                if bv.activeTouches.isEmpty {
                    bv.setPressed(false)
                    client.buttonMask &= ~UInt16(1 << bv.spec.bit.rawValue)
                }
            }
        }
        client.sendNow()
    }

    private func updateStick(at pt: CGPoint) {
        let c = stickOuter.center
        var dx = pt.x - c.x
        var dy = pt.y - c.y
        let maxR: CGFloat = 48
        let dist = hypot(dx, dy)
        if dist > maxR {
            dx = (dx / dist) * maxR
            dy = (dy / dist) * maxR
        }
        stickKnob.center = CGPoint(x: c.x + dx, y: c.y + dy)
        client.lx = Float(dx / maxR)
        client.ly = Float(dy / maxR)
    }
}

struct GamepadRepresentable: UIViewRepresentable {
    @ObservedObject var client: UdpControllerClient

    func makeUIView(context: Context) -> GamepadCanvasView {
        GamepadCanvasView(client: client)
    }

    func updateUIView(_ uiView: GamepadCanvasView, context: Context) {
        uiView.refreshModeBadges()
    }
}

struct ContentView: View {
    @StateObject private var client = UdpControllerClient()
    @State private var showGyroSpeed = false

    var body: some View {
        if !client.isConnected {
            ZStack {
                Color(red: 0.035, green: 0.05, blue: 0.08).ignoresSafeArea()
                VStack(spacing: 14) {
                    Text("GyroPad FPS Controller")
                        .font(.title2.bold())
                        .foregroundColor(.white)

                    HStack(spacing: 10) {
                        TextField("PC IP", text: $client.pcIP)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 170)
                            .keyboardType(.decimalPad)
                        TextField("Port", text: $client.pcPort)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 75)
                            .keyboardType(.numberPad)
                    }

                    Toggle("Xbox 360 Mode (off = Mouse + KB)", isOn: $client.useXboxMode)
                        .foregroundColor(.white)
                        .frame(width: 310)

                    Button("Connect over USB / LAN") {
                        client.connect()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
        } else {
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Circle().fill(Color.green).frame(width: 8, height: 8)
                        Text("UDP Live").font(.caption2.bold()).foregroundColor(.white).lineLimit(1)
                        Spacer()
                        Button(client.useXboxMode ? "Mode: Xbox 360" : "Mode: Mouse+KB") {
                            client.useXboxMode.toggle()
                            client.sendModePacket()
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.blue.opacity(0.25)).foregroundColor(.white)
                        .cornerRadius(6).font(.caption2.bold()).lineLimit(1)

                        Button(client.gyroEnabled ? "Gyro: ON" : "Gyro: OFF") {
                            client.gyroEnabled.toggle()
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background((client.gyroEnabled ? Color.blue : Color.gray).opacity(0.35)).foregroundColor(.white)
                        .cornerRadius(6).font(.caption2.bold()).lineLimit(1)

                        Button(client.touchLookEnabled ? "Swipe: ON" : "Swipe: OFF") {
                            client.touchLookEnabled.toggle()
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background((client.touchLookEnabled ? Color.blue : Color.gray).opacity(0.35)).foregroundColor(.white)
                        .cornerRadius(6).font(.caption2.bold()).lineLimit(1)

                        Button("Sens (\(Int(client.gyroSpeed))/\(Int(client.swipeSpeed)))") {
                            showGyroSpeed.toggle()
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background((showGyroSpeed ? Color.orange : Color.blue).opacity(0.35)).foregroundColor(.white)
                        .cornerRadius(6).font(.caption2.bold()).lineLimit(1)

                        Button("Disconnect") {
                            client.disconnect()
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.red.opacity(0.4)).foregroundColor(.white)
                        .cornerRadius(6).font(.caption2.bold()).lineLimit(1)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 5)
                    .background(Color(red: 0.067, green: 0.094, blue: 0.153))

                    GamepadRepresentable(client: client)
                }
                .ignoresSafeArea()

                if showGyroSpeed {
                    VStack(spacing: 8) {
                        HStack {
                            Text("Gyro Speed: \(Int(client.gyroSpeed))")
                                .font(.caption.bold())
                                .foregroundColor(.white)
                            Spacer()
                            Button("Done") { showGyroSpeed = false }
                                .font(.caption.bold())
                                .foregroundColor(.blue)
                        }
                        Slider(value: $client.gyroSpeed, in: 0...100, step: 1)
                            .tint(.blue)
                        HStack {
                            Text("Swipe Speed: \(Int(client.swipeSpeed))")
                                .font(.caption.bold())
                                .foregroundColor(.white)
                            Spacer()
                            Button(client.invertGyroY ? "Invert Y: ON" : "Invert Y: OFF") {
                                client.invertGyroY.toggle()
                            }
                            .font(.caption.bold())
                            .foregroundColor(client.invertGyroY ? .green : .gray)
                        }
                        Slider(value: $client.swipeSpeed, in: 0...100, step: 1)
                            .tint(.blue)
                    }
                    .padding(12)
                    .frame(width: 280)
                    .background(Color.black.opacity(0.88))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.blue.opacity(0.6), lineWidth: 1))
                    .cornerRadius(12)
                    .padding(.top, 46)
                }
            }
        }
    }
}

@main
struct ControllerApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}
