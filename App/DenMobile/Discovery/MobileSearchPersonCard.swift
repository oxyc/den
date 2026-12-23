import DenKit
import DenLibraryClient
import SwiftUI

struct MobileSearchPersonCard: View {
    let person: Person
    let state: MobileAppState
    let library: LibraryModel
    let context: MobileContentContext

    var body: some View {
        NavigationLink {
            MobilePersonView(personID: person.id, state: state, library: library, context: context)
                .mobilePresentationRoute()
        } label: {
            VStack(spacing: 10) {
                MobileArtwork(url: TMDBImage().profile(person.profilePath, .h632), title: person.name)
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(Circle())
                    .accessibilityHidden(true)
                Text(person.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(MobileTheme.foreground)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text("Person").font(.caption).foregroundStyle(MobileTheme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(person.name), person")
        .accessibilityHint("Opens this person’s filmography")
        .accessibilityIdentifier("mobile_search_person_\(person.id.rawValue)")
    }
}
