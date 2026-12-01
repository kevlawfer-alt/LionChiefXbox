import SwiftUI
import CoreBluetooth
import GameController
import Combine

let trainWriteUUID = CBUUID(string: "08590f7e-db05-467e-8757-72f6faeb13d4")

struct NearbyTrain: Identifiable {
    let id: UUID
    let name: String
    let rssi: Int
}

// MARK: - One train

final class Train: NSObject, ObservableObject, Identifiable, CBPeripheralDelegate {
    let id: UUID
    let peripheral: CBPeripheral
    @Published var name: String
    @Published var connected = false
    @Published var speed = 0
    @Published var direction: UInt8 = 1      // 1 = forward, 2 = reverse
    @Published var bell = false
    @Published var smoke = false
    @Published var lights = true
    @Published var trim = 0                  // percent, -30...+30, for speed matching
    @Published var reversed = false          // unit faces the other way in a consist
    @Published var inConsist = false

    var onReady: (() -> Void)?

    private var writeChar: CBCharacteristic?
    private var queue: [(cmd: UInt8, data: Data)] = []

    init(peripheral: CBPeripheral, name: String) {
        self.id = peripheral.identifier
        self.peripheral = peripheral
        self.name = name
        super.init()
        let d = UserDefaults.standard
        trim = d.integer(forKey: "trim.\(id.uuidString)")
        reversed = d.bool(forKey: "rev.\(id.uuidString)")
        inConsist = d.bool(forKey: "cons.\(id.uuidString)")
        peripheral.delegate = self
    }

    // MARK: Saved settings

    func setTrim(_ v: Int) {
        trim = max(-30, min(30, v))
        UserDefaults.standard.set(trim, forKey: "trim.\(id.uuidString)")
    }

    func setReversed(_ v: Bool) {
        reversed = v
        UserDefaults.standard.set(v, forKey: "rev.\(id.uuidString)")
    }

    func setInConsist(_ v: Bool) {
        inConsist = v
        UserDefaults.standard.set(v, forKey: "cons.\(id.uuidString)")
    }

    // MARK: Bluetooth

    func linkLost() {
        connected = false
        writeChar = nil
        queue.removeAll()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for s in peripheral.services ?? [] {
            peripheral.discoverCharacteristics([trainWriteUUID], for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] where c.uuid == trainWriteUUID {
            writeChar = c
            connected = true
            // Start from a known state: stopped.
            speed = 0
            send(0x45, [0x00])
            send(0x46, [direction])
            onReady?()
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        flush()
    }

    private func send(_ cmd: UInt8, _ vals: [UInt8]) {
        guard writeChar != nil else { return }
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
        flush()
    }

    private func flush() {
        guard let c = writeChar else { return }
        let withoutResponse = c.properties.contains(.writeWithoutResponse)
        while let next = queue.first {
            if withoutResponse && !peripheral.canSendWriteWithoutResponse { return }
            peripheral.writeValue(next.data, for: c, type: withoutResponse ? .withoutResponse : .withResponse)
            queue.removeFirst()
        }
    }

    // MARK: Commands

    func setSpeed(_ s: Int) {
        guard connected else { return }
        let c = max(0, min(31, s))
        if c != speed {
            speed = c
            send(0x45, [UInt8(c)])
        }
    }

    /// Always sends a stop, even if we think the train is already stopped.
    func stop() {
        guard connected else { return }
        speed = 0
        send(0x45, [0x00])
    }

    func setDirection(_ d: UInt8) {
        guard connected else { return }
        direction = d
        send(0x46, [d])
    }

    func setBell(_ on: Bool) {
        guard connected else { return }
        bell = on
        send(0x47, [on ? 1 : 0])
    }

    func setSmoke(_ on: Bool) {
        guard connected else { return }
        smoke = on
        send(0x50, [on ? 1 : 0])
    }

    func setLights(_ on: Bool) {
        guard connected else { return }
        lights = on
        send(0x51, [on ? 1 : 0])
    }

    func whistle(_ on: Bool) {
        guard connected else { return }
        send(0x48, [on ? 1 : 0])
    }

    func crewTalk() {
        guard connected else { return }
        send(0x4D, [0x00, 0x00])
    }

    func coupler() {
        guard connected else { return }
        send(0x4A, [0x01])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.send(0x4A, [0x00])
        }
    }
}

// MARK: - Manager (Bluetooth, trains, consist, controller)

final class TrainManager: NSObject, ObservableObject, CBCentralManagerDelegate {
    @Published var bluetoothStatus = "Starting Bluetooth..."
    @Published var controllerStatus = "No Xbox Controller"
    @Published var nearby: [NearbyTrain] = []
    @Published var trains: [Train] = []
    @Published var selectedID: UUID?
    @Published var consistOn = false
    @Published var masterSpeed = 0
    @Published var masterDirection: UInt8 = 1

    private var central: CBCentralManager!
    private var found: [UUID: CBPeripheral] = [:]
    private var subs: [UUID: AnyCancellable] = [:]
    private var stickY: Float = 0
    private var rampTimer: Timer?
    private var whistleActive: [Train] = []
    private let savedKey = "savedTrains"

    override init() {
        super.init()
        GCController.shouldMonitorBackgroundEvents = true
        central = CBCentralManager(delegate: self, queue: nil, options: [
            CBCentralManagerOptionRestoreIdentifierKey: "com.kevin.lionchief.central"
        ])
        setupGameController()
        startRampTimer()
    }

    // MARK: Who the controls act on

    var selected: Train? {
        trains.first { $0.id == selectedID } ?? trains.first
    }

    var members: [Train] {
        trains.filter { $0.inConsist && $0.connected }
    }

    /// Single mode: the selected train. Consist mode: every connected consist member.
    var targets: [Train] {
        if consistOn { return members }
        if let t = selected, t.connected { return [t] }
        return []
    }

    var canControl: Bool { !targets.isEmpty }
    var controlSpeed: Int { consistOn ? masterSpeed : (selected?.speed ?? 0) }
    var controlDirection: UInt8 { consistOn ? masterDirection : (selected?.direction ?? 1) }

    // MARK: Consist math

    func effectiveSpeed(_ t: Train, master: Int) -> Int {
        guard master > 0 else { return 0 }
        let v = (Double(master) * (1.0 + Double(t.trim) / 100.0)).rounded()
        return max(0, min(31, Int(v)))
    }

    func effectiveDirection(_ t: Train, master: UInt8) -> UInt8 {
        t.reversed ? (master == 1 ? 2 : 1) : master
    }

    private func applyConsist() {
        for t in members {
            t.setDirection(effectiveDirection(t, master: masterDirection))
            t.setSpeed(effectiveSpeed(t, master: masterSpeed))
        }
    }

    // MARK: Controls

    func setSpeed(_ s: Int) {
        let c = max(0, min(31, s))
        if consistOn {
            masterSpeed = c
            for t in members { t.setSpeed(effectiveSpeed(t, master: c)) }
        } else {
            selected?.setSpeed(c)
        }
    }

    func setDirection(_ d: UInt8) {
        if consistOn {
            masterDirection = d
            for t in members { t.setDirection(effectiveDirection(t, master: d)) }
        } else {
            selected?.setDirection(d)
        }
    }

    func toggleBell() {
        let new = !(targets.first?.bell ?? false)
        targets.forEach { $0.setBell(new) }
    }

    func toggleSmoke() {
        let new = !(targets.first?.smoke ?? false)
        targets.forEach { $0.setSmoke(new) }
    }

    func toggleLights() {
        let new = !(targets.first?.lights ?? true)
        targets.forEach { $0.setLights(new) }
    }

    func whistle(_ on: Bool) {
        // Release whatever we pressed, so the horn can't get stuck if the selection changes.
        whistleActive.forEach { $0.whistle(false) }
        whistleActive = []
        if on {
            whistleActive = targets
            whistleActive.forEach { $0.whistle(true) }
        }
    }

    func fireCoupler() { selected?.coupler() }
    func crewTalk() { selected?.crewTalk() }

    /// Stops every connected train, whatever mode we're in.
    func emergencyStop() {
        masterSpeed = 0
        stickY = 0
        trains.forEach { $0.stop() }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    func setConsistMode(_ on: Bool) {
        guard on != consistOn else { return }
        // Switching modes stops everything so no train is left running uncontrolled.
        trains.forEach { $0.stop() }
        masterSpeed = 0
        consistOn = on
        if on { applyConsist() }
    }

    func setInConsist(_ t: Train, _ on: Bool) {
        t.setInConsist(on)
        if consistOn {
            if on {
                t.setDirection(effectiveDirection(t, master: masterDirection))
                t.setSpeed(effectiveSpeed(t, master: masterSpeed))
            } else {
                t.stop()
            }
        }
        objectWillChange.send()
    }

    func setTrim(_ t: Train, _ v: Int) {
        t.setTrim(v)
        if consistOn && t.inConsist {
            t.setSpeed(effectiveSpeed(t, master: masterSpeed))
        }
    }

    func setReversed(_ t: Train, _ on: Bool) {
        t.setReversed(on)
        if consistOn && t.inConsist {
            t.setDirection(effectiveDirection(t, master: masterDirection))
        }
    }

    func cycleSelection(_ step: Int) {
        guard trains.count > 1,
              let current = selected,
              let i = trains.firstIndex(where: { $0.id == current.id }) else { return }
        let n = (i + step + trains.count) % trains.count
        selectedID = trains[n].id
    }

    // MARK: Throttle ramp (left stick)

    func startRampTimer() {
        let timer = Timer(timeInterval: 0.22, repeats: true) { [weak self] _ in
            guard let self = self, self.canControl else { return }
            if self.stickY > 0.35 {
                self.setSpeed(self.controlSpeed + 1)
            } else if self.stickY < -0.35 {
                self.setSpeed(self.controlSpeed - 1)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        rampTimer = timer
    }

    // MARK: Train list

    private var savedIDs: [String] {
        UserDefaults.standard.stringArray(forKey: savedKey) ?? []
    }

    private func save(_ id: UUID) {
        var a = savedIDs
        if !a.contains(id.uuidString) { a.append(id.uuidString) }
        UserDefaults.standard.set(a, forKey: savedKey)
    }

    @discardableResult
    private func adopt(_ p: CBPeripheral, name: String) -> Train {
        let t = Train(peripheral: p, name: name)
        t.onReady = { [weak self, weak t] in
            guard let self = self, let t = t else { return }
            if self.consistOn && t.inConsist {
                t.setDirection(self.effectiveDirection(t, master: self.masterDirection))
                t.setSpeed(self.effectiveSpeed(t, master: self.masterSpeed))
            }
        }
        trains.append(t)
        // Re-publish train changes so the whole UI refreshes.
        subs[t.id] = t.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        if selectedID == nil { selectedID = t.id }
        return t
    }

    func connect(to id: UUID) {
        guard let p = found[id], !trains.contains(where: { $0.id == id }) else { return }
        adopt(p, name: p.name ?? "Train")
        nearby.removeAll { $0.id == id }
        save(id)
        central.connect(p, options: nil)
    }

    /// Disconnect a train and forget it.
    func remove(_ t: Train) {
        central.cancelPeripheralConnection(t.peripheral)
        trains.removeAll { $0.id == t.id }
        subs[t.id] = nil
        var ids = savedIDs
        ids.removeAll { $0 == t.id.uuidString }
        UserDefaults.standard.set(ids, forKey: savedKey)
        if selectedID == t.id { selectedID = trains.first?.id }
        refreshNearby()
    }

    func refreshNearby() {
        nearby.removeAll()
        if central.state == .poweredOn {
            central.stopScan()
            startScan()
        }
    }

    private func startScan() {
        central.scanForPeripherals(withServices: nil, options: nil)
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            bluetoothStatus = "Bluetooth on"
            startScan()
            for t in trains where !t.connected {
                central.connect(t.peripheral, options: nil)
            }
        } else {
            bluetoothStatus = "Turn on iPhone Bluetooth"
            trains.forEach { $0.linkLost() }
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String : Any]) {
        guard let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] else { return }
        for p in peripherals where !trains.contains(where: { $0.id == p.identifier }) {
            found[p.identifier] = p
            adopt(p, name: p.name ?? "Train")
            if p.state == .connected {
                p.discoverServices(nil)
            } else {
                central.connect(p, options: nil)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? "")
        guard name.contains("LC") || name.contains("Lionel") || name.contains("LionChief") || name.contains("425") else { return }

        found[peripheral.identifier] = peripheral
        if trains.contains(where: { $0.id == peripheral.identifier }) { return }

        if !nearby.contains(where: { $0.id == peripheral.identifier }) {
            nearby.append(NearbyTrain(id: peripheral.identifier, name: name, rssi: RSSI.intValue))
            nearby.sort { $0.rssi > $1.rssi }   // closest first
        }

        // Auto-reconnect trains used before.
        if savedIDs.contains(peripheral.identifier.uuidString) {
            connect(to: peripheral.identifier)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if trains.contains(where: { $0.id == peripheral.identifier }) {
            central.connect(peripheral, options: nil)   // keep trying
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard let t = trains.first(where: { $0.id == peripheral.identifier }) else { return }
        t.linkLost()
        central.connect(peripheral, options: nil)       // reconnects when the train comes back
    }

    // MARK: Xbox controller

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
            if pressed, let s = self { s.setSpeed(s.controlSpeed + 1) }
        }
        pad.dpad.down.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed, let s = self { s.setSpeed(s.controlSpeed - 1) }
        }
        pad.dpad.left.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.cycleSelection(-1) }
        }
        pad.dpad.right.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.cycleSelection(1) }
        }
        pad.leftThumbstick.yAxis.valueChangedHandler = { [weak self] _, value in
            self?.stickY = value
        }
    }
}

// MARK: - UI pieces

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
    let label: String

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
                Text(label)
                    .font(.caption).bold().foregroundColor(.white.opacity(0.6))
                    .lineLimit(1)
            }
            .padding(.horizontal, 30)
        }
        .frame(width: 220, height: 220)
    }
}

struct NearbyList: View {
    @ObservedObject var tm: TrainManager
    var onPick: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                Text(tm.nearby.isEmpty ? "Looking for trains…" : "Tap a train to connect")
                    .font(.subheadline).foregroundColor(.white.opacity(0.85))
            }
            if tm.nearby.isEmpty {
                Text("Turn the train on and hold your phone close to it.")
                    .font(.caption).foregroundColor(.white.opacity(0.55))
            }
            ForEach(tm.nearby) { t in
                Button {
                    tm.connect(to: t.id)
                    onPick()
                } label: {
                    HStack {
                        Image(systemName: "tram.fill")
                        Text(t.name).bold()
                        Spacer()
                        Image(systemName: t.rssi > -60 ? "wifi" : "wifi.exclamationmark")
                            .opacity(0.6)
                    }
                    .padding(14)
                    .foregroundColor(.white)
                    .background(Color.white.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AddTrainSheet: View {
    @ObservedObject var tm: TrainManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Add a train").font(.headline).foregroundColor(.white)
                Spacer()
                Button("Done") { dismiss() }.foregroundColor(.mint)
            }
            NearbyList(tm: tm, onPick: { dismiss() })
            Spacer()
        }
        .padding(20)
        .background(
            LinearGradient(colors: [Color(red: 0.05, green: 0.08, blue: 0.16),
                                    Color(red: 0.10, green: 0.16, blue: 0.30)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        )
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .onAppear { tm.refreshNearby() }
    }
}

// MARK: - Main screen

struct ContentView: View {
    @StateObject var tm = TrainManager()
    @State private var whistleDown = false
    @State private var showAdd = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                header
                trainStrip
                if tm.trains.count > 1 { modePicker }
                if tm.trains.isEmpty {
                    emptyState
                } else {
                    controls
                    if tm.consistOn { consistCard }
                }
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
        .sheet(isPresented: $showAdd) { AddTrainSheet(tm: tm) }
    }

    // MARK: Header and train strip

    var header: some View {
        VStack(spacing: 8) {
            Text("TRAIN CONTROLLER")
                .font(.system(.headline, design: .rounded)).bold().foregroundColor(.white)
                .padding(.top, 8)
            HStack(spacing: 14) {
                statusPill(color: tm.bluetoothStatus == "Bluetooth on" ? Color.green : Color.orange,
                           text: tm.bluetoothStatus)
                statusPill(color: tm.controllerStatus.hasPrefix("Controller") ? Color.green : Color.gray,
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

    var trainStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(tm.trains) { t in chip(t) }
                    Button { showAdd = true } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "plus.circle.fill").font(.title2)
                            Text("Add train").font(.caption).bold()
                        }
                        .foregroundColor(.mint)
                        .frame(width: 90, height: 72)
                        .background(Color.white.opacity(0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
            }
            if !tm.trains.isEmpty {
                Text("Tap a train to select it. Press and hold to disconnect it.")
                    .font(.caption2).foregroundColor(.white.opacity(0.4))
            }
        }
    }

    func chip(_ t: Train) -> some View {
        let isSelected = !tm.consistOn && tm.selected?.id == t.id
        return Button { tm.selectedID = t.id } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle().fill(t.connected ? Color.green : Color.orange).frame(width: 8, height: 8)
                    Text(t.name).bold().lineLimit(1)
                }
                Text(t.connected ? "Speed \(t.speed)" : "Connecting…").font(.caption)
                if t.inConsist {
                    Text("IN CONSIST").font(.caption2).bold().foregroundColor(.mint)
                }
            }
            .padding(12)
            .frame(minWidth: 120, alignment: .leading)
            .foregroundColor(.white)
            .background(isSelected ? Color.white.opacity(0.22) : Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(isSelected ? Color.mint : Color.clear, lineWidth: 2)
            )
        }
        .contextMenu {
            Button(role: .destructive) { tm.remove(t) } label: {
                Label("Disconnect \(t.name)", systemImage: "xmark.circle")
            }
        }
    }

    var modePicker: some View {
        Picker("Mode", selection: Binding(
            get: { tm.consistOn },
            set: { tm.setConsistMode($0) }
        )) {
            Text("Single train").tag(false)
            Text("Consist").tag(true)
        }
        .pickerStyle(.segmented)
    }

    var emptyState: some View {
        VStack(spacing: 14) {
            NearbyList(tm: tm)
        }
        .padding(14)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: Controls

    var gaugeLabel: String {
        if tm.consistOn { return "CONSIST  (\(tm.members.count) trains)" }
        return tm.selected?.name.uppercased() ?? "SPEED / 31"
    }

    var controls: some View {
        VStack(spacing: 16) {
            SpeedGauge(speed: tm.controlSpeed, label: gaugeLabel)
                .padding(.top, 4)

            Slider(value: Binding(
                get: { Double(tm.controlSpeed) },
                set: { tm.setSpeed(Int($0)) }
            ), in: 0...31, step: 1)
            .tint(.mint)
            .padding(.horizontal, 8)

            HStack(spacing: 12) {
                Button { tm.setDirection(2) } label: {
                    ControlTile(title: "Reverse", icon: "arrow.backward.circle.fill",
                                hint: "LB", active: tm.controlDirection == 2, tint: .orange)
                }
                Button { tm.setDirection(1) } label: {
                    ControlTile(title: "Forward", icon: "arrow.forward.circle.fill",
                                hint: "RB", active: tm.controlDirection == 1, tint: .green)
                }
            }

            Button { tm.emergencyStop() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.octagon.fill").font(.title2)
                    Text("STOP ALL TRAINS").bold()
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

                let bellOn = tm.targets.first?.bell ?? false
                Button { tm.toggleBell() } label: {
                    ControlTile(title: bellOn ? "Bell ON" : "Bell", icon: "bell.fill",
                                hint: "X", active: bellOn, tint: .yellow)
                }
                let smokeOn = tm.targets.first?.smoke ?? false
                Button { tm.toggleSmoke() } label: {
                    ControlTile(title: smokeOn ? "Smoke ON" : "Smoke", icon: "smoke.fill",
                                hint: "A", active: smokeOn, tint: .gray)
                }
                let lightsOn = tm.targets.first?.lights ?? true
                Button { tm.toggleLights() } label: {
                    ControlTile(title: lightsOn ? "Lights ON" : "Lights", icon: "lightbulb.fill",
                                hint: "Menu", active: lightsOn, tint: .yellow)
                }
                Button { tm.crewTalk() } label: {
                    ControlTile(title: "CrewTalk", icon: "person.wave.2.fill",
                                hint: tm.consistOn ? "Y (selected train)" : "Y")
                }
                Button { tm.fireCoupler() } label: {
                    ControlTile(title: "Coupler", icon: "link",
                                hint: tm.consistOn ? "R3 (selected train)" : "R3")
                }
            }
        }
        .buttonStyle(PressStyle())
        .disabled(!tm.canControl)
        .opacity(tm.canControl ? 1 : 0.45)
    }

    // MARK: Consist setup and speed trim

    var consistCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("CONSIST SETUP")
                .font(.footnote).bold().foregroundColor(.white.opacity(0.6))
            Text("Switch on the trains that run together. Use Trim to speed-match them: + runs a train faster than the master speed, − runs it slower. Turn on \"Runs backward\" for a train that faces the other way. Trim and these settings are remembered.")
                .font(.caption).foregroundColor(.white.opacity(0.55))
            ForEach(tm.trains) { t in consistRow(t) }
        }
        .padding(14)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    func trimLabel(_ v: Int) -> String {
        v > 0 ? "+\(v)%" : "\(v)%"
    }

    func consistRow(_ t: Train) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { t.inConsist },
                set: { tm.setInConsist(t, $0) }
            )) {
                HStack {
                    Text(t.name).bold()
                    Spacer()
                    Text(t.connected ? "now \(t.speed)" : "offline")
                        .font(.caption).opacity(0.6)
                }
            }
            .tint(.mint)

            if t.inConsist {
                HStack(spacing: 8) {
                    Text("Trim").font(.caption)
                    Slider(value: Binding(
                        get: { Double(t.trim) },
                        set: { tm.setTrim(t, Int($0)) }
                    ), in: -30...30, step: 1)
                    .tint(.mint)
                    Text(trimLabel(t.trim))
                        .font(.caption).monospacedDigit()
                        .frame(width: 48, alignment: .trailing)
                }
                HStack {
                    Toggle("Runs backward", isOn: Binding(
                        get: { t.reversed },
                        set: { tm.setReversed(t, $0) }
                    ))
                    .font(.caption)
                    .tint(.mint)
                    Button("Reset trim") { tm.setTrim(t, 0) }
                        .font(.caption).foregroundColor(.mint)
                }
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

@main
struct LionChiefXboxApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
