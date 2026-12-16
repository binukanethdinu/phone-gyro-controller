import SwiftUI
import UIKit
import CoreMotion
import Network

enum XboxBit: Int, CaseIterable, Codable {
    case a = 0, b, x, y, lb, rb, lt, rt, back, start, up, down, left, right, l3, r3
}

struct HudButtonSpec: Identifiable, Codable, Equatable {
    var id: String
    var bitIndex: Int
    var title: String
    var xboxTag: String
    var kbTag: String
    var xPct: CGFloat
    var yPct: CGFloat
    var size: CGFloat
    var isRect: Bool
    var tone: String // "red", "orange", "green", "yellow", "blue", "gray"

    var uiColor: UIColor {
        switch tone {
        case "red": return .systemRed
        case "orange": return .systemOrange
        case "green": return .systemGreen
        case "yellow": return .systemYellow
        case "blue": return .systemBlue
        default: return .darkGray
        }
    }

    static let defaultHud: [HudButtonSpec] = [
        .init(id: "RT",    bitIndex: 7,  title: "FIRE",    xboxTag: "RT",   kbTag: "lmb",   xPct: 0.21, yPct: 0.20, size: 215, isRect: true,  tone: "red"),
        .init(id: "LT",    bitIndex: 6,  title: "AIM",     xboxTag: "LT",   kbTag: "rmb",   xPct: 0.75, yPct: 0.21, size: 200, isRect: true,  tone: "orange"),
        .init(id: "A",     bitIndex: 0,  title: "JUMP",    xboxTag: "A",    kbTag: "space", xPct: 0.93, yPct: 0.52, size: 165, isRect: false, tone: "green"),
        .init(id: "B",     bitIndex: 1,  title: "CROUCH",  xboxTag: "B",    kbTag: "c",     xPct: 0.81, yPct: 0.83, size: 140, isRect: false, tone: "red"),
        .init(id: "L3",    bitIndex: 14, title: "SPRINT",  xboxTag: "L3",   kbTag: "shift", xPct: 0.16, yPct: 0.53, size: 56,  isRect: true,  tone: "blue"),
        .init(id: "LEFT",  bitIndex: 12, title: "INSPECT", xboxTag: "D-L",  kbTag: "1",     xPct: 0.55, yPct: 0.19, size: 46,  isRect: true,  tone: "gray"),
        .init(id: "LB",    bitIndex: 4,  title: "SKILL 2", xboxTag: "LB",   kbTag: "q",     xPct: 0.61, yPct: 0.34, size: 72,  isRect: false, tone: "blue"),
        .init(id: "RB",    bitIndex: 5,  title: "SKILLS",  xboxTag: "RB",   kbTag: "f",     xPct: 0.70, yPct: 0.48, size: 62,  isRect: false, tone: "blue"),
        .init(id: "X",     bitIndex: 2,  title: "RELOAD",  xboxTag: "X",    kbTag: "r",     xPct: 0.49, yPct: 0.74, size: 52,  isRect: false, tone: "blue"),
        .init(id: "Y",     bitIndex: 3,  title: "WEAPON",  xboxTag: "Y",    kbTag: "e",     xPct: 0.49, yPct: 0.88, size: 112, isRect: true,  tone: "yellow"),
        .init(id: "UP",    bitIndex: 10, title: "MEDS",    xboxTag: "D-UP", kbTag: "4",     xPct: 0.37, yPct: 0.86, size: 50,  isRect: true,  tone: "gray"),
        .init(id: "RIGHT", bitIndex: 13, title: "THROW",   xboxTag: "D-R",  kbTag: "g",     xPct: 0.61, yPct: 0.86, size: 50,  isRect: true,  tone: "gray"),
        .init(id: "START", bitIndex: 9,  title: "MENU",    xboxTag: "MENU", kbTag: "esc",   xPct: 0.50, yPct: 0.86, size: 40,  isRect: true,  tone: "gray"),
        .init(id: "DOWN",  bitIndex: 11, title: "EMOTE",   xboxTag: "D-DN", kbTag: "2",     xPct: 0.36, yPct: 0.36, size: 16,  isRect: false, tone: "gray"),
        .init(id: "R3",    bitIndex: 15, title: "MARK",    xboxTag: "R3",   kbTag: "v",     xPct: 0.40, yPct: 0.31, size: 24,  isRect: false, tone: "blue"),
    ]
}

struct SavedHudLayout: Codable {
    var stickX: CGFloat
    var stickY: CGFloat
    var buttons: [HudButtonSpec]
}

final class UdpControllerClient: ObservableObject {
    @Published var isConnected = false
    @Published var pcIP: String = UserDefaults.standard.string(forKey: "pc_ip") ?? "172.20.10.2"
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
    @Published var editMode: Bool = false
    @Published var selectedBtnId: String? = nil
    @Published var hudLayout: SavedHudLayout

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
    var buttonMask: UInt32 = 0

    private var timer: DispatchSourceTimer?

    init() {
        if let data = UserDefaults.standard.data(forKey: "saved_hud_v1"),
           let decoded = try? JSONDecoder().decode(SavedHudLayout.self, from: data) {
            self.hudLayout = decoded
        } else {
            self.hudLayout = SavedHudLayout(stickX: 0.15, stickY: 0.74, buttons: HudButtonSpec.defaultHud)
        }
    }

    func saveHud() {
        if let data = try? JSONEncoder().encode(hudLayout) {
            UserDefaults.standard.set(data, forKey: "saved_hud_v1")
        }
        syncAllKeymaps()
    }

    func resetHud() {
        hudLayout = SavedHudLayout(stickX: 0.15, stickY: 0.74, buttons: HudButtonSpec.defaultHud)
        selectedBtnId = nil
        saveHud()
    }

    func addButton() {
        let used = Set(hudLayout.buttons.map { $0.bitIndex })
        guard let freeBit = (0..<32).first(where: { !used.contains($0) }) else { return }
        let newBtn = HudButtonSpec(
            id: "C\(freeBit)",
            bitIndex: freeBit,
            title: "CUSTOM",
            xboxTag: "C\(freeBit)",
            kbTag: "h",
            xPct: 0.50,
            yPct: 0.50,
            size: 64,
            isRect: false,
            tone: "blue"
        )
        hudLayout.buttons.append(newBtn)
        selectedBtnId = newBtn.id
        saveHud()
    }

    func deleteSelectedButton() {
        guard let sel = selectedBtnId else { return }
        hudLayout.buttons.removeAll { $0.id == sel }
        selectedBtnId = nil
        saveHud()
    }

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
                    self?.syncAllKeymaps()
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
        queue.async { [weak self] in
            self?.connection?.send(content: data, completion: .contentProcessed { _ in })
        }
    }

    func syncAllKeymaps() {
        guard let connection else { return }
        for btn in hudLayout.buttons {
            guard btn.bitIndex >= 0 && btn.bitIndex < 32 else { continue }
            var pkt = Data([3, UInt8(btn.bitIndex)])
            if let ascii = btn.kbTag.lowercased().data(using: .utf8) {
                pkt.append(ascii.prefix(16))
            }
            queue.async {
                connection.send(content: pkt, completion: .contentProcessed { _ in })
            }
        }
    }

    private func startMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 200.0
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, self.gyroEnabled, let rr = data?.rotationRate else { return }
            let radToDeg: Double = 180.0 / .pi
            let orient = UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.interfaceOrientation }
                .first ?? .landscapeRight

            let rawYaw = (orient == .landscapeLeft ? -rr.x : rr.x) * radToDeg
            let rawPitch = (orient == .landscapeLeft ? -rr.y : rr.y) * radToDeg
            let dz = 1.0
            let cleanYaw = abs(rawYaw) > dz ? rawYaw : 0
            let cleanPitch = abs(rawPitch) > dz ? rawPitch : 0

            let mult = self.gyroSpeed / 50.0
            let ySign = self.invertGyroY ? 1.0 : -1.0
            if self.useXboxMode {
                self.pendingGyroX = Float(max(-1.0, min(1.0, (-cleanYaw / 120.0) * mult)))
                self.pendingGyroY = Float(max(-1.0, min(1.0, (ySign * cleanPitch / 120.0) * mult)))
            } else {
                self.pendingGyroX += Float(-cleanYaw * 0.14 * mult)
                self.pendingGyroY += Float(ySign * cleanPitch * 0.14 * mult)
            }
            self.sendNow()
        }
    }

    func sendNow() {
        if Thread.isMainThread {
            flushPacket()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.flushPacket()
            }
        }
    }

    private func startSendLoop() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(4))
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

        // 16-byte packet: <BhhhhIBH
        var packet = Data(capacity: 16)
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
        var gyroMode: UInt8 = useXboxMode ? 1 : 0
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

        queue.async {
            connection.send(content: packet, completion: .contentProcessed { _ in })
        }
    }
}

final class HudButtonView: UIView {
    var spec: HudButtonSpec
    private let titleLbl = UILabel()
    private let badgeLbl = UILabel()
    var activeTouches = Set<ObjectIdentifier>()

    init(spec: HudButtonSpec) {
        self.spec = spec
        super.init(frame: .zero)
        backgroundColor = UIColor(red: 0.08, green: 0.11, blue: 0.16, alpha: 0.88)
        layer.borderWidth = 2

        titleLbl.textColor = .white
        titleLbl.textAlignment = .center

        badgeLbl.textColor = UIColor(red: 0.58, green: 0.77, blue: 0.99, alpha: 1)
        badgeLbl.textAlignment = .center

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
        applySpec(spec, useXbox: false, editMode: false, isSelected: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    func applySpec(_ spec: HudButtonSpec, useXbox: Bool, editMode: Bool, isSelected: Bool) {
        self.spec = spec
        clipsToBounds = true
        layer.cornerRadius = spec.isRect ? min(14, spec.size * 0.2) : spec.size / 2

        if isSelected && editMode {
            layer.borderColor = UIColor.systemGreen.cgColor
            layer.borderWidth = 3
        } else if editMode {
            layer.borderColor = UIColor.systemOrange.cgColor
            layer.borderWidth = 2
        } else {
            layer.borderColor = spec.uiColor.cgColor
            layer.borderWidth = 2
        }

        titleLbl.text = spec.title
        titleLbl.font = .boldSystemFont(ofSize: max(7, min(20, spec.size * 0.18)))
        titleLbl.isHidden = spec.size < 26

        badgeLbl.text = useXbox ? spec.xboxTag : spec.kbTag.uppercased()
        badgeLbl.font = .boldSystemFont(ofSize: max(6, min(14, spec.size * 0.13)))
        badgeLbl.isHidden = spec.size < 38
    }

    func setPressed(_ pressed: Bool) {
        backgroundColor = pressed
            ? spec.uiColor.withAlphaComponent(0.38)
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
    private var lastTouchPt: [ObjectIdentifier: CGPoint] = [:]
    private var dragBtnTouch: (touch: ObjectIdentifier, btnId: String)?
    private let haptics = UIImpactFeedbackGenerator(style: .light)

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

        syncWithClient()
    }

    required init?(coder: NSCoder) { fatalError() }

    func syncWithClient() {
        let specs = client.hudLayout.buttons
        if buttonViews.map({ $0.spec.id }) != specs.map({ $0.id }) {
            buttonViews.forEach { $0.removeFromSuperview() }
            buttonViews.removeAll()
            for spec in specs {
                let bv = HudButtonView(spec: spec)
                bv.isUserInteractionEnabled = false
                addSubview(bv)
                buttonViews.append(bv)
            }
        }
        for (i, spec) in specs.enumerated() where i < buttonViews.count {
            buttonViews[i].applySpec(
                spec,
                useXbox: client.useXboxMode,
                editMode: client.editMode,
                isSelected: client.selectedBtnId == spec.id
            )
        }
        stickOuter.layer.borderColor = client.editMode
            ? UIColor.systemOrange.cgColor
            : UIColor(white: 0.28, alpha: 1).cgColor
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        stickOuter.frame = CGRect(
            x: w * client.hudLayout.stickX - 76,
            y: h * client.hudLayout.stickY - 76,
            width: 152,
            height: 152
        )
        if stickTouch == nil {
            stickKnob.center = stickOuter.center
            stickKnob.bounds = CGRect(x: 0, y: 0, width: 60, height: 60)
        }
        for bv in buttonViews {
            let bh = bv.spec.isRect ? max(10, bv.spec.size * 0.68) : bv.spec.size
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
            lastTouchPt.removeValue(forKey: id)
            let pt = t.location(in: self)

            if client.editMode {
                if let bv = buttonViews.last(where: { $0.frame.insetBy(dx: -8, dy: -8).contains(pt) }) {
                    dragBtnTouch = (id, bv.spec.id)
                    DispatchQueue.main.async { self.client.selectedBtnId = bv.spec.id }
                    continue
                }
                if stickOuter.frame.contains(pt) {
                    stickTouch = id
                    continue
                }
                DispatchQueue.main.async { self.client.selectedBtnId = nil }
                continue
            }

            if let bv = buttonViews.last(where: { $0.frame.contains(pt) }) {
                bv.activeTouches.insert(id)
                lastTouchPt[id] = pt
                bv.setPressed(true)
                client.buttonMask |= UInt32(1 << bv.spec.bitIndex)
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
                lastTouchPt[id] = pt
            }
        }
        if !client.editMode { client.sendNow() }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let w = max(1, bounds.width)
        let h = max(1, bounds.height)

        if client.editMode {
            for t in touches {
                let id = ObjectIdentifier(t)
                let pt = t.location(in: self)
                if let drag = dragBtnTouch, drag.touch == id,
                   let idx = client.hudLayout.buttons.firstIndex(where: { $0.id == drag.btnId }) {
                    let nx = max(0.05, min(0.95, pt.x / w))
                    let ny = max(0.08, min(0.92, pt.y / h))
                    client.hudLayout.buttons[idx].xPct = nx
                    client.hudLayout.buttons[idx].yPct = ny
                    setNeedsLayout()
                } else if id == stickTouch {
                    client.hudLayout.stickX = max(0.08, min(0.45, pt.x / w))
                    client.hudLayout.stickY = max(0.15, min(0.88, pt.y / h))
                    setNeedsLayout()
                }
            }
            return
        }

        let sMult = Float(client.swipeSpeed / 50.0)
        for t in touches {
            let id = ObjectIdentifier(t)
            lastTouchPt.removeValue(forKey: id)
            let samples = event?.coalescedTouches(for: t) ?? [t]

            if id == stickTouch {
                if let last = samples.last {
                    updateStick(at: last.location(in: self))
                }
            } else if client.touchLookEnabled && (id == lookTouch || buttonViews.contains(where: { $0.activeTouches.contains(id) })) {
                var sumDx: Float = 0
                var sumDy: Float = 0
                for sample in samples {
                    let pt = sample.location(in: self)
                    let prev = lastTouchPt[id] ?? sample.previousLocation(in: self)
                    lastTouchPt[id] = pt
                    sumDx += Float(pt.x - prev.x)
                    sumDy += Float(pt.y - prev.y)
                }
                if sumDx != 0 || sumDy != 0 {
                    if client.useXboxMode {
                        client.pendingTouchX = max(-1, min(1, (sumDx / 12) * sMult))
                        client.pendingTouchY = max(-1, min(1, (sumDy / 12) * sMult))
                    } else {
                        client.pendingTouchX += sumDx * 2.2 * sMult
                        client.pendingTouchY += sumDy * 2.2 * sMult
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
        if client.editMode {
            var changed = false
            for t in touches {
                let id = ObjectIdentifier(t)
                if dragBtnTouch?.touch == id {
                    dragBtnTouch = nil
                    changed = true
                }
                if id == stickTouch {
                    stickTouch = nil
                    changed = true
                }
            }
            if changed { client.saveHud() }
            return
        }

        for t in touches {
            let id = ObjectIdentifier(t)
            lastTouchPt.removeValue(forKey: id)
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
                    client.buttonMask &= ~UInt32(1 << bv.spec.bitIndex)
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
        uiView.syncWithClient()
    }
}

struct ContentView: View {
    @StateObject private var client = UdpControllerClient()
    @State private var showGyroSpeed = false

    private var selectedIndex: Int? {
        guard let sel = client.selectedBtnId else { return nil }
        return client.hudLayout.buttons.firstIndex(where: { $0.id == sel })
    }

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
                    HStack(spacing: 6) {
                        Circle().fill(Color.green).frame(width: 8, height: 8)
                        Text("UDP Live").font(.caption2.bold()).foregroundColor(.white).lineLimit(1)
                        Spacer()

                        Button(client.useXboxMode ? "Mode: Xbox 360" : "Mode: Mouse+KB") {
                            client.useXboxMode.toggle()
                            client.sendModePacket()
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(Color.blue.opacity(0.25)).foregroundColor(.white)
                        .cornerRadius(6).font(.caption2.bold()).lineLimit(1)

                        Button(client.gyroEnabled ? "Gyro: ON" : "Gyro: OFF") {
                            client.gyroEnabled.toggle()
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background((client.gyroEnabled ? Color.blue : Color.gray).opacity(0.35)).foregroundColor(.white)
                        .cornerRadius(6).font(.caption2.bold()).lineLimit(1)

                        Button(client.touchLookEnabled ? "Swipe: ON" : "Swipe: OFF") {
                            client.touchLookEnabled.toggle()
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background((client.touchLookEnabled ? Color.blue : Color.gray).opacity(0.35)).foregroundColor(.white)
                        .cornerRadius(6).font(.caption2.bold()).lineLimit(1)

                        Button("Sens (\(Int(client.gyroSpeed))/\(Int(client.swipeSpeed)))") {
                            showGyroSpeed.toggle()
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background((showGyroSpeed ? Color.orange : Color.blue).opacity(0.35)).foregroundColor(.white)
                        .cornerRadius(6).font(.caption2.bold()).lineLimit(1)

                        Button(client.editMode ? "Done" : "Edit HUD") {
                            client.editMode.toggle()
                            if !client.editMode {
                                client.selectedBtnId = nil
                                client.saveHud()
                            }
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background((client.editMode ? Color.orange : Color.gray).opacity(0.4)).foregroundColor(.white)
                        .cornerRadius(6).font(.caption2.bold()).lineLimit(1)

                        Button("Disconnect") {
                            client.disconnect()
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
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
                    .background(Color.black.opacity(0.9))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.blue.opacity(0.6), lineWidth: 1))
                    .cornerRadius(12)
                    .padding(.top, 42)
                }

                if client.editMode {
                    VStack {
                        Spacer()
                        HStack(spacing: 8) {
                            Button("+ Add") { client.addButton() }
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .background(Color.blue).foregroundColor(.white)
                                .cornerRadius(6).font(.caption2.bold())

                            if let idx = selectedIndex {
                                TextField("Label", text: Binding(
                                    get: { client.hudLayout.buttons[idx].title },
                                    set: {
                                        client.hudLayout.buttons[idx].title = $0.uppercased()
                                        client.saveHud()
                                    }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 72)
                                .font(.caption2)

                                TextField("Key", text: Binding(
                                    get: { client.hudLayout.buttons[idx].kbTag },
                                    set: {
                                        client.hudLayout.buttons[idx].kbTag = $0.lowercased()
                                        client.saveHud()
                                    }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 56)
                                .font(.caption2)

                                Text("\(Int(client.hudLayout.buttons[idx].size))px")
                                    .font(.caption2.bold()).foregroundColor(.white)
                                Slider(value: Binding(
                                    get: { Double(client.hudLayout.buttons[idx].size) },
                                    set: {
                                        client.hudLayout.buttons[idx].size = CGFloat($0)
                                        client.saveHud()
                                    }
                                ), in: 12...240, step: 2)
                                .frame(width: 110)

                                Button("Shape") {
                                    client.hudLayout.buttons[idx].isRect.toggle()
                                    client.saveHud()
                                }
                                .padding(.horizontal, 7).padding(.vertical, 5)
                                .background(Color.gray.opacity(0.5)).foregroundColor(.white)
                                .cornerRadius(6).font(.caption2.bold())

                                Button("Del") { client.deleteSelectedButton() }
                                    .padding(.horizontal, 7).padding(.vertical, 5)
                                    .background(Color.red.opacity(0.8)).foregroundColor(.white)
                                    .cornerRadius(6).font(.caption2.bold())
                            } else {
                                Text("Tap a button to edit • Drag to move")
                                    .font(.caption2)
                                    .foregroundColor(.gray)
                            }

                            Button("Reset") { client.resetHud() }
                                .padding(.horizontal, 7).padding(.vertical, 5)
                                .background(Color.orange.opacity(0.7)).foregroundColor(.black)
                                .cornerRadius(6).font(.caption2.bold())
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.92))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange, lineWidth: 1))
                        .cornerRadius(10)
                        .padding(.bottom, 8)
                    }
                }
            }
        }
    }
}

@main
struct PhoneGyroControllerApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}
