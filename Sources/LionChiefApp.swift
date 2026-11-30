import SwiftUI
import CoreBluetooth
import GameController

@main
struct LionChiefXboxApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

class TrainManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var status = "Scanning for Reading & Northern #425..."
    @Published var controllerStatus = "Pair Xbox Controller in iOS Settings"
    @Published var speed: Int = 0
    @Published var direction: Int = 1
    @Published var bellOn = false
    @Published var lightsOn = true
    @Published var smokeOn = false
    @Published var volume: Int = 5

    private var central: CBCentralManager!
    private var train: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private let writeUUID = CBUUID(string: "08590f7e-db05-467e-8757-72f6faeb13d4")
    private var timer: Timer?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
        setupControllerObservers()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            status = "Scanning for Reading & Northern #425..."
            central.scanForPeripherals(withServices: nil)
        } else {
            status = "Turn on iPhone Bluetooth"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        if let name = peripheral.name, name.contains("LC") {
            train = peripheral
            train?.delegate = self
            central.stopScan()
            status = "Connecting to \(name)..."
            central.connect(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = "Connected • \(peripheral.name ?? "#425")"
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        status = "Signal lost — reconnecting..."
        writeChar = nil
        central.scanForPeripherals(withServices: nil)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        peripheral.services?.forEach { peripheral.discoverCharacteristics([writeUUID], for: $0) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let char = service.characteristics?.first(where: { $0.uuid == writeUUID }) {
            writeChar = char
        }
    }

    func send(_ cmd: UInt8, _ vals: [UInt8]) {
        guard let char = writeChar, let p = train else { return }
        let payload = [cmd] + vals
        let sum = payload.reduce(0) { $0 + Int($1) }
        let cs = UInt8((256 - (sum % 256)) % 256)
        p.writeValue(Data([0x00] + payload + [cs]), for: char, type: .withoutResponse)
    }

    func setSpeed(_ s: Int) {
        speed = max(0, min(31, s))
        send(0x45, [UInt8(speed)])
    }

    func setDir(_ d: Int) {
        direction = d
        send(0x46, [UInt8(d)])
    }

    func emergencyStop() {
        speed = 0
        send(0x45, [0x00])
    }

    private func setupControllerObservers() {
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { _ in self.bindController() }
        NotificationCenter.default.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { _ in self.controllerStatus = "Controller Disconnected" }
        bindController()
    }

    private func bindController() {
        guard let pad = GCController.controllers().first?.extendedGamepad else { return }
        controllerStatus = "Gamepad: \(GCController.controllers().first?.vendorName ?? "Xbox Controller")"
        pad.rightTrigger.valueChangedHandler = { _, val, pressed in self.send(0x48, [pressed || val > 0.3 ? 1 : 0]) }
        pad.buttonX.pressedChangedHandler = { _, _, pressed in if pressed { self.bellOn.toggle(); self.send(0x47, [self.bellOn ? 1 : 0]) } }
        pad.buttonA.pressedChangedHandler = { _, _, pressed in if pressed { self.smokeOn.toggle(); self.send(0x50, [self.smokeOn ? 1 : 0]) } }
        pad.buttonY.pressedChangedHandler = { _, _, pressed in if pressed { self.send(0x4D, [0x00, 0x00]) } }
        pad.buttonB.pressedChangedHandler = { _, _, pressed in if pressed { self.emergencyStop() } }
        pad.leftShoulder.pressedChangedHandler = { _, _, pressed in if pressed { self.setDir(2) } }
        pad.rightShoulder.pressedChangedHandler = { _, _, pressed in if pressed { self.setDir(1) } }
        pad.buttonMenu.pressedChangedHandler = { _, _, pressed in if pressed { self.lightsOn.toggle(); self.send(0x51, [self.lightsOn ? 1 : 0]) } }
        pad.dpad.up.pressedChangedHandler = { _, _, pressed in if pressed { self.setSpeed(self.speed + 1) } }
        pad.dpad.down.pressedChangedHandler = { _, _, pressed in if pressed { self.setSpeed(self.speed - 1) } }
        pad.dpad.right.pressedChangedHandler = { _, _, pressed in if pressed { self.volume = min(7, self.volume + 1); self.send(0x4B, [UInt8(self.volume)]) } }
        pad.dpad.left.pressedChangedHandler = { _, _, pressed in if pressed { self.volume = max(0, self.volume - 1); self.send(0x4B, [UInt8(self.volume)]) } }

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: true) { _ in
            let y = pad.leftThumbstick.yAxis.value
            if y > 0.3 { self.setSpeed(self.speed + 1) }
            else if y < -0.3 { self.setSpeed(self.speed - 1) }
        }
    }
}

struct ContentView: View {
    @StateObject private var tm = TrainManager()

    var body: some View {
        VStack(spacing: 16) {
            Text("READING & NORTHERN #425").font(.headline).foregroundColor(.white)
            Text(tm.status).font(.caption).foregroundColor(tm.status.contains("Connected") ? .green : .yellow)
            Text(tm.controllerStatus).font(.caption2).foregroundColor(.gray)

            Text("SPEED: \(tm.speed) / 31").font(.title.bold()).foregroundColor(.green).padding(10).background(Color.black.opacity(0.4)).cornerRadius(10)
            Slider(value: Binding(get: { Double(tm.speed) }, set: { tm.setSpeed(Int($0)) }), in: 0...31, step: 1).padding(.horizontal)

            HStack(spacing: 12) {
                Button("FORWARD (RB)") { tm.setDir(1) }.frame(maxWidth: .infinity).padding().background(tm.direction == 1 ? Color.green : Color.gray.opacity(0.4)).foregroundColor(.white).cornerRadius(10)
                Button("REVERSE (LB)") { tm.setDir(2) }.frame(maxWidth: .infinity).padding().background(tm.direction == 2 ? Color.orange : Color.gray.opacity(0.4)).foregroundColor(.white).cornerRadius(10)
            }.padding(.horizontal)

            Button("EMERGENCY STOP (B)") { tm.emergencyStop() }.frame(maxWidth: .infinity).padding().background(Color.red).foregroundColor(.white).bold().cornerRadius(10).padding(.horizontal)

            HStack(spacing: 12) {
                Button("WHISTLE (RT)") {}
                    .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in tm.send(0x48, [1]) }.onEnded { _ in tm.send(0x48, [0]) })
                    .frame(maxWidth: .infinity).padding().background(Color.blue.opacity(0.6)).foregroundColor(.white).cornerRadius(10)
                Button("BELL: \(tm.bellOn ? "ON" : "OFF") (X)") { tm.bellOn.toggle(); tm.send(0x47, [tm.bellOn ? 1 : 0]) }
                    .frame(maxWidth: .infinity).padding().background(tm.bellOn ? Color.yellow : Color.blue.opacity(0.6)).foregroundColor(tm.bellOn ? .black : .white).cornerRadius(10)
            }.padding(.horizontal)

            HStack(spacing: 12) {
                Button("SMOKE: \(tm.smokeOn ? "ON" : "OFF") (A)") { tm.smokeOn.toggle(); tm.send(0x50, [tm.smokeOn ? 1 : 0]) }
                    .frame(maxWidth: .infinity).padding().background(tm.smokeOn ? Color.yellow : Color.blue.opacity(0.6)).foregroundColor(tm.smokeOn ? .black : .white).cornerRadius(10)
                Button("CREWTALK (Y)") { tm.send(0x4D, [0x00, 0x00]) }
                    .frame(maxWidth: .infinity).padding().background(Color.blue.opacity(0.6)).foregroundColor(.white).cornerRadius(10)
            }.padding(.horizontal)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.1, green: 0.15, blue: 0.23).ignoresSafeArea())
    }
}
