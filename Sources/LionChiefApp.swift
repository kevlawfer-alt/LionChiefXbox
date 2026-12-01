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

struct ContentView: View {
    @StateObject var tm = TrainManager()
    @State private var whistleDown = false

    var body: some View {
        VStack(spacing: 12) {
            Text("READING & NORTHERN #425")
                .font(.headline).bold().foregroundColor(.white)
            Text(tm.trainStatus)
                .foregroundColor(tm.connected ? .green : .orange)
                .font(.subheadline)
            Text(tm.controllerStatus).foregroundColor(.gray).font(.caption)
            Text(tm.debugLog).foregroundColor(.yellow).font(.caption2)

            Text("SPEED: \(tm.speed) / 31")
                .font(.title).bold().foregroundColor(.mint)
                .padding(.vertical, 10).padding(.horizontal, 20)
                .background(Color.black.opacity(0.4)).cornerRadius(10)

            Slider(value: Binding(
                get: { Double(tm.speed) },
                set: { tm.setSpeed(Int($0)) }
            ), in: 0...31, step: 1)
            .padding(.horizontal)

            HStack(spacing: 12) {
                Button("FORWARD (RB)") { tm.setDirection(1) }
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(tm.direction == 1 ? Color.green : Color.blue.opacity(0.5))
                    .foregroundColor(.white).cornerRadius(8)
                Button("REVERSE (LB)") { tm.setDirection(2) }
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(tm.direction == 2 ? Color.orange : Color.blue.opacity(0.5))
                    .foregroundColor(.white).cornerRadius(8)
            }.padding(.horizontal)

            Button("EMERGENCY STOP (B)") { tm.emergencyStop() }
                .frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(Color.red).foregroundColor(.white).bold().cornerRadius(8)
                .padding(.horizontal)

            HStack(spacing: 12) {
                Button("WHISTLE (RT)") {}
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
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(whistleDown ? Color.cyan : Color.blue)
                    .foregroundColor(.white).cornerRadius(8)

                Button("BELL: \(tm.bell ? "ON" : "OFF")") { tm.toggleBell() }
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(tm.bell ? Color.yellow : Color.blue)
                    .foregroundColor(tm.bell ? .black : .white).cornerRadius(8)
            }.padding(.horizontal)

            HStack(spacing: 12) {
                Button("SMOKE: \(tm.smoke ? "ON" : "OFF")") { tm.toggleSmoke() }
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(tm.smoke ? Color.yellow : Color.blue)
                    .foregroundColor(tm.smoke ? .black : .white).cornerRadius(8)

                Button("LIGHTS: \(tm.lights ? "ON" : "OFF")") { tm.toggleLights() }
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(tm.lights ? Color.yellow : Color.blue)
                    .foregroundColor(tm.lights ? .black : .white).cornerRadius(8)
            }.padding(.horizontal)

            HStack(spacing: 12) {
                Button("CREWTALK (Y)") { tm.crewTalk() }
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(Color.blue).foregroundColor(.white).cornerRadius(8)

                Button("COUPLER (R3)") { tm.fireCoupler() }
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(Color.blue).foregroundColor(.white).cornerRadius(8)
            }.padding(.horizontal)
        }
        .padding(.vertical)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.1, green: 0.15, blue: 0.25))
    }
}

@main
struct LionChiefXboxApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
