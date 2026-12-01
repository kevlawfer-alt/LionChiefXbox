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

    private var central: CBCentralManager!
    private var train: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var stickY: Float = 0
    private var rampTimer: Timer?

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

    func startRampTimer() {
        let timer = Timer(timeInterval: 0.22, repeats: true) { _ in
            if self.stickY > 0.35 {
                self.setSpeed(self.speed + 1)
            } else if self.stickY < -0.35 {
                self.setSpeed(self.speed - 1)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        rampTimer = timer
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String : Any]) {
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral], let p = peripherals.first {
            train = p
            train?.delegate = self
            trainStatus = "Restored: \(p.name ?? "Train")"
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            trainStatus = "Scanning for LC train..."
            central.scanForPeripherals(withServices: nil, options: nil)
        } else {
            trainStatus = "Turn on iPhone Bluetooth"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? "")
        if name.contains("LC") || name.contains("425") || name.contains("Lionel") {
            train = peripheral
            train?.delegate = self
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

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        trainStatus = "Disconnected — Rescanning..."
        writeChar = nil
        central.scanForPeripherals(withServices: nil, options: nil)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for s in peripheral.services ?? [] {
            peripheral.discoverCharacteristics(nil, for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            if c.uuid == writeUUID {
                writeChar = c
                debugLog = "Locked on 08590f7e!"
                sendPacket(0x46, [direction])
            }
        }
    }

    func sendPacket(_ cmd: UInt8, _ vals: [UInt8]) {
        guard let p = train, let c = writeChar else {
            debugLog = "Waiting for 08590f7e..."
            return
        }
        var payload = [cmd] + vals
        let sum = payload.reduce(0) { $0 + Int($1) }
        let cs = UInt8((256 - (sum % 256)) % 256)
        payload.insert(0x00, at: 0)
        payload.append(cs)
        let data = Data(payload)
        let writeType: CBCharacteristicWriteType = c.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        p.writeValue(data, for: c, type: writeType)
        debugLog = "Sent 0x\(String(cmd, radix: 16)): \(vals)"
    }

    func setSpeed(_ s: Int) {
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

    func toggleLights() {
        lights.toggle()
        sendPacket(0x51, [lights ? 1 : 0])
    }

    func fireCoupler() {
        sendPacket(0x4A, [0x01])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.sendPacket(0x4A, [0x00])
        }
    }

    func emergencyStop() {
        speed = 0
        sendPacket(0x45, [0x00])
    }
    func setupGameController() {
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { _ in
            self.bindController()
        }
        bindController()
    }

    func bindController() {
        guard let gc = GCController.controllers().first, let pad = gc.extendedGamepad else {
            controllerStatus = "No Xbox Controller"
            return
        }
        controllerStatus = "Controller: \(gc.vendorName ?? "Xbox")"
        pad.buttonA.pressedChangedHandler = { _, _, pressed in
            if pressed { self.smoke.toggle(); self.sendPacket(0x50, [self.smoke ? 1 : 0]) }
        }
        pad.buttonB.pressedChangedHandler = { _, _, pressed in
            if pressed { self.emergencyStop() }
        }
        pad.buttonX.pressedChangedHandler = { _, _, pressed in
            if pressed { self.bell.toggle(); self.sendPacket(0x47, [self.bell ? 1 : 0]) }
        }
        pad.buttonY.pressedChangedHandler = { _, _, pressed in
            if pressed { self.sendPacket(0x4D, [0x00, 0x00]) }
        }
        pad.buttonMenu.pressedChangedHandler = { _, _, pressed in
            if pressed { self.toggleLights() }
        }
        pad.buttonOptions?.pressedChangedHandler = { _, _, pressed in
            if pressed { self.toggleLights() }
        }
        if #available(iOS 15.0, *), let shareBtn = gc.physicalInputProfile.buttons[GCInputButtonShare] {
            shareBtn.pressedChangedHandler = { _, _, pressed in
                if pressed { self.toggleLights() }
            }
        }
        pad.rightThumbstickButton?.pressedChangedHandler = { _, _, pressed in
            if pressed { self.fireCoupler() }
        }
        pad.leftShoulder.pressedChangedHandler = { _, _, pressed in
            if pressed { self.setDirection(2) }
        }
        pad.rightShoulder.pressedChangedHandler = { _, _, pressed in
            if pressed { self.setDirection(1) }
        }
        pad.rightTrigger.pressedChangedHandler = { _, _, pressed in
            self.sendPacket(0x48, [pressed ? 1 : 0])
        }
        pad.dpad.up.pressedChangedHandler = { _, _, pressed in
            if pressed { self.setSpeed(self.speed + 1) }
        }
        pad.dpad.down.pressedChangedHandler = { _, _, pressed in
            if pressed { self.setSpeed(self.speed - 1) }
        }
        pad.leftThumbstick.yAxis.valueChangedHandler = { _, value in
            self.stickY = value
        }
    }
}

struct ContentView: View {
    @StateObject var tm = TrainManager()

    var body: some View {
        VStack(spacing: 12) {
            Text("READING & NORTHERN #425")
                .font(.headline).bold().foregroundColor(.white)
            Text(tm.trainStatus).foregroundColor(.green).font(.subheadline)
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
                        .onChanged { _ in tm.sendPacket(0x48, [UInt8(1)]) }
                        .onEnded { _ in tm.sendPacket(0x48, [UInt8(0)]) })
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(Color.blue).foregroundColor(.white).cornerRadius(8)

                Button("BELL: \(tm.bell ? "ON" : "OFF")") {
                    tm.bell.toggle(); tm.sendPacket(0x47, [tm.bell ? 1 : 0])
                }
                .frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(tm.bell ? Color.yellow : Color.blue)
                .foregroundColor(tm.bell ? .black : .white).cornerRadius(8)
            }.padding(.horizontal)

            HStack(spacing: 12) {
                Button("SMOKE: \(tm.smoke ? "ON" : "OFF")") {
                    tm.smoke.toggle(); tm.sendPacket(0x50, [tm.smoke ? 1 : 0])
                }
                .frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(tm.smoke ? Color.yellow : Color.blue)
                .foregroundColor(tm.smoke ? .black : .white).cornerRadius(8)

                Button("LIGHTS: \(tm.lights ? "ON" : "OFF")") {
                    tm.toggleLights()
                }
                .frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(tm.lights ? Color.yellow : Color.blue)
                .foregroundColor(tm.lights ? .black : .white).cornerRadius(8)
            }.padding(.horizontal)

            HStack(spacing: 12) {
                Button("CREWTALK (Y)") { tm.sendPacket(0x4D, [0x00, 0x00]) }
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
