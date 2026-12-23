import SwiftUI

@main
struct CapnoApp: App {
    @State private var store = CapnoStore()
    @State private var lumen = LumenManager()
    @State private var health = HealthContextManager()
    @State private var reminders = ReminderManager()

    var body: some Scene {
        WindowGroup {
            ContentView(store: store, lumen: lumen, health: health, reminders: reminders)
        }
    }
}
