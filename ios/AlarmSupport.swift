import AlarmKit
import AppIntents
import SwiftUI

@available(iOS 26.0, *)
struct OpenJournalFromAlarm: LiveActivityIntent {
    static let title: LocalizedStringResource = "打开体重日记"
    static let openAppWhenRun = true

    @Parameter(title: "闹钟编号") var alarmID: String

    init() {}

    init(id: UUID) { alarmID = id.uuidString }

    func perform() async throws -> some IntentResult {
        if let id = UUID(uuidString: alarmID) {
            try? AlarmManager.shared.stop(id: id)
        }
        await MainActor.run { JournalEntryRoute.shared.open() }
        return .result()
    }
}

@available(iOS 26.0, *)
@MainActor
enum JournalAlarms {
    private struct Metadata: AlarmMetadata {}
    private static let manager = AlarmManager.shared
    private static let testID = UUID(uuid: (0xA0, 0xC3, 0xFD, 0x6E, 0x98, 0xDB, 0x47, 0x4A, 0xBA, 0x8B, 0x16, 0x85, 0x57, 0xAC, 0x1F, 0x0E))

    private static func planIDs() throws -> [UUID] {
        try manager.alarms.map(\.id).filter { $0 != testID }
    }

    static func count() throws -> Int { try planIDs().count }

    static func cancelPlan() throws {
        guard manager.authorizationState == .authorized else { return }
        for id in try planIDs() { try manager.cancel(id: id) }
    }

    static func authorize() async throws -> Bool {
        switch manager.authorizationState {
        case .authorized: return true
        case .notDetermined: return try await manager.requestAuthorization() == .authorized
        case .denied: return false
        @unknown default: return false
        }
    }

    static func replacePlan(_ events: [(kind: String, time: Date)]) async throws {
        let previous = try planIDs()
        var attempted: [UUID] = []
        do {
            for event in events {
                let id = UUID()
                attempted.append(id)
                let title: LocalizedStringResource
                switch event.kind {
                case "carry": title = "起床带药"
                case "lunch": title = "午餐后记录"
                default: title = "晚餐后记录"
                }
                try await schedule(id: id, at: event.time, title: title)
            }
            let active = try Set(planIDs())
            for id in previous where active.contains(id) { try manager.cancel(id: id) }
        } catch {
            for id in attempted { try? manager.cancel(id: id) }
            throw error
        }
    }

    static func scheduleTest() async throws {
        if try manager.alarms.contains(where: { $0.id == testID }) {
            try manager.cancel(id: testID)
        }
        try await schedule(id: testID, at: Date().addingTimeInterval(10), title: "日记闹钟测试")
    }

    private static func schedule(id: UUID, at date: Date, title: LocalizedStringResource) async throws {
        let alert = AlarmPresentation.Alert(
            title: title,
            stopButton: AlarmButton(text: "停止", textColor: .white, systemImageName: "stop.circle"),
            secondaryButton: AlarmButton(text: "打开记录", textColor: .black, systemImageName: "book.closed"),
            secondaryButtonBehavior: .custom
        )
        let attributes = AlarmAttributes(
            presentation: AlarmPresentation(alert: alert),
            metadata: Metadata(),
            tintColor: Color(red: 0.08, green: 0.33, blue: 0.26)
        )
        let configuration = AlarmManager.AlarmConfiguration<Metadata>.alarm(
            schedule: .fixed(date),
            attributes: attributes,
            secondaryIntent: OpenJournalFromAlarm(id: id)
        )
        _ = try await manager.schedule(id: id, configuration: configuration)
    }
}
