import DenLibraryClient
import Observation
import SwiftUI

@MainActor
@Observable
final class MobileProfilePresentation {
    var isPresented = false
}

private struct MobileProfilePresenterModifier: ViewModifier {
    let session: PairedLibrarySession?
    @Bindable var presentation: MobileProfilePresentation
    @Environment(\.locale) private var locale

    func body(content: Content) -> some View {
        content
            .popover(isPresented: isPresented) {
                if let session = eligibleSession {
                    NavigationStack {
                        MobileProfileSelectionView(session: session, presentation: .switcher) {
                            presentation.isPresented = false
                        }
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(MobileLocalization.string("Done", locale: locale)) {
                                    presentation.isPresented = false
                                }
                            }
                        }
                    }
                    .frame(idealWidth: 680, idealHeight: 560)
                    .presentationCompactAdaptation(.sheet)
                }
            }
    }

    private var eligibleSession: PairedLibrarySession? {
        guard let session, session.status == .ready,
              session.activeProfile != nil, !session.profileChoices.isEmpty else { return nil }
        return session
    }

    private var isPresented: Binding<Bool> {
        Binding(
            get: { presentation.isPresented && eligibleSession != nil },
            set: { presentation.isPresented = $0 && eligibleSession != nil }
        )
    }
}

extension View {
    func mobileProfilePresenter(session: PairedLibrarySession?, presentation: MobileProfilePresentation) -> some View {
        modifier(MobileProfilePresenterModifier(session: session, presentation: presentation))
    }
}
