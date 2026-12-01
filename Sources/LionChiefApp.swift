import SwiftUI
import CoreBluetooth
import GameController
import Combine

class TrainManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var trainStatus = "Scanning for #425..."
    @Published var controllerStatus = "No Xbox Controller"
    @Published var debugLog = "Waiting..."
    @Published var speed: Int = 0
    @Published var direction: UInt8 = 1
    @Published var bell = false
    @Published var smoke = false
    @Published var lights = true
    @Published var connected = false

    private var central: CBCentralManager!
    private var train: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var stickY: Float = 0
    private var rampTimer: Timer?
    private var queue: [(cmd: UInt8, data: Data)] = []

    let writeUUID = CBUUID(string: "08590f7e-db05-467e-8757-72f6faeb13d4")

    override init() {
        super.init()
        GCController.shouldMonitorBackgroundEvents = true
        central = CBCentralManager(delegate: self, queue: nil, options: [
            CBCentralManagerOptionRestoreIdentifierKey: "com.kevin.lionchief.central"
        ])
        setupGameController()
        startRampTimer()
    }

    // MARK: - Throttle ramp (left stick)

    func startRampTimer() {
        let timer = Timer(timeInterval: 0.22, repeats: true) { [weak self] _ in
            guard let self = self, self.connected else { return }
            if self.stickY > 0.35 {
                self.setSpeed(self.speed + 1)
            } else if self.stickY < -0.35 {
                self.setSpeed(self.speed - 1)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        rampTimer = timer
    }

    // MARK: - Bluetooth

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String : Any]) {
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral], let p = peripherals.first {
            train = p
            p.delegate = self
            trainStatus = "Restored: \(p.name ?? "Train")"
            if p.state == .connected {
                p.discoverServices(nil)
            } else {
                central.connect(p, options: nil)
            }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            if let p = train, p.state != .disconnected { return }
            startScan()
        } else {
            connected = false
            trainStatus = "Turn on iPhone Bluetooth"
        }
    }

    private func startScan() {
        trainStatus = "Scanning for LC train..."
        central.scanForPeripherals(withServices: nil, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? "")
        if name.contains("LC") || name.contains("425") || name.contains("Lionel") {
            train = peripheral
            peripheral.delegate = self
            trainStatus = "Connecting to \(name)..."
            central.stopScan()
            central.connect(peripheral, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        trainStatus = "Connected: \(peripheral.name ?? "Train")"
        debugLog = "Discovering services..."
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        trainStatus = "Connect failed — Rescanning..."
        connected = false
        startScan()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        trainStatus = "Disconnected — Rescanning..."
        writeChar = nil
        connected = false
        queue.removeAll()
        startScan()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for s in peripheral.services ?? [] {
            peripheral.discoverCharacteristics([writeUUID], for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] where c.uuid == writeUUID {
            writeChar = c
            connected = true
            debugLog = "Locked on 08590f7e!"
            // Start from a known state: stopped, current direction.
            speed = 0
            sendPacket(0x45, [0x00])
            sendPacket(0x46, [direction])
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        flushQueue()
    }

    // MARK: - Sending

    func sendPacket(_ cmd: UInt8, _ vals: [UInt8]) {
        guard train != nil, writeChar != nil else {
            debugLog = "Waiting for 08590f7e..."
            return
        }
        var payload = [cmd] + vals
        let sum = payload.reduce(0) { $0 + Int($1) }
        let cs = UInt8((256 - (sum % 256)) % 256)
        payload.insert(0x00, at: 0)
        payload.append(cs)
        let data = Data(payload)

        // Only the newest speed value matters; everything else is sent in order.
        if cmd == 0x45, let i = queue.firstIndex(where: { $0.cmd == 0x45 }) {
            queue[i].data = data
        } else {
            queue.append((cmd, data))
        }
        flushQueue()
        debugLog = "Sent 0x\(String(cmd, radix: 16)): \(vals)"
    }

    private func flushQueue() {
        guard let p = train, let c = writeChar else { return }
        let withoutResponse = c.properties.contains(.writeWithoutResponse)
        while let next = queue.first {
            if withoutResponse && !p.canSendWriteWithoutResponse { return }
            p.writeValue(next.data, for: c, type: withoutResponse ? .withoutResponse : .withResponse)
            queue.removeFirst()
        }
    }

    // MARK: - Train actions

    func setSpeed(_ s: Int) {
        guard connected else { return }
        let clamped = max(0, min(31, s))
        if clamped != speed {
            speed = clamped
            sendPacket(0x45, [UInt8(speed)])
        }
    }

    func setDirection(_ d: UInt8) {
        direction = d
        sendPacket(0x46, [d])
    }

    func toggleBell() {
        bell.toggle()
        sendPacket(0x47, [bell ? 1 : 0])
    }

    func toggleSmoke() {
        smoke.toggle()
        sendPacket(0x50, [smoke ? 1 : 0])
    }

    func toggleLights() {
        lights.toggle()
        sendPacket(0x51, [lights ? 1 : 0])
    }

    func whistle(_ on: Bool) {
        sendPacket(0x48, [on ? 1 : 0])
    }

    func crewTalk() {
        sendPacket(0x4D, [0x00, 0x00])
    }

    func fireCoupler() {
        sendPacket(0x4A, [0x01])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.sendPacket(0x4A, [0x00])
        }
    }

    func emergencyStop() {
        speed = 0
        stickY = 0
        sendPacket(0x45, [0x00])
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    // MARK: - Xbox controller

    func setupGameController() {
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
            self?.bindController()
        }
        NotificationCenter.default.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            // A stick held at disconnect would otherwise keep ramping the throttle.
            self?.stickY = 0
            self?.bindController()
        }
        bindController()
    }

    func bindController() {
        guard let gc = GCController.controllers().first, let pad = gc.extendedGamepad else {
            controllerStatus = "No Xbox Controller"
            return
        }
        controllerStatus = "Controller: \(gc.vendorName ?? "Xbox")"
        pad.buttonA.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.toggleSmoke() }
        }
        pad.buttonB.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.emergencyStop() }
        }
        pad.buttonX.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.toggleBell() }
        }
        pad.buttonY.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.crewTalk() }
        }
        pad.buttonMenu.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.toggleLights() }
        }
        pad.buttonOptions?.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.toggleLights() }
        }
        if #available(iOS 15.0, *), let shareBtn = gc.physicalInputProfile.buttons[GCInputButtonShare] {
            shareBtn.pressedChangedHandler = { [weak self] _, _, pressed in
                if pressed { self?.toggleLights() }
            }
        }
        pad.rightThumbstickButton?.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.fireCoupler() }
        }
        pad.leftShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.setDirection(2) }
        }
        pad.rightShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.setDirection(1) }
        }
        pad.rightTrigger.pressedChangedHandler = { [weak self] _, _, pressed in
            self?.whistle(pressed)
        }
        pad.dpad.up.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.setSpeed((self?.speed ?? 0) + 1) }
        }
        pad.dpad.down.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.setSpeed((self?.speed ?? 0) - 1) }
        }
        pad.leftThumbstick.yAxis.valueChangedHandler = { [weak self] _, value in
            self?.stickY = value
        }
    }
}

// MARK: - UI

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct ControlTile: View {
    let title: String
    let icon: String
    var hint: String? = nil
    var active: Bool = false
    var tint: Color = .mint

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.title2)
            Text(title).font(.footnote).bold()
            if let hint = hint {
                Text(hint).font(.caption2).opacity(0.6)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 84)
        .foregroundColor(active ? .black : .white)
        .background(active ? tint : Color.white.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
    }
}

struct SpeedGauge: View {
    let speed: Int

    var body: some View {
        ZStack {
            Circle()
                .trim(from: 0, to: 0.75)
                .stroke(Color.white.opacity(0.10),
                        style: StrokeStyle(lineWidth: 18, lineCap: .round))
                .rotationEffect(.degrees(135))
            Circle()
                .trim(from: 0, to: 0.75 * CGFloat(speed) / 31)
                .stroke(LinearGradient(colors: [.mint, .yellow, .orange],
                                       startPoint: .leading, endPoint: .trailing),
                        style: StrokeStyle(lineWidth: 18, lineCap: .round))
                .rotationEffect(.degrees(135))
                .animation(.easeOut(duration: 0.15), value: speed)
            VStack(spacing: 0) {
                Text("\(speed)")
                    .font(.system(size: 64, weight: .heavy, design: .rounded))
                    .foregroundColor(.white)
                Text("SPEED  /  31")
                    .font(.caption).bold().foregroundColor(.white.opacity(0.6))
            }
        }
        .frame(width: 220, height: 220)
    }
}

struct ContentView: View {
    @StateObject var tm = TrainManager()
    @State private var whistleDown = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                header
                VStack(spacing: 16) {
                SpeedGauge(speed: tm.speed)
                    .padding(.top, 4)

                Slider(value: Binding(
                    get: { Double(tm.speed) },
                    set: { tm.setSpeed(Int($0)) }
                ), in: 0...31, step: 1)
                .tint(.mint)
                .padding(.horizontal, 8)

                HStack(spacing: 12) {
                    Button { tm.setDirection(2) } label: {
                        ControlTile(title: "Reverse", icon: "arrow.backward.circle.fill",
                                    hint: "LB", active: tm.direction == 2, tint: .orange)
                    }
                    Button { tm.setDirection(1) } label: {
                        ControlTile(title: "Forward", icon: "arrow.forward.circle.fill",
                                    hint: "RB", active: tm.direction == 1, tint: .green)
                    }
                }

                Button { tm.emergencyStop() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.octagon.fill").font(.title2)
                        Text("EMERGENCY STOP").bold()
                        Text("B").font(.caption).opacity(0.7)
                    }
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .foregroundColor(.white)
                    .background(Color.red)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                    GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    Button {} label: {
                        ControlTile(title: "Whistle", icon: "speaker.wave.3.fill",
                                    hint: "RT (hold)", active: whistleDown, tint: .cyan)
                    }
                    .simultaneousGesture(DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            // onChanged fires continuously while held; only send once.
                            if !whistleDown {
                                whistleDown = true
                                tm.whistle(true)
                            }
                        }
                        .onEnded { _ in
                            whistleDown = false
                            tm.whistle(false)
                        })

                    Button { tm.toggleBell() } label: {
                        ControlTile(title: tm.bell ? "Bell ON" : "Bell", icon: "bell.fill",
                                    hint: "X", active: tm.bell, tint: .yellow)
                    }
                    Button { tm.toggleSmoke() } label: {
                        ControlTile(title: tm.smoke ? "Smoke ON" : "Smoke", icon: "smoke.fill",
                                    hint: "A", active: tm.smoke, tint: .gray)
                    }
                    Button { tm.toggleLights() } label: {
                        ControlTile(title: tm.lights ? "Lights ON" : "Lights", icon: "lightbulb.fill",
                                    hint: "Menu", active: tm.lights, tint: .yellow)
                    }
                    Button { tm.crewTalk() } label: {
                        ControlTile(title: "CrewTalk", icon: "person.wave.2.fill", hint: "Y")
                    }
                    Button { tm.fireCoupler() } label: {
                        ControlTile(title: "Coupler", icon: "link", hint: "R3")
                    }
                }

                Text(tm.debugLog)
                    .font(.caption2).foregroundColor(.white.opacity(0.4))
                }
                // Only the controls dim when the train isn't connected; the header stays bright.
                .buttonStyle(PressStyle())
                .disabled(!tm.connected)
                .opacity(tm.connected ? 1 : 0.45)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .background(
            LinearGradient(colors: [Color(red: 0.05, green: 0.08, blue: 0.16),
                                    Color(red: 0.10, green: 0.16, blue: 0.30)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        )
        .preferredColorScheme(.dark)
    }

    var header: some View {
        VStack(spacing: 8) {
            Text("READING & NORTHERN #425")
                .font(.system(.headline, design: .rounded)).bold().foregroundColor(.white)
                .padding(.top, 8)
            HStack(spacing: 14) {
                statusPill(color: tm.connected ? .green : .orange, text: tm.trainStatus)
                statusPill(color: tm.controllerStatus.hasPrefix("Controller") ? .green : .gray,
                           text: tm.controllerStatus)
            }
        }
    }

    func statusPill(color: Color, text: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.caption).foregroundColor(.white.opacity(0.85)).lineLimit(1)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.white.opacity(0.08))
        .clipShape(Capsule())
    }
}

@main
struct LionChiefXboxApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
