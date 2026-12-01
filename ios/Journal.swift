import Charts
import SwiftUI
import UIKit
import UserNotifications

private let green = Color(red: 0.08, green: 0.33, blue: 0.26)

@MainActor
final class JournalEntryRoute: ObservableObject {
    static let shared = JournalEntryRoute()
    @Published private(set) var pending = false

    func open() { pending = true }
    func consume() { pending = false }
}

final class NotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completion([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completion: @escaping () -> Void
    ) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            Task { @MainActor in JournalEntryRoute.shared.open() }
        }
        completion()
    }
}

@main
struct JournalApp: App {
    @UIApplicationDelegateAdaptor(NotificationDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup { JournalView().tint(green) }
    }
}

private struct ReminderPlan: Codable {
    var day: Date
    var wake: Int
    var lunch: Int
    var dinner: Int

    static var tomorrow: Self {
        let next = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        return Self(day: next, wake: 510, lunch: 725, dinner: 1110)
    }

    static let identifiers = ["carry", "lunch", "dinner"]

    func events(calendar: Calendar, now: Date) -> [(kind: String, time: Date)]? {
        var result: [(kind: String, time: Date)] = []
        for (index, minute) in [wake, lunch, dinner].enumerated() {
            var date = calendar.dateComponents([.year, .month, .day], from: day)
            date.hour = minute / 60
            date.minute = minute % 60
            date.second = 0
            guard let fire = calendar.date(from: date), fire > now else { return nil }
            result.append((kind: Self.identifiers[index], time: fire))
        }
        return result
    }

    func requests(calendar: Calendar, now: Date) -> [UNNotificationRequest]? {
        guard let events = events(calendar: calendar, now: now) else { return nil }
        let messages = [
            ("起床带药", "把药放进随身包。"),
            ("午餐记录提醒", "核对这餐和药品说明书。服用后记下实际时间。"),
            ("晚餐记录提醒", "核对这餐和药品说明书。服用后记下实际时间。")
        ]
        return events.enumerated().map { index, event in
            let date = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: event.time)
            let content = UNMutableNotificationContent()
            content.title = messages[index].0
            content.body = messages[index].1
            content.sound = .default
            let trigger = UNCalendarNotificationTrigger(dateMatching: date, repeats: false)
            return UNNotificationRequest(identifier: event.kind, content: content, trigger: trigger)
        }
    }
}

@MainActor
private struct JournalView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var entryRoute = JournalEntryRoute.shared
    @AppStorage("journal.plan") private var storedPlan = Data()
    @State private var journal = JournalState()
    @State private var tokenInput = ""
    @State private var connected = false
    @State private var syncStatus = ""
    @State private var syncTask: Task<Void, Never>?
    @State private var syncEpoch = 0
    @State private var plan = ReminderPlan.tomorrow
    @State private var entryTime = Date()
    @State private var weightText = ""
    @State private var status = ""
    @State private var reminderStatus = ""
    @State private var scheduling = false
    @State private var tab = 0
    @State private var quickEntry = false

    private var entries: [SharedEntry] { journal.entries }
    private var weights: [SharedEntry] { entries.filter { $0.weight != nil } }
    private let journalKey = "journal.shared.v1"

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                List {
                    Section { hero.listRowInsets(EdgeInsets()).listRowBackground(Color.clear) }
                    entryForm
                    trend
                    history
                }
                .navigationTitle("体重日记")
            }
            .tabItem { Label("日记", systemImage: "book.closed") }
            .tag(0)

            NavigationStack {
                Form {
                    Section("单日计划") {
                        DatePicker("提醒日期", selection: $plan.day, in: Calendar.current.startOfDay(for: Date())..., displayedComponents: .date)
                        DatePicker("起床带药", selection: timeBinding($plan.wake), displayedComponents: .hourAndMinute)
                        DatePicker("午餐提醒", selection: timeBinding($plan.lunch), displayedComponents: .hourAndMinute)
                        DatePicker("晚餐提醒", selection: timeBinding($plan.dinner), displayedComponents: .hourAndMinute)
                    }
                    Section {
                        if #available(iOS 26.0, *) {
                            Button("保存并开启响铃闹钟") { Task { await scheduleAlarm(test: false) } }
                            Button("测试响铃闹钟（10 秒后）") { Task { await scheduleAlarm(test: true) } }
                        }
                        Button("保存并开启普通通知") { Task { await schedule(test: false) } }
                        Button("测试普通通知（5 秒后）") { Task { await schedule(test: true) } }
                        Button("取消计划提醒", role: .destructive, action: cancelPlan)
                    } footer: {
                        Text(reminderStatus.isEmpty ? "允许通知后，iPhone 会在指定时间提醒。" : reminderStatus)
                    }
                    .disabled(scheduling)
                    Section("用药记录") {
                        Text("餐时提醒用于核对这餐和手头的奥利司他说明书。服用后请记录实际时间。")
                        Button("填写服用记录") {
                            entryRoute.open()
                        }
                    }
                }
                .navigationTitle("系统提醒")
                .task {
                    if let saved = try? JSONDecoder().decode(ReminderPlan.self, from: storedPlan),
                       Calendar.current.startOfDay(for: saved.day) >= Calendar.current.startOfDay(for: Date()) {
                        plan = saved
                    }
                    await refreshReminderStatus()
                }
            }
            .tabItem { Label("提醒", systemImage: "bell") }
            .tag(1)

            NavigationStack {
                Form {
                    Section("私有 GitHub 同步") {
                        if connected {
                            Button("立即同步", action: startSync)
                                .disabled(syncTask != nil)
                            Button("断开同步", role: .destructive, action: disconnectCloud)
                        } else {
                            SecureField("GitHub 细粒度令牌", text: $tokenInput)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                            Button("连接并同步", action: connectCloud)
                                .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        if !syncStatus.isEmpty { Text(syncStatus).foregroundStyle(.secondary) }
                    }
                    Section("令牌权限") {
                        Text("请选择 personal-weight-journal-data 私有仓库，授予 Contents 读写权限。令牌仅保存在本机钥匙串。")
                        Text("离线也可以新增或删除记录。恢复连接后，打开应用或点立即同步来更新其他设备。")
                    }
                }
                .navigationTitle("同步")
            }
            .tabItem { Label("同步", systemImage: "arrow.triangle.2.circlepath") }
            .tag(2)
        }
        .onChange(of: entryRoute.pending, initial: true) { _, pending in
            guard pending else { return }
            entryTime = Date()
            tab = 0
            quickEntry = true
            entryRoute.consume()
        }
        .sheet(isPresented: $quickEntry) {
            NavigationStack {
                Form { entryForm }
                    .navigationTitle("填写记录")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("关闭") { quickEntry = false }
                        }
                    }
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { loadLocalAndSync() }
        }
    }

    private var hero: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text("最近体重").font(.subheadline)
                if let weight = weights.first?.weight {
                    Text("\(weight, format: .number.precision(.fractionLength(1))) kg")
                        .font(.title.bold()).monospacedDigit()
                } else {
                    Text("暂无").font(.title.bold())
                }
                if weights.count >= 2, let latest = weights[0].weight, let previous = weights[1].weight {
                    Text("较上次 \(latest - previous, format: .number.precision(.fractionLength(1)).sign(strategy: .always())) kg")
                        .font(.caption)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 8) {
                Text("今日服用").font(.subheadline)
                Text("\(entries.filter { $0.weight == nil && $0.date.map(Calendar.current.isDateInToday) == true }.count) 次")
                    .font(.title.bold()).monospacedDigit()
            }
        }
        .padding(20)
        .foregroundStyle(.white)
        .background {
            RoundedRectangle(cornerRadius: 22)
                .fill(LinearGradient(colors: [green, Color(red: 0.14, green: 0.47, blue: 0.35)], startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        .accessibilityElement(children: .combine)
    }

    private var entryForm: some View {
        Section {
            DatePicker("实际时间", selection: $entryTime, in: ...Date(), displayedComponents: [.date, .hourAndMinute])
            Button("时间设为现在") { entryTime = Date() }
            TextField("体重（kg）", text: $weightText)
                .keyboardType(.decimalPad)
            Button("保存体重", action: saveWeight)
            Button("记录奥利司他服用时间") { saveEntry(weight: nil) }
        } header: {
            Text("新增记录")
        } footer: {
            Text(status.isEmpty ? "记录先保存到本机。连接私有仓库后可在多设备间同步。" : status)
        }
    }

    private var trend: some View {
        Section("体重趋势") {
            if weights.count < 2 {
                Text("记录两次体重后显示趋势。").foregroundStyle(.secondary)
            } else {
                Chart(Array(weights.prefix(30).reversed())) { entry in
                    if let weight = entry.weight, let date = entry.date {
                        LineMark(x: .value("时间", date), y: .value("体重（kg）", weight))
                            .symbol(.circle)
                            .foregroundStyle(green)
                    }
                }
                .chartYScale(domain: .automatic(includesZero: false))
                .frame(height: 150)
                .accessibilityLabel("最近体重趋势")
            }
        }
    }

    private var history: some View {
        Section("历史记录") {
            if entries.isEmpty {
                Text("暂无记录。").foregroundStyle(.secondary)
            }
            ForEach(entries) { entry in
                VStack(alignment: .leading, spacing: 5) {
                    if let weight = entry.weight {
                        Label("\(weight, format: .number.precision(.fractionLength(1))) kg", systemImage: "scalemass")
                    } else {
                        Label("奥利司他", systemImage: "pills")
                    }
                    Text(entry.time.replacingOccurrences(of: "T", with: " "))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .onDelete { indices in
                let removed = indices.map { entries[$0].id }
                do {
                    let current = try readLocal()
                    try writeLocal(JournalState(entries: current.entries, deleted: current.deleted + removed))
                    status = "已删除记录。"
                    startSync()
                } catch {
                    status = "删除失败，原记录已保留。"
                }
            }
        }
    }

    private func saveWeight() {
        let text = weightText.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard let weight = Double(text), (0.1...999.0).contains(weight) else {
            status = "请输入有效的千克数。"
            return
        }
        if saveEntry(weight: (weight * 10).rounded() / 10) { weightText = "" }
    }

    @discardableResult
    private func saveEntry(weight: Double?) -> Bool {
        guard entryTime <= Date() else {
            status = "请选择当前或过去的时间。"
            return false
        }
        do {
            let current = try readLocal()
            let entry = SharedEntry(id: UUID().uuidString, time: entryTime, weight: weight)
            try writeLocal(JournalState(entries: current.entries + [entry], deleted: current.deleted))
            status = "记录已保存。"
            startSync()
            return true
        } catch {
            status = "保存失败，已有记录已保留。"
            return false
        }
    }

    private func readLocal() throws -> JournalState {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: journalKey) {
            return try JSONDecoder().decode(JournalState.self, from: data)
        }
        let migrated = try JournalState.migrateLegacy(defaults.data(forKey: "journal.entries") ?? Data())
        defaults.set(try migrated.encoded(), forKey: journalKey)
        return migrated
    }

    private func writeLocal(_ state: JournalState) throws {
        UserDefaults.standard.set(try state.encoded(), forKey: journalKey)
        journal = state
    }

    private func loadLocalAndSync() {
        do {
            journal = try readLocal()
            connected = try CloudCredential.load() != nil
            startSync()
        } catch {
            syncStatus = (error as? CloudError ?? .invalidRecords).localizedDescription
        }
    }

    private func connectCloud() {
        let token = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.range(of: #"^github_pat_[a-zA-Z0-9_]+$"#, options: .regularExpression) != nil else {
            syncStatus = "请输入 GitHub 细粒度个人访问令牌。"
            return
        }
        do {
            try CloudCredential.save(token)
            tokenInput = ""
            connected = true
            startSync()
        } catch {
            syncStatus = CloudError.credentials.localizedDescription
        }
    }

    private func disconnectCloud() {
        do {
            try CloudCredential.remove()
            syncTask?.cancel()
            syncTask = nil
            syncEpoch += 1
            connected = false
            tokenInput = ""
            syncStatus = "已断开同步，本机记录已保留。"
        } catch {
            syncStatus = CloudError.credentials.localizedDescription
        }
    }

    private func startSync() {
        guard connected, syncTask == nil else { return }
        let epoch = syncEpoch
        syncStatus = "正在同步…"
        syncTask = Task {
            defer { if epoch == syncEpoch { syncTask = nil } }
            do {
                guard let token = try CloudCredential.load() else { throw CloudError.credentials }
                let cloud = JournalCloud(token: token)
                for _ in 0..<5 {
                    let remote = try await cloud.read()
                    try Task.checkCancellation()
                    let current = try readLocal()
                    let merged = current.merging(remote: remote.state)
                    if merged != current { try writeLocal(merged) }
                    if merged != remote.state {
                        do {
                            try await cloud.write(merged, sha: remote.sha)
                        } catch CloudError.conflict {
                            continue
                        }
                        try Task.checkCancellation()
                        if try readLocal() != merged { continue }
                    }
                    syncStatus = "已同步 " + Date().formatted(date: .omitted, time: .shortened)
                    return
                }
                throw CloudError.conflict
            } catch {
                if !Task.isCancelled {
                    syncStatus = (error as? CloudError ?? .transport).localizedDescription
                }
            }
        }
    }

    private func timeBinding(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding {
            Calendar.current.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60, second: 0, of: plan.day) ?? plan.day
        } set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            minutes.wrappedValue = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        }
    }

    private func refreshReminderStatus() async {
        if #available(iOS 26.0, *), let alarms = try? JournalAlarms.count(), alarms > 0 {
            reminderStatus = "已开启 \(alarms) 项响铃闹钟。"
            return
        }
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
        let count = pending.filter { ReminderPlan.identifiers.contains($0.identifier) }.count
        reminderStatus = count == 0 ? "尚无待发送的计划提醒。" : "已开启 \(count) 项系统提醒。"
    }

    private func cancelPlan() {
        do {
            if #available(iOS 26.0, *) { try JournalAlarms.cancelPlan() }
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ReminderPlan.identifiers)
            storedPlan = Data()
            reminderStatus = "已取消计划提醒。"
        } catch {
            reminderStatus = "部分闹钟可能仍在，请再次尝试取消。"
        }
    }

    @available(iOS 26.0, *)
    private func scheduleAlarm(test: Bool) async {
        guard !scheduling else { return }
        scheduling = true
        defer { scheduling = false }
        let selected = plan
        do {
            guard try await JournalAlarms.authorize() else {
                reminderStatus = "请到 iPhone 设置中允许本应用使用闹钟。"
                return
            }
            if test {
                try await JournalAlarms.scheduleTest()
                reminderStatus = "测试闹钟将在 10 秒后响铃。"
                return
            }
            guard let events = selected.events(calendar: .current, now: Date()) else {
                reminderStatus = "请选择未来的日期和时间。"
                return
            }
            let data = try JSONEncoder().encode(selected)
            try await JournalAlarms.replacePlan(events)
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ReminderPlan.identifiers)
            storedPlan = data
            await refreshReminderStatus()
        } catch {
            reminderStatus = "未能保存闹钟计划，请检查权限后重试。"
        }
    }

    private func schedule(test: Bool) async {
        guard !scheduling else { return }
        scheduling = true
        defer { scheduling = false }
        let selected = plan
        let center = UNUserNotificationCenter.current()
        do {
            guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                reminderStatus = "请到 iPhone 设置中允许本应用发送通知。"
                return
            }
            if test {
                let content = UNMutableNotificationContent()
                content.title = "系统提醒测试"
                content.body = "iPhone 已收到体重日记通知。"
                content.sound = .default
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)
                try await center.add(UNNotificationRequest(identifier: "test", content: content, trigger: trigger))
                reminderStatus = "测试通知已安排在 5 秒后。"
                return
            }
            guard let requests = selected.requests(calendar: .current, now: Date()) else {
                reminderStatus = "请选择未来的日期和时间。"
                return
            }
            let previous = await center.pendingNotificationRequests().filter { ReminderPlan.identifiers.contains($0.identifier) }
            do {
                for request in requests { try await center.add(request) }
                if #available(iOS 26.0, *) { try JournalAlarms.cancelPlan() }
            } catch {
                center.removePendingNotificationRequests(withIdentifiers: ReminderPlan.identifiers)
                for request in previous { try? await center.add(request) }
                throw error
            }
            storedPlan = try JSONEncoder().encode(selected)
            await refreshReminderStatus()
        } catch {
            reminderStatus = "未能安排新通知，请检查通知权限后重试。"
        }
    }
}
