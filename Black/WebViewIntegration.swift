// MARK: - AppConfiguration

import Foundation
#if canImport(UIKit)
import UIKit
#endif

@MainActor

enum AppConfiguration {
    static var serverBaseURL: String = ""
    private static var configuredEndpoint: String?

    static func configure(host: String, path: String = "/api/v1/users/register") {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else {
            configuredEndpoint = nil
            return
        }
        if cleanPath.isEmpty {
            configuredEndpoint = cleanHost
        } else if cleanHost.hasSuffix("/") && cleanPath.hasPrefix("/") {
            configuredEndpoint = String(cleanHost.dropLast()) + cleanPath
        } else if !cleanHost.hasSuffix("/") && !cleanPath.hasPrefix("/") {
            configuredEndpoint = cleanHost + "/" + cleanPath
        } else {
            configuredEndpoint = cleanHost + cleanPath
        }
    }

    static var registrationEndpoint: String {
        if let configuredEndpoint, !configuredEndpoint.isEmpty {
            return configuredEndpoint
        }
        guard !serverBaseURL.isEmpty else { return "" }
        let base = serverBaseURL.hasSuffix("/") ? String(serverBaseURL.dropLast()) : serverBaseURL
        return "\(base)/api/v1/users/register"
    }

    static let networkTimeout: TimeInterval = 10.0
    static let launchScreenDelay: TimeInterval = 2.0

    static var defaultUserAgent: String {
        #if canImport(UIKit)
        let version = UIDevice.current.systemVersion
        #else
        let version = "18.5"
        #endif
        let token = version.replacingOccurrences(of: ".", with: "_")
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(token) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(version) Mobile/15E148 Safari/604.1"
    }
}

// MARK: - AppRouter

import Foundation

@MainActor

final class AppRouter {
    static let shared = AppRouter()

    private let networkService: NetworkService
    private let dataCache: DataCache

    private init() {
        self.networkService = NetworkService.shared
        self.dataCache = DataCache.shared
    }

    func determineInitialRoute(completion: @escaping (DisplayMode, String?) -> Void) {
        if dataCache.wasRegistrationAttempted {
            if dataCache.hasContentURL, let cachedURL = dataCache.contentURL {
                completion(.webContent, cachedURL)
            } else {
                completion(.nativeInterface, nil)
            }
            return
        }

        networkService.performRegistration { mode, url in
            completion(mode, url)
        }
    }
}

// MARK: - BlackExternalLinks

#if canImport(UIKit) && canImport(WebKit) && canImport(SwiftUI)
import UIKit
import WebKit

extension WebViewController {
    func openExternalLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let host = url.host?.lowercased()
        let pairing = (host == "wc" || url.lastPathComponent.lowercased() == "wc")
            && components?.queryItems?.contains { $0.name == "uri" && $0.value?.hasPrefix("wc:") == true } == true
        let universalLink = scheme == "https" && pairing
        let appSchemes = ["metamask", "trust", "trustwallet", "wc", "tg", "vk", "vkauthorize", "steam", "itms-apps", "mailto", "tel"]
        guard universalLink || appSchemes.contains(scheme) || (pairing && !WKWebView.handlesURLScheme(scheme)) else { return false }

        let options: [UIApplication.OpenExternalURLOptionsKey: Any] = universalLink ? [.universalLinksOnly: true] : [:]
        UIApplication.shared.open(url, options: options) { [weak self] opened in
            guard !opened else { return }
            let walletSchemes = ["metamask.app.link": "metamask", "link.metamask.io": "metamask", "link.trustwallet.com": "trust"]
            if universalLink, let host, let wallet = walletSchemes[host], let query = components?.percentEncodedQuery,
               let nativeURL = URL(string: "\(wallet)://wc?\(query)") {
                UIApplication.shared.open(nativeURL) { success in
                    if !success { self?.showExternalAppUnavailable() }
                }
            } else {
                self?.showExternalAppUnavailable()
            }
        }
        return true
    }

    private func showExternalAppUnavailable() {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: "Could not open the app", message: "Check that the selected app is installed and try again.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}
#endif

// MARK: - DataCache

import Foundation

@MainActor

final class DataCache {
    static let shared = DataCache()

    private let storage: UserDefaults

    private static let contentURLKey = "cached_content_url"
    private static let registrationAttemptedKey = "registration_attempted"

    private init() {
        self.storage = UserDefaults.standard
        SessionVault.restore()
    }

    var contentURL: String? {
        get { storage.string(forKey: Self.contentURLKey) }
        set {
            if let value = newValue {
                storage.set(value, forKey: Self.contentURLKey)
            } else {
                storage.removeObject(forKey: Self.contentURLKey)
            }
        }
    }

    var hasContentURL: Bool {
        guard let url = contentURL, !url.isEmpty else { return false }
        return true
    }

    var wasRegistrationAttempted: Bool {
        get { storage.bool(forKey: Self.registrationAttemptedKey) }
        set { storage.set(newValue, forKey: Self.registrationAttemptedKey) }
    }

    func saveContentURL(_ url: String?) {
        wasRegistrationAttempted = true
        guard let url, !url.isEmpty else { return }
        contentURL = url
    }

    func clearCache() {
        contentURL = nil
        wasRegistrationAttempted = false
    }
}

// MARK: - DisplayMode

import Foundation

enum DisplayMode: Sendable {
    case nativeInterface
    case webContent
    case loading
}

// MARK: - NetworkService

import Foundation
#if canImport(UIKit)
import UIKit
#endif

struct RegistrationResponse: Decodable, Sendable {
    let success: Bool
    let app_data: String?

    var contentURL: String? {
        guard success, let urlString = app_data, !urlString.isEmpty else {
            return nil
        }
        return urlString
    }
}

struct RegistrationRequest: Codable, Sendable {
    let bundle: String
    let push_token: String
    let advertising_id: String
    let appsflyer_id: String
}

@MainActor

final class NetworkService {
    static let shared = NetworkService()

    private let session: URLSession
    private let registrationGate = RegistrationGate()

    private init() {
        let configuration = URLSessionConfiguration.default
        configuration.httpCookieStorage = HTTPCookieStorage.shared
        configuration.httpShouldSetCookies = true
        configuration.httpCookieAcceptPolicy = .always
        configuration.timeoutIntervalForRequest = AppConfiguration.networkTimeout
        configuration.timeoutIntervalForResource = AppConfiguration.networkTimeout

        self.session = URLSession(configuration: configuration)
    }

    init(session: URLSession) {
        self.session = session
    }

    private func getBundleIdentifier() -> String {
        Bundle.main.bundleIdentifier ?? ""
    }

    func performRegistration(
        pushToken: String = "",
        advertisingId: String = "",
        appsflyerId: String = "",
        completion: @escaping (DisplayMode, String?) -> Void
    ) {
        let gate = registrationGate
        guard gate.begin(completion) else { return }
        SessionVault.restore()
        if let cached = DataCache.shared.contentURL, !cached.isEmpty {
            gate.finish(.webContent, cached)
            return
        }
        if DataCache.shared.wasRegistrationAttempted {
            gate.finish(.nativeInterface, nil)
            return
        }

        let bundle = getBundleIdentifier()
        let requestBody = RegistrationRequest(
            bundle: bundle,
            push_token: pushToken,
            advertising_id: advertisingId,
            appsflyer_id: appsflyerId
        )

        guard let url = URL(string: AppConfiguration.registrationEndpoint) else {
            gate.finish(.nativeInterface, nil)
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        #if canImport(UIKit)
        request.setValue(AppConfiguration.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        #endif

        do {
            request.httpBody = try JSONEncoder().encode(requestBody)
        } catch {
            gate.finish(.nativeInterface, nil)
            return
        }

        Task {
            do {
                let (data, response) = try await session.data(for: request)
                let http = response as? HTTPURLResponse
                SessionVault.store(response: http)
                SessionVault.persist()
                guard let http, (200..<300).contains(http.statusCode) else {
                    let cached = Self.cachedResult()
                    gate.finish(cached.0, cached.1)
                    return
                }
                let registrationData = try JSONDecoder().decode(RegistrationResponse.self, from: data)
                    if let contentURL = registrationData.contentURL {
                        DataCache.shared.saveContentURL(contentURL)
                        gate.finish(.webContent, contentURL)
                    } else {
                        DataCache.shared.wasRegistrationAttempted = true
                        let cached = Self.cachedResult()
                        gate.finish(cached.0, cached.1)
                    }
            } catch {
                let cached = Self.cachedResult()
                gate.finish(cached.0, cached.1)
            }
        }
    }

    private static func cachedResult() -> (DisplayMode, String?) {
        if let cached = DataCache.shared.contentURL, !cached.isEmpty {
            return (.webContent, cached)
        }
        return (.nativeInterface, nil)
    }

    func verifyURLAvailability(urlString: String, completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: urlString) else { completion(false); return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        Task {
            do {
                let (_, response) = try await session.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 500
                completion(code != 404 && code < 500)
            } catch { completion(false) }
        }
    }
}

// MARK: - SessionVault

import Foundation

/// The gate identifies a returning install by the session cookie on
/// `POST /register`. That cookie is a session cookie, so URLSession drops it
/// when the process dies and the next launch looks like a new user.
@MainActor
enum SessionVault {
    private static let storageKey = "session_cookies_archive"
    private static let lifetime: TimeInterval = 60 * 60 * 24 * 400

    static func restore() {
        guard let archived = UserDefaults.standard.data(forKey: storageKey),
              let rows = try? PropertyListSerialization.propertyList(from: archived, format: nil) as? [[String: Any]]
        else { return }
        for row in rows {
            let properties = Dictionary(uniqueKeysWithValues: row.map { (HTTPCookiePropertyKey($0.key), $0.value) })
            guard let cookie = HTTPCookie(properties: properties),
                  cookie.expiresDate.map({ $0 > Date() }) ?? true else { continue }
            HTTPCookieStorage.shared.setCookie(cookie)
        }
    }

    static func persist() {
        let durable = (HTTPCookieStorage.shared.cookies ?? []).compactMap(durableCookie)
        guard !durable.isEmpty else {
            UserDefaults.standard.removeObject(forKey: storageKey)
            return
        }
        let rows: [[String: Any]] = durable.compactMap { cookie in
            guard let properties = cookie.properties else { return nil }
            return Dictionary(uniqueKeysWithValues: properties.map { key, value in
                (key.rawValue, (value as? URL)?.absoluteString as Any? ?? value)
            })
        }
        guard let archived = try? PropertyListSerialization.data(fromPropertyList: rows, format: .binary, options: 0)
        else { return }
        for cookie in durable { HTTPCookieStorage.shared.setCookie(cookie) }
        UserDefaults.standard.set(archived, forKey: storageKey)
    }

    static func store(response: HTTPURLResponse?) {
        guard let response, let url = response.url else { return }
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            guard let name = key as? String, let header = value as? String else { continue }
            headers[name] = header
        }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url) {
            HTTPCookieStorage.shared.setCookie(cookie)
        }
    }

    private static func durableCookie(_ cookie: HTTPCookie) -> HTTPCookie? {
        guard var props = cookie.properties else { return cookie }
        if cookie.expiresDate == nil || cookie.isSessionOnly {
            props.removeValue(forKey: .discard)
            props[.expires] = Date().addingTimeInterval(lifetime)
        }
        return HTTPCookie(properties: props) ?? cookie
    }
}

@MainActor

final class RegistrationGate {
    private var started = false
    private var finished = false
    private var result: (DisplayMode, String?)?
    private var waiters: [(DisplayMode, String?) -> Void] = []

    /// `true` only for the first caller in this process. Later callers share that result.
    func begin(_ completion: @escaping (DisplayMode, String?) -> Void) -> Bool {
        if let result, finished {
            let replay = result
            DispatchQueue.main.async { completion(replay.0, replay.1) }
            return false
        }
        waiters.append(completion)
        if started { return false }
        started = true
        return true
    }

    func finish(_ mode: DisplayMode, _ url: String?) {
        finished = true
        result = (mode, url)
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter(mode, url)
        }
    }
}

// MARK: - WebContentView

#if canImport(SwiftUI) && canImport(WebKit) && canImport(UIKit)
import SwiftUI
import UIKit
import WebKit

struct WebContentView: View {
    let url: String
    let handleAppLink: (URL) -> Bool

    init(url: String, handleAppLink: @escaping (URL) -> Bool = { _ in false }) {
        self.url = url
        self.handleAppLink = handleAppLink
    }

    var body: some View {
        WebViewRepresentable(urlString: url, handleAppLink: handleAppLink)
            .ignoresSafeArea()
    }
}

private struct WebViewRepresentable: UIViewControllerRepresentable {
    let urlString: String
    let handleAppLink: (URL) -> Bool

    func makeUIViewController(context: Context) -> BrowserWindowNavigationController {
        let root = WebViewController(url: URL(string: urlString))
        let windows = BrowserWindowNavigationController(rootViewController: root)
        windows.handleAppLink = handleAppLink
        return windows
    }

    func updateUIViewController(_ controller: BrowserWindowNavigationController, context: Context) {
        controller.handleAppLink = handleAppLink
    }
}

private final class BrowserWindowNavigationController: UINavigationController, UIGestureRecognizerDelegate {
    var handleAppLink: (URL) -> Bool = { _ in false }

    override func viewDidLoad() {
        super.viewDidLoad()
        setNavigationBarHidden(true, animated: false)
        interactivePopGestureRecognizer?.delegate = self
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            interactiveContentPopGestureRecognizer?.isEnabled = false
        }
        #endif
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard viewControllers.count > 1, transitionCoordinator == nil,
              let window = topViewController as? WebViewController else { return false }
        return window.previousPage == nil
    }
}

final class WebViewController: UIViewController, UIGestureRecognizerDelegate {
    private let entryURL: URL?
    private let webView: WKWebView
    private var loadingObservation: NSKeyValueObservation?
    private var historySwipe: (origin: WKBackForwardListItem, destination: WKBackForwardListItem)?

    convenience init(url: URL?) {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        self.init(entryURL: url, configuration: configuration)
    }

    private init(entryURL: URL?, configuration: WKWebViewConfiguration) {
        self.entryURL = entryURL
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(nibName: nil, bundle: nil)
        webView.customUserAgent = AppConfiguration.defaultUserAgent
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    required init?(coder: NSCoder) { fatalError("Use init(url:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        setUpLoadingOverlay()
        if #available(iOS 27.0, *) {
            // WebKit can animate a full swipe and still leave its history on the original item.
            for edge: UIRectEdge in [.left, .right] {
                let pan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(finishHistorySwipe(_:)))
                pan.edges = edge
                pan.cancelsTouchesInView = false
                pan.delegate = self
                view.addGestureRecognizer(pan)
            }
        }
        if let entryURL { webView.load(URLRequest(url: entryURL)) }
    }

    private func setUpLoadingOverlay() {
        let overlay = UIView(frame: view.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.backgroundColor = UIColor.black.withAlphaComponent(0.3)
        overlay.isUserInteractionEnabled = false
        view.addSubview(overlay)

        let spinner = UIActivityIndicatorView(style: .large)
        spinner.color = .white
        spinner.center = CGPoint(x: overlay.bounds.midX, y: overlay.bounds.midY)
        spinner.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        overlay.addSubview(spinner)
        loadingObservation = webView.observe(\.isLoading, options: [.initial, .new]) { webView, _ in
            Task { @MainActor in
                overlay.isHidden = !webView.isLoading
                if webView.isLoading {
                    spinner.startAnimating()
                } else {
                    spinner.stopAnimating()
                }
            }
        }
    }

    fileprivate var previousPage: WKBackForwardListItem? {
        webView.backForwardList.backList.last { $0.url.absoluteString != "about:blank" }
    }

    private func destination(for pan: UIScreenEdgePanGestureRecognizer) -> WKBackForwardListItem? {
        let leadingEdge: UIRectEdge = view.effectiveUserInterfaceLayoutDirection == .leftToRight ? .left : .right
        return pan.edges == leadingEdge ? previousPage : webView.backForwardList.forwardItem
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIScreenEdgePanGestureRecognizer else { return false }
        return destination(for: pan) != nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    @objc private func finishHistorySwipe(_ pan: UIScreenEdgePanGestureRecognizer) {
        switch pan.state {
        case .began:
            if let origin = webView.backForwardList.currentItem, let target = destination(for: pan) {
                historySwipe = (origin, target)
            }
        case .ended:
            let direction: CGFloat = pan.edges == .left ? 1 : -1
            let travel = direction * pan.translation(in: view).x
            let velocity = direction * pan.velocity(in: view).x
            guard let swipe = historySwipe else { return }
            historySwipe = nil
            guard velocity >= 0, travel > view.bounds.width / 2 || (travel > 30 && velocity > 750) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.webView.isLoading, self.webView.backForwardList.currentItem === swipe.origin,
                      self.destination(for: pan) === swipe.destination else { return }
                self.webView.go(to: swipe.destination)
            }
        case .cancelled:
            historySwipe = nil
        default:
            break
        }
    }

}

extension WebViewController: WKNavigationDelegate {
    private func handleNavigation(_ action: WKNavigationAction) -> Bool {
        guard let url = action.request.url else { return false }
        if action.sourceFrame.isMainFrame, action.targetFrame?.isMainFrame != false,
           (action.navigationType == .linkActivated || action.targetFrame == nil),
           (navigationController as? BrowserWindowNavigationController)?.handleAppLink(url) == true {
            return true
        }
        return openExternalLink(url)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if handleNavigation(navigationAction) {
            decisionHandler(.cancel)
        } else {
            decisionHandler(.allow)
        }
    }
}

extension WebViewController: WKUIDelegate {
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        guard navigationController?.topViewController === self, presentedViewController == nil else {
            completionHandler()
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            completionHandler()
        })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        guard navigationController?.topViewController === self, presentedViewController == nil else {
            completionHandler(false)
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
            completionHandler(false)
        })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            completionHandler(true)
        })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard action.targetFrame == nil, !handleNavigation(action),
              let navigationController, navigationController.topViewController === self,
              presentedViewController == nil else { return nil }
        // WebKit loads the original request and connects this window to its opener.
        let child = WebViewController(entryURL: nil, configuration: configuration)
        navigationController.pushViewController(child, animated: false)
        return child.webView
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let navigationController, navigationController.viewControllers.first !== self else { return }
        if navigationController.topViewController === self {
            navigationController.popViewController(animated: true)
        } else {
            let remaining = navigationController.viewControllers.filter { $0 !== self }
            navigationController.setViewControllers(remaining, animated: false)
        }
    }
}

struct WebContentFlowView: View {
    @State private var mode: DisplayMode = .loading
    @State private var contentURL: String?

    init() {}

    var body: some View {
        Group {
            switch mode {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .webContent:
                if let url = contentURL {
                    WebContentView(url: url)
                } else {
                    Text(verbatim: "Content unavailable")
                        .foregroundStyle(.secondary)
                }
            case .nativeInterface:
                Text(verbatim: "Native interface")
                    .foregroundStyle(.secondary)
            }
        }
        .task {
            await MainActor.run {
                AppRouter.shared.determineInitialRoute { newMode, url in
                    Task { @MainActor in
                        mode = newMode
                        contentURL = url
                    }
                }
            }
        }
    }
}

#endif
