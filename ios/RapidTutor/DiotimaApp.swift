import SwiftUI

@main
struct DiotimaApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var store: CourseStore = {
        #if DEBUG
        // Screenshot data: launch with `-demo YES`.
        if UserDefaults.standard.bool(forKey: "demo") {
            let store = CourseStore(filename: "demo.json")
            if store.courses.isEmpty {
                let c = store.add(topic: "How Procore works")
                store.update(c.id) {
                    $0.phase = .teaching
                    $0.currentFocus = "Change management"
                    $0.sessionCount = 2
                    $0.subskills = [
                        .init(name: "Platform structure", level: 3), .init(name: "Project parties", level: 4),
                        .init(name: "RFIs", level: 3), .init(name: "Submittals", level: 2),
                        .init(name: "Contracts & SOV", level: 2), .init(name: "Change management", level: 1),
                        .init(name: "Budget & billing", level: 0),
                    ]
                    $0.notes = "Solid on who contracts with whom. Confuses PCOs with change events; review next time."
                    $0.vision = "Project Manager Workflow: run core project controls in Procore from preconstruction through closeout."
                    $0.primers = [Podcast(title: "Procore PM Workflow Primer",
                                         outline: "What Procore is: one connected project control system\nDirectory, roles and permissions\nRFIs and submittals as decision workflows\nCommitments and change events\nBudget, forecasts and actuals\nMental model: people, workflow, money, record",
                                         lines: [], chunksDone: 5, chunkCount: 5, duration: 642, primerID: UUID(), jobState: .ready),
                                  Podcast(title: "Change events vs change orders", outline: "", lines: [], chunksDone: 2, chunkCount: 3,
                                          primerID: UUID(), subtopic: "Change events vs change orders", minutes: 5, jobID: "demo", jobState: .recording)]
                    $0.transcript = [
                        .init(speaker: .tutor, text: "A sub finds a door drawn where the structural plans show a column. What gets created, and who answers it?"),
                        .init(speaker: .you, text: "The sub tells the GC, and the GC sends an RFI to the architect."),
                        .init(speaker: .tutor, text: "Right. While the architect is working on it, who has the ball in court?"),
                    ]
                }
                _ = store.add(topic: "Options trading")
            }
            return store
        }
        #endif
        return CourseStore()
    }()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    if ["diotima", "socrates"].contains(url.scheme ?? ""), url.host == "paid" { Task { await AccountState.shared.refresh() }; return }
                    if let id = CourseSharing.shareID(from: url) { AppRouter.shared.importShareID = id }
                }
                .onAppear {
                    PrimerStudio.shared.attach(store)
                    Reminders.reschedule(store.courses)
                }
        }
        .onChange(of: scenePhase) {
            // Primer jobs run in the cloud regardless; the app follows them while it's open.
            if scenePhase == .active { PrimerStudio.shared.resume() } else { PrimerStudio.shared.pause() }
        }
    }
}

/// Onboarding until signed in, then the app.
struct RootView: View {
    @ObservedObject private var account = AccountState.shared

    var body: some View {
        if account.signedIn || Self.demo { HomeView() } else { OnboardingView() }
    }

    private static var demo: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-demo")
        #else
        false
        #endif
    }
}
