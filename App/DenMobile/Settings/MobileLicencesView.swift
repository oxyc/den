import SwiftUI

/// The About section's Terms of Use and Licences rows.
struct MobileLegalLinks: View {
    var body: some View {
        NavigationLink {
            MobileTermsView()
        } label: {
            Label("Terms of Use", systemImage: "doc.text")
        }
        .accessibilityIdentifier("mobile_terms_link")
        NavigationLink {
            MobileLicencesView()
        } label: {
            Label("Licences", systemImage: "doc.plaintext")
        }
        .accessibilityIdentifier("mobile_licences_link")
    }
}

/// Settings › About › Licences: the third-party software Den ships and each one's licence text (`ThirdPartyNotice`).
struct MobileLicencesView: View {
    var body: some View {
        List {
            Section {
                ForEach(ThirdPartyNotice.all) { notice in
                    NavigationLink {
                        MobileLicenceTextView(notice: notice)
                    } label: {
                        LabeledContent(notice.name, value: notice.licence)
                    }
                    .accessibilityIdentifier("mobile_licence_\(notice.file)")
                }
            } footer: {
                Text("Den is MIT licensed. It includes the open-source software above, each under its own licence.")
            }
        }
        .navigationTitle("Licences")
    }
}

/// One component's licence text, monospaced to keep the hard-wrapped layout, one lazy paragraph at a time.
struct MobileLicenceTextView: View {
    let notice: ThirdPartyNotice

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(Array(notice.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                    Text(verbatim: paragraph)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
        }
        .navigationTitle(notice.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}
