import Foundation

/// Which reminder notifications to schedule: every remaining day of each reminder's run, nearest first,
/// capped under iOS's 64 pending-notification limit. Pure, so it can be tested without a device.
enum ReminderPlan {
    struct Item: Equatable {
        var id: String
        var date: Date
        var title: String
        var body: String
        var courseID: UUID?
    }

    static let limit = 60

    static func days(_ r: Reminder, now: Date, calendar: Calendar = .current) -> [Date] {
        guard r.enabled else { return [] }
        var out: [Date] = []
        var day = calendar.startOfDay(for: max(r.startDate, now))
        while day <= r.endDate {
            if let fire = calendar.date(bySettingHour: r.hour, minute: r.minute, second: 0, of: day), fire > now { out.append(fire) }
            day = calendar.date(byAdding: .day, value: 1, to: day)!
        }
        return out
    }

    static func items(courses: [Course], global: Reminder?, now: Date = Date()) -> [Item] {
        var items: [Item] = []
        for course in courses {
            guard let r = course.reminder else { continue }
            let body = course.subskills.isEmpty ? "Diotima has a few questions to see where you stand."
                : "Diotima has a question waiting. \(Int((course.progress * 100).rounded()))% of the way there."
            for date in days(r, now: now) {
                items.append(Item(id: "course-\(course.id)-\(Int(date.timeIntervalSince1970))", date: date,
                                  title: "\(r.minutesGoal) minutes on \(course.topic)?", body: body, courseID: course.id))
            }
        }
        if let r = global {
            let recent = courses.max(by: { $0.updatedAt < $1.updatedAt })
            for date in days(r, now: now) {
                items.append(Item(id: "global-\(Int(date.timeIntervalSince1970))", date: date,
                                  title: "Time for \(r.minutesGoal) minutes of learning",
                                  body: recent.map { "Pick up \($0.topic) with Diotima." } ?? "Pick a topic and let Diotima quiz you.",
                                  courseID: recent?.id))
            }
        }
        return Array(items.sorted { $0.date < $1.date }.prefix(limit))
    }
}
