import SwiftUI

/// Full-screen update gate (CC-09): shown when den-edge reports the running version is below the
/// minimum supported. Blocks the app until updated.
struct UpdateGateView: View {
    var body: some View {
        ZStack {
            Color.black.opacity(0.92).ignoresSafeArea()
            VStack(spacing: 24) {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 90)).foregroundStyle(.tint)
                    .accessibilityHidden(true)   // decorative — the heading below says the same thing
                Text("Update Den").font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                // Den is sideloaded, not distributed through the App Store, so pointing there would send
                // the user somewhere the app doesn't exist. Installing a newer build is what unblocks this.
                Text("This version is no longer supported. Install a newer build of Den to continue.")
                    .font(.title3).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 760)
            }
            .padding(60)
        }
    }
}
