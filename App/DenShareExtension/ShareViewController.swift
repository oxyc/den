import UIKit
import UniformTypeIdentifiers

@MainActor
final class ShareViewController: UIViewController {
    enum SharedItem {
        case url(URL)
        case plainText(String)
    }

    private enum Phase {
        case loading
        case opening
        case failed
        case finished
    }

    private let spinner = UIActivityIndicatorView(style: .large)
    private let failureView = UIStackView()
    private let failureTitle = UILabel()
    private let failureMessage = UILabel()
    private let suppliedItemLoader: (@MainActor () async -> SharedItem?)?
    private let suppliedOpen: (@MainActor (URL, @escaping @Sendable (Bool) -> Void) -> Void)?
    private let suppliedComplete: (@MainActor () -> Void)?
    private let suppliedCancel: (@MainActor (Error) -> Void)?

    private var phase = Phase.loading
    private var query: String?
    private var nextAttemptID = 0
    private var activeAttemptID: Int?
    private var didInstallFailureView = false

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        suppliedItemLoader = nil
        suppliedOpen = nil
        suppliedComplete = nil
        suppliedCancel = nil
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
    }

    required init?(coder: NSCoder) {
        suppliedItemLoader = nil
        suppliedOpen = nil
        suppliedComplete = nil
        suppliedCancel = nil
        super.init(coder: coder)
    }

    /// The extension target and the mobile integration tests compile this same controller. Injecting the item and
    /// open boundaries lets tests control system outcomes while URL interpretation, URL construction, UI actions,
    /// retry retention, and lifecycle fencing continue through the production implementation.
    init(
        loadItem: @escaping @MainActor () async -> SharedItem?,
        open: @escaping @MainActor (URL, @escaping @Sendable (Bool) -> Void) -> Void,
        complete: @escaping @MainActor () -> Void,
        cancel: @escaping @MainActor (Error) -> Void
    ) {
        suppliedItemLoader = loadItem
        suppliedOpen = open
        suppliedComplete = complete
        suppliedCancel = cancel
        super.init(nibName: nil, bundle: nil)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        installSpinner()
        showOpening()
        Task { @MainActor [weak self] in await self?.sendToDen() }
    }

    private func installSpinner() {
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.accessibilityLabel = String(localized: "Opening Den")
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    private func installFailureView() {
        guard !didInstallFailureView else { return }
        didInstallFailureView = true

        let icon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle.fill"))
        icon.tintColor = .systemOrange
        icon.contentMode = .scaleAspectFit
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 34)

        failureTitle.text = String(localized: "Den Couldn’t Open")
        failureTitle.font = .preferredFont(forTextStyle: .title2)
        failureTitle.adjustsFontForContentSizeCategory = true
        failureTitle.textAlignment = .center
        failureTitle.accessibilityIdentifier = "share_open_failure_title"
        failureTitle.accessibilityTraits.insert(.header)

        failureMessage.text = String(localized: "Den couldn’t open the shared item. Try again, or cancel to return to the app you were sharing from.")
        failureMessage.font = .preferredFont(forTextStyle: .body)
        failureMessage.adjustsFontForContentSizeCategory = true
        failureMessage.textAlignment = .center
        failureMessage.numberOfLines = 0
        failureMessage.accessibilityIdentifier = "share_open_failure_message"

        var retryConfiguration = UIButton.Configuration.filled()
        retryConfiguration.title = String(localized: "Try Again")
        let retry = UIButton(configuration: retryConfiguration)
        retry.accessibilityIdentifier = "share_open_retry"
        retry.addTarget(self, action: #selector(retryOpen), for: .touchUpInside)

        var cancelConfiguration = UIButton.Configuration.plain()
        cancelConfiguration.title = String(localized: "Cancel")
        let cancel = UIButton(configuration: cancelConfiguration)
        cancel.accessibilityIdentifier = "share_open_cancel"
        cancel.addTarget(self, action: #selector(cancelSharing), for: .touchUpInside)

        failureView.axis = .vertical
        failureView.alignment = .fill
        failureView.spacing = 16
        failureView.translatesAutoresizingMaskIntoConstraints = false
        failureView.accessibilityIdentifier = "share_open_failure"
        [icon, failureTitle, failureMessage, retry, cancel].forEach(failureView.addArrangedSubview)
        view.addSubview(failureView)

        NSLayoutConstraint.activate([
            failureView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            failureView.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor, constant: 16),
            failureView.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor, constant: -16),
        ])
    }

    private func sendToDen() async {
        if let suppliedItemLoader {
            if let item = await suppliedItemLoader() {
                accept(item)
            } else {
                cancelUnreadableItem()
            }
            return
        }

        let providers = extensionContext?.inputItems
            .compactMap { $0 as? NSExtensionItem }
            .flatMap { $0.attachments ?? [] } ?? []
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
               let value = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier),
               let url = value as? URL {
                accept(.url(url))
                return
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
               let value = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier),
               let text = value as? String {
                accept(.plainText(text))
                return
            }
        }
        cancelUnreadableItem()
    }

    private func accept(_ item: SharedItem) {
        switch item {
        case .url(let url): beginOpening(query: searchText(for: url))
        case .plainText(let text): beginOpening(query: text)
        }
    }

    private func cancelUnreadableItem() {
        finishCancellation(NSError(
            domain: "fi.oxy.den.share", code: 1,
            userInfo: [NSLocalizedDescriptionKey: String(localized: "Den could not read the shared item.")]
        ))
    }

    private func beginOpening(query: String) {
        guard phase == .loading else { return }
        self.query = query
        openDen()
    }

    @objc private func retryOpen() {
        guard phase == .failed else { return }
        openDen()
    }

    private func openDen() {
        guard let query, phase == .loading || phase == .failed else { return }
        var components = URLComponents()
        components.scheme = "den"
        components.host = "search"
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = components.url else {
            showFailure()
            return
        }

        phase = .opening
        nextAttemptID &+= 1
        let attemptID = nextAttemptID
        activeAttemptID = attemptID
        showOpening()
        performOpen(url) { [weak self] opened in
            Task { @MainActor in self?.handleOpen(opened, attemptID: attemptID) }
        }
    }

    private func performOpen(_ url: URL, completion: @escaping @Sendable (Bool) -> Void) {
        if let suppliedOpen {
            suppliedOpen(url, completion)
        } else if let extensionContext {
            extensionContext.open(url, completionHandler: completion)
        } else {
            completion(false)
        }
    }

    private func handleOpen(_ opened: Bool, attemptID: Int) {
        guard phase == .opening, activeAttemptID == attemptID else { return }
        activeAttemptID = nil
        if opened {
            phase = .finished
            spinner.stopAnimating()
            if let suppliedComplete {
                suppliedComplete()
            } else {
                extensionContext?.completeRequest(returningItems: nil)
            }
        } else {
            phase = .failed
            showFailure()
        }
    }

    private func showOpening() {
        failureView.isHidden = true
        spinner.isHidden = false
        spinner.startAnimating()
    }

    private func showFailure() {
        phase = .failed
        activeAttemptID = nil
        spinner.stopAnimating()
        spinner.isHidden = true
        installFailureView()
        failureView.isHidden = false
        UIAccessibility.post(notification: .screenChanged, argument: failureTitle)
    }

    @objc private func cancelSharing() {
        finishCancellation(NSError(
            domain: NSCocoaErrorDomain, code: NSUserCancelledError,
            userInfo: [NSLocalizedDescriptionKey: String(localized: "Sharing to Den was cancelled.")]
        ))
    }

    private func finishCancellation(_ error: Error) {
        guard phase != .finished else { return }
        phase = .finished
        activeAttemptID = nil
        spinner.stopAnimating()
        if let suppliedCancel {
            suppliedCancel(error)
        } else {
            extensionContext?.cancelRequest(withError: error)
        }
    }

    private func searchText(for url: URL) -> String {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        for name in ["title", "q", "query"] {
            if let value = components?.queryItems?.first(where: { $0.name == name })?.value,
               !value.isEmpty { return value }
        }
        let tail = url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return tail.count > 2 ? tail : url.absoluteString
    }
}
