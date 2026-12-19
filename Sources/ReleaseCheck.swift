import Foundation
import Combine

struct GitHubRelease: Decodable {
    let tag_name: String
    let draft: Bool
    let prerelease: Bool

    static let releases = URL(string:"https://github.com/guerrerocarlos/iphone-photo-backup/releases")!

    private static func components(_ version: String) -> [Int]? {
        let parts = version.split(separator:".",omittingEmptySubsequences:false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let major = Int(parts[0]), let minor = Int(parts[1]), let patch = Int(parts[2]) else { return nil }
        return [major,minor,patch]
    }

    func newerTag(than version: String) throws -> String? {
        let number = tag_name.hasPrefix("v") ? String(tag_name.dropFirst()) : tag_name
        guard !draft, !prerelease, let current = Self.components(version), let latest = Self.components(number)
        else { throw URLError(.cannotParseResponse) }
        return current.lexicographicallyPrecedes(latest) ? tag_name : nil
    }

    static func latest() async throws -> GitHubRelease {
        let endpoint = URL(string:"https://api.github.com/repos/guerrerocarlos/iphone-photo-backup/releases/latest")!
        var request = URLRequest(url:endpoint,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:12)
        request.setValue("application/vnd.github+json",forHTTPHeaderField:"Accept")
        request.setValue("iPhone-Photos-Backup",forHTTPHeaderField:"User-Agent")
        request.httpShouldHandleCookies = false
        let (data,response) = try await URLSession.shared.data(for:request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Self.self,from:data)
    }
}

@MainActor final class ReleaseCheck: ObservableObject {
    enum Status { case idle, checking, checked, unavailable }
    let version: String
    @Published private(set) var status: Status = .idle
    @Published private(set) var update: String?
    @Published var showingDetails = false
    private let fetch: () async throws -> GitHubRelease

    init(version: String = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "Development",
         fetch: @escaping () async throws -> GitHubRelease = GitHubRelease.latest) {
        self.version = version
        self.fetch = fetch
    }

    var releaseURL: URL {
        guard let update else { return GitHubRelease.releases }
        return GitHubRelease.releases.appending(path:"tag").appending(path:update)
    }

    func check() async {
        guard status != .checking else { return }
        status = .checking
        do {
            let release = try await fetch()
            update = try release.newerTag(than:version)
            status = .checked
        } catch {
            // A temporary outage should not clear a known update or disturb a backup.
            status = .unavailable
        }
    }

    func monitor() async {
        while !Task.isCancelled {
            await check()
            do { try await Task.sleep(for:.seconds(3600)) } catch { return }
        }
    }
}
