//
//  UpdateCheck.swift
//  Nativerate
//
//  Tells the user when a newer release exists on GitHub. On its own it checks at most once a day and
//  stays quiet on any failure; a check the user asks for runs at once and reports how it went.
//  It never downloads or installs anything.
//

import Foundation

struct ReleaseInfo: Equatable {
    let version: String
    let url: URL
}

enum UpdateCheck {
    static let kEnabled = "CheckForUpdates"
    static let kLastCheck = "LastUpdateCheck"
    static let kLastRelease = "LastUpdateRelease"
    static let interval: TimeInterval = 24 * 60 * 60
    static let latestURL = URL(string: "https://api.github.com/repos/dizzysound/Nativerate/releases/latest")!

    /// True when `latest` is a higher dotted number than `current` ("v0.23" vs "0.22.1"). A missing part counts as 0.
    /// A string with a non-numeric part is never newer.
    static func isNewer(_ latest: String, than current: String) -> Bool {
        guard let a = parts(latest), let b = parts(current) else { return false }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    private static func parts(_ s: String) -> [Int]? {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("v") || t.hasPrefix("V") { t.removeFirst() }
        let pieces = t.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        return pieces.contains(where: { $0 == nil }) || pieces.isEmpty ? nil : pieces.map { $0! }
    }

    /// The release from a GitHub "latest release" reply, or nil for a draft, a prerelease or bad data.
    static func parseRelease(_ data: Data) -> ReleaseInfo? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              o["draft"] as? Bool != true, o["prerelease"] as? Bool != true,
              let tag = o["tag_name"] as? String,
              let link = o["html_url"] as? String, let url = URL(string: link),
              url.scheme == "https", url.host == "github.com" else { return nil }
        return ReleaseInfo(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag, url: url)
    }

    /// Saves the release found by the last good check, so a relaunch within the day still shows the notice.
    static func saveRelease(_ r: ReleaseInfo, defaults: UserDefaults) {
        defaults.set(["version": r.version, "url": r.url.absoluteString], forKey: kLastRelease)
    }

    /// The saved release, or nil when none is saved, it is not a github.com https link, or it is not newer than `version`.
    static func savedRelease(defaults: UserDefaults, newerThan version: String) -> ReleaseInfo? {
        guard let d = defaults.dictionary(forKey: kLastRelease) as? [String: String],
              let v = d["version"], let link = d["url"], let url = URL(string: link),
              url.scheme == "https", url.host == "github.com", isNewer(v, than: version) else { return nil }
        return ReleaseInfo(version: v, url: url)
    }

    /// At most one check per `interval`. A saved time in the future (clock moved back) allows a check.
    static func isDue(now: Date, lastCheck: Date?) -> Bool {
        guard let last = lastCheck else { return true }
        return now < last || now.timeIntervalSince(last) >= interval
    }
}

enum UpdateCheckResult: Equatable {
    case available(ReleaseInfo)
    case upToDate
    case failed
}

final class UpdateNotice: ObservableObject {
    /// Sends the request; replaced in tests.
    typealias Fetch = (URLRequest, @escaping (Data?, URLResponse?, Error?) -> Void) -> Void

    static let shared = UpdateNotice()
    @Published private(set) var available: ReleaseInfo?

    /// How often a running app asks whether a check is due.
    static let tick: TimeInterval = 60 * 60

    private let defaults: UserDefaults
    private let version: String
    private let fetch: Fetch
    private var timer: Timer?

    init(defaults: UserDefaults = .standard, version: String = currentVersion,
         fetch: @escaping Fetch = { URLSession.shared.dataTask(with: $0, completionHandler: $1).resume() }) {
        self.defaults = defaults
        self.version = version
        self.fetch = fetch
        enabled = defaults.object(forKey: UpdateCheck.kEnabled) == nil || defaults.bool(forKey: UpdateCheck.kEnabled)
    }

    /// Settings > General > Check for updates automatically. On unless the user turned it off.
    /// Turning it on checks at once.
    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: UpdateCheck.kEnabled)
            if !enabled {
                available = nil
            } else if !oldValue {
                request(askedByUser: false)
            }
        }
    }

    /// Call at launch: checks if one is due, then keeps asking while the app stays open.
    func start(every tick: TimeInterval = UpdateNotice.tick) {
        checkIfDue()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: tick, repeats: true) { [weak self] _ in self?.checkIfDue() }
    }

    /// The automatic check. Does nothing when the setting is off or the last good check was under a day ago.
    func checkIfDue() {
        guard enabled else { return }
        let last = defaults.object(forKey: UpdateCheck.kLastCheck) as? Date
        guard UpdateCheck.isDue(now: Date(), lastCheck: last) else {
            publish(UpdateCheck.savedRelease(defaults: defaults, newerThan: version))
            return
        }
        request(askedByUser: false)
    }

    /// A check the user asked for: runs now, even within the day or with automatic checks off.
    /// `completion` is called on the main queue.
    func checkNow(completion: ((UpdateCheckResult) -> Void)? = nil) {
        request(askedByUser: true, completion: completion)
    }

    private func publish(_ release: ReleaseInfo?) {
        if available != release { available = release }
    }

    private func request(askedByUser: Bool, completion: ((UpdateCheckResult) -> Void)? = nil) {
        var request = URLRequest(url: UpdateCheck.latestURL, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // Ask GitHub, not the URL cache: a release published a minute ago must show.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        fetch(request) { data, response, error in
            DispatchQueue.main.async {
                let result = self.handle(data, response, error, askedByUser: askedByUser)
                completion?(result)
            }
        }
    }

    private func handle(_ data: Data?, _ response: URLResponse?, _ error: Error?, askedByUser: Bool) -> UpdateCheckResult {
        // Offline, a bad status or bad data: keep what is shown. The next tick or launch tries again.
        guard error == nil, (response as? HTTPURLResponse)?.statusCode == 200, let data else { return .failed }
        // A captive portal can answer 200 with its own page, so only a readable release counts as a check.
        guard let release = UpdateCheck.parseRelease(data) else { return .failed }
        defaults.set(Date(), forKey: UpdateCheck.kLastCheck)
        UpdateCheck.saveRelease(release, defaults: defaults)
        let newer = UpdateCheck.isNewer(release.version, than: version)
        // The user may have turned the setting off while an automatic request was pending.
        if askedByUser || enabled { publish(newer ? release : nil) }
        return newer ? .available(release) : .upToDate
    }
}
