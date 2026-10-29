import UIKit
import UniformTypeIdentifiers

/// Logs only in DEBUG builds. Release ship-builds do not write share-extension
/// diagnostics (which previously included full shared URLs) to the unified
/// system log.
@inline(__always)
private func debugLog(_ message: @autoclosure () -> String) {
    #if DEBUG
    print(message())
    #endif
}

/// The extension's principal class. It only hosts `ShareViewController` in a system
/// `UINavigationController`, so the bar is placed (and, on iPhone Duo, oriented) by the
/// system and its safe areas come from UIKit instead of a hand-built, top-pinned bar.
final class ShareNavigationController: UINavigationController {
    // The extension host may create the principal class through either initializer,
    // so both install the content controller.
    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        setViewControllers([ShareViewController()], animated: false)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setViewControllers([ShareViewController()], animated: false)
    }
}

class ShareViewController: UIViewController {
    private var websiteDomain: String?
    private var titleLabel: UILabel!
    private var descriptionLabel: UILabel!

    /// The extension context is injected into the principal class (the navigation
    /// controller); fall back to it explicitly rather than relying on ancestor lookup.
    private var hostContext: NSExtensionContext? {
        extensionContext ?? navigationController?.extensionContext
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
        extractWebsiteDomain()
    }
    
    private func setupUI() {
        view.backgroundColor = UIColor.systemBackground
        
        // Title and buttons live on the navigation item; the navigation controller
        // owns the bar, so there is no manual bar layout or padding.
        navigationItem.title = "Create Email Alias"
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "Cancel", style: .plain, target: self, action: #selector(cancelTapped))
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Create", style: .done, target: self, action: #selector(createTapped))
        
        // Main content
        let stackView = UIStackView()
        stackView.axis = .vertical
        stackView.spacing = 20
        stackView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stackView)
        
        // Title label
        titleLabel = UILabel()
        titleLabel.text = "Creating email alias..."
        titleLabel.font = UIFont.systemFont(ofSize: 20, weight: .medium)
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 0
        stackView.addArrangedSubview(titleLabel)
        
        // Description label
        descriptionLabel = UILabel()
        descriptionLabel.text = "This will open Ghost Mail to create a new email alias."
        descriptionLabel.font = UIFont.systemFont(ofSize: 16)
        descriptionLabel.textColor = UIColor.secondaryLabel
        descriptionLabel.textAlignment = .center
        descriptionLabel.numberOfLines = 0
        stackView.addArrangedSubview(descriptionLabel)
        
        // Readable content guide: derived from the safe area and layout margins, so the
        // text stays clear of asymmetric insets (status area, vertical bar) and keeps a
        // comfortable measure on wide displays. Centered in the area below the bar.
        let readable = view.readableContentGuide
        NSLayoutConstraint.activate([
            stackView.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            stackView.leadingAnchor.constraint(equalTo: readable.leadingAnchor, constant: 24),
            stackView.trailingAnchor.constraint(equalTo: readable.trailingAnchor, constant: -24)
        ])
    }
    
    @objc private func cancelTapped() {
        completeRequest()
    }
    
    @objc private func createTapped() {
        debugLog("[GhostMailShareExt] createTapped")
        handleInputAndOpenHostApp()
    }

    private func extractWebsiteDomain() {
        guard let extensionItem = hostContext?.inputItems.first as? NSExtensionItem else { return }
        let providers = extensionItem.attachments ?? []
        
        if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }) {
            provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                let url = (item as? URL) ?? (item as? NSURL) as URL?
                if let host = url?.host {
                    var domain = host.lowercased()
                    if domain.hasPrefix("www.") { domain.removeFirst(4) }
                    DispatchQueue.main.async {
                        self.websiteDomain = domain
                        self.titleLabel.text = "Create alias for \(domain)"
                        self.descriptionLabel.text = "This will create a new email alias for \(domain) in Ghost Mail."
                    }
                } else {
                    DispatchQueue.main.async {
                        self.titleLabel.text = "Create new email alias"
                        self.descriptionLabel.text = "This will open Ghost Mail to create a new email alias."
                    }
                }
            }
        } else {
            DispatchQueue.main.async {
                self.titleLabel.text = "Create new email alias"
                self.descriptionLabel.text = "This will open Ghost Mail to create a new email alias."
            }
        }
    }

    private func handleInputAndOpenHostApp() {
        debugLog("[GhostMailShareExt] handleInputAndOpenHostApp start")
        guard let extensionItem = self.hostContext?.inputItems.first as? NSExtensionItem else {
            debugLog("[GhostMailShareExt] No extension item")
            completeRequest()
            return
        }
        let providers = extensionItem.attachments ?? []
        debugLog("[GhostMailShareExt] attachments count=\(providers.count)")
        if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }) {
            debugLog("[GhostMailShareExt] Found URL provider")
            provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                let url = (item as? URL) ?? (item as? NSURL) as URL?
                self.openHostApp(with: url)
            }
        } else if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) }) {
            debugLog("[GhostMailShareExt] Found plain text provider")
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                let text = item as? String
                let url = text.flatMap { URL(string: $0) }
                self.openHostApp(with: url)
            }
        } else {
            debugLog("[GhostMailShareExt] No suitable provider, opening without URL")
            self.openHostApp(with: nil)
        }
    }

    private func openHostApp(with url: URL?) {
        var components = URLComponents()
        components.scheme = "ghostmail"
        components.host = "create"
        if let u = url?.absoluteString, !u.isEmpty {
            components.queryItems = [URLQueryItem(name: "url", value: u)]
        }
        guard let openURL = components.url else {
            debugLog("[GhostMailShareExt] Failed to build deep link")
            completeRequest()
            return
        }
        DispatchQueue.main.async {
            self.hostContext?.open(openURL, completionHandler: { success in
                debugLog("[GhostMailShareExt] extensionContext open success=\(success)")
                if !success {
                    self.openViaResponderChain(openURL)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    self.completeRequest()
                }
            })
        }
    }

    // Fallback when `extensionContext.open(_:completionHandler:)` reports
    // `success: false` (a long-standing behavior for Share Extensions when the
    // host app isn't already running). Walk the responder chain to find the
    // `UIApplication` instance and invoke its non-deprecated
    // `openURL:options:completionHandler:` IMP directly via the Obj-C runtime.
    //
    // The class check is load-bearing: `UIScene` exposes a same-named selector
    // whose second argument is a `UISceneOpenExternalURLOptions` *object*
    // rather than an `NSDictionary`. Hitting UIScene first and feeding it a
    // dictionary crashes inside UIKit with
    // `-[__NSDictionary universalLinksOnly]` unrecognized selector. The
    // legacy single-arg `openURL:` selector is also no longer usable — iOS
    // logs "BUG IN CLIENT OF UIKIT" and force-returns NO for it.
    private func openViaResponderChain(_ url: URL) {
        guard let appClass = NSClassFromString("UIApplication") else {
            debugLog("[GhostMailShareExt] responder fallback: UIApplication class missing")
            return
        }
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        typealias OpenURLFn = @convention(c) (NSObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
        var responder: UIResponder? = self
        while let current = responder {
            if current.isKind(of: appClass), current.responds(to: selector) {
                debugLog("[GhostMailShareExt] responder fallback: invoking UIApplication.openURL:options:completionHandler:")
                let target = current as NSObject
                let imp = target.method(for: selector)
                let fn = unsafeBitCast(imp, to: OpenURLFn.self)
                fn(target, selector, url as NSURL, [:] as NSDictionary, nil)
                return
            }
            responder = current.next
        }
        debugLog("[GhostMailShareExt] responder fallback: UIApplication not found in responder chain")
    }

    private func completeRequest() {
        self.hostContext?.completeRequest(returningItems: [], completionHandler: nil)
    }
}
