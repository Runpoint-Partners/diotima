import SwiftUI
import UserNotifications

/// Daily study nudges. Every day of a reminder's run is scheduled up front (no need to reopen the app to
/// keep them coming), nearest dates first, within iOS's 64 pending-notification limit.
@MainActor
enum Reminders {
    static let globalKey = "globalReminder"

    static var global: Reminder? {
        get { UserDefaults.standard.data(forKey: globalKey).flatMap { try? JSONDecoder().decode(Reminder.self, from: $0) } }
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: globalKey) }
    }

    static func requestPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    /// Rebuilds every pending reminder from the saved settings. Call after any change and at launch.
    static func reschedule(_ courses: [Course]) {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        for item in ReminderPlan.items(courses: courses, global: global) {
            let content = UNMutableNotificationContent()
            content.title = item.title
            content.body = item.body
            content.sound = .default
            if let id = item.courseID { content.userInfo = ["courseID": id.uuidString] }
            let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: item.date)
            center.add(UNNotificationRequest(identifier: item.id, content: content,
                                             trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
        }
    }
}

/// Where a tapped notification wants to go. HomeView watches it.
@MainActor
final class AppRouter: ObservableObject {
    static let shared = AppRouter()
    @Published var openCourse: UUID?
    /// Set to open Settings with an explanation (e.g. free time used up).
    @Published var settingsReason: String?
    /// A shared-course link to import.
    @Published var importShareID: String?
}

/// Set as the notification delegate at launch, so a tap that cold-starts the app still routes.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let raw = response.notification.request.content.userInfo["courseID"] as? String, let id = UUID(uuidString: raw) else { return }
        await MainActor.run { AppRouter.shared.openCourse = id }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

/// The reminder form, used for one topic or for the whole app.
struct ReminderSheet: View {
    let title: String
    let subtitle: String
    @State var reminder: Reminder
    let isOn: Bool
    var onSave: (Reminder?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var enabled: Bool
    @State private var time: Date
    @State private var denied = false

    init(title: String, subtitle: String, reminder: Reminder?, onSave: @escaping (Reminder?) -> Void) {
        self.title = title
        self.subtitle = subtitle
        let r = reminder ?? Reminder()
        _reminder = State(initialValue: r)
        isOn = reminder?.enabled ?? false
        _enabled = State(initialValue: reminder?.enabled ?? true)
        _time = State(initialValue: Calendar.current.date(bySettingHour: r.hour, minute: r.minute, second: 0, of: Date()) ?? Date())
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Daily reminder", isOn: $enabled).tint(Theme.gold)
                } footer: { Text(subtitle) }
                if enabled {
                    Section {
                        DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute)
                        Picker("For", selection: $reminder.days) {
                            Text("1 week").tag(7); Text("2 weeks").tag(14); Text("30 days").tag(30); Text("60 days").tag(60)
                        }
                        Stepper("\(reminder.minutesGoal) minutes a day", value: $reminder.minutesGoal, in: 5...60, step: 5)
                    } footer: {
                        Text("Ends \(endDate.formatted(date: .abbreviated, time: .omitted)).")
                    }
                }
                if denied {
                    Section { Text("Notifications are off for Diotima. Turn them on in Settings › Diotima › Notifications.").foregroundStyle(.orange) }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.night)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { Task { await save() } }.bold() }
            }
        }
        .tint(Theme.gold)
        .preferredColorScheme(.dark)
    }

    private var endDate: Date {
        Calendar.current.date(byAdding: .day, value: reminder.days - 1, to: Calendar.current.startOfDay(for: Date()))!
    }

    private func save() async {
        guard enabled else { onSave(nil); dismiss(); return }
        guard await Reminders.requestPermission() else { denied = true; return }
        var r = reminder
        let parts = Calendar.current.dateComponents([.hour, .minute], from: time)
        r.hour = parts.hour ?? 8
        r.minute = parts.minute ?? 0
        r.enabled = true
        r.startDate = Date()
        onSave(r)
        dismiss()
    }
}
