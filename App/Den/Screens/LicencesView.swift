import SwiftUI

/// Settings › Licences: the third-party software Den ships and each one's licence text (`ThirdPartyNotice`).
struct LicencesView: View {
    var body: some View {
        SettingsScreen("Licences",
                       description: "Den is MIT licensed. It includes the open-source software below, each under its own licence.") {
            Form {
                Section {
                    ForEach(ThirdPartyNotice.all) { notice in
                        NavigationLink {
                            LicenceTextView(notice: notice)
                        } label: {
                            LabeledContent(notice.name, value: notice.licence)
                        }
                        .settingsRowInset()
                        .accessibilityIdentifier("licence_\(notice.file)")
                    }
                }
            }
        }
        .accessibilityIdentifier("licences_screen")
    }
}

/// One component's licence text. The texts are hard-wrapped plain text, so they render monospaced to keep their
/// layout, one lazy paragraph at a time (the GPL alone is ~35 KB).
struct LicenceTextView: View {
    let notice: ThirdPartyNotice

    var body: some View {
        SettingsScreen(notice.name, description: notice.licence) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(Array(notice.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                        Text(verbatim: paragraph)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, 24)
            }
            // Hold focus inside the screen so Menu pops to Licences, and let the remote scroll the text.
            .retainsFocus()
        }
        .accessibilityIdentifier("licence_text_screen")
    }
}
