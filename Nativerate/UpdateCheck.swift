//
//  UpdateCheck.swift
//  Nativerate
//
//  Tells the user when a newer release exists on GitHub. It checks at most once a day, stays quiet
//  on any failure, and never downloads or installs anything.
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

final class UpdateNotice: ObservableObject {
    static let shared = UpdateNotice()
    @Published private(set) var available: ReleaseInfo?

    /// Settings > General > Check for updates. On unless the user turned it off.
    @Published var enabled: Bool = UserDefaults.standard.object(forKey: UpdateCheck.kEnabled) == nil || UserDefaults.standard.bool(forKey: UpdateCheck.kEnabled) {
        didSet {
            UserDefaults.standard.set(enabled, forKey: UpdateCheck.kEnabled)
            if !enabled { available = nil }
        }
    }

    /// Call at launch. Does nothing when the setting is off or the last check was under a day ago.
    func checkIfDue(defaults: UserDefaults = .standard, version: String = currentVersion) {
        guard enabled else { return }
        let last = defaults.object(forKey: UpdateCheck.kLastCheck) as? Date
        guard UpdateCheck.isDue(now: Date(), lastCheck: last) else {
            available = UpdateCheck.savedRelease(defaults: defaults, newerThan: version)
            return
        }
        var request = URLRequest(url: UpdateCheck.latestURL, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, response, error in
            // Offline, a bad status or bad data: stay quiet and try again at the next launch.
            guard error == nil, (response as? HTTPURLResponse)?.statusCode == 200, let data else { return }
            defaults.set(Date(), forKey: UpdateCheck.kLastCheck)
            let release = UpdateCheck.parseRelease(data)
            if let release { UpdateCheck.saveRelease(release, defaults: defaults) } else { defaults.removeObject(forKey: UpdateCheck.kLastRelease) }
            DispatchQueue.main.async {
                // The user may have turned the setting off while the request was pending.
                guard self.enabled, let release, UpdateCheck.isNewer(release.version, than: version) else { return }
                self.available = release
            }
        }.resume()
    }
}
