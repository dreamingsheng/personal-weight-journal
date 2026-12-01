import Charts
import SwiftUI
import UIKit
import UserNotifications

private let green = Color(red: 0.08, green: 0.33, blue: 0.26)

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
}

@main
struct JournalApp: App {
    @UIApplicationDelegateAdaptor(NotificationDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup { JournalView().tint(green) }
    }
}

private struct Entry: Codable, Identifiable {
    let id: UUID
    let time: Date
    let weight: Double?
}

private struct ReminderPlan: Codable {
    var day: Date
    var wake: Int
    var lunch: Int
    var dinner: Int

    static var tomorrow: Self {
        let next = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        return Self(day: next, wake: 420, lunch: 750, dinner: 1110)
    }

    static let identifiers = ["carry", "lunch", "dinner"]

    func requests(calendar: Calendar, now: Date) -> [UNNotificationRequest]? {
        let messages = [
            ("起床带药", "把药放进随身包。"),
            ("午餐记录提醒", "核对这餐和药品说明书。服用后记下实际时间。"),
            ("晚餐记录提醒", "核对这餐和药品说明书。服用后记下实际时间。")
        ]
        var requests: [UNNotificationRequest] = []
        for (index, minute) in [wake, lunch, dinner].enumerated() {
            var date = calendar.dateComponents([.year, .month, .day], from: day)
            date.hour = minute / 60
            date.minute = minute % 60
            date.second = 0
            guard let fire = calendar.date(from: date), fire > now else { return nil }
            let content = UNMutableNotificationContent()
            content.title = messages[index].0
            content.body = messages[index].1
            content.sound = .default
            let trigger = UNCalendarNotificationTrigger(dateMatching: date, repeats: false)
            requests.append(UNNotificationRequest(identifier: Self.identifiers[index], content: content, trigger: trigger))
        }
        return requests
    }
}

private struct JournalView: View {
    @AppStorage("journal.entries") private var storedEntries = Data()
    @AppStorage("journal.plan") private var storedPlan = Data()
    @State private var plan = ReminderPlan.tomorrow
    @State private var entryTime = Date()
    @State private var weightText = ""
    @State private var status = ""
    @State private var reminderStatus = ""
    @State private var scheduling = false
    @State private var tab = 0

    private var entries: [Entry] {
        (try? JSONDecoder().decode([Entry].self, from: storedEntries)) ?? []
    }

    private var weights: [Entry] { entries.filter { $0.weight != nil } }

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
                        Button("保存并开启提醒") { Task { await schedule(test: false) } }
                        Button("测试系统通知（5 秒后）") { Task { await schedule(test: true) } }
                        Button("取消计划提醒", role: .destructive, action: cancelPlan)
                    } footer: {
                        Text(reminderStatus.isEmpty ? "允许通知后，iPhone 会在指定时间提醒。" : reminderStatus)
                    }
                    .disabled(scheduling)
                    Section("用药记录") {
                        Text("餐时提醒用于核对这餐和手头的奥利司他说明书。服用后请记录实际时间。")
                        Button("填写服用记录") {
                            entryTime = Date()
                            tab = 0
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
                Text("\(entries.filter { $0.weight == nil && Calendar.current.isDateInToday($0.time) }.count) 次")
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
            Text(status.isEmpty ? "记录保存在这部 iPhone 上。" : status)
        }
    }

    private var trend: some View {
        Section("体重趋势") {
            if weights.count < 2 {
                Text("记录两次体重后显示趋势。").foregroundStyle(.secondary)
            } else {
                Chart(Array(weights.prefix(30).reversed())) { entry in
                    if let weight = entry.weight {
                        LineMark(x: .value("时间", entry.time), y: .value("体重（kg）", weight))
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
                    Text(entry.time, format: .dateTime.year().month().day().hour().minute())
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .onDelete { indices in
                var updated = entries
                updated.remove(atOffsets: indices)
                storeEntries(updated, message: "已删除记录。")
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
        let updated = [Entry(id: UUID(), time: entryTime, weight: weight)] + entries
        return storeEntries(updated.sorted { $0.time > $1.time }, message: "记录已保存。")
    }

    @discardableResult
    private func storeEntries(_ records: [Entry], message: String) -> Bool {
        guard let data = try? JSONEncoder().encode(records) else {
            status = "保存失败。"
            return false
        }
        storedEntries = data
        status = message
        return true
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
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
        let count = pending.filter { ReminderPlan.identifiers.contains($0.identifier) }.count
        reminderStatus = count == 0 ? "尚无待发送的计划提醒。" : "已开启 \(count) 项系统提醒。"
    }

    private func cancelPlan() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ReminderPlan.identifiers)
        storedPlan = Data()
        reminderStatus = "已取消计划提醒。"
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
