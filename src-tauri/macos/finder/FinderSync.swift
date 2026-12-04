import AppKit
import FinderSync

private struct WorkspaceStatus: Decodable {
    let scanned_at: TimeInterval
    let paths: [String: String]
}

private struct Snapshot: Decodable {
    let roots: [String: WorkspaceStatus?]
}

@objc(StoneSVNFinderSync)
final class StoneSVNFinderSync: FIFinderSync {
    private let controller = FIFinderSyncController.default()
    private var snapshot = Snapshot(roots: [:])
    private var cacheStamp: Date?
    private var watchedFolders: Set<URL> = []
    private var requestedURLs: Set<URL> = []
    private var timer: Timer?

    private let cacheURL: URL? = {
        // NSHomeDirectory reports the extension's sandbox container.
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
            .appendingPathComponent("Library/Application Support/com.orcasvn.desktop/Finder/status.json")
    }()

    override init() {
        super.init()
        let badges: [(String, String, NSColor)] = [
            ("normal", "✓", .systemGreen),
            ("unversioned", "?", .systemGray),
            ("added", "+", .systemGreen),
            ("modified", "•", .systemBlue),
            ("deleted", "−", .systemRed),
            ("missing", "!", .systemOrange),
            ("conflicted", "!", .systemRed),
        ]
        for (name, glyph, color) in badges {
            let image = NSImage(size: NSSize(width: 24, height: 24), flipped: false) { _ in
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: 1, y: 1, width: 22, height: 22)).fill()
                let text = NSAttributedString(string: glyph, attributes: [
                    .font: NSFont.boldSystemFont(ofSize: 15),
                    .foregroundColor: NSColor.white,
                ])
                let size = text.size()
                text.draw(at: NSPoint(x: (24 - size.width) / 2, y: (24 - size.height) / 2))
                return true
            }
            controller.setBadgeImage(image, label: localized(name), forBadgeIdentifier: name)
        }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    deinit { timer?.invalidate() }

    override func beginObservingDirectory(at url: URL) {
        watchedFolders.insert(url)
    }

    override func endObservingDirectory(at url: URL) {
        watchedFolders.remove(url)
        requestedURLs = requestedURLs.filter { candidate in
            watchedFolders.contains { contains($0.path, candidate.path) }
        }
    }

    override func requestBadgeIdentifier(for url: URL) {
        requestedURLs.insert(url)
        setBadge(for: url)
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems || menuKind == .contextualMenuForContainer else { return nil }
        let urls = controller.selectedItemURLs() ?? []
        let target = urls.first ?? controller.targetedURL()
        guard let target = target, let root = root(for: target.path),
              urls.allSatisfy({ self.root(for: $0.path) == root }) else { return nil }
        let menu = NSMenu()
        for (title, action) in [("Open in StoneSVN", "workspace"), ("SVN Update…", "update"),
                                ("SVN Commit…", "commit"), ("SVN Timeline", "log")] {
            let item = NSMenuItem(title: localized(title), action: #selector(openWorkspace(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = handoffURL(action: action, root: root)
            menu.addItem(item)
        }
        return menu
    }

    @objc private func openWorkspace(_ item: NSMenuItem) {
        guard let url = item.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    private func handoffURL(action: String, root: String) -> URL? {
        var components = URLComponents()
        components.scheme = "stonesvn-finder"
        components.host = "workspace"
        components.path = "/" + action
        components.queryItems = [URLQueryItem(name: "path", value: root)]
        // Rust decodes application/x-www-form-urlencoded query values.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    private func refresh() {
        guard let url = cacheURL else { return }
        let stamp = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if stamp != cacheStamp {
            if let stamp = stamp, let data = try? Data(contentsOf: url),
               let updated = try? JSONDecoder().decode(Snapshot.self, from: data) {
                snapshot = updated
                cacheStamp = stamp
            } else if stamp == nil {
                snapshot = Snapshot(roots: [:])
                cacheStamp = nil
            }
            let directories = Set(snapshot.roots.keys.map { URL(fileURLWithPath: $0, isDirectory: true) })
            if controller.directoryURLs != directories { controller.directoryURLs = directories }
        }
        for url in requestedURLs { setBadge(for: url) }
    }

    private func setBadge(for url: URL) {
        let path = url.path
        var badge = ""
        if let root = root(for: path), let status = snapshot.roots[root] ?? nil,
           Date().timeIntervalSince1970 - status.scanned_at < 180 {
            let prefixLength = root.hasSuffix("/") ? root.count : root.count + 1
            let relative = root == path ? "." : String(path.dropFirst(prefixLength))
            badge = status.paths[relative] ?? (relative == "." ? "normal" : "")
        }
        controller.setBadgeIdentifier(badge, for: url)
    }

    private func root(for path: String) -> String? {
        snapshot.roots.keys.filter { contains($0, path) }.max { $0.count < $1.count }
    }

    private func contains(_ root: String, _ path: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    private func localized(_ key: String) -> String {
        Bundle(for: Self.self).localizedString(forKey: key, value: key, table: nil)
    }
}
