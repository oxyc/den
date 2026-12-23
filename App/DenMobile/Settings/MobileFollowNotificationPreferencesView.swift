import SwiftUI

/// Local notification choices for the active profile. Follows and inbox marks sync; permission, quiet time and which
/// physical device is allowed to interrupt remain device decisions.
struct MobileFollowNotificationPreferencesView: View {
    let profile: String
    @State private var preferences: MobileFollowNotificationPreferences
    @State private var rescheduleTask: Task<Void, Never>?

    init(profile: String) {
        self.profile = profile
        _preferences = State(initialValue: MobileFollowUpdateNotifications.preferences(for: profile))
    }

    var body: some View {
        Section("Follow notifications") {
            Toggle("Notify on this device", isOn: binding(\.enabled))
                .accessibilityIdentifier("mobile_follow_notifications_enabled")
            Toggle("New episodes", isOn: binding(\.episodes))
                .disabled(!preferences.enabled)
            Toggle("Season returns", isOn: binding(\.returns))
                .disabled(!preferences.enabled)
            Toggle("Film and creator releases", isOn: binding(\.releases))
                .disabled(!preferences.enabled)
            Toggle("Quiet hours", isOn: binding(\.quietHours))
                .disabled(!preferences.enabled)
            if preferences.enabled && preferences.quietHours {
                DatePicker("From", selection: timeBinding(\.quietStart), displayedComponents: .hourAndMinute)
                DatePicker("Until", selection: timeBinding(\.quietEnd), displayedComponents: .hourAndMinute)
            }
            Text(
                """
                Den batches updates into one alert. These choices apply only to this profile on this device; \
                the updates list still works when notifications are off.
                """
            )
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func binding(_ keyPath: WritableKeyPath<MobileFollowNotificationPreferences, Bool>) -> Binding<Bool> {
        Binding(
            get: { preferences[keyPath: keyPath] },
            set: { value in
                preferences[keyPath: keyPath] = value
                save(
                    requestPermission: keyPath == \.enabled && value,
                    reconcileQuietHours: keyPath == \.quietHours
                )
            }
        )
    }

    private func timeBinding(_ keyPath: WritableKeyPath<MobileFollowNotificationPreferences, Int>) -> Binding<Date> {
        Binding(
            get: {
                let minute = preferences[keyPath: keyPath]
                return Calendar.current.date(
                    bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()
                ) ?? Date()
            },
            set: { date in
                preferences[keyPath: keyPath] = Calendar.current.component(.hour, from: date) * 60
                    + Calendar.current.component(.minute, from: date)
                save(reconcileQuietHours: true)
            }
        )
    }

    private func save(requestPermission: Bool = false, reconcileQuietHours: Bool = false) {
        let previous = MobileFollowUpdateNotifications.preferences(for: profile)
        let current = preferences
        let restrictedKind = (previous.episodes && !current.episodes)
            || (previous.returns && !current.returns)
            || (previous.releases && !current.releases)
        let shouldRetire = !current.enabled || restrictedKind
        MobileFollowUpdateNotifications.setPreferences(current, for: profile)
        let priorTask = rescheduleTask
        priorTask?.cancel()
        if reconcileQuietHours || shouldRetire || priorTask != nil {
            rescheduleTask = Task {
                await priorTask?.value
                guard !Task.isCancelled else { return }
                if shouldRetire {
                    MobileFollowUpdateNotifications.retire(profile: profile)
                } else if reconcileQuietHours {
                    await MobileFollowUpdateNotifications.reconcileDeferredBatch(for: profile)
                }
            }
        }
        if requestPermission { Task { await MobileFollowUpdateNotifications.requestPermission() } }
    }
}
