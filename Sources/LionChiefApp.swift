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

struct PresetMember: Codable {
    var trainID: String
    var trim: Int
    var reversed: Bool
}

struct ConsistPreset: Codable, Identifiable {
    var id = UUID()
    var name: String
    var members: [PresetMember]
}

final class Train: NSObject, ObservableObject, Identifiable, CBPeripheralDelegate {
    let id: UUID
    let peripheral: CBPeripheral
    @Published var name: String
    @Published var connected = false
    @Published var speed = 0
    @Published var direction: UInt8 = 1
    @Published var bell = false
    @Published var smoke = true
    @Published var lights = true
    @Published var volume = 5
    @Published var trim = 0
    @Published var reversed = false
    @Published var inConsist = false
    @Published var maxSpeed = 31
    var onReady: (() -> Void)?

    private var writeChar: CBCharacteristic?
    private var queue: [(cmd: UInt8, data: Data)] = []

    init(peripheral: CBPeripheral, name: String) {
        self.id = peripheral.identifier
        self.peripheral = peripheral
        let d = UserDefaults.standard
        let savedName = d.string(forKey: "name.\(peripheral.identifier.uuidString)") ?? ""
        self.name = savedName.isEmpty ? name : savedName
        super.init()
        trim = d.integer(forKey: "trim.\(id.uuidString)")
        reversed = d.bool(forKey: "rev.\(id.uuidString)")
        inConsist = d.bool(forKey: "cons.\(id.uuidString)")
        let lim = d.integer(forKey: "max.\(id.uuidString)")
        maxSpeed = lim == 0 ? 31 : max(1, min(31, lim))
        let vol = d.integer(forKey: "vol.\(id.uuidString)")
        volume = vol == 0 ? 5 : max(1, min(7, vol))
        peripheral.delegate = self
    }

    func setCustomName(_ newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        name = trimmed
        UserDefaults.standard.set(trimmed, forKey: "name.\(id.uuidString)")
    }

    func setTrim(_ v: Int) { trim = max(-30, min(30, v)); UserDefaults.standard.set(trim, forKey: "trim.\(id.uuidString)") }
    func setReversed(_ v: Bool) { reversed = v; UserDefaults.standard.set(v, forKey: "rev.\(id.uuidString)") }
    func setInConsist(_ v: Bool) { inConsist = v; UserDefaults.standard.set(v, forKey: "cons.\(id.uuidString)") }
    func setMaxSpeed(_ v: Int) { maxSpeed = max(1, min(31, v)); UserDefaults.standard.set(maxSpeed, forKey: "max.\(id.uuidString)") }
    func linkLost() { connected = false; writeChar = nil; queue.removeAll() }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for s in peripheral.services ?? [] { peripheral.discoverCharacteristics([trainWriteUUID], for: s) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] where c.uuid == trainWriteUUID {
            writeChar = c; connected = true; speed = 0
            send(0x45, [0x00]); send(0x46, [direction]); send(0x4B, [UInt8(volume)]); send(0x50, [smoke ? 1 : 0]); onReady?()
        }
    }
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) { flush() }

    private func send(_ cmd: UInt8, _ vals: [UInt8]) {
        guard writeChar != nil else { return }
        var payload = [cmd] + vals
        let sum = payload.reduce(0) { $0 + Int($1) }
        let cs = UInt8((256 - (sum % 256)) % 256)
        payload.insert(0x00, at: 0); payload.append(cs)
        let data = Data(payload)
        if let i = queue.firstIndex(where: { $0.cmd == cmd && (cmd == 0x45 || cmd == 0x4B) }) {
            queue[i] = (cmd, data)
        } else { queue.append((cmd, data)) }
        flush()
    }

    private func flush() {
        guard let c = writeChar else { return }
        let noResp = c.properties.contains(.writeWithoutResponse)
        while let next = queue.first {
            if noResp && !peripheral.canSendWriteWithoutResponse { return }
            peripheral.writeValue(next.data, for: c, type: noResp ? .withoutResponse : .withResponse)
            queue.removeFirst()
        }
    }

    func setSpeed(_ s: Int) { guard connected else { return }; let c = max(0, min(min(31, maxSpeed), s)); if c != speed { speed = c; send(0x45, [UInt8(c)]) } }
    func stop() { guard connected else { return }; speed = 0; send(0x45, [0x00]) }
    func setDirection(_ d: UInt8) { guard connected else { return }; direction = d; send(0x46, [d]) }
    func setBell(_ on: Bool) { guard connected else { return }; bell = on; send(0x47, [on ? 1 : 0]) }
    func setSmoke(_ on: Bool) { guard connected else { return }; smoke = on; send(0x50, [on ? 1 : 0]) }
    func setLights(_ on: Bool) { guard connected else { return }; lights = on; send(0x51, [on ? 1 : 0]) }
    func setVolume(_ v: Int) { guard connected else { return }; let c = max(1, min(7, v)); volume = c; UserDefaults.standard.set(c, forKey: "vol.\(id.uuidString)"); send(0x4B, [UInt8(c)]) }
    func whistle(_ on: Bool) { guard connected else { return }; send(0x48, [on ? 1 : 0]) }
    func crewTalk() { guard connected else { return }; send(0x4D, [0x00, 0x00]) }
    func coupler() { guard connected else { return }; send(0x4A, [0x01]); DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.send(0x4A, [0x00]) } }
}

final class TrainManager: NSObject, ObservableObject, CBCentralManagerDelegate {
    @Published var bluetoothStatus = "Starting Bluetooth..."
    @Published var controllerStatus = "No Xbox Controller"
    @Published var nearby: [NearbyTrain] = []
    @Published var trains: [Train] = []
    @Published var selectedID: UUID?
    @Published var consistOn = false
    @Published var masterSpeed = 0
    @Published var masterDirection: UInt8 = 1
    @Published var momentum = 1
    @Published var targetSpeed = 0
    @Published var masterVolume = 5
    @Published var presets: [ConsistPreset] = []
    @Published var notice: String?
    @Published var consistLimit: Int = {
        let v = UserDefaults.standard.integer(forKey: "consistLimit")
        return v == 0 ? 31 : max(1, min(31, v))
    }()
    @Published var autoStop: Bool = (UserDefaults.standard.object(forKey: "autoStop") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(autoStop, forKey: "autoStop") }
    }
    private let presetsKey = "consistPresets"

    private var central: CBCentralManager!
    private var found: [UUID: CBPeripheral] = [:]
    private var subs: [UUID: AnyCancellable] = [:]
    private var stickY: Float = 0
    private var rampTimer: Timer?
    private var coastTimer: Timer?
    private var lastCoastTick = Date.distantPast
    private var whistleActive: [Train] = []
    private let savedKey = "savedTrains"
    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: presetsKey),
           let saved = try? JSONDecoder().decode([ConsistPreset].self, from: data) { presets = saved }
        GCController.shouldMonitorBackgroundEvents = true
        central = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionRestoreIdentifierKey: "com.kevin.lionchief.central"])
        setupGameController(); startRampTimer(); startCoastTimer()
    }

    var selected: Train? { trains.first { $0.id == selectedID } ?? trains.first }
    var members: [Train] { trains.filter { $0.inConsist && $0.connected } }
    var targets: [Train] { consistOn ? members : (selected?.connected == true ? [selected!] : []) }
    var canControl: Bool { !targets.isEmpty }
    var controlSpeed: Int { consistOn ? masterSpeed : (selected?.speed ?? 0) }
    var controlDirection: UInt8 { consistOn ? masterDirection : (selected?.direction ?? 1) }
    var anyConnected: Bool { trains.contains { $0.connected } }
    /// Highest speed the controls can ask for right now (consist limit, or the selected train's limit).
    var speedLimit: Int { consistOn ? consistLimit : (selected?.maxSpeed ?? 31) }

    func effectiveSpeed(_ t: Train, master: Int) -> Int {
        guard master > 0 else { return 0 }
        return max(0, min(31, Int((Double(master) * (1.0 + Double(t.trim) / 100.0)).rounded())))
    }
    func effectiveDirection(_ t: Train, master: UInt8) -> UInt8 { t.reversed ? (master == 1 ? 2 : 1) : master }

    private func applySpeedNow(_ c: Int) {
        if consistOn { masterSpeed = c; members.forEach { $0.setSpeed(effectiveSpeed($0, master: c)) } }
        else { selected?.setSpeed(c) }
    }

    func setSpeed(_ s: Int) { let c = max(0, min(speedLimit, s)); targetSpeed = c; if momentum == 0 { applySpeedNow(c) } }
    func setMaxSpeed(_ t: Train, _ v: Int) { t.setMaxSpeed(v); if targetSpeed > speedLimit { setSpeed(speedLimit) } }
    func setConsistLimit(_ v: Int) {
        consistLimit = max(1, min(31, v)); UserDefaults.standard.set(consistLimit, forKey: "consistLimit")
        if targetSpeed > speedLimit { setSpeed(speedLimit) }
    }
    func setDirection(_ d: UInt8) {
        if consistOn { masterDirection = d; members.forEach { $0.setDirection(effectiveDirection($0, master: d)) } }
        else { selected?.setDirection(d) }
    }
    func setVolume(_ v: Int) { let c = max(1, min(7, v)); masterVolume = c; targets.forEach { $0.setVolume(c) } }
    var controlVolume: Int { targets.first?.volume ?? masterVolume }
    func toggleBell() { let n = !(targets.first?.bell ?? false); targets.forEach { $0.setBell(n) } }
    func toggleSmoke() { let n = !(targets.first?.smoke ?? false); targets.forEach { $0.setSmoke(n) } }
    func toggleLights() { let n = !(targets.first?.lights ?? true); targets.forEach { $0.setLights(n) } }

    func whistle(_ on: Bool) {
        whistleActive.forEach { $0.whistle(false) }; whistleActive = []
        if on { whistleActive = targets; whistleActive.forEach { $0.whistle(true) } }
    }
    func fireCoupler() { selected?.coupler() }
    func crewTalk() { selected?.crewTalk() }
    func emergencyStop() {
        targetSpeed = 0; masterSpeed = 0; stickY = 0; trains.forEach { $0.stop() }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    func setConsistMode(_ on: Bool) {
        guard on != consistOn else { return }
        trains.forEach { $0.stop() }; targetSpeed = 0; masterSpeed = 0; consistOn = on
        // Nothing picked yet: start with every connected train so the controls work right away.
        if on && !trains.contains(where: { $0.inConsist }) { trains.filter { $0.connected }.forEach { $0.setInConsist(true) } }
        if on { members.forEach { $0.setDirection(effectiveDirection($0, master: masterDirection)); $0.setSpeed(effectiveSpeed($0, master: masterSpeed)) } }
    }
    func setInConsist(_ t: Train, _ on: Bool) {
        t.setInConsist(on)
        if consistOn {
            if on {
                // Joining a running consist: match its direction and speed right away.
                t.setDirection(effectiveDirection(t, master: masterDirection))
                t.setSpeed(effectiveSpeed(t, master: masterSpeed))
            } else {
                t.stop()
            }
        }
        objectWillChange.send()
    }
    func selectTrain(_ id: UUID) {
        selectedID = id
        if !consistOn { targetSpeed = controlSpeed }
    }

    // MARK: Saved consists

    private func persistPresets() {
        if let d = try? JSONEncoder().encode(presets) { UserDefaults.standard.set(d, forKey: presetsKey) }
    }
    func savePreset(name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = trains.filter { $0.inConsist }.map { PresetMember(trainID: $0.id.uuidString, trim: $0.trim, reversed: $0.reversed) }
        guard !n.isEmpty, !list.isEmpty else { return }
        presets.removeAll { $0.name == n }
        presets.append(ConsistPreset(name: n, members: list))
        persistPresets()
    }
    func applyPreset(_ p: ConsistPreset) {
        for t in trains {
            if let m = p.members.first(where: { $0.trainID == t.id.uuidString }) {
                setInConsist(t, true); setTrim(t, m.trim); setReversed(t, m.reversed)
            } else {
                setInConsist(t, false)
            }
        }
        if !consistOn { setConsistMode(true) }
    }
    func deletePreset(_ p: ConsistPreset) {
        presets.removeAll { $0.id == p.id }
        persistPresets()
    }
    func setTrim(_ t: Train, _ v: Int) { t.setTrim(v); if consistOn && t.inConsist { t.setSpeed(effectiveSpeed(t, master: masterSpeed)) } }
    func setReversed(_ t: Train, _ on: Bool) { t.setReversed(on); if consistOn && t.inConsist { t.setDirection(effectiveDirection(t, master: masterDirection)) } }
    func cycleSelection(_ step: Int) {
        guard trains.count > 1, let cur = selected, let i = trains.firstIndex(where: { $0.id == cur.id }) else { return }
        selectedID = trains[(i + step + trains.count) % trains.count].id; targetSpeed = controlSpeed
    }
    func startRampTimer() {
        let t = Timer(timeInterval: 0.22, repeats: true) { [weak self] _ in
            guard let self = self, self.canControl else { return }
            let base = self.momentum == 0 ? self.controlSpeed : self.targetSpeed
            if self.stickY > 0.35 { self.setSpeed(base + 1) } else if self.stickY < -0.35 { self.setSpeed(base - 1) }
        }
        RunLoop.main.add(t, forMode: .common); rampTimer = t
    }

    func startCoastTimer() {
        let t = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in
            guard let self = self, self.canControl, self.momentum > 0 else { return }
            let delays = [0.0, 0.30, 0.65, 1.10]
            guard Date().timeIntervalSince(self.lastCoastTick) >= delays[self.momentum] else { return }
            let cur = self.controlSpeed
            if cur < self.targetSpeed { self.lastCoastTick = Date(); self.applySpeedNow(cur + 1) }
            else if cur > self.targetSpeed { self.lastCoastTick = Date(); self.applySpeedNow(cur - 1) }
        }
        RunLoop.main.add(t, forMode: .common); coastTimer = t
    }

    private var savedIDs: [String] { UserDefaults.standard.stringArray(forKey: savedKey) ?? [] }
    private func save(_ id: UUID) { var a = savedIDs; if !a.contains(id.uuidString) { a.append(id.uuidString) }; UserDefaults.standard.set(a, forKey: savedKey) }

    @discardableResult
    private func adopt(_ p: CBPeripheral, name: String) -> Train {
        let t = Train(peripheral: p, name: name)
        t.onReady = { [weak self, weak t] in
            guard let self = self, let t = t, self.consistOn && t.inConsist else { return }
            t.setDirection(self.effectiveDirection(t, master: self.masterDirection)); t.setSpeed(self.effectiveSpeed(t, master: self.masterSpeed))
        }
        trains.append(t); subs[t.id] = t.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        if selectedID == nil { selectedID = t.id }; return t
    }

    func connect(to id: UUID) {
        guard let p = found[id], !trains.contains(where: { $0.id == id }) else { return }
        adopt(p, name: p.name ?? "Train"); nearby.removeAll { $0.id == id }; save(id); central.connect(p, options: nil)
    }

    func refreshNearby() { nearby.removeAll(); if central.state == .poweredOn { central.stopScan(); central.scanForPeripherals(withServices: nil) } }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { bluetoothStatus = "Bluetooth on"; central.scanForPeripherals(withServices: nil); trains.filter { !$0.connected }.forEach { central.connect($0.peripheral) } }
        else { bluetoothStatus = "Turn on iPhone Bluetooth"; trains.forEach { $0.linkLost() } }
    }
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String : Any]) {
        (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.forEach { p in
            if !trains.contains(where: { $0.id == p.identifier }) { found[p.identifier] = p; adopt(p, name: p.name ?? "Train"); p.state == .connected ? p.discoverServices(nil) : central.connect(p) }
        }
    }
    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String : Any], rssi: NSNumber) {
        let name = p.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? "")
        guard name.contains("LC") || name.contains("Lionel") || name.contains("LionChief") || name.contains("425") else { return }
        found[p.identifier] = p; if trains.contains(where: { $0.id == p.identifier }) { return }
        if !nearby.contains(where: { $0.id == p.identifier }) { nearby.append(NearbyTrain(id: p.identifier, name: name, rssi: rssi.intValue)); nearby.sort { $0.rssi > $1.rssi } }
        if savedIDs.contains(p.identifier.uuidString) { connect(to: p.identifier) }
    }
    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) { p.discoverServices(nil) }
    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) { if trains.contains(where: { $0.id == p.identifier }) { central.connect(p) } }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard let t = trains.first(where: { $0.id == p.identifier }) else { return }
        let wasRunning = t.speed > 0, wasInConsist = t.inConsist
        t.linkLost(); central.connect(p)
        // A consist with a missing member would pull apart, so stop the others.
        if autoStop && consistOn && wasInConsist && wasRunning {
            targetSpeed = 0; masterSpeed = 0; members.forEach { $0.stop() }
            notice = "Lost connection to \(t.name). The rest of the consist was stopped."
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    func setupGameController() {
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in self?.bindController() }
        bindController()
    }

    func bindController() {
        guard let gc = GCController.controllers().first, let pad = gc.extendedGamepad else { controllerStatus = "No Xbox Controller"; return }
        controllerStatus = "Controller: \(gc.vendorName ?? "Xbox")"
        pad.buttonA.pressedChangedHandler = { [weak self] _, _, p in if p { self?.toggleSmoke() } }
        pad.buttonB.pressedChangedHandler = { [weak self] _, _, p in if p { self?.emergencyStop() } }
        pad.buttonX.pressedChangedHandler = { [weak self] _, _, p in if p { self?.toggleBell() } }
        pad.buttonY.pressedChangedHandler = { [weak self] _, _, p in if p { self?.crewTalk() } }
        pad.buttonMenu.pressedChangedHandler = { [weak self] _, _, p in if p { self?.toggleLights() } }
        pad.buttonOptions?.pressedChangedHandler = { [weak self] _, _, p in if p { self?.toggleLights() } }
        if #available(iOS 15.0, *), let share = gc.physicalInputProfile.buttons[GCInputButtonShare] { share.pressedChangedHandler = { [weak self] _, _, p in if p { self?.toggleLights() } } }
        pad.rightThumbstickButton?.pressedChangedHandler = { [weak self] _, _, p in if p { self?.fireCoupler() } }
        pad.leftShoulder.pressedChangedHandler = { [weak self] _, _, p in if p { self?.setDirection(2) } }
        pad.rightShoulder.pressedChangedHandler = { [weak self] _, _, p in if p { self?.setDirection(1) } }
        pad.rightTrigger.pressedChangedHandler = { [weak self] _, _, p in self?.whistle(p) }
        pad.dpad.up.pressedChangedHandler = { [weak self] _, _, p in if p, let s = self { s.setSpeed((s.momentum == 0 ? s.controlSpeed : s.targetSpeed) + 1) } }
        pad.dpad.down.pressedChangedHandler = { [weak self] _, _, p in if p, let s = self { s.setSpeed((s.momentum == 0 ? s.controlSpeed : s.targetSpeed) - 1) } }
        pad.dpad.left.pressedChangedHandler = { [weak self] _, _, p in if p { self?.cycleSelection(-1) } }
        pad.dpad.right.pressedChangedHandler = { [weak self] _, _, p in if p { self?.cycleSelection(1) } }
        pad.leftThumbstick.yAxis.valueChangedHandler = { [weak self] _, v in self?.stickY = v }
    }
}
/// Makes the whole drawn area of a button tappable, and shows a press effect so you can see what registered.
struct TileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

struct ControlTile: View {
    let title: String; let icon: String; var hint: String = ""; var active = false; var tint: Color = .blue
    var body: some View {
        VStack(spacing: 6) { Image(systemName: icon).font(.title2); Text(title).font(.subheadline).bold(); if !hint.isEmpty { Text(hint).font(.caption2).opacity(0.75) } }
            .frame(maxWidth: .infinity, minHeight: 72).foregroundColor(active && tint == .yellow ? .black : .white)
            .background(active ? tint : Color.white.opacity(0.12)).clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct SpeedGauge: View {
    let speed: Int; let target: Int; let coasting: Bool; let label: String
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.12), lineWidth: 16)
            Circle().trim(from: 0, to: CGFloat(speed) / 31.0).stroke(Color.mint, style: StrokeStyle(lineWidth: 16, lineCap: .round)).rotationEffect(.degrees(-90))
            VStack(spacing: 4) {
                Text("\(speed)").font(.system(size: 62, weight: .heavy, design: .rounded)).foregroundColor(.white)
                Text(coasting && target != speed ? "TARGET \(target) / 31" : label).font(.caption).bold().foregroundColor(coasting && target != speed ? .mint : .white.opacity(0.6)).lineLimit(1)
            }
        }.frame(width: 210, height: 210)
    }
}

struct ContentView: View {
    @StateObject var tm = TrainManager()
    @State private var whistleDown = false; @State private var showAdd = false
    @State private var showRename = false; @State private var draftName = ""
    @State private var showSetup = true
    @State private var showSavePreset = false; @State private var presetName = ""
    private let speedPresets: [(name: String, value: Int)] = [("Stop", 0), ("Slow", 8), ("Cruise", 16), ("Fast", 26)]

    // MARK: Train strip (pick which train the controls act on)

    var trainStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(tm.trains) { t in chip(t) }
            }
        }
    }

    func chip(_ t: Train) -> some View {
        let selected = !tm.consistOn && tm.selected?.id == t.id
        return Button { tm.selectTrain(t.id) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle().fill(t.connected ? Color.green : Color.orange).frame(width: 8, height: 8)
                    Text(t.name).bold().lineLimit(1)
                }
                Text(t.connected ? "Speed \(t.speed)" : "Connecting…").font(.caption)
                if t.inConsist { Text("IN CONSIST").font(.caption2).bold().foregroundColor(.mint) }
            }
            .padding(10)
            .frame(minWidth: 118, alignment: .leading)
            .foregroundColor(.white)
            .background(selected ? Color.white.opacity(0.22) : Color.white.opacity(0.08))
            .cornerRadius(12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? Color.mint : Color.clear, lineWidth: 2))
        }
    }

    // MARK: Consist setup (which trains run together, speed trim, direction)

    var setupTitle: String {
        let n = tm.members.count
        if n == 0 { return "Consist setup: no trains switched on" }
        return "Consist setup: \(n) train" + (n == 1 ? "" : "s")
    }

    var consistSetup: some View {
        DisclosureGroup(isExpanded: $showSetup) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Switch on the trains that run together. Trim speed-matches them: + runs a train faster than the master speed, − runs it slower. Use \"Runs backward\" for a train that faces the other way. Everything is remembered.")
                    .font(.caption).foregroundColor(.white.opacity(0.6))
                ForEach(tm.trains) { t in consistRow(t) }
                Button { presetName = ""; showSavePreset = true } label: {
                    Label("Save this consist", systemImage: "square.and.arrow.down").font(.footnote).bold().foregroundColor(.mint)
                }
                .disabled(tm.members.isEmpty)
            }
            .padding(.top, 8)
        } label: {
            Text(setupTitle).font(.subheadline).bold().foregroundColor(.white)
        }
        .tint(.mint)
        .padding(12)
        .background(Color.white.opacity(0.08))
        .cornerRadius(14)
        .alert("Save consist", isPresented: $showSavePreset) {
            TextField("e.g. Freight pair", text: $presetName)
            Button("Save") { tm.savePreset(name: presetName) }
            Button("Cancel", role: .cancel) {}
        }
    }

    func trimText(_ v: Int) -> String { v > 0 ? "+\(v)%" : "\(v)%" }

    func consistRow(_ t: Train) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { t.inConsist }, set: { tm.setInConsist(t, $0) })) {
                HStack(spacing: 6) {
                    Circle().fill(t.connected ? Color.green : Color.orange).frame(width: 8, height: 8)
                    Text(t.name).bold().foregroundColor(.white)
                    Spacer()
                    Text(t.connected ? "now \(t.speed)" : "offline").font(.caption).foregroundColor(.white.opacity(0.6))
                }
            }
            .tint(.mint)
            if t.inConsist {
                HStack(spacing: 8) {
                    Text("Trim").font(.caption).foregroundColor(.white.opacity(0.8))
                    Slider(value: Binding(get: { Double(t.trim) }, set: { tm.setTrim(t, Int($0.rounded())) }), in: -30...30, step: 1).tint(.mint)
                    Text(trimText(t.trim)).font(.caption).monospacedDigit().foregroundColor(.white).frame(width: 48, alignment: .trailing)
                }
                HStack {
                    Toggle("Runs backward", isOn: Binding(get: { t.reversed }, set: { tm.setReversed(t, $0) }))
                        .font(.caption).foregroundColor(.white).tint(.mint)
                    Button("Reset trim") { tm.setTrim(t, 0) }.font(.caption).foregroundColor(.mint)
                }
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.06))
        .cornerRadius(12)
    }

    // MARK: Notice, saved consists

    func noticeBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(text).font(.footnote).bold()
            Spacer()
            Button { tm.notice = nil } label: { Image(systemName: "xmark").frame(width: 40, height: 40) }
        }
        .padding(12).foregroundColor(.black).background(Color.orange).cornerRadius(14)
    }

    var presetsRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("SAVED CONSISTS").font(.caption).bold().foregroundColor(.white.opacity(0.5))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(tm.presets) { p in
                        Button { tm.applyPreset(p) } label: {
                            Text(p.name).font(.footnote).bold()
                                .padding(.horizontal, 14).padding(.vertical, 10)
                                .foregroundColor(.white).background(Color.white.opacity(0.12)).clipShape(Capsule())
                        }
                        .contextMenu {
                            Button(role: .destructive) { tm.deletePreset(p) } label: { Label("Delete \(p.name)", systemImage: "trash") }
                        }
                    }
                }
            }
            Text("Tap to load a saved consist. Press and hold to delete it.").font(.caption2).foregroundColor(.white.opacity(0.4))
        }
    }

    // MARK: Main sections

    var headerBar: some View {
        HStack {
            Button {
                if let t = tm.selected { draftName = t.name; showRename = true }
            } label: {
                VStack(alignment: .leading) {
                    HStack(spacing: 6) {
                        Text(tm.selected?.name ?? "LionChief Cab").font(.headline).foregroundColor(.white)
                        if tm.selected != nil { Image(systemName: "pencil").font(.caption).foregroundColor(.mint) }
                    }
                    Text("\(tm.bluetoothStatus) • \(tm.controllerStatus)").font(.caption).foregroundColor(.white.opacity(0.65))
                }
            }
            Spacer()
            Button { showAdd = true } label: { Image(systemName: "plus.circle.fill").font(.title2).foregroundColor(.mint).frame(width: 48, height: 48) }
        }
    }

    var modePicker: some View {
        Picker("Mode", selection: Binding(get: { tm.consistOn }, set: { tm.setConsistMode($0) })) {
            Text("Single").tag(false); Text("Consist (\(tm.members.count))").tag(true)
        }.pickerStyle(.segmented)
    }

    var speedBlock: some View {
        VStack(spacing: 14) {
            SpeedGauge(speed: tm.controlSpeed, target: tm.targetSpeed, coasting: tm.momentum > 0, label: tm.consistOn ? "CONSIST · \(tm.members.count) TRAINS" : "SPEED / 31")
            Slider(value: Binding(get: { Double(tm.momentum == 0 ? tm.controlSpeed : tm.targetSpeed) }, set: { tm.setSpeed(Int($0.rounded())) }), in: 0...Double(tm.speedLimit), step: 1).tint(.mint)
            HStack(spacing: 8) {
                ForEach(0..<speedPresets.count, id: \.self) { i in
                    Button { tm.setSpeed(speedPresets[i].value) } label: {
                        Text(speedPresets[i].name).font(.footnote).bold()
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .foregroundColor(.white).background(Color.white.opacity(0.10)).clipShape(Capsule())
                    }
                }
            }
            HStack(spacing: 12) {
                Button { tm.setDirection(2) } label: { ControlTile(title: "Reverse", icon: "arrow.backward.circle.fill", hint: "LB", active: tm.controlDirection == 2, tint: .orange) }
                Button { tm.setDirection(1) } label: { ControlTile(title: "Forward", icon: "arrow.forward.circle.fill", hint: "RB", active: tm.controlDirection == 1, tint: .green) }
            }
            Button { tm.emergencyStop() } label: {
                HStack { Image(systemName: "exclamationmark.octagon.fill"); Text("EMERGENCY STOP (B)").bold() }.frame(maxWidth: .infinity, minHeight: 54).foregroundColor(.white).background(Color.red).cornerRadius(16)
            }
        }
    }

    var buttonGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
            ControlTile(title: "Whistle", icon: "speaker.wave.3.fill", hint: "RT (hold)", active: whistleDown, tint: .cyan)
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .gesture(DragGesture(minimumDistance: 0).onChanged { _ in if !whistleDown { whistleDown = true; tm.whistle(true) } }.onEnded { _ in whistleDown = false; tm.whistle(false) })
            Button { tm.toggleBell() } label: { ControlTile(title: (tm.targets.first?.bell ?? false) ? "Bell ON" : "Bell", icon: "bell.fill", hint: "X", active: tm.targets.first?.bell ?? false, tint: .yellow) }
            Button { tm.toggleSmoke() } label: { ControlTile(title: (tm.targets.first?.smoke ?? false) ? "Smoke ON" : "Smoke", icon: "smoke.fill", hint: "A", active: tm.targets.first?.smoke ?? false, tint: .gray) }
            Button { tm.toggleLights() } label: { ControlTile(title: (tm.targets.first?.lights ?? true) ? "Lights ON" : "Lights", icon: "lightbulb.fill", hint: "Share/Menu", active: tm.targets.first?.lights ?? true, tint: .yellow) }
            Button { tm.crewTalk() } label: { ControlTile(title: "CrewTalk", icon: "person.wave.2.fill", hint: "Y") }
            Button { tm.fireCoupler() } label: { ControlTile(title: "Coupler", icon: "link", hint: "R3") }
        }
    }

    var limitTitle: String {
        if tm.consistOn { return "Consist speed limit: \(tm.consistLimit) / 31" }
        let who = tm.selected?.name ?? "train"
        return "Speed limit, \(who): \(tm.speedLimit) / 31"
    }

    var settingsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Coasting", systemImage: "wind").font(.subheadline).bold().foregroundColor(.white); Spacer()
                Picker("Coasting", selection: $tm.momentum) { Text("Off").tag(0); Text("Low").tag(1); Text("Med").tag(2); Text("High").tag(3) }.pickerStyle(.segmented).frame(width: 210)
            }
            HStack(spacing: 10) {
                Image(systemName: "speaker.wave.2.fill").foregroundColor(.mint)
                Text("Vol \(tm.controlVolume)/7").font(.subheadline).bold().foregroundColor(.white).frame(width: 65, alignment: .leading)
                Slider(value: Binding(get: { Double(tm.controlVolume) }, set: { tm.setVolume(Int($0.rounded())) }), in: 1...7, step: 1).tint(.mint)
            }
            if tm.selected != nil {
                VStack(alignment: .leading, spacing: 2) {
                    Text(limitTitle).font(.subheadline).bold().foregroundColor(.white)
                    Slider(value: Binding(get: { Double(tm.speedLimit) }, set: { v in
                        if tm.consistOn { tm.setConsistLimit(Int(v.rounded())) } else if let t = tm.selected { tm.setMaxSpeed(t, Int(v.rounded())) }
                    }), in: 1...31, step: 1).tint(.mint)
                    Text(tm.consistOn ? "Caps the whole consist. To limit one train, select it in Single mode." : "This train never goes faster than this, from the screen or the controller.")
                        .font(.caption2).foregroundColor(.white.opacity(0.5))
                }
            }
            if tm.trains.count > 1 {
                Toggle("Stop the consist if a train loses signal", isOn: $tm.autoStop)
                    .font(.caption).foregroundColor(.white).tint(.mint)
            }
        }
        .padding(12).background(Color.white.opacity(0.08)).cornerRadius(14)
    }

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 14) {
                    headerBar
                    if let n = tm.notice { noticeBanner(n) }
                    if tm.trains.count > 1 { trainStrip }
                    if tm.trains.count > 1 { modePicker }
                    if tm.trains.count > 1 && !tm.presets.isEmpty { presetsRow }
                    if tm.consistOn { consistSetup }
                    if geo.size.width > 650 {
                        // Wide screen (iPad or phone on its side): two columns.
                        HStack(alignment: .top, spacing: 16) {
                            VStack(spacing: 14) { speedBlock }.frame(maxWidth: .infinity)
                            VStack(spacing: 14) { buttonGrid; settingsCard }.frame(maxWidth: .infinity)
                        }
                    } else {
                        speedBlock
                        buttonGrid
                        settingsCard
                    }
                }
                .padding()
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
                .buttonStyle(TileButtonStyle())
            }
        }
        .background(LinearGradient(colors: [Color(red: 0.05, green: 0.08, blue: 0.16), Color(red: 0.10, green: 0.16, blue: 0.30)], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
        .alert("Rename Locomotive", isPresented: $showRename) {
            TextField("e.g. Reading & Northern #425", text: $draftName)
            Button("Save") { tm.selected?.setCustomName(draftName); tm.objectWillChange.send() }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $showAdd) {
            VStack(alignment: .leading, spacing: 14) {
                HStack { Text("Add a train").font(.headline).foregroundColor(.white); Spacer(); Button("Done") { showAdd = false }.foregroundColor(.mint) }
                ForEach(tm.nearby) { t in Button { tm.connect(to: t.id); showAdd = false } label: { HStack { Image(systemName: "tram.fill"); Text(t.name).bold(); Spacer() }.padding(14).foregroundColor(.white).background(Color.white.opacity(0.12)).cornerRadius(12) } }
                Spacer()
            }.padding(20).background(Color(red: 0.08, green: 0.13, blue: 0.25).ignoresSafeArea()).onAppear { tm.refreshNearby() }
        }
        // Keep the screen awake while a train is connected, so the phone doesn't lock mid-run.
        .onAppear { UIApplication.shared.isIdleTimerDisabled = tm.anyConnected }
        .onChange(of: tm.anyConnected) { on in UIApplication.shared.isIdleTimerDisabled = on }
    }
}

@main struct LionChiefXboxApp: App { var body: some Scene { WindowGroup { ContentView() } } }
