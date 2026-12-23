import DenKit
import DenLibraryClient
import SwiftUI

/// The touch-first view of the encrypted household device directory.
///
/// The session owns mutations and transport. This view only renders its display-safe projection, so play keys,
/// pending addon URLs, and unknown wire fields never cross into SwiftUI state.
struct MobileDevicesView: View {
    let state: MobileAppState
    let session: PairedLibrarySession
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var selectedDevice: LibraryDeviceDirectory.Device?
    @State private var pendingRemoval: LibraryDeviceDirectory.Device?
    @State private var actionNotice: String?

    var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                HStack(spacing: 0) {
                    deviceList
                        .frame(minWidth: 320, idealWidth: 380, maxWidth: 440)
                    Divider()
                    detailPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                deviceList
            }
        }
        .navigationTitle("Linked Devices")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: compactSelection) { device in
            NavigationStack {
                MobileDeviceDetailView(session: session, deviceID: device.id, dismissOnRemoval: true) {
                    selectedDevice = nil
                }
            }
        }
        .confirmationDialog(
            "Remove this device from the list?",
            isPresented: isConfirmingRemoval,
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { device in
            Button("Remove \(deviceName(device))", role: .destructive) {
                Task { await remove(device) }
            }
        } message: { device in
            Text("\(deviceName(device)) may return if it still has the household key. This does not revoke access.")
        }
        .task {
            if horizontalSizeClass == .regular, selectedDevice == nil {
                selectedDevice = session.devices.first
            }
        }
    }

    private var deviceList: some View {
        List(selection: regularSelection) {
            if let actionNotice {
                Section {
                    Label(actionNotice, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(MobileTheme.accent)
                }
            }

            Section {
                if session.devices.isEmpty {
                    ContentUnavailableView(
                        "No devices yet",
                        systemImage: "rectangle.connected.to.line.below",
                        description: Text("Pull to refresh the encrypted household directory.")
                    )
                } else {
                    ForEach(session.devices) { device in
                        let presentation = LibraryDevicePresentation(
                            device: device, localDeviceID: session.localDeviceID
                        )
                        Button {
                            selectedDevice = device
                        } label: {
                            MobileDeviceRow(presentation: presentation)
                        }
                        .buttonStyle(.plain)
                        .tag(device.id)
                        .contextMenu {
                            if session.canManageDevices, presentation.canRemove {
                                Button("Remove from list", systemImage: "trash", role: .destructive) {
                                    pendingRemoval = device
                                }
                            }
                        }
                        .swipeActions {
                            if session.canManageDevices, presentation.canRemove {
                                Button("Remove", systemImage: "trash", role: .destructive) {
                                    pendingRemoval = device
                                }
                            }
                        }
                        .accessibilityIdentifier("household_device_\(device.id)")
                    }
                }
            } header: {
                Text("Your household")
            } footer: {
                Text("This list syncs through your encrypted Den library on web, TVs, iPhone, and iPad.")
            }

            if session.canManageDevices {
                Section("Security") {
                    NavigationLink {
                        MobileLibraryKeyRotationView(state: state, session: session)
                    } label: {
                        Label("Reset Library Key", systemImage: "key.horizontal")
                    }
                    .accessibilityIdentifier("mobile_reset_library_key_link")
                }
            }
        }
        .refreshable { await session.synchronize() }
        .toolbar {
            if session.canManageDevices, let recovery = session.recoveryCodes() {
                ToolbarItem(placement: .secondaryAction) {
                    NavigationLink {
                        MobileRecoveryCodeView(
                            service: recovery,
                            authorizationID: session.recoveryAuthorizationID ?? ""
                        )
                    } label: {
                        Label("Recovery Code", systemImage: "key.viewfinder")
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await session.synchronize() }
                }
            }
        }
    }

    @ViewBuilder private var detailPane: some View {
        if let selectedDevice,
           session.devices.contains(where: { $0.id == selectedDevice.id }) {
            MobileDeviceDetailView(session: session, deviceID: selectedDevice.id, dismissOnRemoval: false) {
                self.selectedDevice = session.devices.first
            }
        } else {
            ContentUnavailableView("Select a device", systemImage: "rectangle.connected.to.line.below")
        }
    }

    private var compactSelection: Binding<LibraryDeviceDirectory.Device?> {
        Binding(
            get: { horizontalSizeClass == .regular ? nil : selectedDevice },
            set: { selectedDevice = $0 }
        )
    }

    private var regularSelection: Binding<String?> {
        Binding(
            get: { horizontalSizeClass == .regular ? selectedDevice?.id : nil },
            set: { id in selectedDevice = session.devices.first { $0.id == id } }
        )
    }

    private var isConfirmingRemoval: Binding<Bool> {
        Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } }
        )
    }

    private func remove(_ device: LibraryDeviceDirectory.Device) async {
        let removed = await session.removeDevice(device.id)
        if removed {
            actionNotice = nil
            if selectedDevice?.id == device.id { selectedDevice = session.devices.first }
        } else {
            actionNotice = "That device could not be removed. Refresh and try again."
        }
        pendingRemoval = nil
    }

    private func deviceName(_ device: LibraryDeviceDirectory.Device) -> String {
        let trimmed = device.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Unnamed device" : trimmed
    }
}

private struct MobileDeviceRow: View {
    let presentation: LibraryDevicePresentation

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(MobileTheme.accent)
                .frame(width: 42, height: 42)
                .background(MobileTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(name).font(.headline)
                    if isCurrent {
                        Text("This device")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(MobileTheme.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(MobileTheme.accent.opacity(0.14), in: Capsule())
                    }
                }
                Text(summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Opens device details")
    }

    private var device: LibraryDeviceDirectory.Device { presentation.device }
    private var isCurrent: Bool { presentation.isCurrent }
    private var name: String {
        let trimmed = device.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Unnamed device" : trimmed
    }
    private var symbol: String {
        presentation.category.symbol
    }
    private var summary: String {
        var parts = [presentation.category.displayName]
        if let seen = device.seen { parts.append("seen \(seen.formatted(.relative(presentation: .named)))") }
        if device.pendingCount > 0 { parts.append("\(device.pendingCount) pending") }
        return parts.joined(separator: " · ")
    }
    private var accessibilityValue: String {
        isCurrent ? "This device, \(summary)" : summary
    }
}

private struct MobileDeviceDetailView: View {
    let session: PairedLibrarySession
    let deviceID: String
    let dismissOnRemoval: Bool
    let onRemoved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var isConfirmingRemoval = false
    @State private var actionNotice: String?
    @State private var isRenaming = false

    var body: some View {
        Group {
            if let device {
                let presentation = LibraryDevicePresentation(device: device, localDeviceID: session.localDeviceID)
                Form {
                    Section {
                        VStack(spacing: 12) {
                            Image(systemName: presentation.category.symbol)
                                .font(.system(size: 44))
                                .foregroundStyle(MobileTheme.accent)
                                .accessibilityHidden(true)
                            Text(displayName(device)).font(.title2.bold())
                            if isCurrent {
                                Text("This device")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(MobileTheme.accent)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }

                    if isCurrent, session.canManageDevices {
                        Section("Name everywhere") {
                            TextField("Device name", text: $name)
                                .textInputAutocapitalization(.words)
                                .submitLabel(.done)
                                .onSubmit { rename() }
                            Button("Save name") { rename() }
                                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isRenaming)
                        }
                    }

                    Section("Details") {
                        LabeledContent("Type", value: presentation.category.displayName)
                        if let seen = device.seen {
                            LabeledContent("Last seen", value: seen.formatted(date: .abbreviated, time: .shortened))
                        }
                        if device.pendingCount > 0 {
                            LabeledContent("Pending approvals", value: device.pendingCount, format: .number)
                        }
                        if presentation.supportsPlaybackControl {
                            Label("Remote control supported", systemImage: "play.tv")
                        }
                    }

                    if !isCurrent, session.canManageDevices {
                        Section {
                            Button("Remove from list", systemImage: "trash", role: .destructive) {
                                isConfirmingRemoval = true
                            }
                        } footer: {
                            Text("Removing an entry does not revoke its household key. It may return when that device reconnects.")
                        }
                    }

                    if let actionNotice {
                        Section { Label(actionNotice, systemImage: "exclamationmark.triangle.fill") }
                    }
                }
                .onAppear { name = displayName(device) }
            } else {
                ContentUnavailableView("Device no longer available", systemImage: "questionmark.square.dashed")
            }
        }
        .navigationTitle("Device")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Remove this device from the list?", isPresented: $isConfirmingRemoval) {
            Button("Remove Device", role: .destructive) {
                Task {
                    if await session.removeDevice(deviceID) {
                        onRemoved()
                        if dismissOnRemoval { dismiss() }
                    } else {
                        actionNotice = "That device could not be removed. Refresh and try again."
                    }
                }
            }
        } message: {
            Text("This does not revoke access. The device may return when it reconnects.")
        }
    }

    private var device: LibraryDeviceDirectory.Device? { session.devices.first { $0.id == deviceID } }
    private var isCurrent: Bool { deviceID == session.localDeviceID }

    private func displayName(_ device: LibraryDeviceDirectory.Device) -> String {
        let trimmed = device.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Unnamed device" : trimmed
    }

    private func rename() {
        let proposed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !proposed.isEmpty, !isRenaming else { return }
        isRenaming = true
        Task {
            let renamed = await session.renameLocalDevice(proposed)
            isRenaming = false
            actionNotice = renamed ? nil : "That name could not be saved. Refresh and try again."
        }
    }
}

private extension LibraryDevicePresentation.Category {
    var symbol: String {
        switch self {
        case .television: "appletv"
        case .phone: "iphone.gen3"
        case .tablet: "ipad.gen2"
        case .computer: "laptopcomputer"
        case .browser: "globe"
        }
    }

    var displayName: String {
        switch self {
        case .television: "TV"
        case .phone: "Phone"
        case .tablet: "Tablet"
        case .computer: "Computer"
        case .browser: "Browser"
        }
    }
}
