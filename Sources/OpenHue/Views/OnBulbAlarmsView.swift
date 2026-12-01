import SwiftUI

// MARK: - Linked bulbs banner

/// Compact bar showing that all bulbs are linked together on the Schedules page.
struct LinkedBulbsBanner: View {
    let lights: [HueLight]

    var body: some View {
        HStack(spacing: 10) {
            Label("All bulbs linked", systemImage: "link")
                .font(.callout.weight(.medium))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(lights) { light in
                        LinkedBulbPill(light: light)
                    }
                }
            }

            Spacer(minLength: 4)

            let readyCount = lights.filter { $0.connection.isReady }.count
            Text("\(readyCount)/\(lights.count) connected")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor.opacity(0.2)))
    }
}

private struct LinkedBulbPill: View {
    @ObservedObject var light: HueLight

    var body: some View {
        HStack(spacing: 5) {
            StatusDot(connection: light.connection)
            Text(light.name)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.secondary.opacity(0.12)))
    }
}

// MARK: - Linked model

/// One on-bulb alarm grouped across all bulbs by its shared `uuid`.
@MainActor
struct LinkedBulbAlarm: Identifiable {
    let id: UUID
    let entries: [(light: HueLight, alarm: HueAlarm)]
    let totalSupportedLights: Int
    let readyMissingLights: [HueLight]

    var representative: HueAlarm {
        entries.first(where: { $0.alarm.isEnabled })?.alarm ?? entries[0].alarm
    }

    var isEnabled: Bool { entries.contains { $0.alarm.isEnabled } }
    var isMixedEnabled: Bool { Set(entries.map(\.alarm.isEnabled)).count > 1 }
    var isFullySynced: Bool { totalSupportedLights > 0 && entries.count >= totalSupportedLights && !isMixedEnabled }

    static func group(lights: [HueLight], excludingUUIDs: Set<UUID> = []) -> [LinkedBulbAlarm] {
        let supported = lights.filter { $0.alarms.status != .unsupported }
        var byUUID: [UUID: [(light: HueLight, alarm: HueAlarm)]] = [:]
        for light in supported {
            for alarm in light.alarms.alarms where !excludingUUIDs.contains(alarm.uuid) {
                byUUID[alarm.uuid, default: []].append((light, alarm))
            }
        }
        return byUUID.map { uuid, entries in
            let presentIDs = Set(entries.map(\.light.id))
            let readyMissing = supported.filter { !presentIDs.contains($0.id) && $0.connection.isReady }
            return LinkedBulbAlarm(
                id: uuid,
                entries: entries,
                totalSupportedLights: supported.count,
                readyMissingLights: readyMissing
            )
        }
        .sorted { $0.representative.fireAt < $1.representative.fireAt }
    }
}

// MARK: - "On the bulbs · Linked" section

/// Unified section for alarms stored in the bulbs' own memory. Every action applies to all bulbs at once.
struct LinkedOnBulbAlarmsSection: View {
    @EnvironmentObject private var model: AppModel
    @State private var showEditor = false
    @State private var pendingDelete: LinkedBulbAlarm?
    @State private var pendingDeleteRepeating: RepeatingBulbSchedule?

    private var readySupportedLights: [HueLight] {
        model.readyLights.filter { $0.alarms.status != .unsupported }
    }

    private var allReadyUnsupported: Bool {
        !model.readyLights.isEmpty && model.readyLights.allSatisfy { $0.alarms.status == .unsupported }
    }

    private var anyBusy: String? {
        for light in model.lights {
            if case .busy(let what) = light.alarms.status { return what }
        }
        return nil
    }

    private var isReadingInitial: Bool {
        readySupportedLights.contains { $0.alarms.lastRefreshed == nil }
    }

    private var repeatingSlotUUIDs: Set<UUID> {
        Set(model.settings.repeatingBulbSchedules.flatMap(\.slotUUIDs))
    }

    private var linkedAlarms: [LinkedBulbAlarm] {
        LinkedBulbAlarm.group(lights: model.lights, excludingUUIDs: repeatingSlotUUIDs)
    }

    private var recentOutcomes: [(light: HueLight, outcome: HueAlarmClient.Outcome)] {
        let now = Date()
        return model.lights.compactMap { light in
            guard let outcome = light.alarms.lastOutcome,
                  outcome.isError,
                  now.timeIntervalSince(outcome.at) < 120 else { return nil }
            return (light, outcome)
        }
    }

    private var errorMessages: [(light: HueLight, message: String)] {
        model.lights.compactMap { light in
            if case .error(let message) = light.alarms.status { return (light, message) }
            return nil
        }
    }

    var body: some View {
        let repeatingSchedules = model.settings.repeatingBulbSchedules
        Section {
            if model.readyLights.isEmpty && repeatingSchedules.isEmpty && linkedAlarms.isEmpty {
                placeholder("Connect your bulbs to read and manage the schedules stored on them.", systemImage: "antenna.radiowaves.left.and.right.slash")
            } else if allReadyUnsupported && repeatingSchedules.isEmpty && linkedAlarms.isEmpty {
                placeholder("These bulbs have no schedule storage.", systemImage: "questionmark.circle")
            } else if repeatingSchedules.isEmpty && linkedAlarms.isEmpty {
                placeholder(isReadingInitial ? "Reading the bulbs' schedules…" : "Nothing stored on the bulbs yet.", systemImage: "clock.badge.questionmark")
            } else {
                ForEach(repeatingSchedules) { schedule in
                    RepeatingBulbScheduleRow(
                        schedule: schedule,
                        onDelete: { pendingDeleteRepeating = schedule }
                    )
                }
                ForEach(linkedAlarms) { item in
                    LinkedOnBulbAlarmRow(
                        item: item,
                        isRepeating: model.isRepeating(item.id),
                        onDelete: { pendingDelete = item }
                    )
                }
            }

            ForEach(recentOutcomes, id: \.light.id) { entry in
                Label("\(entry.light.name): \(entry.outcome.message)", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            ForEach(errorMessages, id: \.light.id) { entry in
                if !recentOutcomes.contains(where: { $0.light.id == entry.light.id && $0.outcome.isError }) {
                    Label("\(entry.light.name): \(entry.message)", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        } header: {
            HStack(spacing: 8) {
                Text("On the bulbs · Linked")
                if anyBusy != nil {
                    ProgressView().controlSize(.mini)
                    Text("Syncing…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.refreshAllOnBulbAlarms()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Re-read schedules from all connected bulbs")
                .disabled(readySupportedLights.isEmpty || anyBusy != nil)

                Button {
                    showEditor = true
                } label: {
                    Label("Add to All Bulbs", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .help("Store a new linked schedule on all bulbs")
                .disabled(readySupportedLights.isEmpty)
            }
        }
        .sheet(isPresented: $showEditor) {
            LinkedOnBulbAlarmEditor()
                .environmentObject(model)
        }
        .confirmationDialog(
            "Delete “\(pendingDelete?.representative.name ?? "")” from all bulbs?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { item in
            Button("Delete from All Bulbs", role: .destructive) {
                model.deleteLinkedOnBulbAlarm(item.id)
            }
        } message: { _ in
            Text("All linked bulbs will forget this schedule. This can't be undone.")
        }
        .confirmationDialog(
            "Delete “\(pendingDeleteRepeating?.name ?? "")” from all bulbs?",
            isPresented: Binding(get: { pendingDeleteRepeating != nil }, set: { if !$0 { pendingDeleteRepeating = nil } }),
            titleVisibility: .visible,
            presenting: pendingDeleteRepeating
        ) { schedule in
            Button("Delete from All Bulbs", role: .destructive) {
                model.deleteRepeatingBulbSchedule(schedule.id)
            }
        } message: { _ in
            Text("All linked bulbs will remove this repeating schedule. This can't be undone.")
        }
    }

    private func placeholder(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.vertical, 4)
    }
}

// MARK: - Row

private struct RepeatingBulbScheduleRow: View {
    @EnvironmentObject private var model: AppModel
    let schedule: RepeatingBulbSchedule
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Toggle("Enabled", isOn: Binding(
                get: { schedule.isEnabled },
                set: { model.setRepeatingBulbScheduleEnabled(schedule.id, enabled: $0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .padding(.top, 2)
            .help(schedule.isEnabled ? "Active — upcoming days are pre-loaded on your bulbs" : "Paused — switch on to schedule upcoming days")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(schedule.name.isEmpty ? "Untitled" : schedule.name)
                        .font(.headline)

                    Label("Every day", systemImage: "repeat")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                        .foregroundStyle(Color.accentColor)
                }

                Text(OnBulbText.action(schedule))
                Text(OnBulbText.nextFire(schedule))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .opacity(schedule.isEnabled ? 1 : 0.6)

            Spacer(minLength: 8)

            Menu {
                actions
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.vertical, 6)
        .contextMenu { actions }
    }

    @ViewBuilder private var actions: some View {
        Button(schedule.isEnabled ? "Pause" : "Turn On") {
            model.setRepeatingBulbScheduleEnabled(schedule.id, enabled: !schedule.isEnabled)
        }
        Divider()
        Button("Delete from All Bulbs…", role: .destructive, action: onDelete)
    }
}

private struct LinkedOnBulbAlarmRow: View {
    @EnvironmentObject private var model: AppModel
    let item: LinkedBulbAlarm
    let isRepeating: Bool
    let onDelete: () -> Void

    private var alarm: HueAlarm { item.representative }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Toggle("Armed", isOn: Binding(
                get: { item.isEnabled },
                set: { model.setLinkedOnBulbAlarmEnabled(item.id, enabled: $0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .padding(.top, 2)
            .help(item.isEnabled ? "Armed on linked bulbs — fires once, then disarms" : "Disarmed — switch on to arm all bulbs for the next occurrence")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(alarm.name.isEmpty ? "Untitled" : alarm.name).font(.headline)

                    if isRepeating {
                        Label("Daily", systemImage: "repeat")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                            .foregroundStyle(Color.accentColor)
                            .help("OpenHue re-arms this schedule on all bulbs for the next day whenever they are connected")
                    }

                    if alarm.isTimer {
                        Text("Timer").font(.caption).foregroundStyle(.secondary)
                    }

                    syncBadge
                }

                Text(OnBulbText.action(alarm))
                Text(OnBulbText.fires(alarm))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .opacity(item.isEnabled ? 1 : 0.6)

            Spacer(minLength: 8)

            if !item.readyMissingLights.isEmpty {
                Button("Sync to All") {
                    model.syncLinkedOnBulbAlarm(item.id)
                }
                .controlSize(.small)
                .help("Copy this schedule to \(item.readyMissingLights.map(\.name).joined(separator: ", "))")
            }

            Menu {
                actions
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.vertical, 6)
        .contextMenu { actions }
    }

    @ViewBuilder private var syncBadge: some View {
        if item.isMixedEnabled {
            Label("Out of sync", systemImage: "exclamationmark.triangle")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.orange.opacity(0.18)))
                .foregroundStyle(Color.orange)
                .help("Bulbs have different armed states — toggle the switch to sync them")
        } else if item.totalSupportedLights > 1 && item.entries.count < item.totalSupportedLights {
            Label("\(item.entries.count)/\(item.totalSupportedLights) bulbs", systemImage: "link")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.orange.opacity(0.15)))
                .foregroundStyle(Color.orange)
        }
    }

    @ViewBuilder private var actions: some View {
        if !alarm.isTimer {
            Toggle("Re-arm Every Day", isOn: Binding(
                get: { isRepeating },
                set: { model.setLinkedOnBulbAlarmRepeating(item.id, repeating: $0) }
            ))
        }
        Button(item.isEnabled ? "Disarm All" : "Arm All for Next Occurrence") {
            model.setLinkedOnBulbAlarmEnabled(item.id, enabled: !item.isEnabled)
        }
        if !item.readyMissingLights.isEmpty {
            Button("Sync to Missing Bulbs") {
                model.syncLinkedOnBulbAlarm(item.id)
            }
        }
        Divider()
        Button("Delete from All Bulbs…", role: .destructive, action: onDelete)
    }
}

// MARK: - Editor

/// Stores a new linked alarm across all connected bulbs at once: name, time, what the lights should do.
struct LinkedOnBulbAlarmEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private enum Kind: String, CaseIterable, Identifiable {
        case turnOn, turnOff
        var id: String { rawValue }
        var title: String { self == .turnOn ? "Turn on" : "Turn off" }
    }

    private enum Warmth: Double, CaseIterable, Identifiable {
        case warm = 2700, neutral = 4000, cool = 5500
        var id: Double { rawValue }
        var title: String {
            switch self {
            case .warm: return "Warm"
            case .neutral: return "Neutral"
            case .cool: return "Cool"
            }
        }
    }

    @State private var name = "Wake up"
    @State private var time = Calendar.current.date(bySettingHour: 7, minute: 0, second: 0, of: Date()) ?? Date()
    @State private var kind: Kind = .turnOn
    @State private var brightness: Double = 254
    @State private var warmth: Warmth = .warm
    @State private var fadeMinutes = 15
    @State private var repeatsDaily = true

    private var readyLights: [HueLight] {
        model.readyLights.filter { $0.alarms.status != .unsupported }
    }

    private var offlineLights: [HueLight] {
        model.lights.filter { !$0.connection.isReady }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Add to All Bulbs").font(.title2.weight(.semibold))
                    Spacer()
                    HStack(spacing: 6) {
                        ForEach(model.lights) { light in
                            LinkedBulbPill(light: light)
                        }
                    }
                }
                Text("Stored in each bulb's own memory and fired by its clock — this Mac and your phone can both be off.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !offlineLights.isEmpty {
                    Text("\(offlineLights.map(\.name).joined(separator: ", ")) offline — you can sync it once connected.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            HStack(spacing: 8) {
                Text("Presets:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Sunrise 7 AM") {
                    applyPreset(name: "Wake up", hour: 7, minute: 0, kind: .turnOn, brightness: 254, warmth: .warm, fade: 15)
                }
                Button("Evening Warm") {
                    applyPreset(name: "Evening", hour: 19, minute: 0, kind: .turnOn, brightness: 180, warmth: .warm, fade: 5)
                }
                Button("Bedtime Off") {
                    applyPreset(name: "Bedtime", hour: 23, minute: 0, kind: .turnOff, brightness: 254, warmth: .warm, fade: 0)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Form {
                TextField("Name", text: $name)
                DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute)
                Picker("Action", selection: $kind) {
                    ForEach(Kind.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                if kind == .turnOn {
                    LabeledContent("Brightness") {
                        HStack {
                            Slider(value: $brightness, in: 1...254)
                            Text("\(percent)%").monospacedDigit().frame(width: 44, alignment: .trailing)
                        }
                    }
                    Picker("Warmth", selection: $warmth) {
                        ForEach(Warmth.allCases) { Text("\($0.title) · \(Int($0.rawValue)) K").tag($0) }
                    }
                    Stepper(value: $fadeMinutes, in: 0...60, step: 5) {
                        LabeledContent("Fade in", value: fadeMinutes == 0 ? "Instant" : "\(fadeMinutes) min")
                    }
                }
                Toggle(isOn: $repeatsDaily) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Repeat every day")
                        Text("Runs automatically on your bulbs even when your Mac is off. OpenHue quietly keeps upcoming days topped up whenever your Mac connects.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .fixedSize(horizontal: false, vertical: true)

            Text(preview)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save to All Bulbs") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || readyLights.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private func applyPreset(name: String, hour: Int, minute: Int, kind: Kind, brightness: Double, warmth: Warmth, fade: Int) {
        self.name = name
        self.time = Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) ?? Date()
        self.kind = kind
        self.brightness = brightness
        self.warmth = warmth
        self.fadeMinutes = fade
    }

    private var percent: Int { max(1, Int((Double(max(Int(brightness) - 1, 0)) / 253 * 100).rounded())) }

    /// Next occurrence of the chosen clock time whose fade start is in the future.
    private var fireTime: Date {
        let now = Date()
        let hm = HourMinute(date: time)
        var next = hm.date(on: now)
        while next.addingTimeInterval(-fadeSeconds) <= now {
            next = Calendar.current.date(byAdding: .day, value: 1, to: next) ?? next.addingTimeInterval(24 * 3600)
        }
        return next
    }

    private var fadeSeconds: TimeInterval { kind == .turnOn ? TimeInterval(fadeMinutes * 60) : 0 }

    private var preview: String {
        let when = fireTime.formatted(.dateTime.weekday(.wide).hour().minute())
        let fade = fadeSeconds > 0 ? " (fade starts \(fireTime.addingTimeInterval(-fadeSeconds).formatted(.dateTime.hour().minute())))" : ""
        let count = readyLights.count
        return "Fires \(when)\(fade) on \(count) linked bulb\(count == 1 ? "" : "s")."
    }

    private func save() {
        let hm = HourMinute(date: time)
        model.createLinkedOnBulbSchedule(
            name: name.trimmingCharacters(in: .whitespaces),
            hour: hm.hour,
            minute: hm.minute,
            turnOn: kind == .turnOn,
            brightness: UInt8(clamping: Int(brightness.rounded())),
            warmthKelvin: warmth.rawValue,
            fadeSeconds: fadeSeconds,
            repeatsForever: repeatsDaily
        )
        dismiss()
    }
}

// MARK: - Text

enum OnBulbText {
    static func action(_ alarm: HueAlarm) -> String {
        switch alarm.action {
        case .simple(let code):
            let what = code == 0x02 ? "off" : code == 0x01 ? "on" : "action \(code)"
            if let d = alarm.durationSeconds { return "Countdown \(SleepTimerRunner.durationText(TimeInterval(d))) → \(what)" }
            return "Turn \(what)"
        case .lightState:
            guard let state = alarm.lightState else { return "Light state" }
            guard state.on else { return "Turn off" }
            var parts = ["Turn on"]
            parts.append("\(max(1, Int((Double(max(Int(state.brightness) - 1, 0)) / 253 * 100).rounded())))%")
            if case .ct(let m) = state.color { parts.append("\(Int(ColorMath.kelvin(fromMireds: m).rounded())) K") }
            if let t = alarm.transitionSeconds, t > 0 { parts.append("fade \(SleepTimerRunner.durationText(t))") }
            if case .lightState(let tlv) = alarm.action, let effect = HueTLV.parse(tlv)[0x06]?.first, effect == 0x09 {
                parts.append("sunrise")
            }
            return parts.joined(separator: " · ")
        case .unknown(let type, let payload):
            return "Unknown action \(type): \(payload.hexString)"
        }
    }

    static func action(_ schedule: RepeatingBulbSchedule) -> String {
        guard schedule.turnOn else { return "Turn off" }
        var parts = ["Turn on"]
        parts.append("\(max(1, Int((Double(max(Int(schedule.brightness) - 1, 0)) / 253 * 100).rounded())))%")
        parts.append("\(Int(schedule.warmthKelvin.rounded())) K")
        if schedule.fadeSeconds > 0 {
            parts.append("fade \(SleepTimerRunner.durationText(schedule.fadeSeconds))")
        }
        return parts.joined(separator: " · ")
    }

    static func nextFire(_ schedule: RepeatingBulbSchedule) -> String {
        guard schedule.isEnabled else { return "Paused" }
        if let fireAt = schedule.upcomingOccurrences(count: 1).first {
            let target = fireAt.addingTimeInterval(max(0, schedule.fadeSeconds))
            let when = target.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
            return "Next: \(when)"
        }
        return "Scheduled"
    }

    static func fires(_ alarm: HueAlarm) -> String {
        let end = alarm.fireAt.addingTimeInterval(alarm.transitionSeconds ?? 0)
        let when = end.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
        if alarm.isEnabled {
            return end < Date() ? "Was set for \(when) — the bulb's clock may be off" : "Fires \(when)"
        }
        return "Disarmed · last set for \(when)"
    }
}
