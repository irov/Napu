#if !NAPU_APP_STORE
import AppKit
import ObjectiveC

/// The part of Sparkle's `SPUStandardUpdaterController` that Napu calls. Sparkle is loaded only when it is needed, so
/// Napu does not link it and reaches the class through this protocol, which `Updates.loadSparkle` adds to it.
@objc private protocol SparkleUpdaterController: NSObjectProtocol {
    @objc(initWithStartingUpdater:updaterDelegate:userDriverDelegate:)
    init(startingUpdater: Bool, updaterDelegate: AnyObject?, userDriverDelegate: AnyObject?)
    @objc(checkForUpdates:)
    func checkForUpdates(_ sender: Any?)
    @objc var updater: NSObject { get }
}

/// Napu ▸ Check for Updates…, through Sparkle. The feed and the public EdDSA key that signs updates come from the build
/// settings `NAPU_UPDATE_FEED_URL` and `NAPU_UPDATE_PUBLIC_KEY`, which Info.plist passes on as `SUFeedURL` and
/// `SUPublicEDKey`. Until a release sets both, Sparkle is not even loaded and the menu item stays hidden. Sparkle asks
/// at the second launch before it checks on its own, so Napu contacts the feed only after the person agrees or chooses
/// Check for Updates (AGENTS.md, “Updates with Sparkle”).
///
/// Sparkle is embedded but not linked, and loaded from the app's Frameworks folder when updates are on. Linked, it
/// loaded at every launch: an ad hoc build with the hardened runtime then failed to start, and `napu` with it, because
/// library validation refuses a framework without the app's Team ID; and `xcodebuild test` loaded Sparkle's copy
/// outside the app, which the test host could not read in a project on the Desktop.
@MainActor
final class Updates {
    private let controller: SparkleUpdaterController?

    nonisolated static func isConfigured(_ info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> Bool {
        let feed = (info["SUFeedURL"] as? String).flatMap(URL.init(string:))
        let key = info["SUPublicEDKey"] as? String ?? ""
        return feed?.scheme == "https" && !key.isEmpty
    }

    /// Sparkle's updater controller class from the embedded framework, or `nil` when it cannot be loaded, for
    /// example when a build signed without a Team ID uses the hardened runtime.
    fileprivate static func loadSparkle(from frameworks: URL? = Bundle.main.privateFrameworksURL) -> (any SparkleUpdaterController.Type)? {
        guard let url = frameworks?.appendingPathComponent("Sparkle.framework"), let bundle = Bundle(url: url) else { return nil }
        do {
            try bundle.loadAndReturnError()
        } catch {
            NSLog("Napu: Sparkle could not be loaded, so updates are off: %@", error.localizedDescription)
            return nil
        }
        guard let type = NSClassFromString("SPUStandardUpdaterController"),
              ["initWithStartingUpdater:updaterDelegate:userDriverDelegate:", "checkForUpdates:", "updater"]
                .allSatisfy({ class_getInstanceMethod(type, NSSelectorFromString($0)) != nil })
        else { return nil }
        class_addProtocol(type, SparkleUpdaterController.self)
        return type as? any SparkleUpdaterController.Type
    }

    /// Whether the embedded Sparkle loads and answers the calls Napu makes, with an updater that is not started and so
    /// contacts nothing; for tests.
    static func sparkleIsUsable() -> Bool {
        guard let type = loadSparkle() else { return false }
        let idle = type.init(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
        return idle.updater.value(forKey: "canCheckForUpdates") as? Bool == false
    }

    init(starting: Bool = Updates.isConfigured()) {
        controller = starting ? Self.loadSparkle()?.init(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil) : nil
    }

    var isAvailable: Bool { controller != nil }
    var canCheck: Bool { controller?.updater.value(forKey: "canCheckForUpdates") as? Bool == true }
    func check() { controller?.checkForUpdates(nil) }
}
#endif
