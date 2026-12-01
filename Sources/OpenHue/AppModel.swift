import Foundation
import Combine
import AppKit

/// The one app-wide model: owns persistence, the BLE central, the scheduler and the fade runner,
/// and exposes everything the views need. Everything runs on the main actor.
@MainActor
final class AppModel: ObservableObject, SchedulerContext {
    enum SidebarItem: Hashable {
        case allLights
        case light(UUID)
        case scenes
        case sleepTimer
        case schedules
        case diagnostics
    }

    let store: Store
    let central: HueCentral
    let fadeRunner: FadeRunner
    let appEffects = AppEffectRunner()
    let scheduler: Scheduler
    let sleepTimers: SleepTimerRunner

    /// Presets (`Presets.all`) first, then user scenes. Only user scenes are persisted.
    @Published var scenes: [HueScene] { didSet { scheduleSave(.scenes) } }
    @Published var schedules: [Schedule] { didSet { scheduleSave(.schedules) } }
    @Published private(set) var settings: AppSettings { didSet { scheduleSave(.settings) } }
    @Published var selection: SidebarItem? = .allLights
    @Published var isDiscoveryPresented = false
    @Published private(set) var loginItemError: String?
    @Published private(set) var pmsetError: String?

    private var cancellables = Set<AnyCancellable>()
    /// Per-light `objectWillChange` forwarders, keyed by light id (rebuilt whenever the list changes).
    private var lightCancellables: [UUID: AnyCancellable] = [:]
    private var alarmCancellables: [UUID: AnyCancellable] = [:]
    private var fullTableLights: Set<UUID> = []
    private var pendingSaves: [Store.File: Task<Void, Never>] = [:]
    private var sleepAssertion: PowerManagement.SleepAssertion?
    private var wakeObserver: PowerManagement.WakeObserver?

    // MARK: - Init

    init() {
        let store = Store()
        self.store = store

        let known: [KnownLight] = store.load(.lights, default: [])
        let userScenes: [HueScene] = store.load(.scenes, default: [])
        let loadedSchedules: [Schedule] = store.load(.schedules, default: [])
        let schedules: [Schedule] = loadedSchedules.map {
            var s = $0
            s.targets = []
            return s
        }
        var settings: AppSettings = store.load(.settings, default: AppSettings())
        settings.launchAtLogin = PowerManagement.LoginItem.isEnabled

        self.settings = settings
        self.scenes = Presets.all + userScenes.filter { $0.kind == .user }
        self.schedules = schedules

        let central = HueCentral(known: known)
        self.central = central
        let fadeRunner = FadeRunner()
        self.fadeRunner = fadeRunner
        self.scheduler = Scheduler(fadeRunner: fadeRunner)
        self.sleepTimers = SleepTimerRunner(fadeRunner: fadeRunner)

        AppDelegate.shouldHideWindowAtLaunch = !settings.openWindowAtLaunch
        hueLog("AppModel: loaded \(known.count) light(s), \(userScenes.count) user scene(s), \(schedules.count) schedule(s)")

        scheduler.context = self
        sleepTimers.resolveLights = { [weak self] target in self?.lights(for: target) ?? [] }
        sleepTimers.onChange = { [weak self] in self?.scheduleSave(.sleepTimers) }
        sleepTimers.keepsMacAwake = settings.keepMacAwakeForSleepTimers

        // Persist the light list whenever the central reports a change.
        central.onLightsChanged = { [weak self] in self?.scheduleSave(.lights) }

        // Wire every light (now and whenever the list changes).
        central.$lights
            .sink { [weak self] lights in self?.wire(lights) }
            .store(in: &cancellables)

        // Views that only observe `model` still refresh when nested objects change.
        central.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        scheduler.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        fadeRunner.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        appEffects.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        sleepTimers.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Make sure nothing debounced is lost when the app quits.
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.flushPendingSaves() }
            .store(in: &cancellables)

        applySideEffects(from: nil, to: settings)

        wakeObserver = PowerManagement.WakeObserver(onWake: { [weak self] in
            hueLog("System woke — re-issuing connects in 4 s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                MainActor.assumeIsolated { self?.central.reconnectAfterWake() }
            }
        })

        central.start()
        scheduler.start()
        let savedTimers: [SleepTimer] = store.load(.sleepTimers, default: [])
        sleepTimers.restore(savedTimers)

        // Developer hook: OPENHUE_ALARM_SELFTEST=<seconds> (or 0 for a disarmed store/delete test),
        // optional OPENHUE_ALARM_SELFTEST_LIGHT=<name>.
        if let raw = ProcessInfo.processInfo.environment["OPENHUE_ALARM_SELFTEST"] {
            let seconds = TimeInterval(raw) ?? 0
            let wanted = ProcessInfo.processInfo.environment["OPENHUE_ALARM_SELFTEST_LIGHT"]
            Task { @MainActor [weak self] in
                for _ in 0..<120 {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self else { return }
                    let candidates = self.lights.filter { $0.connection.isReady && $0.alarms.lastRefreshed != nil }
                    if let light = candidates.first(where: { wanted == nil || $0.name == wanted }) {
                        self.testOnBulbStorage(light: light, fireIn: seconds > 5 ? seconds : nil)
                        return
                    }
                }
            }
        }
    }

    private func wire(_ lights: [HueLight]) {
        var forwarders: [UUID: AnyCancellable] = [:]
        var alarmWatchers: [UUID: AnyCancellable] = [:]
        for light in lights {
            light.onUserWrite = { [weak self] light in
                self?.fadeRunner.cancel(light: light)
                self?.appEffects.cancel(light: light)
            }
            light.alarms.onTableFull = { [weak self, weak light] in
                guard let self, let light else { return }
                self.fullTableLights.insert(light.id)
            }
            forwarders[light.id] = light.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
            alarmWatchers[light.id] = light.alarms.$alarms
                .sink { [weak self, weak light] alarms in
                    guard let self, let light else { return }
                    self.rearmRepeatingAlarms(alarms, on: light)
                    Task { @MainActor [weak self, weak light] in
                        guard let self, let light else { return }
                        self.syncRepeatingSchedules(on: light)
                    }
                }
        }
        lightCancellables = forwarders
        alarmCancellables = alarmWatchers
    }

    // MARK: - On-bulb alarms

    func isRepeating(_ uuid: UUID) -> Bool { settings.repeatingBulbAlarms.contains(uuid) }

    func setRepeating(_ uuid: UUID, _ on: Bool, light: HueLight? = nil) {
        updateSettings { if on { $0.repeatingBulbAlarms.insert(uuid) } else { $0.repeatingBulbAlarms.remove(uuid) } }
        if on, let light { rearmRepeatingAlarms(light.alarms.alarms, on: light) }
    }

    func createOnBulbAlarm(_ alarm: HueAlarm, on light: HueLight, repeatsDaily: Bool) {
        if repeatsDaily { setRepeating(alarm.uuid, true) }
        hueLog("On-bulb alarm “\(alarm.name)” → \(light.name), fires \(alarm.fireAt)\(repeatsDaily ? ", re-armed daily" : "")")
        light.alarms.create(alarm)
    }

    func deleteOnBulbAlarm(_ alarm: HueAlarm, on light: HueLight) {
        setRepeating(alarm.uuid, false)
        light.alarms.delete(alarm)
    }

    /// Creates one linked on-bulb alarm (sharing the same UUID) across every ready bulb.
    func createLinkedOnBulbAlarm(name: String, fireAt: Date, turnOn: Bool, brightness: UInt8, warmthKelvin: Double, fadeSeconds: TimeInterval, repeatsDaily: Bool) {
        let sharedUUID = UUID()
        if repeatsDaily { setRepeating(sharedUUID, true) }
        let targets = readyLights.filter { $0.alarms.status != .unsupported }
        let repeatingUUIDs = Set(settings.repeatingBulbSchedules.flatMap(\.slotUUIDs))
        hueLog("Linked on-bulb alarm “\(name)” → \(targets.count) bulb(s), fires \(fireAt)\(repeatsDaily ? ", re-armed daily" : "")")
        for light in targets {
            if light.alarms.alarms.count >= Self.maxSlotsPerBulb,
               let farthestRepeating = light.alarms.alarms
                .filter({ repeatingUUIDs.contains($0.uuid) })
                .max(by: { $0.fireAt < $1.fireAt }) {
                light.alarms.delete(farthestRepeating)
                fullTableLights.remove(light.id)
            }
            let action: HueAlarm.Action
            if turnOn {
                let mireds = HueWire.clampMireds(ColorMath.mireds(fromKelvin: warmthKelvin), max: light.maxMireds)
                action = HueAlarm.lightStateAction(on: true, brightness: brightness, color: .ct(mireds: mireds),
                                                   transition: fadeSeconds > 0 ? fadeSeconds : nil)
            } else {
                action = HueAlarm.lightStateAction(on: false, transition: fadeSeconds > 0 ? fadeSeconds : nil)
            }
            let alarm = HueAlarm(id: HueAlarm.Request.createID, flagA: 0, isEnabled: true, kind: 0,
                                 fireAt: fireAt, action: action, uuid: sharedUUID, marker: 1,
                                 trailer: .none, name: name, trailing: 1)
            light.alarms.create(alarm)
        }
    }

    func setLinkedOnBulbAlarmEnabled(_ uuid: UUID, enabled: Bool) {
        let source = lights.compactMap { $0.alarms.alarms.first(where: { $0.uuid == uuid }) }.first
        for light in readyLights where light.alarms.status != .unsupported {
            let matching = light.alarms.alarms.filter { $0.uuid == uuid }
            if matching.isEmpty {
                if let source {
                    var copy = adaptedAlarm(source, for: light)
                    copy.isEnabled = enabled
                    copy.trailing = enabled ? 1 : 0
                    light.alarms.create(copy)
                }
            } else {
                for alarm in matching {
                    light.alarms.setEnabled(alarm, enabled)
                }
            }
        }
    }

    func setLinkedOnBulbAlarmRepeating(_ uuid: UUID, repeating: Bool) {
        updateSettings {
            if repeating { $0.repeatingBulbAlarms.insert(uuid) }
            else { $0.repeatingBulbAlarms.remove(uuid) }
        }
        if repeating {
            for light in readyLights {
                rearmRepeatingAlarms(light.alarms.alarms, on: light)
            }
        }
    }

    func syncLinkedOnBulbAlarm(_ uuid: UUID) {
        guard let source = lights.compactMap({ $0.alarms.alarms.first(where: { $0.uuid == uuid }) }).first else { return }
        for light in readyLights where light.alarms.status != .unsupported {
            guard !light.alarms.alarms.contains(where: { $0.uuid == uuid }) else { continue }
            let copy = adaptedAlarm(source, for: light)
            hueLog("Syncing on-bulb alarm “\(source.name)” → \(light.name)")
            light.alarms.create(copy)
        }
    }

    private func adaptedAlarm(_ source: HueAlarm, for light: HueLight, now: Date = Date()) -> HueAlarm {
        var copy = source
        copy.id = HueAlarm.Request.createID
        copy.trailing = copy.isEnabled ? 1 : 0
        // Hue bulbs reject creating an alarm whose fireAt is in the past (status 2).
        var next = copy.fireAt
        let minFuture = now.addingTimeInterval(60)
        while next <= minFuture {
            next = next.addingTimeInterval(24 * 3600)
        }
        copy.fireAt = next
        if case .lightState(let tlv) = copy.action {
            let state = LightState.decode(combined: tlv, into: LightState(on: true, brightness: 254, color: .ct(mireds: 367)))
            let adapted = adapt(state, for: light)
            if adapted.color != state.color {
                let parsed = HueTLV.parse(tlv)
                let effect = parsed[0x06]?.first.flatMap(HueEffect.init(rawValue:))
                let speed = parsed[0x08]?.first
                copy.action = HueAlarm.lightStateAction(
                    on: adapted.on,
                    brightness: adapted.on ? adapted.brightness : nil,
                    color: adapted.on ? adapted.color : nil,
                    transition: source.transitionSeconds,
                    effect: effect,
                    speed: speed
                )
            }
        }
        return copy
    }

    func deleteLinkedOnBulbAlarm(_ uuid: UUID) {
        setRepeating(uuid, false)
        for light in readyLights {
            for alarm in light.alarms.alarms where alarm.uuid == uuid {
                light.alarms.delete(alarm)
            }
        }
    }

    func refreshAllOnBulbAlarms() {
        fullTableLights.removeAll()
        for light in readyLights where light.alarms.status != .unsupported {
            light.alarms.refresh()
        }
    }

    // MARK: - Multi-day repeating on-bulb schedules

    private static let maxSlotsPerBulb = 9

    /// Creates either a multi-day repeating on-bulb schedule (pre-loaded across ready bulbs) or a
    /// single one-shot linked on-bulb alarm.
    func createLinkedOnBulbSchedule(
        name: String,
        hour: Int,
        minute: Int,
        turnOn: Bool,
        brightness: UInt8,
        warmthKelvin: Double,
        fadeSeconds: TimeInterval,
        repeatsForever: Bool
    ) {
        let schedule = RepeatingBulbSchedule(
            name: name,
            hour: hour,
            minute: minute,
            turnOn: turnOn,
            brightness: brightness,
            warmthKelvin: warmthKelvin,
            fadeSeconds: fadeSeconds,
            isEnabled: true,
            slotUUIDs: []
        )
        if repeatsForever {
            updateSettings { $0.repeatingBulbSchedules.append(schedule) }
            let targets = readyLights.filter { $0.alarms.status != .unsupported }
            hueLog("Repeating on-bulb schedule “\(name)” (\(hour):\(String(format: "%02d", minute))) → pre-loading onto \(targets.count) bulb(s)")
            for light in targets {
                fullTableLights.remove(light.id)
                syncRepeatingSchedules(on: light)
            }
        } else {
            guard let fireAt = schedule.upcomingOccurrences(count: 1).first else { return }
            createLinkedOnBulbAlarm(
                name: name,
                fireAt: fireAt,
                turnOn: turnOn,
                brightness: brightness,
                warmthKelvin: warmthKelvin,
                fadeSeconds: fadeSeconds,
                repeatsDaily: false
            )
        }
    }

    func setRepeatingBulbScheduleEnabled(_ scheduleID: UUID, enabled: Bool) {
        guard let existing = settings.repeatingBulbSchedules.first(where: { $0.id == scheduleID }) else { return }
        updateSettings { settings in
            guard let index = settings.repeatingBulbSchedules.firstIndex(where: { $0.id == scheduleID }) else { return }
            settings.repeatingBulbSchedules[index].isEnabled = enabled
        }
        let targets = readyLights.filter { $0.alarms.status != .unsupported }
        if enabled {
            for light in targets {
                fullTableLights.remove(light.id)
                syncRepeatingSchedules(on: light)
            }
        } else {
            let uuids = existing.slotUUIDs
            for light in targets {
                for alarm in light.alarms.alarms where uuids.contains(alarm.uuid) {
                    light.alarms.delete(alarm)
                }
                fullTableLights.remove(light.id)
            }
        }
    }

    func deleteRepeatingBulbSchedule(_ scheduleID: UUID) {
        guard let schedule = settings.repeatingBulbSchedules.first(where: { $0.id == scheduleID }) else { return }
        let uuids = schedule.slotUUIDs
        updateSettings {
            $0.repeatingBulbSchedules.removeAll { $0.id == scheduleID }
            $0.repeatingBulbAlarms.subtract(uuids)
            $0.deletedRepeatingSlotUUIDs.formUnion(uuids)
        }
        for light in readyLights where light.alarms.status != .unsupported {
            for alarm in light.alarms.alarms where uuids.contains(alarm.uuid) {
                light.alarms.delete(alarm)
            }
            fullTableLights.remove(light.id)
        }
    }

    /// Reconciles `light`'s on-bulb alarm slots against `settings.repeatingBulbSchedules`: deletes
    /// disabled, fired, stale, or duplicate slots, then pre-loads upcoming occurrences round-robin
    /// across enabled schedules up to `maxSlotsPerBulb`.
    func syncRepeatingSchedules(on light: HueLight) {
        guard light.connection.isReady, light.alarms.status != .unsupported else { return }
        guard !light.alarms.isBusy, light.alarms.lastRefreshed != nil else { return }

        let currentAlarms = light.alarms.alarms
        let pendingDeletes = settings.deletedRepeatingSlotUUIDs
        let allScheduleUUIDs = Set(settings.repeatingBulbSchedules.flatMap(\.slotUUIDs))

        if !pendingDeletes.isEmpty {
            var cleanedAny = false
            for alarm in currentAlarms where pendingDeletes.contains(alarm.uuid) && !allScheduleUUIDs.contains(alarm.uuid) {
                light.alarms.delete(alarm)
                cleanedAny = true
            }
            if cleanedAny {
                fullTableLights.remove(light.id)
                return
            }
            // If every ready bulb has been refreshed and none still hold these deleted UUIDs, prune them.
            let readyRefreshed = readyLights.filter { $0.alarms.lastRefreshed != nil }
            if !readyRefreshed.isEmpty, readyRefreshed.count == lights.count {
                let stillOnAnyBulb = Set(readyRefreshed.flatMap { $0.alarms.alarms.map(\.uuid) })
                let pruned = pendingDeletes.intersection(stillOnAnyBulb)
                if pruned != pendingDeletes {
                    updateSettings { $0.deletedRepeatingSlotUUIDs = pruned }
                }
            }
        }

        guard !settings.repeatingBulbSchedules.isEmpty else { return }

        let now = Date()
        let enabledSchedules = settings.repeatingBulbSchedules.filter(\.isEnabled)

        let nonRepeatingCount = currentAlarms.filter { !allScheduleUUIDs.contains($0.uuid) }.count
        let slotBudget = max(0, Self.maxSlotsPerBulb - nonRepeatingCount)

        var desiredPlan: [(scheduleID: UUID, fireAt: Date)] = []
        if !enabledSchedules.isEmpty, slotBudget > 0 {
            let perScheduleDates = enabledSchedules.map { $0.upcomingOccurrences(count: slotBudget, from: now) }
            for dayIndex in 0..<slotBudget {
                for (scheduleIndex, schedule) in enabledSchedules.enumerated() {
                    guard desiredPlan.count < slotBudget else { break }
                    let dates = perScheduleDates[scheduleIndex]
                    if dayIndex < dates.count {
                        desiredPlan.append((schedule.id, dates[dayIndex]))
                    }
                }
                if desiredPlan.count >= slotBudget { break }
            }
        }

        var keptAlarmIDs = Set<UInt16>()
        var missingPlan: [(scheduleID: UUID, fireAt: Date)] = []

        for entry in desiredPlan {
            guard let schedule = enabledSchedules.first(where: { $0.id == entry.scheduleID }) else { continue }
            if let existing = currentAlarms.first(where: {
                $0.isEnabled
                    && !keptAlarmIDs.contains($0.id)
                    && schedule.slotUUIDs.contains($0.uuid)
                    && abs($0.fireAt.timeIntervalSince(entry.fireAt)) < 90
            }) {
                keptAlarmIDs.insert(existing.id)
            } else {
                missingPlan.append(entry)
            }
        }

        var deletedCount = 0
        for alarm in currentAlarms where allScheduleUUIDs.contains(alarm.uuid) && !keptAlarmIDs.contains(alarm.id) {
            light.alarms.delete(alarm)
            deletedCount += 1
        }
        if deletedCount > 0 {
            fullTableLights.remove(light.id)
        }

        guard !fullTableLights.contains(light.id) else { return }

        var usedSlots = currentAlarms.count - deletedCount
        var newUUIDsBySchedule: [UUID: [UUID]] = [:]

        for entry in missingPlan {
            guard usedSlots < Self.maxSlotsPerBulb else { break }
            guard let schedule = enabledSchedules.first(where: { $0.id == entry.scheduleID }) else { continue }
            let alarm = makeAlarm(for: schedule, fireAt: entry.fireAt, light: light)
            newUUIDsBySchedule[schedule.id, default: []].append(alarm.uuid)
            light.alarms.create(alarm, silentOnFull: true)
            usedSlots += 1
        }

        if !newUUIDsBySchedule.isEmpty {
            updateSettings { settings in
                for index in settings.repeatingBulbSchedules.indices {
                    let id = settings.repeatingBulbSchedules[index].id
                    if let added = newUUIDsBySchedule[id] {
                        settings.repeatingBulbSchedules[index].slotUUIDs.formUnion(added)
                    }
                }
            }
        }
    }

    private func makeAlarm(for schedule: RepeatingBulbSchedule, fireAt: Date, light: HueLight) -> HueAlarm {
        let action: HueAlarm.Action
        if schedule.turnOn {
            let mireds = HueWire.clampMireds(ColorMath.mireds(fromKelvin: schedule.warmthKelvin), max: light.maxMireds)
            action = HueAlarm.lightStateAction(
                on: true,
                brightness: schedule.brightness,
                color: .ct(mireds: mireds),
                transition: schedule.fadeSeconds > 0 ? schedule.fadeSeconds : nil
            )
        } else {
            action = HueAlarm.lightStateAction(on: false, transition: schedule.fadeSeconds > 0 ? schedule.fadeSeconds : nil)
        }
        return HueAlarm.make(name: schedule.name, fireAt: fireAt, action: action, enabled: true)
    }

    /// Latest line of the storage self-test per light (Diagnostics).
    @Published private(set) var onBulbTestReport: [UUID: String] = [:]

    /// Creates a test schedule on `light`, reads it back and deletes it. With `fireIn` it is armed
    /// for that many seconds ahead with the light's *current* state as its action (nothing visible
    /// happens) and the test waits to see the bulb fire and disarm it on its own clock.
    func testOnBulbStorage(light: HueLight, fireIn: TimeInterval?) {
        let state = light.state
        let action = HueAlarm.lightStateAction(on: state.on, brightness: state.brightness, color: state.color)
        let fireAt = Date().addingTimeInterval(fireIn ?? 3600)
        let alarm = HueAlarm.make(name: "OpenHue test", fireAt: fireAt, action: action, enabled: fireIn != nil)
        report(light, "Creating test schedule \(alarm.uuid.uuidString.lowercased()) (\(fireIn == nil ? "disarmed" : "fires \(fireAt)"))…")
        light.alarms.create(alarm)

        Task { @MainActor [weak self, weak light] in
            guard let self, let light else { return }
            var stored: HueAlarm?
            for _ in 0..<25 {
                try? await Task.sleep(for: .seconds(1))
                if let found = light.alarms.alarms.first(where: { $0.uuid == alarm.uuid }) { stored = found; break }
                if let outcome = light.alarms.lastOutcome, outcome.isError, outcome.at > fireAt.addingTimeInterval(-(fireIn ?? 3600)) { break }
            }
            guard let stored else {
                self.report(light, "❌ The bulb did not store the test schedule: \(light.alarms.lastOutcome?.message ?? "no answer")")
                return
            }
            let same = stored.encodeBody() == alarm.encodeBody()
            self.report(light, "✅ Stored as slot \(stored.id): \(OnBulbText.action(stored)) · \(OnBulbText.fires(stored)) — read-back \(same ? "identical" : "differs: \(stored.encodeBody().hexString)")")
            guard let fireIn else {
                light.alarms.delete(stored)
                self.report(light, "✅ Deleted it again — this bulb stores schedules.")
                return
            }
            let wait = max(5, fireIn + 25)
            self.report(light, "Waiting \(Int(wait)) s for the bulb to fire it on its own clock…")
            try? await Task.sleep(for: .seconds(wait))
            light.alarms.refresh()
            for _ in 0..<20 {
                try? await Task.sleep(for: .seconds(1))
                if !light.alarms.isBusy { break }
            }
            if let after = light.alarms.alarms.first(where: { $0.uuid == alarm.uuid }) {
                if after.isEnabled {
                    self.report(light, "❌ Still armed \(Int(Date().timeIntervalSince(fireAt))) s after its time — the bulb did not fire it (clock offset \(light.clockOffset.map { String(format: "%+.0f", $0) } ?? "?") s)")
                } else {
                    self.report(light, "✅ The bulb fired it and disarmed it itself — on-bulb schedules work.")
                }
                light.alarms.delete(after)
            } else {
                self.report(light, "⚠️ The test schedule vanished after its time (the bulb may delete fired one-shots).")
            }
        }
    }

    private func report(_ light: HueLight, _ text: String) {
        hueLog("[\(light.name)] bulb storage test: \(text)")
        onBulbTestReport[light.id] = text
    }

    /// The bulb disarms an alarm after it fires; alarms marked "daily" are armed again for the next
    /// occurrence whenever the list comes back with them disarmed and in the past.
    private func rearmRepeatingAlarms(_ alarms: [HueAlarm], on light: HueLight) {
        let now = Date()
        for alarm in alarms
        where settings.repeatingBulbAlarms.contains(alarm.uuid) && !alarm.isEnabled && !alarm.isTimer && alarm.fireAt < now {
            hueLog("On-bulb alarm “\(alarm.name)” on \(light.name) fired — re-arming for the next day")
            light.alarms.setEnabled(alarm, true)
        }
    }

    // MARK: - Lights

    var lights: [HueLight] { central.lights }
    var readyLights: [HueLight] { lights.filter { $0.connection.isReady } }

    /// Ready lights, falling back to every remembered light (their last known state) when none is connected.
    private var controlLights: [HueLight] {
        let ready = readyLights
        return ready.isEmpty ? lights : ready
    }

    var anyLightOn: Bool { controlLights.contains { $0.state.on } }

    /// Average brightness over ready lights (fallback: last known states), 1...254.
    var allLightsBrightness: UInt8 {
        let group = controlLights
        guard !group.isEmpty else { return 254 }
        let total = group.reduce(0) { $0 + Int($1.state.brightness) }
        let average = Double(total) / Double(group.count)
        return HueWire.clampBrightness(UInt8(clamping: Int(average.rounded())))
    }

    func setAll(power: Bool) {
        controlLights.forEach { $0.set(power: power) }
    }

    func setAll(brightness: UInt8) {
        let value = HueWire.clampBrightness(brightness)
        controlLights.forEach { $0.set(brightness: value) }
    }

    func setAll(mireds: UInt16) {
        controlLights.forEach { $0.set(mireds: HueWire.clampMireds(mireds, max: $0.maxMireds)) }
    }

    func setAll(xy: XY) {
        for light in controlLights {
            if light.supportsColor {
                light.set(xy: xy)
            } else {
                light.set(mireds: HueWire.clampMireds(ColorMath.approxMireds(fromXY: xy), max: light.maxMireds))
            }
        }
    }

    func setAll(effect: HueEffect, speed: UInt8) {
        controlLights.forEach { $0.set(effect: effect, speed: max(1, speed)) }
    }

    func addLight(_ bulb: DiscoveredBulb) {
        let light = central.add(bulb)
        hueLog("Added light \(light.name) (\(light.id))")
        selection = .light(light.id)
    }

    func replaceLight(_ old: HueLight, with bulb: DiscoveredBulb) {
        let oldID = old.id
        fadeRunner.cancel(light: old)
        appEffects.cancel(light: old)
        let new = central.add(bulb, replacing: old)
        guard new.id != oldID else { return }
        hueLog("Replaced light \(old.name): \(oldID) → \(new.id)")
        migrateReferences(from: oldID, to: new.id)
        sleepTimers.migrate(lightID: oldID, to: new.id)
        if selection == .light(oldID) { selection = .light(new.id) }
    }

    func forgetLight(_ light: HueLight) {
        hueLog("Forgot light \(light.name) (\(light.id))")
        fadeRunner.cancel(light: light)
        appEffects.cancel(light: light)
        sleepTimers.cancel(.light(light.id))
        central.forget(light)
        // Drop dead entries from user scenes; schedules always stay linked to all bulbs.
        for index in scenes.indices where scenes[index].kind == .user {
            scenes[index].states.removeValue(forKey: light.id)
        }
        if selection == .light(light.id) { selection = .allLights }
    }

    func light(id: UUID) -> HueLight? { central.light(id: id) }

    /// Moves every scene entry and schedule target from `oldID` to `newID`.
    private func migrateReferences(from oldID: UUID, to newID: UUID) {
        var updatedScenes = scenes
        var scenesChanged = false
        for index in updatedScenes.indices where updatedScenes[index].kind == .user {
            if let state = updatedScenes[index].states.removeValue(forKey: oldID) {
                updatedScenes[index].states[newID] = state
                scenesChanged = true
            }
        }
        if scenesChanged { scenes = updatedScenes }

        var updatedSchedules = schedules
        var schedulesChanged = false
        for index in updatedSchedules.indices {
            if updatedSchedules[index].targets.remove(oldID) != nil {
                updatedSchedules[index].targets.insert(newID)
                schedulesChanged = true
            }
        }
        if schedulesChanged {
            schedules = updatedSchedules
            scheduler.schedulesDidChange()
        }
    }

    // MARK: - Scenes

    var presetScenes: [HueScene] { scenes.filter(\.isPreset) }
    var userScenes: [HueScene] { scenes.filter { !$0.isPreset } }

    func scene(id: UUID) -> HueScene? { scenes.first { $0.id == id } }

    /// Applies a scene to `lights` (nil = every remembered light). Color states are converted to a
    /// color temperature for white-only bulbs.
    func apply(scene: HueScene, to lights: [HueLight]? = nil) {
        let targets = lights ?? self.lights
        hueLog("Applying scene “\(scene.name)” to \(targets.count) light(s)")
        for (index, light) in targets.enumerated() {
            guard let state = scene.state(for: light.id, index: index) else { continue }
            light.apply(adapt(state, for: light))
        }
    }

    @discardableResult
    func saveCurrentAsScene(named name: String) -> HueScene {
        var states: [UUID: LightState] = [:]
        for light in lights { states[light.id] = light.state }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let scene = HueScene(name: trimmed.isEmpty ? "New Scene" : trimmed, kind: .user, symbol: "star", states: states)
        scenes.append(scene)
        hueLog("Saved scene “\(scene.name)” with \(states.count) light(s)")
        return scene
    }

    func renameScene(id: UUID, to name: String) {
        guard let index = scenes.firstIndex(where: { $0.id == id && $0.kind == .user }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        scenes[index].name = trimmed
    }

    func deleteScene(id: UUID) {
        scenes.removeAll { $0.id == id && $0.kind == .user }
    }

    // MARK: - Schedules

    // Schedules are "armed" at save time (lastFired = now) so a trigger time that already passed
    // today doesn't count as a missed occurrence inside the grace window and fire immediately.
    func addSchedule(_ schedule: Schedule) {
        var armed = schedule
        armed.targets = []
        armed.lastFired = Date()
        schedules.append(armed)
        scheduler.schedulesDidChange()
    }

    func updateSchedule(_ schedule: Schedule) {
        var updated = schedule
        updated.targets = []
        if let index = schedules.firstIndex(where: { $0.id == schedule.id }) {
            if schedules[index].trigger != updated.trigger || schedules[index].action != updated.action {
                updated.lastFired = Date()
            }
            schedules[index] = updated
        } else {
            updated.lastFired = Date()
            schedules.append(updated)
        }
        scheduler.schedulesDidChange()
    }

    func deleteSchedule(id: UUID) {
        schedules.removeAll { $0.id == id }
        scheduler.schedulesDidChange()
    }

    func setSchedule(id: UUID, enabled: Bool) {
        guard let index = schedules.firstIndex(where: { $0.id == id }) else { return }
        schedules[index].isEnabled = enabled
        if enabled { schedules[index].lastFired = Date() }
        scheduler.schedulesDidChange()
    }

    // MARK: - App effects (Mac-driven)

    func toggleAppEffect(_ kind: AppEffectRunner.Kind, on targets: [HueLight]) {
        let ids = Set(targets.map(\.id))
        if let running = appEffects.running, running.kind == kind, Set(running.lightIDs) == ids {
            appEffects.stop(restore: true)
        } else {
            appEffects.start(kind, on: targets)
        }
    }

    func runNow(_ schedule: Schedule) {
        scheduler.runNow(schedule)
    }

    // MARK: - Sleep timers

    func lights(for target: SleepTimer.Target) -> [HueLight] {
        switch target {
        case .allLights: return lights
        case .light(let id): return light(id: id).map { [$0] } ?? []
        }
    }

    /// Starts (or replaces) a countdown for `target`: `.switchOff` keeps the lights as they are and
    /// switches them off at the end (after the configured `sleepTimerFadeSeconds` fade-out);
    /// `.dimToSleep` ramps the brightness down over the whole countdown, then off.
    func startSleepTimer(_ target: SleepTimer.Target, minutes: Int, mode: SleepTimer.Mode = .switchOff) {
        let duration = TimeInterval(max(1, minutes)) * 60
        sleepTimers.start(target, duration: duration, fadeSeconds: settings.sleepTimerFadeSeconds, mode: mode)
    }

    // MARK: - Settings

    /// Mutates a copy of the settings, applies the side effects of whatever changed, then persists.
    func updateSettings(_ mutate: (inout AppSettings) -> Void) {
        var updated = settings
        mutate(&updated)
        guard updated != settings else { return }
        let previous = settings
        settings = updated
        applySideEffects(from: previous, to: updated)
    }

    private func applySideEffects(from old: AppSettings?, to new: AppSettings) {
        central.keepAlive = new.keepLightsConnected
        sleepTimers.keepsMacAwake = new.keepMacAwakeForSleepTimers

        if new.keepMacAwakeWhileRunning {
            if sleepAssertion == nil {
                sleepAssertion = PowerManagement.SleepAssertion(reason: "OpenHue is keeping your lights connected")
            }
        } else if let assertion = sleepAssertion {
            assertion.release()
            sleepAssertion = nil
        }

        guard let old else { return }

        if old.launchAtLogin != new.launchAtLogin {
            do {
                try PowerManagement.LoginItem.setEnabled(new.launchAtLogin)
                loginItemError = nil
            } catch {
                loginItemError = error.localizedDescription
                hueLog("Login item change failed: \(error.localizedDescription)", level: .error)
                settings.launchAtLogin = PowerManagement.LoginItem.isEnabled   // keep the toggle honest
            }
        }

        // pmset runs `osascript … with administrator privileges`, which blocks until the admin
        // password dialog is dismissed — keep it off the main actor.
        if new.wakeMac.enabled {
            if old.wakeMac != new.wakeMac {
                let days = new.wakeMac.days, time = new.wakeMac.time
                runPmset("pmset wake schedule") { try PowerManagement.PmsetWake.apply(days: days, time: time) }
            }
        } else if old.wakeMac.enabled {
            runPmset("pmset wake cancel") { try PowerManagement.PmsetWake.cancel() }
        }
    }

    private func runPmset(_ label: String, _ work: @escaping @Sendable () throws -> Void) {
        Task.detached(priority: .userInitiated) {
            let result: String?
            do {
                try work()
                result = nil
            } catch {
                result = error.localizedDescription
            }
            await MainActor.run { [weak self] in
                self?.pmsetError = result
                if let result { hueLog("\(label) failed: \(result)", level: .error) }
                else { hueLog("\(label) applied", level: .info) }
            }
        }
    }

    func openDataFolder() {
        NSWorkspace.shared.open(Store.directory)
    }

    // MARK: - SchedulerContext

    func lights(for schedule: Schedule) -> [HueLight] {
        lights
    }

    func resolve(_ target: LightTarget, for light: HueLight, index: Int) -> LightState? {
        switch target {
        case .state(let brightness, let color):
            return adapt(LightState(on: true, brightness: brightness, color: color), for: light)
        case .scene(let id):
            guard let state = scene(id: id)?.state(for: light.id, index: index) else { return nil }
            return adapt(state, for: light)
        }
    }

    /// Fits a state to what a bulb can actually show: xy → mireds on white-only bulbs, mireds clamped
    /// to the bulb's range, brightness clamped to 1...254.
    private func adapt(_ state: LightState, for light: HueLight) -> LightState {
        var fitted = state
        switch fitted.color {
        case .xy(let point) where !light.supportsColor:
            fitted.color = .ct(mireds: HueWire.clampMireds(ColorMath.approxMireds(fromXY: point), max: light.maxMireds))
        case .ct(let mireds):
            fitted.color = .ct(mireds: HueWire.clampMireds(mireds, max: light.maxMireds))
        default:
            break
        }
        fitted.brightness = HueWire.clampBrightness(fitted.brightness)
        return fitted
    }

    // MARK: - Persistence (debounced 500 ms per file)

    private func scheduleSave(_ file: Store.File) {
        pendingSaves[file]?.cancel()
        pendingSaves[file] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.pendingSaves[file] = nil
            self.performSave(file)
        }
    }

    private func performSave(_ file: Store.File) {
        switch file {
        case .lights: store.save(central.knownLights, to: .lights)
        case .scenes: store.save(userScenes, to: .scenes)
        case .schedules: store.save(schedules, to: .schedules)
        case .settings: store.save(settings, to: .settings)
        case .sleepTimers: store.save(sleepTimers.timers, to: .sleepTimers)
        }
    }

    /// Writes everything that is still debounced. Called on quit.
    func flushPendingSaves() {
        let pending = pendingSaves
        pendingSaves = [:]
        for (file, task) in pending {
            task.cancel()
            performSave(file)
        }
    }
}
