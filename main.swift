// AerialDesktop: makes macOS's own aerial wallpaper keep playing on the desktop
// (no extra layer), lets you pick categories / skip aerials from the menu bar,
// and downloads missing aerials from Apple's catalog.
//
// How it plays: the wallpaper engine (WallpaperAgent) animates aerials while it is
// in its "idle" presentation mode. Apple's Wallpaper.framework lets a client hold an
// idle assertion (WallpaperPresentationModeAssertion.takeIdleAssertion), the same
// mechanism WindowManager uses. While we hold it, the real wallpaper keeps playing.
import AppKit
import AVFoundation
import Carbon.HIToolbox
import MediaPlayer
import Wallpaper

let fm = FileManager.default
let aerialsDir = fm.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/com.apple.wallpaper/aerials")
let videosDir = aerialsDir.appendingPathComponent("videos")
let manifestDir = aerialsDir.appendingPathComponent("manifest")
let indexPlist = fm.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
let aerialsProvider = "com.apple.wallpaper.choice.aerials"
let defaults = UserDefaults.standard

func allVideos() -> [URL] {
    let files = (try? fm.contentsOfDirectory(at: videosDir, includingPropertiesForKeys: nil)) ?? []
    return files.filter { $0.pathExtension.lowercased() == "mov" }
}
func assetID(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }
func videoURL(_ id: String) -> URL { videosDir.appendingPathComponent(id + ".mov") }

func gb(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(bytes) / 1e9) }
/// Space that is really free right now. (macOS's "available for important use" figure also
/// counts purgeable files, which includes the aerials themselves, so it overstates the room.)
func freeSpace() -> Int64 {
    let v = try? fm.homeDirectoryForCurrentUser.resourceValues(forKeys: [.volumeAvailableCapacityKey])
    return Int64(v?.volumeAvailableCapacity ?? 0)
}

/// Downloads pause below this much free space, so they don't push macOS into deleting
/// aerials you already have (it marks them purgeable and removes them when space runs low).
let downloadReserve: Int64 = 15_000_000_000

// MARK: - Tags macOS keeps on each aerial

/// macOS tags every aerial it downloads with the URL it came from. If the tag is missing, or
/// isn't the catalog's URL, it downloads the video again each time that aerial is in use.
/// Anything we put in its folder has to carry the same tags.
enum DownloadTags {
    static func source(of file: URL) -> String? {
        let size = getxattr(file.path, "SourceURL", nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard getxattr(file.path, "SourceURL", &bytes, size, 0, 0) == size else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    @discardableResult
    static func write(source: String, etag: String?, to file: URL) -> Bool {
        func set(_ name: String, _ value: String) -> Bool {
            let bytes = Array(value.utf8)
            return setxattr(file.path, name, bytes, bytes.count, 0, 0) == 0
        }
        if let etag, !set("LastETag", etag) { return false }
        return set("SourceURL", source)
    }
}

/// Bytes macOS's aerial engine has written to disk so far. It writes nothing while it only
/// plays, so a rising number means it is downloading.
func engineBytesWritten() -> UInt64 {
    var pids = [pid_t](repeating: 0, count: 8192)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    var total: UInt64 = 0
    for pid in pids.prefix(Int(max(0, count))) {
        var name = [CChar](repeating: 0, count: 64)
        proc_name(pid, &name, UInt32(name.count))
        guard String(cString: name) == "WallpaperAerialsExtension" else { continue }
        var info = rusage_info_v2()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        if ok == 0 { total += info.ri_diskio_byteswritten }
    }
    return total
}

// MARK: - Apple's aerial catalog

struct Group { let id: String; let name: String; let order: Int }
struct Category { let group: Group; let places: [Group] }
struct Asset { let id: String; let name: String; let groups: Set<String>; let url: URL? }

enum Selection: Equatable {
    case all, category(String), place(String)
    var key: String {
        switch self { case .all: return "all"; case .category(let i): return "cat:" + i; case .place(let i): return "place:" + i }
    }
    init(key: String) {
        if key.hasPrefix("cat:") { self = .category(String(key.dropFirst(4))) }
        else if key.hasPrefix("place:") { self = .place(String(key.dropFirst(6))) }
        else { self = .all }
    }
}

final class Catalog {
    var categories: [Category] = []     // every category/place in Apple's catalog
    var assets: [String: Asset] = [:]   // every landscape aerial in Apple's catalog
    var downloaded: Set<String> = []
    /// Aerials that were on this Mac and have since been deleted (macOS purges them for space).
    var removed: Set<String> = Set(defaults.stringArray(forKey: "removedAerials") ?? [])
    /// Downloaded aerials macOS would download again if we played them (see DownloadTags).
    var outdated: Set<String> = []

    init() { load() }

    func load() {
        categories = []; assets = [:]
        downloaded = Set(allVideos().map(assetID))
        var seen = Set(defaults.stringArray(forKey: "seenAerials") ?? [])
        removed.formUnion(seen.subtracting(downloaded))
        removed.subtract(downloaded)            // downloaded again
        seen.formUnion(downloaded)
        seen.subtract(removed)
        defaults.set(Array(seen), forKey: "seenAerials")
        defaults.set(Array(removed), forKey: "removedAerials")
        guard let data = try? Data(contentsOf: manifestDir.appendingPathComponent("entries.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        var strings: [String: String] = [:]
        let tableURL = manifestDir.appendingPathComponent("TVIdleScreenStrings.bundle/Contents/Resources/Localizable.nocache.loctable")
        // The table maps language -> [key: text], plus a "LocProvenance" entry that is not a
        // string table, so read it loosely (a strict cast drops the whole table).
        if let d = try? Data(contentsOf: tableURL),
           let table = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] {
            let langs = table.filter { $0.value is [String: String] }.map(\.key)
            let lang = Bundle.preferredLocalizations(from: langs, forPreferences: nil).first ?? "en"
            strings = (table["en"] as? [String: String] ?? [:])
                .merging(table[lang] as? [String: String] ?? [:]) { _, local in local }
        }
        func text(_ key: Any?) -> String { let k = key as? String ?? ""; return strings[k] ?? k }

        for a in json["assets"] as? [[String: Any]] ?? [] {
            guard let id = a["id"] as? String else { continue }
            // Portrait variants are for rotated displays; skip them unless already downloaded.
            let portrait = (a["variant"] as? [String: Any])?["orientation"] as? String == "portrait"
            if portrait && !downloaded.contains(id) { continue }
            var name = text(a["localizedNameKey"])
            if name == a["localizedNameKey"] as? String, let label = a["accessibilityLabel"] as? String { name = label }
            assets[id] = Asset(id: id, name: name,
                               groups: Set((a["categories"] as? [String] ?? []) + (a["subcategories"] as? [String] ?? [])),
                               url: (a["url-4K-SDR-240FPS"] as? String).flatMap(URL.init(string:)))
        }
        for c in json["categories"] as? [[String: Any]] ?? [] {
            guard let id = c["id"] as? String, !members(of: id).isEmpty else { continue }
            let places = (c["subcategories"] as? [[String: Any]] ?? []).compactMap { s -> Group? in
                guard let sid = s["id"] as? String, !members(of: sid).isEmpty else { return nil }
                return Group(id: sid, name: text(s["localizedNameKey"]), order: s["preferredOrder"] as? Int ?? 0)
            }.sorted { $0.name < $1.name }
            categories.append(Category(group: Group(id: id, name: text(c["localizedNameKey"]), order: c["preferredOrder"] as? Int ?? 0), places: places))
        }
        categories.sort { $0.group.order < $1.group.order }
        findOutdated()
    }

    func findOutdated() {
        outdated = downloaded.filter { id in
            guard let url = assets[id]?.url else { return false }
            return DownloadTags.source(of: videoURL(id)) != url.absoluteString
        }
    }

    /// Tag aerials saved without tags by older versions of this app, once Apple's server
    /// confirms the file is the one it serves now. The rest stay outdated.
    func repairTags(then: @escaping () -> Void) {
        let g = DispatchGroup()
        for id in outdated {
            let file = videoURL(id)
            guard let url = assets[id]?.url,
                  let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { continue }
            var r = URLRequest(url: url); r.httpMethod = "HEAD"
            g.enter()
            URLSession.shared.dataTask(with: r) { _, resp, _ in
                if let h = resp as? HTTPURLResponse, h.statusCode == 200, h.expectedContentLength == Int64(size) {
                    DownloadTags.write(source: url.absoluteString, etag: h.value(forHTTPHeaderField: "ETag"), to: file)
                }
                g.leave()
            }.resume()
        }
        g.notify(queue: .main) { self.findOutdated(); then() }
    }

    func needsDownload(_ id: String) -> Bool { !downloaded.contains(id) || outdated.contains(id) }

    func members(of group: String?) -> [Asset] {
        guard let group else { return Array(assets.values) }
        return assets.values.filter { $0.groups.contains(group) }
    }
    func missing(in group: String?) -> [Asset] { members(of: group).filter { needsDownload($0.id) && $0.url != nil } }

    func videos(for sel: Selection) -> [URL] {
        let all = allVideos()
        switch sel {
        case .all: return all
        case .category(let g), .place(let g):
            let pick = all.filter { assets[assetID($0)]?.groups.contains(g) == true }
            return pick.isEmpty ? all : pick
        }
    }

    /// "South Africa · Earth"
    func displayName(_ id: String) -> String {
        guard let a = assets[id] else { return "Unknown aerial" }
        let cat = categories.first { a.groups.contains($0.group.id) }?.group.name
        return cat.map { "\(a.name) · \($0)" } ?? a.name
    }

    func name(of url: URL?) -> String {
        guard let url else { return "—" }
        return assets[assetID(url)]?.name ?? assetID(url)
    }
}

let catalog = Catalog()
var selection = Selection(key: defaults.string(forKey: "selection") ?? "all")

// MARK: - Native wallpaper sync (desktop, Spaces previews, lock screen)

enum NativeWallpaper {
    static func read() -> NSMutableDictionary? {
        guard let d = try? Data(contentsOf: indexPlist) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: d, options: .mutableContainersAndLeaves, format: nil)) as? NSMutableDictionary
    }

    /// Every aerial "choice" dict in the store (all spaces/displays, desktop + lock/idle).
    static func aerialChoices(in obj: Any) -> [NSMutableDictionary] {
        var out: [NSMutableDictionary] = []
        if let d = obj as? NSMutableDictionary {
            if d["Provider"] as? String == aerialsProvider { out.append(d) }
            for v in d.allValues { out += aerialChoices(in: v) }
        } else if let a = obj as? NSArray {
            for v in a { out += aerialChoices(in: v) }
        }
        return out
    }

    static func assetID(of choice: NSDictionary) -> String? {
        guard let cfg = choice["Configuration"] as? Data,
              let p = try? PropertyListSerialization.propertyList(from: cfg, format: nil) as? [String: Any] else { return nil }
        return p["assetID"] as? String
    }

    /// The aerial currently set for the desktop on all spaces/displays.
    static func currentDesktopAsset() -> String? {
        guard let root = read(),
              let desktop = (root["AllSpacesAndDisplays"] as? NSDictionary)?["Desktop"] else { return nil }
        return aerialChoices(in: desktop).first.flatMap(assetID(of:))
    }

    /// Point every aerial choice at `id`, then restart WallpaperAgent so it shows it.
    @discardableResult
    static func set(_ id: String) -> Bool {
        guard let root = read() else { return false }
        let choices = aerialChoices(in: root)
        guard !choices.isEmpty,
              let cfg = try? PropertyListSerialization.data(fromPropertyList: ["assetID": id], format: .binary, options: 0) else { return false }
        if defaults.string(forKey: "originalNativeAsset") == nil, let orig = choices.first.flatMap(assetID(of:)) {
            defaults.set(orig, forKey: "originalNativeAsset")   // so sync can be turned off cleanly
        }
        choices.forEach { $0["Configuration"] = cfg }
        guard let out = try? PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0),
              (try? out.write(to: indexPlist, options: .atomic)) != nil else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        // -9: a normal quit makes WallpaperAgent save its in-memory settings over ours.
        p.arguments = ["-9", "WallpaperAgent"]   // launchd restarts it immediately with the new setting
        try? p.run()
        return true
    }
}

// MARK: - Downloader

let supportDir: URL = {
    let d = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Aerial Desktop")
    try? fm.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}()
/// Notes for continuing files that were cut off, one per aerial. On disk, so they survive quitting,
/// a crash or a restart. The parts themselves sit in the temp folder, where nobody else cleans
/// them up, so each one has to be either continued or discarded.
let partsDir = supportDir.appendingPathComponent("Unfinished")

func formatBytes(_ b: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
}
func formatDuration(_ secs: Double) -> String {
    guard secs.isFinite, secs > 0 else { return "—" }
    let f = DateComponentsFormatter()
    f.allowedUnits = secs >= 3600 ? [.hour, .minute] : (secs >= 60 ? [.minute] : [.second])
    f.unitsStyle = .short
    return f.string(from: secs) ?? "—"
}

final class Downloader: NSObject, URLSessionDownloadDelegate {
    var pending: [Asset] = []
    var active: Asset?
    private var savedActive = false     // the active file made it into macOS's folder
    var done = 0, total = 0
    /// Files Apple's server refused, until a retry works.
    private var failedIDs: Set<String> = []
    var failedCount: Int { failedIDs.count }
    var failed: [Asset] = []
    var retryRound = 0
    var onUpdate: (() -> Void)?
    var onFinished: ((Asset) -> Void)?
    lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    var task: URLSessionDownloadTask?
    var sizes: [String: Int64] = (defaults.dictionary(forKey: "assetSizes") as? [String: Int64]) ?? [:]

    // Progress of the current file and of the whole queue.
    var written: Int64 = 0, expected: Int64 = 0
    var totalBytes: Int64 = 0      // everything queued this run
    var doneBytes: Int64 = 0       // finished (or failed) files this run
    /// Bytes per second, smoothed over the last few seconds.
    var speed: Double = 0
    private var lastSample: (time: Date, bytes: Int64)?

    /// Waiting for disk space; the queue is kept and resumes by itself.
    var pausedForSpace = false
    private var spaceTimer: Timer?

    /// The connection dropped; the queue is kept and tries again by itself.
    var waitingForNetwork = false
    var firstNetworkDelay: Double = 5      // doubles up to a minute while the connection stays down
    private lazy var networkDelay = firstNetworkDelay
    private var networkTimer: Timer?

    var isBusy: Bool { active != nil }
    var progress: Double { expected > 0 ? Double(written) / Double(expected) : 0 }
    var overallProgress: Double { totalBytes > 0 ? Double(doneBytes + written) / Double(totalBytes) : 0 }
    var remainingBytes: Int64 { max(0, totalBytes - doneBytes - written) }
    var secondsLeft: Double { speed > 1 ? Double(remainingBytes) / speed : .infinity }

    /// HEAD every missing aerial once to learn its size (cached).
    func fetchSizes(_ assets: [Asset], then: @escaping () -> Void) {
        let need = assets.filter { sizes[$0.id] == nil }
        guard !need.isEmpty else { return then() }
        let g = DispatchGroup()
        for a in need {
            guard let url = a.url else { continue }
            var r = URLRequest(url: url); r.httpMethod = "HEAD"
            g.enter()
            URLSession.shared.dataTask(with: r) { _, resp, _ in
                DispatchQueue.main.async {
                    if let h = resp as? HTTPURLResponse, h.statusCode == 200, h.expectedContentLength > 0 {
                        self.sizes[a.id] = h.expectedContentLength
                    }
                    g.leave()
                }
            }.resume()
        }
        g.notify(queue: .main) { defaults.set(self.sizes, forKey: "assetSizes"); then() }
    }

    func size(of a: Asset) -> Int64 { sizes[a.id] ?? 500_000_000 }
    func size(of assets: [Asset]) -> Int64 { assets.reduce(0) { $0 + size(of: $1) } }

    func enqueue(_ assets: [Asset]) {
        if active == nil && pending.isEmpty { resetCounters(); failed = [] }
        // Skip what's already on its way, including failed files waiting for their retry.
        let onTheWay = Set((pending + failed + [active].compactMap { $0 }).map(\.id))
        let new = assets.filter { !onTheWay.contains($0.id) }
        pending += new; total += new.count
        totalBytes += size(of: new)
        retryRound = 0                      // asked again: failed files get their retries again
        saveQueue()
        if active == nil { startNext() }
        onUpdate?()
    }

    func cancel() {
        task?.cancel(); task = nil
        pending = []; active = nil; failed = []
        discardParts()
        stopWaiting()
        resetCounters()
        saveQueue()
        onUpdate?()
    }

    private func stopWaiting() {
        pausedForSpace = false; spaceTimer?.invalidate()
        waitingForNetwork = false; networkTimer?.invalidate()
    }

    private func resetCounters() {
        done = 0; failedIDs = []; total = 0; retryRound = 0
        written = 0; expected = 0; totalBytes = 0; doneBytes = 0; speed = 0; lastSample = nil
    }

    // MARK: survive app restarts

    /// Remember the queue so downloads continue after a restart or login.
    func saveQueue() {
        defaults.set(([active].compactMap { $0 } + pending + failed).map(\.id), forKey: "downloadQueue")
    }

    /// Called when the app quits: keep what's downloaded so far of the current file.
    func suspendForQuit(_ completion: @escaping () -> Void) {
        guard let t = task, let a = active else { return completion() }
        task = nil
        t.cancel { data in
            DispatchQueue.main.async { self.savePart(data, a); completion() }
        }
    }

    // MARK: files that were cut off

    private func savePart(_ data: Data?, _ a: Asset) {
        guard let data else { return }
        try? fm.createDirectory(at: partsDir, withIntermediateDirectories: true)
        try? data.write(to: partsDir.appendingPathComponent(a.id), options: .atomic)
    }

    /// The part a note belongs to, if it's still in the temp folder, and whether all of it is there.
    /// (The note is a keyed archive that names the file. There's no public way to ask for it.)
    private func part(of note: Data) -> (file: URL, intact: Bool)? {
        guard let u = try? NSKeyedUnarchiver(forReadingFrom: note) else { return nil }
        u.requiresSecureCoding = false
        let info = u.decodeObject(forKey: "NSKeyedArchiveRootObjectKey") as? [String: Any]
        guard let name = info?["NSURLSessionResumeInfoTempFileName"] as? String,
              name.hasPrefix("CFNetworkDownload_"), !name.contains("/") else { return nil }
        let file = fm.temporaryDirectory.appendingPathComponent(name)
        guard let size = fileSize(file) else { return nil }
        let received = (info?["NSURLSessionResumeBytesReceived"] as? NSNumber)?.int64Value
        return (file, received.map { size >= $0 } ?? false)
    }

    private func fileSize(_ file: URL) -> Int64? {
        ((try? fm.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value
    }

    /// A download that picks up where this file was cut off, if there's a usable part of it.
    private func continuePart(_ a: Asset) -> URLSessionDownloadTask? {
        let note = partsDir.appendingPathComponent(a.id)
        guard let data = try? Data(contentsOf: note) else { return nil }
        try? fm.removeItem(at: note)
        // Without the part, the system would fetch only the rest and call that the whole file.
        guard let part = part(of: data) else { return nil }
        let t = session.downloadTask(withResumeData: data)
        guard part.intact, t.originalRequest?.url == a.url else {      // damaged, or Apple replaced the file
            t.cancel(); try? fm.removeItem(at: part.file)
            return nil
        }
        return t
    }

    /// Delete the parts of files that won't be continued. (The system never does: cancelling a
    /// continued download leaves its part in the temp folder.)
    func discardParts(except keep: [Asset] = []) {
        adoptOldPart()
        let keep = Set(keep.map(\.id))
        for id in (try? fm.contentsOfDirectory(atPath: partsDir.path)) ?? [] where !keep.contains(id) {
            let note = partsDir.appendingPathComponent(id)
            if let data = try? Data(contentsOf: note), let part = part(of: data) { try? fm.removeItem(at: part.file) }
            try? fm.removeItem(at: note)
        }
    }

    /// Versions before December 22, 2026 kept a single note, in another place.
    private func adoptOldPart() {
        guard let id = defaults.string(forKey: "resumeID") else { return }
        let old = supportDir.appendingPathComponent("resume.data")
        try? fm.createDirectory(at: partsDir, withIntermediateDirectories: true)
        try? fm.moveItem(at: old, to: partsDir.appendingPathComponent(id))
        defaults.removeObject(forKey: "resumeID")
    }

    // MARK: queue

    private func startNext() {
        stopWaiting()
        if pending.isEmpty, !failed.isEmpty, retryRound < 2 {
            // Try the ones that failed again (slow or dropped connections), up to twice.
            retryRound += 1
            pending = failed; failed = []
        }
        guard !pending.isEmpty else {
            active = nil
            if failedCount == 0 { resetCounters() }
            saveQueue(); onUpdate?(); return
        }
        let a = pending.removeFirst()
        // Pause (keeping the queue) if this file would leave less than the reserve free.
        if freeSpace() - size(of: a) < downloadReserve {
            pending.insert(a, at: 0)
            active = nil
            pausedForSpace = true
            saveQueue(); onUpdate?()
            spaceTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                guard let self, self.pausedForSpace, self.active == nil else { return }
                if freeSpace() - self.size(of: self.pending.first ?? a) >= downloadReserve {
                    self.startNext()
                }
            }
            return
        }
        active = a; savedActive = false; written = 0; expected = size(of: a); lastSample = nil
        task = continuePart(a) ?? session.downloadTask(with: a.url!)
        task?.resume()
        saveQueue()
        onUpdate?()
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten w: Int64, totalBytesExpectedToWrite t: Int64) {
        guard downloadTask === task else { return }
        written = w
        networkDelay = firstNetworkDelay
        if t > 0 { expected = t }
        let now = Date()
        if let last = lastSample {
            let dt = now.timeIntervalSince(last.time)
            if dt >= 0.5 {
                let instant = Double(w - last.bytes) / dt
                speed = speed == 0 ? instant : speed * 0.7 + instant * 0.3   // smooth it
                lastSample = (now, w)
            }
        } else {
            lastSample = (now, w)
        }
        onUpdate?()
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        defer { try? fm.removeItem(at: location) }      // if it's still there: the system doesn't always
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard let a = active, let source = a.url, status == 200 || status == 206 else { return }
        // Only a complete file may reach macOS's folder. Otherwise it counts as failed and is retried.
        if let whole = wholeSize(downloadTask.response), fileSize(location) != whole {
            NSLog("AerialDesktop: \(a.name) arrived incomplete, not saving it"); return
        }
        // Tag it first, so macOS never sees an untagged file (it would download it again).
        let etag = (downloadTask.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
        guard DownloadTags.write(source: source.absoluteString, etag: etag, to: location) else {
            NSLog("AerialDesktop: could not tag \(a.name), not saving it"); return
        }
        let dest = videoURL(a.id)
        try? fm.removeItem(at: dest)
        if (try? fm.moveItem(at: location, to: dest)) != nil {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
            savedActive = true
            onFinished?(a)
        }
    }

    /// The size the server gives for the whole file, also when it only sent the rest of it.
    private func wholeSize(_ response: URLResponse?) -> Int64? {
        guard let h = response as? HTTPURLResponse else { return nil }
        if h.statusCode == 206 {
            return h.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) }
        }
        return h.expectedContentLength > 0 ? h.expectedContentLength : nil
    }

    func urlSession(_ s: URLSession, task t: URLSessionTask, didCompleteWithError error: Error?) {
        guard t === task, let a = active else { return }
        task = nil
        if savedActive {
            done += 1
            doneBytes += size(of: a)
            failedIDs.remove(a.id)
        } else if let error {
            // The connection dropped (or the Mac slept). That isn't the file's fault, and the next
            // file would fail too, so keep the whole queue and try again in a moment.
            NSLog("AerialDesktop: connection problem at \(a.name): \(error.localizedDescription)")
            savePart((error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data, a)
            // Continue the same file, unless it got nothing this time: then let another go first.
            pending.insert(a, at: written > 0 ? 0 : pending.count)
            active = nil
            return waitForNetwork()
        } else {
            failed.append(a)
            failedIDs.insert(a.id)
            NSLog("AerialDesktop: download failed for \(a.name): bad response")
        }
        written = 0
        startNext()
    }

    private func waitForNetwork() {
        written = 0; speed = 0
        waitingForNetwork = true
        saveQueue(); onUpdate?()
        networkTimer?.invalidate()
        networkTimer = Timer.scheduledTimer(withTimeInterval: networkDelay, repeats: false) { [weak self] _ in
            guard let self, self.waitingForNetwork, self.active == nil else { return }
            self.startNext()
        }
        networkDelay = min(60, networkDelay * 2)
    }
}

// MARK: - Rotation timer

/// Fires once, after a delay that takes a moment to look up (the video's length). Scheduling
/// again or cancelling also stops a lookup in progress, so there is never more than one pending.
@MainActor
final class RotationTimer {
    private var timer: Timer?
    private var generation = 0

    func cancel() { generation += 1; timer?.invalidate(); timer = nil }

    func schedule(after delay: @escaping () async -> Double, _ fire: @escaping @MainActor () -> Void) {
        cancel()
        let mine = generation
        Task { @MainActor in
            let secs = await delay()
            guard mine == self.generation else { return }
            self.timer = Timer.scheduledTimer(withTimeInterval: secs, repeats: false) { _ in
                MainActor.assumeIsolated { fire() }
            }
        }
    }
}

// MARK: - Download progress view (shown inside the menu)

final class DownloadProgressView: NSView {
    let title = NSTextField(labelWithString: "")
    let fileBar = NSProgressIndicator()
    let fileInfo = NSTextField(labelWithString: "")
    let overallTitle = NSTextField(labelWithString: "")
    let overallBar = NSProgressIndicator()
    let overallInfo = NSTextField(labelWithString: "")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 118))
        for bar in [fileBar, overallBar] {
            bar.isIndeterminate = false; bar.minValue = 0; bar.maxValue = 1; bar.style = .bar
            bar.controlSize = .small
        }
        title.font = .menuFont(ofSize: 13)
        title.lineBreakMode = .byTruncatingTail
        overallTitle.font = .menuFont(ofSize: 13)
        for l in [fileInfo, overallInfo] {
            l.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            l.textColor = .secondaryLabelColor
        }
        let stack = NSStackView(views: [title, fileBar, fileInfo, overallTitle, overallBar, overallInfo])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.setCustomSpacing(10, after: fileInfo)
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 20, bottom: 6, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            fileBar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            overallBar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ d: Downloader) {
        guard let a = d.active else {
            title.stringValue = d.waitingForNetwork ? "Waiting for the connection…"
                : d.pausedForSpace ? "Paused: disk almost full" : "Downloads finished"
            fileBar.doubleValue = 1; fileInfo.stringValue = ""
            overallTitle.stringValue = ""; overallBar.doubleValue = 1; overallInfo.stringValue = ""
            return
        }
        let retry = d.retryRound > 0 ? " (retry)" : ""
        title.stringValue = "\(a.name)\(retry)"
        fileBar.doubleValue = d.progress
        let speed = d.speed > 0 ? "\(formatBytes(Int64(d.speed)))/s" : "starting…"
        fileInfo.stringValue = "\(formatBytes(d.written)) of \(formatBytes(d.expected))  ·  \(speed)"
        overallTitle.stringValue = "Aerial \(min(d.done + 1, d.total)) of \(d.total)"
        overallBar.doubleValue = d.overallProgress
        var info = "\(formatBytes(d.remainingBytes)) left  ·  about \(formatDuration(d.secondsLeft))"
        if d.failedCount > 0 { info += "  ·  \(d.failedCount) to retry" }
        if d.speed > 0 && d.speed < 2_000_000 && d.secondsLeft > 3600 { info += "  ·  slow connection" }
        overallInfo.stringValue = info
    }
}

// MARK: - Keeping the native wallpaper playing

@MainActor
final class Player {
    private var assertion: WallpaperPresentationModeAssertion?
    private var taking = false
    var wanted = false { didSet { wanted ? take() : release() } }
    var isHeld: Bool { assertion != nil }

    func take() {
        guard wanted, assertion == nil, !taking else { return }
        taking = true
        Task { @MainActor in
            defer { taking = false }
            do {
                let a = try await WallpaperPresentationModeAssertion.takeIdleAssertion()
                if wanted { assertion = a }   // if no longer wanted, `a` is dropped and released
            } catch {
                NSLog("AerialDesktop: could not take idle assertion: \(error)")
            }
        }
    }

    func release() { assertion = nil }   // deinit tells WallpaperAgent to drop it

    /// After WallpaperAgent restarts, our old assertion belongs to a dead connection.
    func renew(after seconds: Double = 2) {
        release()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.take() }
    }

}

// MARK: - System-wide keyboard shortcuts

/// Registers shortcuts that work in any app (Carbon hot keys: no Accessibility permission needed).
final class HotKeys {
    static var actions: [UInt32: () -> Void] = [:]
    private static var installed = false
    private var refs: [EventHotKeyRef?] = []

    /// Control-Option-Command + key
    static let modifiers = UInt32(controlKey | optionKey | cmdKey)
    static let menuModifiers: NSEvent.ModifierFlags = [.control, .option, .command]

    func register(keyCode: Int, id: UInt32, _ action: @escaping () -> Void) {
        HotKeys.installHandler()
        HotKeys.actions[id] = action
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: OSType(0x4145524C) /* 'AERL' */, id: id)
        let status = RegisterEventHotKey(UInt32(keyCode), HotKeys.modifiers, hkID, GetApplicationEventTarget(), 0, &ref)
        if status != noErr { NSLog("AerialDesktop: shortcut \(id) is taken by another app (\(status))") }
        refs.append(ref)
    }

    private static func installHandler() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            DispatchQueue.main.async { HotKeys.actions[hk.id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

// MARK: - Lock screen / Control Center ("Now Playing")

/// Shows the aerial in macOS's Now Playing controls (lock screen, Control Center), with
/// Repeat On/Off underneath. ⏯ pauses/resumes, ⏭ is Next Aerial.
@MainActor
final class NowPlaying {
    private var lastKey = ""
    private var artwork: [String: MPMediaItemArtwork] = [:]
    var onToggle: (() -> Void)?
    var onSetPaused: ((Bool) -> Void)?
    var onNext: (() -> Void)?
    var onRepeat: ((Bool) -> Void)?

    init() {
        let c = MPRemoteCommandCenter.shared()
        c.togglePlayPauseCommand.addTarget { [weak self] _ in self?.onToggle?(); return .success }
        c.playCommand.addTarget { [weak self] _ in self?.onSetPaused?(false); return .success }
        c.pauseCommand.addTarget { [weak self] _ in self?.onSetPaused?(true); return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in self?.onNext?(); return .success }
        c.changeRepeatModeCommand.addTarget { [weak self] e in
            self?.onRepeat?(((e as? MPChangeRepeatModeCommandEvent)?.repeatType ?? .off) != .off); return .success
        }
        for cmd in [c.previousTrackCommand, c.skipBackwardCommand, c.skipForwardCommand,
                    c.seekForwardCommand, c.seekBackwardCommand, c.changePlaybackPositionCommand,
                    c.changeShuffleModeCommand, c.changePlaybackRateCommand] { cmd.isEnabled = false }
    }

    func update(id: String?, title: String, paused: Bool, repeatOn: Bool, enabled: Bool) {
        let key = "\(id ?? "-")|\(title)|\(paused)|\(repeatOn)|\(enabled)"
        guard key != lastKey else { return }
        lastKey = key
        let center = MPNowPlayingInfoCenter.default()
        let c = MPRemoteCommandCenter.shared()
        for cmd in [c.togglePlayPauseCommand, c.playCommand, c.pauseCommand, c.nextTrackCommand, c.changeRepeatModeCommand] {
            cmd.isEnabled = enabled
        }
        guard enabled else { center.nowPlayingInfo = nil; center.playbackState = .stopped; return }
        c.changeRepeatModeCommand.currentRepeatType = repeatOn ? .one : .off
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: repeatOn ? "🔁 Repeat On" : "Repeat Off",
            MPMediaItemPropertyAlbumTitle: "Aerial Desktop",
            MPNowPlayingInfoPropertyPlaybackRate: paused ? 0.0 : 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
        ]
        if let id, let art = artwork[id] { info[MPMediaItemPropertyArtwork] = art }
        center.nowPlayingInfo = info
        center.playbackState = paused ? .paused : .playing
        if let id, artwork[id] == nil { loadArtwork(id) }
    }

    /// A still from the aerial for the artwork square.
    private func loadArtwork(_ id: String) {
        Task { @MainActor in
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: videoURL(id)))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 600, height: 600)
            guard let (cg, _) = try? await gen.image(at: CMTime(seconds: 8, preferredTimescale: 600)) else { return }
            let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            artwork = [id: MPMediaItemArtwork(boundsSize: img.size) { _ in img }]   // only the latest
            lastKey = ""            // redraw with the picture
            NotificationCenter.default.post(name: .init("AerialNowPlayingArtwork"), object: nil)
        }
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let player = Player()
    var statusItem: NSStatusItem!
    var pausedByUser = defaults.bool(forKey: "paused")
    /// Keep playing the current aerial instead of moving on when its video ends.
    var repeatOne = defaults.bool(forKey: "repeat")
    /// Show in the lock screen / Control Center Now Playing controls.
    var showNowPlaying = defaults.object(forKey: "nowPlaying") as? Bool ?? true
    let nowPlaying = NowPlaying()
    var locked = false, asleep = false
    let downloader = Downloader()
    let hotKeys = HotKeys()
    let progressView = DownloadProgressView()
    var lastUIUpdate = Date.distantPast
    /// Specific aerial we set (nil while macOS's own "Shuffle All" is in charge).
    var current: String?
    /// What we last wrote to the native store; anything else there came from System Settings.
    var lastWritten: String?
    let rotation = RotationTimer()
    private var engineWritten: UInt64 = 0
    private var engineLastWrote = Date.distantPast
    /// Switching restarts the engine, which would leave a half-finished file behind for good.
    var engineIsDownloading: Bool { Date().timeIntervalSince(engineLastWrote) < 15 }

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        downloader.onFinished = { _ in catalog.load() }
        downloader.onUpdate = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Progress events arrive many times a second; redraw at most 4 times a second.
                if Date().timeIntervalSince(self.lastUIUpdate) < 0.25 && self.downloader.isBusy { return }
                self.lastUIUpdate = Date()
                self.updateIcon()
                if self.progressView.window != nil { self.progressView.update(self.downloader) }   // menu is open
            }
        }

        lastWritten = NativeWallpaper.currentDesktopAsset()
        if let id = lastWritten, !id.hasPrefix("shuffle") { current = id }
        apply(selection, restart: false)
        updatePlaying()

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(didSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(didSleep), name: NSWorkspace.willSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(didWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(didLock), name: .init("com.apple.screenIsLocked"), object: nil)
        dnc.addObserver(self, selector: #selector(didUnlock), name: .init("com.apple.screenIsUnlocked"), object: nil)
        // "Next Aerial" from outside (e.g. a Shortcuts keyboard shortcut running:
        //   osascript -l JavaScript -e '$.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately("local.aerialdesktop.next", $(), $(), true)')
        dnc.addObserver(self, selector: #selector(nextVideo), name: .init("local.aerialdesktop.next"), object: nil)
        dnc.addObserver(self, selector: #selector(downloadAllMissing), name: .init("local.aerialdesktop.downloadMissing"), object: nil)

        // Follow System Settings > Wallpaper, and re-take the assertion if WallpaperAgent restarted.
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        catalog.repairTags { [weak self] in self?.downloader.fetchSizes(catalog.missing(in: nil)) {} }

        // Shortcuts that work anywhere: ⌃⌥⌘N = Next Aerial, ⌃⌥⌘P = Pause / Resume, ⌃⌥⌘R = Repeat.
        hotKeys.register(keyCode: kVK_ANSI_N, id: 1) { [weak self] in self?.nextVideo() }
        hotKeys.register(keyCode: kVK_ANSI_P, id: 2) { [weak self] in self?.togglePause() }
        hotKeys.register(keyCode: kVK_ANSI_R, id: 3) { [weak self] in self?.toggleRepeat() }

        nowPlaying.onToggle = { [weak self] in self?.togglePause() }
        nowPlaying.onSetPaused = { [weak self] paused in
            guard let self, paused != self.pausedByUser else { return }
            self.togglePause()
        }
        nowPlaying.onNext = { [weak self] in self?.nextVideo() }
        nowPlaying.onRepeat = { [weak self] on in
            guard let self, on != self.repeatOne else { return }
            self.toggleRepeat()
        }
        NotificationCenter.default.addObserver(forName: .init("AerialNowPlayingArtwork"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshNowPlaying() }
        }
        refreshNowPlaying()

        // Continue downloads that were running when the app last quit.
        let saved = (defaults.stringArray(forKey: "downloadQueue") ?? [])
            .compactMap { catalog.assets[$0] }.filter { catalog.needsDownload($0.id) }
        downloader.discardParts(except: saved)
        if !saved.isEmpty { downloader.fetchSizes(saved) { [weak self] in self?.downloader.enqueue(saved) } }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        downloader.saveQueue()
        guard downloader.isBusy else { return .terminateNow }
        downloader.suspendForQuit { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    // MARK: playing state

    /// Play whenever the user hasn't paused and the Mac is awake and unlocked.
    /// (While locked, macOS plays the aerial on the lock screen by itself.)
    func updatePlaying() {
        // Keep holding the idle assertion through the lock screen: when you unlock, the login
        // window drops its own assertion, and if ours isn't already there the engine briefly
        // falls back to its normal mode and the video visibly slows toward a stop.
        player.wanted = !pausedByUser && !asleep
        updateIcon()
        refreshNowPlaying()
    }

    func refreshNowPlaying() {
        let title = current.map(catalog.displayName) ?? "Shuffle (picked by macOS)"
        nowPlaying.update(id: current, title: title, paused: pausedByUser, repeatOn: repeatOne, enabled: showNowPlaying)
    }

    var agentPID: pid_t = 0
    func tick() {
        // WallpaperAgent restarted (crash, update, or our own switch): our assertion died with it.
        let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.wallpaper.agent").first?.processIdentifier ?? 0
        if pid != 0 && agentPID != 0 && pid != agentPID && !switching { player.renew(after: 1) }
        agentPID = pid
        let bytes = engineBytesWritten()
        if bytes > engineWritten + 100_000 { engineLastWrote = Date() }
        engineWritten = bytes
        if !switching { player.take() }
        refreshNowPlaying()

        guard !locked, !switching, Date() > ignoreStoreUntil,
              let id = NativeWallpaper.currentDesktopAsset(), id != lastWritten else { return }
        // Changed in System Settings: go along with it.
        lastWritten = id
        rotation.cancel()
        if id.hasPrefix("shuffle") {
            // Shuffle picked in System Settings: let macOS shuffle (it keeps playing via our
            // idle assertion). Next Aerial / Category take over again when used.
            current = nil
            selection = .all
            defaults.set(selection.key, forKey: "selection")
            return
        }
        current = id                // one aerial picked in System Settings: keep it, rotate from there
        defaults.set(selection.key, forKey: "selection")
        scheduleRotation()
    }

    // MARK: switching aerials

    /// Point macOS's wallpaper (desktop + lock screen) at `id`.
    /// Order matters: releasing our assertion makes WallpaperAgent save its settings, so we
    /// release first, wait for that save, then write ours and force-restart the agent.
    var switching = false
    var ignoreStoreUntil = Date.distantPast
    func setNative(_ id: String) {
        guard id != lastWritten, !switching else { return }
        switching = true
        lastWritten = id
        ignoreStoreUntil = Date().addingTimeInterval(10)
        player.release()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
            if !NativeWallpaper.set(id) { NSLog("AerialDesktop: could not write wallpaper store") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                switching = false
                agentPID = 0            // the restart was ours, so tick() shouldn't react to it
                player.take()
            }
        }
    }

    func apply(_ sel: Selection, restart: Bool = true) {
        selection = sel
        defaults.set(sel.key, forKey: "selection")
        rotation.cancel()
        // macOS's own shuffle ignores "skip" requests, so we always do the shuffling:
        // set one specific aerial, then move to the next when its video ends.
        if restart || current == nil || !catalog.videos(for: sel).map(assetID).contains(current!) {
            playNext()
        } else {
            scheduleRotation()
        }
    }

    /// Next aerial within the chosen category/place (we do the shuffling).
    func playNext() {
        guard !switching else { return }
        let pool = catalog.videos(for: selection).map(assetID).filter { $0 != current && !catalog.outdated.contains($0) }
        guard let id = pool.randomElement() ?? current else { return }
        current = id
        setNative(id)
        scheduleRotation()
    }

    func scheduleRotation() {
        rotation.cancel()
        guard let id = current, !repeatOne else { return }
        rotation.schedule(after: {
            let secs = (try? await AVURLAsset(url: videoURL(id)).load(.duration).seconds) ?? 300
            return max(60, secs.isFinite ? secs : 300)
        }) { [weak self] in
            guard let self else { return }
            if self.locked || self.asleep || self.pausedByUser || self.engineIsDownloading { self.scheduleRotation() }
            else { self.playNext() }
        }
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        catalog.load()
        let nowTitle = "Now Playing: " + (current.map(catalog.displayName) ?? "Shuffle (picked by macOS)")
        let now = NSMenuItem(title: nowTitle, action: nil, keyEquivalent: "")
        now.isEnabled = false
        menu.addItem(now)
        menu.addItem(.separator())
        add(menu, "Next Aerial", #selector(nextVideo), "n").keyEquivalentModifierMask = HotKeys.menuModifiers
        let rep = add(menu, current == nil ? "Repeat This Aerial (press Next first)" : "Repeat This Aerial",
                      #selector(toggleRepeat), "r")
        rep.keyEquivalentModifierMask = HotKeys.menuModifiers
        rep.state = repeatOne ? .on : .off
        rep.isEnabled = current != nil || repeatOne

        let catItem = NSMenuItem(title: "Category", action: nil, keyEquivalent: "")
        let cats = NSMenu()
        cats.addItem(choice("Shuffle All", .all, count: catalog.downloaded.count))
        cats.addItem(.separator())
        for c in catalog.categories {
            let have = catalog.members(of: c.group.id).filter { catalog.downloaded.contains($0.id) }
            guard !have.isEmpty else { continue }
            let sub = NSMenu()
            sub.addItem(choice("All " + c.group.name, .category(c.group.id), count: have.count))
            let places = c.places.filter { p in have.contains { $0.groups.contains(p.id) } }
            if !places.isEmpty { sub.addItem(.separator()) }
            for p in places {
                sub.addItem(choice(p.name, .place(p.id), count: have.filter { $0.groups.contains(p.id) }.count))
            }
            let item = NSMenuItem(title: c.group.name, action: nil, keyEquivalent: "")
            item.submenu = sub
            let inThis = selection == .category(c.group.id) || c.places.contains { selection == .place($0.id) }
            item.state = inThis ? .mixed : .off
            cats.addItem(item)
        }
        catItem.submenu = cats
        menu.addItem(catItem)
        menu.addItem(downloadMenuItem())

        let np = add(menu, "Show on Lock Screen", #selector(toggleNowPlaying), "")
        np.state = showNowPlaying ? .on : .off
        np.toolTip = "Shows the aerial, Repeat On/Off, and pause/next buttons in the lock screen and Control Center media controls."
        add(menu, pausedByUser ? "Resume" : "Pause", #selector(togglePause), "p").keyEquivalentModifierMask = HotKeys.menuModifiers
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Aerial Desktop", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @discardableResult
    func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let i = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    func choice(_ title: String, _ sel: Selection, count: Int) -> NSMenuItem {
        let item = NSMenuItem(title: "\(title)  (\(count))", action: #selector(pick(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = sel.key
        item.state = selection == sel ? .on : .off
        return item
    }

    @objc func pick(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        apply(Selection(key: key))
    }

    @objc func nextVideo() { playNext() }

    @objc func toggleNowPlaying() {
        showNowPlaying.toggle()
        defaults.set(showNowPlaying, forKey: "nowPlaying")
        refreshNowPlaying()
    }

    @objc func toggleRepeat() {
        // In macOS's own shuffle we can't tell which aerial is on screen, so there's nothing to repeat yet.
        guard current != nil || repeatOne else { NSSound.beep(); return }
        repeatOne.toggle()
        defaults.set(repeatOne, forKey: "repeat")
        scheduleRotation()          // off: move on when this video ends; on: stay
        refreshNowPlaying()
    }

    @objc func togglePause() {
        pausedByUser.toggle()
        defaults.set(pausedByUser, forKey: "paused")
        updatePlaying()
    }

    func downloadMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Download Aerials", action: nil, keyEquivalent: "")
        let m = NSMenu()
        if downloader.isBusy {
            let t = NSMenuItem()
            t.view = progressView          // live: bars, speed and time left update while the menu is open
            progressView.update(downloader)
            m.addItem(t)
            add(m, "Cancel Downloads", #selector(cancelDownloads), "")
            m.addItem(.separator())
        }
        if downloader.pausedForSpace || downloader.waitingForNetwork {
            let lines = downloader.pausedForSpace
                ? ["Downloads paused: disk almost full",
                   "\(downloader.pending.count) waiting · resumes when \(gb(downloadReserve))+ is free"]
                : ["Waiting for the connection…",
                   "\(downloader.pending.count) waiting · continues by itself"]
            for line in lines {
                let i = NSMenuItem(title: line, action: nil, keyEquivalent: ""); i.isEnabled = false; m.addItem(i)
            }
            add(m, "Cancel Downloads", #selector(cancelDownloads), "")
            m.addItem(.separator())
        }
        let free = NSMenuItem(title: "\(gb(freeSpace())) free on disk (downloads keep \(gb(downloadReserve)) free)", action: nil, keyEquivalent: "")
        free.isEnabled = false
        m.addItem(free)
        let removedNow = catalog.removed.compactMap { catalog.assets[$0] }.filter { !catalog.downloaded.contains($0.id) }
        if !removedNow.isEmpty {
            let r = NSMenuItem(title: "\(removedNow.count) removed by macOS to free space", action: nil, keyEquivalent: "")
            r.isEnabled = false
            r.toolTip = "macOS treats aerials as purgeable and deletes them when the disk runs low."
            m.addItem(r)
            m.addItem(downloadChoice("Download Removed Again", removedNow))
            m.addItem(.separator())
        }
        let allMissing = catalog.missing(in: nil)
        if allMissing.isEmpty {
            let none = NSMenuItem(title: "All aerials are downloaded", action: nil, keyEquivalent: "")
            none.isEnabled = false
            m.addItem(none)
        } else {
            m.addItem(downloadChoice("Everything Missing", allMissing))
            m.addItem(.separator())
            for c in catalog.categories {
                let missing = catalog.missing(in: c.group.id)
                guard !missing.isEmpty else { continue }
                let sub = NSMenu()
                sub.addItem(downloadChoice("All Missing " + c.group.name, missing))
                let places = c.places.compactMap { p -> (Group, [Asset])? in
                    let mp = missing.filter { $0.groups.contains(p.id) }
                    return mp.isEmpty ? nil : (p, mp)
                }
                if !places.isEmpty { sub.addItem(.separator()) }
                for (p, mp) in places { sub.addItem(downloadChoice(p.name, mp)) }
                let ci = NSMenuItem(title: c.group.name + " (\(missing.count) missing)", action: nil, keyEquivalent: "")
                ci.submenu = sub
                m.addItem(ci)
            }
        }
        item.submenu = m
        if downloader.isBusy {
            item.title = "Download Aerials — \(Int(downloader.overallProgress * 100))%  ·  \(downloader.speed > 0 ? formatBytes(Int64(downloader.speed)) + "/s" : "starting…")"
        }
        return item
    }

    func downloadChoice(_ title: String, _ assets: [Asset]) -> NSMenuItem {
        let i = NSMenuItem(title: "\(title)  (\(assets.count), \(gb(downloader.size(of: assets))))",
                           action: #selector(download(_:)), keyEquivalent: "")
        i.target = self
        i.representedObject = assets.map(\.id)
        return i
    }

    @objc func downloadAllMissing() {
        catalog.load()
        startDownload(catalog.missing(in: nil).map(\.id))
    }

    @objc func download(_ sender: NSMenuItem) {
        guard let ids = sender.representedObject as? [String] else { return }
        startDownload(ids)
    }

    func startDownload(_ ids: [String]) {
        let assets = ids.compactMap { catalog.assets[$0] }.filter { catalog.needsDownload($0.id) }
        downloader.fetchSizes(assets) { [self] in
            // Whatever fits downloads now; the rest waits until there's room (see downloadReserve).
            downloader.enqueue(assets)
        }
    }

    @objc func cancelDownloads() { downloader.cancel() }

    private var iconName = ""
    func updateIcon() {
        let name = downloader.isBusy ? "arrow.down.circle"
            : downloader.pausedForSpace ? "externaldrive.badge.exclamationmark"
            : downloader.waitingForNetwork ? "wifi.exclamationmark"
            : (pausedByUser ? "pause.rectangle" : "play.tv")
        guard name != iconName, let button = statusItem?.button else { return }   // called often; redrawing isn't free
        iconName = name
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: "Aerial Desktop")
    }

    // While you're away the rotation clock stops, so the wallpaper doesn't change the moment
    // you come back; the aerial gets a full play after unlock before the next one.
    @objc func didLock() { locked = true; rotation.cancel(); updatePlaying() }
    @objc func didUnlock() { locked = false; scheduleRotation(); updatePlaying() }
    @objc func didSleep() { asleep = true; rotation.cancel(); updatePlaying() }
    @objc func didWake() { asleep = false; if !locked { scheduleRotation() }; updatePlaying() }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
