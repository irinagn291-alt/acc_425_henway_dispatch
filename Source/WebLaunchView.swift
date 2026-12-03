import SwiftUI

struct NativeLaunchLink: Equatable {
    let id = UUID()
    let url: URL
}

struct WebLaunchView<Native: View>: View {
    @ViewBuilder let native: (NativeLaunchLink?) -> Native
    @State private var mode = DisplayMode.loading
    @State private var address: String?
    @State private var nativeLink: NativeLaunchLink?

    var body: some View {
        Group {
            switch mode {
            case .loading:
                ProgressView()
            case .webContent:
                if let address {
                    WebContentView(url: address, handleAppLink: openNative)
                        .preferredColorScheme(.dark)
                }
            case .nativeInterface:
                native(nativeLink)
            }
        }
        .onAppear(perform: register)
        .onOpenURL { _ = openNative($0) }
    }

    private func register() {
        guard mode == .loading else { return }
        #if DEBUG && targetEnvironment(simulator)
        let process = ProcessInfo.processInfo
        if process.arguments.contains("-ReviewScreen") || process.arguments.contains("-AppStoreScreenshots")
            || process.environment["APPSTORE_SCREENSHOTS"] == "1" {
            mode = .nativeInterface
            return
        }
        #endif
        AppConfiguration.configure(host: "https://api.hey-way-trouble-touch.pro")
        NetworkService.shared.performRegistration { result, raw in
            guard mode == .loading else { return }
            if result == .webContent, let raw {
                let candidate = raw.contains("://") ? raw : "https://" + raw
                if let url = URL(string: candidate), let scheme = url.scheme?.lowercased(),
                   ["https", "http"].contains(scheme), url.host?.isEmpty == false {
                    address = url.absoluteString
                    mode = .webContent
                    return
                }
            }
            mode = .nativeInterface
        }
    }

    private func openNative(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "henwaydispatch" else { return false }
        nativeLink = NativeLaunchLink(url: url)
        mode = .nativeInterface
        return true
    }
}
