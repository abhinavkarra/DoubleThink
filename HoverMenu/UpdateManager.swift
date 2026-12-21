import Cocoa
import Combine
import Foundation
import os

struct AppVersion: Comparable, Equatable, Sendable {
    enum PrereleasePart: Comparable, Equatable, Sendable {
        case numeric(Int)
        case lexical(String)

        static func < (lhs: PrereleasePart, rhs: PrereleasePart) -> Bool {
            switch (lhs, rhs) {
            case let (.numeric(a), .numeric(b)):
                return a < b
            case (.numeric, .lexical):
                return true
            case (.lexical, .numeric):
                return false
            case let (.lexical(a), .lexical(b)):
                return a < b
            }
        }
    }

    let major: Int
    let minor: Int
    let patch: Int
    let prereleaseIdentifier: String?
    let prereleaseParts: [PrereleasePart]

    var isPrerelease: Bool {
        !prereleaseParts.isEmpty
    }

    var displayString: String {
        let core = "\(major).\(minor).\(patch)"
        if let prereleaseIdentifier, !prereleaseIdentifier.isEmpty {
            return "\(core)-\(prereleaseIdentifier)"
        }
        return core
    }

    init?(rawString: String) {
        var trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        let withoutMetadata = trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        let splitHyphen = withoutMetadata.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreString = String(splitHyphen[0])
        let coreParts = coreString.split(separator: ".").compactMap { Int($0) }
        guard !coreParts.isEmpty, coreParts.count == coreString.split(separator: ".").count else {
            return nil
        }

        self.major = coreParts[0]
        self.minor = coreParts.count > 1 ? coreParts[1] : 0
        self.patch = coreParts.count > 2 ? coreParts[2] : 0

        if splitHyphen.count > 1, !splitHyphen[1].isEmpty {
            let rawPre = String(splitHyphen[1])
            self.prereleaseIdentifier = rawPre
            self.prereleaseParts = rawPre.split(separator: ".").map { token in
                if let num = Int(token) {
                    return .numeric(num)
                }
                return .lexical(String(token).lowercased())
            }
        } else {
            self.prereleaseIdentifier = nil
            self.prereleaseParts = []
        }
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.isPrerelease, rhs.isPrerelease) {
        case (false, false):
            return false
        case (true, false):
            return true
        case (false, true):
            return false
        case (true, true):
            let count = max(lhs.prereleaseParts.count, rhs.prereleaseParts.count)
            for idx in 0..<count {
                if idx >= lhs.prereleaseParts.count { return true }
                if idx >= rhs.prereleaseParts.count { return false }
                let a = lhs.prereleaseParts[idx]
                let b = rhs.prereleaseParts[idx]
                if a != b { return a < b }
            }
            return false
        }
    }
}

struct GitHubRelease: Decodable, Equatable, Sendable {
    struct Asset: Decodable, Equatable, Sendable {
        let name: String
        let browserDownloadURL: URL
        let size: Int

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case size
        }
    }

    let tagName: String
    let name: String?
    let body: String?
    let prerelease: Bool
    let draft: Bool
    let htmlURL: URL?
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case prerelease
        case draft
        case htmlURL = "html_url"
        case assets
    }
}

struct UpdateCandidate: Equatable, Sendable {
    let release: GitHubRelease
    let version: AppVersion
    let asset: GitHubRelease.Asset
    let isDowngradeToStable: Bool
}

enum UpdateReleaseSelector {
    static func preferredAsset(in assets: [GitHubRelease.Asset]) -> GitHubRelease.Asset? {
        let lower = { (asset: GitHubRelease.Asset) in asset.name.lowercased() }
        if let zip = assets.first(where: { lower($0).hasSuffix(".zip") && lower($0).contains("doublethink") }) {
            return zip
        }
        if let zip = assets.first(where: { lower($0).hasSuffix(".zip") }) {
            return zip
        }
        if let dmg = assets.first(where: { lower($0).hasSuffix(".dmg") && lower($0).contains("doublethink") }) {
            return dmg
        }
        return assets.first(where: { lower($0).hasSuffix(".dmg") })
    }

    static func selectCandidate(
        from releases: [GitHubRelease],
        currentVersion: AppVersion,
        developerModeEnabled: Bool,
        allowDowngradeToStable: Bool = false
    ) -> UpdateCandidate? {
        var best: UpdateCandidate?

        for release in releases {
            guard !release.draft else { continue }
            if !developerModeEnabled && release.prerelease {
                continue
            }
            guard let version = AppVersion(rawString: release.tagName),
                  let asset = preferredAsset(in: release.assets) else {
                continue
            }

            if let existing = best {
                if version > existing.version {
                    best = UpdateCandidate(
                        release: release,
                        version: version,
                        asset: asset,
                        isDowngradeToStable: false
                    )
                }
            } else {
                best = UpdateCandidate(
                    release: release,
                    version: version,
                    asset: asset,
                    isDowngradeToStable: false
                )
            }
        }

        guard let topCandidate = best else {
            return nil
        }

        if topCandidate.version > currentVersion {
            return topCandidate
        }

        if allowDowngradeToStable,
           !developerModeEnabled,
           currentVersion.isPrerelease,
           !topCandidate.release.prerelease,
           topCandidate.version != currentVersion {
            return UpdateCandidate(
                release: topCandidate.release,
                version: topCandidate.version,
                asset: topCandidate.asset,
                isDowngradeToStable: true
            )
        }

        return nil
    }
}

final class UpdateManager: ObservableObject {
    private enum Constants {
        static let releasesEndpoint = URL(string: "https://api.github.com/repos/abhinavkarra/DoubleThink/releases?per_page=15")!
        static let autoUpdateDefaultsKey = "DoubleThink.autoUpdateEnabled"
        static let developerModeDefaultsKey = "DoubleThink.developerModeEnabled"
        static let initialCheckDelay: TimeInterval = 8.0
        static let backgroundCheckInterval: TimeInterval = 15 * 60
        static let deferredInstallRetryInterval: TimeInterval = 5.0
        static let expectedBundleID = "com.doublethink.app"
    }

    private let logger = Logger(subsystem: "com.doublethink.app", category: "updater")
    private let session: URLSession
    private var periodicTimer: Timer?
    private var deferredInstallTimer: Timer?
    private var pendingAutoInstallCandidate: UpdateCandidate?

    @Published private(set) var isChecking = false {
        didSet { onStateChanged?() }
    }
    @Published private(set) var isInstalling = false {
        didSet { onStateChanged?() }
    }
    @Published private(set) var availableCandidate: UpdateCandidate? {
        didSet { onStateChanged?() }
    }
    @Published private(set) var lastCheckSummary: String? {
        didSet { onStateChanged?() }
    }
    @Published private(set) var lastCheckFailed = false

    var isAutomaticUpdatesEnabled: Bool {
        get {
            let defaults = UserDefaults.standard
            if defaults.object(forKey: Constants.autoUpdateDefaultsKey) == nil {
                return true
            }
            return defaults.bool(forKey: Constants.autoUpdateDefaultsKey)
        }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: Constants.autoUpdateDefaultsKey)
            rescheduleBackgroundChecks()
            onStateChanged?()
        }
    }

    var isDeveloperModeEnabled: Bool {
        get {
            UserDefaults.standard.bool(forKey: Constants.developerModeDefaultsKey)
        }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: Constants.developerModeDefaultsKey)
            availableCandidate = nil
            lastCheckSummary = nil
            lastCheckFailed = false
            onStateChanged?()
        }
    }

    var onStateChanged: (() -> Void)?
    var canInstallAutomaticallyNow: (() -> Bool)?

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        self.session = URLSession(configuration: config)
    }

    deinit {
        stop()
    }

    static func currentAppVersion(bundle: Bundle = .main) -> AppVersion {
        if let releaseTag = bundle.object(forInfoDictionaryKey: "DoubleThinkReleaseTag") as? String,
           !releaseTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let parsedTag = AppVersion(rawString: releaseTag) {
            return parsedTag
        }
        if let shortVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           let parsedShort = AppVersion(rawString: shortVersion) {
            return parsedShort
        }
        return AppVersion(rawString: "0.0.0")!
    }

    var currentChannelLabel: String {
        isDeveloperModeEnabled ? "Developer Mode (Experiments)" : "Stable"
    }

    func start() {
        rescheduleBackgroundChecks()
        guard isAutomaticUpdatesEnabled else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + Constants.initialCheckDelay) { [weak self] in
            guard let self, self.isAutomaticUpdatesEnabled else { return }
            self.checkForUpdates(userInitiated: false)
        }
    }

    func stop() {
        periodicTimer?.invalidate()
        periodicTimer = nil
        deferredInstallTimer?.invalidate()
        deferredInstallTimer = nil
        pendingAutoInstallCandidate = nil
    }

    private func rescheduleBackgroundChecks() {
        periodicTimer?.invalidate()
        periodicTimer = nil
        guard isAutomaticUpdatesEnabled else { return }

        let timer = Timer(timeInterval: Constants.backgroundCheckInterval, repeats: true) { [weak self] _ in
            guard let self, self.isAutomaticUpdatesEnabled else { return }
            self.checkForUpdates(userInitiated: false)
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        periodicTimer = timer
    }

    func checkForUpdates(
        userInitiated: Bool,
        allowDowngradeToStable: Bool = false,
        showModalDialogs: Bool = true
    ) {
        guard !isChecking, !isInstalling else { return }
        isChecking = true
        if userInitiated {
            lastCheckFailed = false
            lastCheckSummary = "Checking GitHub releases…"
        }

        var request = URLRequest(url: Constants.releasesEndpoint)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("DoubleThink-Updater/1.0", forHTTPHeaderField: "User-Agent")

        let current = Self.currentAppVersion()
        let devMode = isDeveloperModeEnabled

        session.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isChecking = false

                if let error {
                    self.logger.error("Update check failed: \(error.localizedDescription, privacy: .public)")
                    self.lastCheckFailed = true
                    self.lastCheckSummary = error.localizedDescription
                    if userInitiated && showModalDialogs {
                        self.presentAlert(
                            title: "Unable to Check for Updates",
                            message: error.localizedDescription
                        )
                    }
                    return
                }

                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    self.logger.error("Update check HTTP \(http.statusCode, privacy: .public)")
                    self.lastCheckFailed = true
                    self.lastCheckSummary = "GitHub returned HTTP \(http.statusCode)."
                    if userInitiated && showModalDialogs {
                        self.presentAlert(
                            title: "Unable to Check for Updates",
                            message: "GitHub returned HTTP \(http.statusCode)."
                        )
                    }
                    return
                }

                guard let data,
                      let releases = try? JSONDecoder().decode([GitHubRelease].self, from: data) else {
                    self.lastCheckFailed = true
                    self.lastCheckSummary = "Unexpected release metadata from GitHub."
                    if userInitiated && showModalDialogs {
                        self.presentAlert(
                            title: "Unable to Parse Releases",
                            message: "Received unexpected release metadata from GitHub."
                        )
                    }
                    return
                }

                guard let candidate = UpdateReleaseSelector.selectCandidate(
                    from: releases,
                    currentVersion: current,
                    developerModeEnabled: devMode,
                    allowDowngradeToStable: allowDowngradeToStable
                ) else {
                    self.availableCandidate = nil
                    self.lastCheckFailed = false
                    self.lastCheckSummary = "Up to date (v\(current.displayString))"
                    if userInitiated && showModalDialogs {
                        self.presentAlert(
                            title: "DoubleThink is Up to Date",
                            message: "You're running v\(current.displayString) on the \(self.currentChannelLabel) channel."
                        )
                    }
                    return
                }

                self.handleAvailableCandidate(candidate, userInitiated: userInitiated, showModalDialogs: showModalDialogs)
            }
        }.resume()
    }

    func installAvailableCandidate(showModalDialogs: Bool = false) {
        guard let candidate = availableCandidate else { return }
        downloadAndInstall(candidate, userInitiated: showModalDialogs || true, showModalDialogs: showModalDialogs)
    }

    private func handleAvailableCandidate(
        _ candidate: UpdateCandidate,
        userInitiated: Bool,
        showModalDialogs: Bool
    ) {
        availableCandidate = candidate
        lastCheckFailed = false
        lastCheckSummary = candidate.isDowngradeToStable
            ? "Stable v\(candidate.version.displayString) available"
            : "Update v\(candidate.version.displayString) available"

        if !userInitiated && isAutomaticUpdatesEnabled && !candidate.isDowngradeToStable {
            scheduleOrInstallAutomatically(candidate)
            return
        }

        guard showModalDialogs else {
            return
        }

        let current = Self.currentAppVersion()
        let channelNote = candidate.release.prerelease ? "Experimental Pre-Release" : "Stable Release"
        let actionWord = candidate.isDowngradeToStable ? "Switch Back to Stable" : "Install & Relaunch"
        let title = candidate.isDowngradeToStable
            ? "Switch to DoubleThink v\(candidate.version.displayString)?"
            : "DoubleThink v\(candidate.version.displayString) Available"
        let notesPreview = (candidate.release.body ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(500)
        var message = "Current: v\(current.displayString)\nTarget: v\(candidate.version.displayString) (\(channelNote))"
        if !notesPreview.isEmpty {
            message += "\n\n\(notesPreview)"
        }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: actionWord)
        alert.addButton(withTitle: "Later")

        if alert.runModal() == .alertFirstButtonReturn {
            downloadAndInstall(candidate, userInitiated: true, showModalDialogs: true)
        }
    }

    private func scheduleOrInstallAutomatically(_ candidate: UpdateCandidate) {
        if canInstallAutomaticallyNow?() ?? true {
            pendingAutoInstallCandidate = nil
            deferredInstallTimer?.invalidate()
            deferredInstallTimer = nil
            downloadAndInstall(candidate, userInitiated: false)
            return
        }

        pendingAutoInstallCandidate = candidate
        deferredInstallTimer?.invalidate()
        let timer = Timer(timeInterval: Constants.deferredInstallRetryInterval, repeats: true) { [weak self] timer in
            guard let self, let pending = self.pendingAutoInstallCandidate else {
                timer.invalidate()
                return
            }
            if self.canInstallAutomaticallyNow?() ?? true {
                timer.invalidate()
                self.deferredInstallTimer = nil
                self.pendingAutoInstallCandidate = nil
                self.downloadAndInstall(pending, userInitiated: false)
            }
        }
        timer.tolerance = 1.0
        RunLoop.main.add(timer, forMode: .common)
        deferredInstallTimer = timer
    }

    private func downloadAndInstall(_ candidate: UpdateCandidate, userInitiated: Bool, showModalDialogs: Bool = true) {
        guard !isInstalling else { return }

        let targetAppURL = Bundle.main.bundleURL
        let parentDir = targetAppURL.deletingLastPathComponent()
        guard targetAppURL.pathExtension == "app",
              FileManager.default.isWritableFile(atPath: parentDir.path) else {
            let reason = "Move DoubleThink.app into /Applications to enable self-updates."
            lastCheckFailed = true
            lastCheckSummary = reason
            if userInitiated && showModalDialogs {
                presentAlert(
                    title: "Move DoubleThink to Applications",
                    message: "DoubleThink cannot update itself from \(targetAppURL.path). Move DoubleThink.app into /Applications first."
                )
            }
            return
        }

        isInstalling = true
        lastCheckFailed = false
        lastCheckSummary = "Installing v\(candidate.version.displayString)…"
        logger.notice("Downloading DoubleThink v\(candidate.version.displayString, privacy: .public)...")

        session.downloadTask(with: candidate.asset.browserDownloadURL) { [weak self] tempFileURL, _, error in
            guard let self else { return }

            if let error {
                self.finishInstallWithError("Download failed: \(error.localizedDescription)", userInitiated: userInitiated, showModalDialogs: showModalDialogs)
                return
            }
            guard let tempFileURL else {
                self.finishInstallWithError("Downloaded archive was missing.", userInitiated: userInitiated, showModalDialogs: showModalDialogs)
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try self.stageAndRelaunch(
                        downloadedArchiveURL: tempFileURL,
                        assetName: candidate.asset.name,
                        targetAppURL: targetAppURL
                    )
                } catch {
                    self.finishInstallWithError(error.localizedDescription, userInitiated: userInitiated, showModalDialogs: showModalDialogs)
                }
            }
        }.resume()
    }

    private func finishInstallWithError(_ message: String, userInitiated: Bool, showModalDialogs: Bool) {
        logger.error("Update installation failed: \(message, privacy: .public)")
        DispatchQueue.main.async {
            self.isInstalling = false
            self.lastCheckFailed = true
            self.lastCheckSummary = message
            if userInitiated && showModalDialogs {
                self.presentAlert(title: "Update Failed", message: message)
            }
        }
    }

    private func stageAndRelaunch(
        downloadedArchiveURL: URL,
        assetName: String,
        targetAppURL: URL
    ) throws {
        let fm = FileManager.default
        let stagingRoot = fm.temporaryDirectory.appendingPathComponent("DoubleThinkUpdate-\(UUID().uuidString)")
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        let archiveURL = stagingRoot.appendingPathComponent(assetName)
        try fm.moveItem(at: downloadedArchiveURL, to: archiveURL)

        let extractDir = stagingRoot.appendingPathComponent("extracted")
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

        if assetName.lowercased().hasSuffix(".zip") {
            let status = try runTool("/usr/bin/ditto", arguments: ["-xk", archiveURL.path, extractDir.path])
            guard status == 0 else {
                throw NSError(domain: "DoubleThinkUpdater", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Failed to unpack update zip archive."
                ])
            }
        } else {
            let mountPlistData = try runToolOutput("/usr/bin/hdiutil", arguments: [
                "attach", archiveURL.path, "-nobrowse", "-readonly", "-plist"
            ])
            guard let plist = try PropertyListSerialization.propertyList(from: mountPlistData, format: nil) as? [String: Any],
                  let entities = plist["system-entities"] as? [[String: Any]],
                  let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first else {
                throw NSError(domain: "DoubleThinkUpdater", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Unable to mount update disk image."
                ])
            }
            defer {
                _ = try? runTool("/usr/bin/hdiutil", arguments: ["detach", mountPoint, "-quiet"])
            }

            let mountedApp = URL(fileURLWithPath: mountPoint).appendingPathComponent("DoubleThink.app")
            let copiedApp = extractDir.appendingPathComponent("DoubleThink.app")
            let copyStatus = try runTool("/usr/bin/ditto", arguments: [mountedApp.path, copiedApp.path])
            guard copyStatus == 0 else {
                throw NSError(domain: "DoubleThinkUpdater", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "Failed to copy DoubleThink.app from disk image."
                ])
            }
        }

        guard let stagedAppURL = findAppBundle(in: extractDir) else {
            throw NSError(domain: "DoubleThinkUpdater", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "DoubleThink.app was not found inside the downloaded release."
            ])
        }

        guard let stagedBundle = Bundle(url: stagedAppURL),
              stagedBundle.bundleIdentifier == Constants.expectedBundleID else {
            throw NSError(domain: "DoubleThinkUpdater", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Downloaded bundle identifier mismatch."
            ])
        }

        let verifyStatus = try runTool("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", stagedAppURL.path])
        guard verifyStatus == 0 else {
            throw NSError(domain: "DoubleThinkUpdater", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Code signature verification failed for the downloaded app."
            ])
        }

        let scriptURL = stagingRoot.appendingPathComponent("apply_update.sh")
        let script = """
        #!/bin/sh
        TARGET="$1"
        STAGED="$2"
        PID="$3"
        STAGING_ROOT="$4"
        while kill -0 "$PID" 2>/dev/null; do
          sleep 0.1
        done
        BACKUP="${TARGET}.backup.$$"
        rm -rf "$BACKUP"
        if [ -e "$TARGET" ]; then
          mv "$TARGET" "$BACKUP" || exit 1
        fi
        if /usr/bin/ditto "$STAGED" "$TARGET"; then
          rm -rf "$BACKUP"
          /usr/bin/xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
          /usr/bin/open -n "$TARGET"
        else
          rm -rf "$TARGET"
          if [ -e "$BACKUP" ]; then
            mv "$BACKUP" "$TARGET"
          fi
        fi
        rm -rf "$STAGING_ROOT"
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let pid = ProcessInfo.processInfo.processIdentifier
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = [scriptURL.path, targetAppURL.path, stagedAppURL.path, "\(pid)", stagingRoot.path]
        try launcher.run()

        DispatchQueue.main.async {
            NSApp.terminate(nil)
        }
    }

    private func findAppBundle(in directory: URL) -> URL? {
        let direct = directory.appendingPathComponent("DoubleThink.app")
        if FileManager.default.fileExists(atPath: direct.path) {
            return direct
        }
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for case let url as URL in enumerator where url.pathExtension == "app" {
            return url
        }
        return nil
    }

    private func runTool(_ executable: String, arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func runToolOutput(_ executable: String, arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "DoubleThinkUpdater", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "Helper tool \(executable) exited with status \(process.terminationStatus)."
            ])
        }
        return outPipe.fileHandleForReading.readDataToEndOfFile()
    }

    private func presentAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
