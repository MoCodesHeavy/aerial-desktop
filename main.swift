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
import IOKit.ps
import MediaPlayer
import OSLog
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

/// Readable in Console and with `log show` (NSLog's text shows up there as <private>).
let logger = Logger(subsystem: "local.aerialdesktop", category: "app")
func logLine(_ text: String) {
    logger.notice("\(text, privacy: .public)")
    LogFile.add(text)
}

/// The same lines in a file of our own: macOS sometimes drops an app's lines from its log within
/// days, and then there's nothing to look at when something went wrong. Stays under 300 KB.
enum LogFile {
    static let url = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Aerial Desktop/log.txt")
    static var limit = 300_000
    private static let queue = DispatchQueue(label: "local.aerialdesktop.log")
    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private static var last = (text: "", at: Date.distantPast)

    static func add(_ text: String) {
        queue.sync {
            // The same problem over and over would push out everything else.
            if text == last.text && Date().timeIntervalSince(last.at) < 600 { return }
            last = (text, Date())
            let line = Data("\(time.string(from: Date()))  \(text)\n".utf8)
            guard let file = try? FileHandle(forWritingTo: url), let size = try? file.seekToEnd() else {
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? line.write(to: url)
                return
            }
            try? file.write(contentsOf: line)
            try? file.close()
            // Too long: keep the newer half, from the start of a line.
            if size > UInt64(limit), let all = try? Data(contentsOf: url) {
                let half = all.suffix(limit / 2)
                try? Data(half.drop { $0 != 10 }.dropFirst()).write(to: url, options: .atomic)
            }
        }
    }
}

/// The one private call the app can't do without. The framework is linked weakly, so if a macOS
/// update removes the call, the app still opens and can say so, instead of crashing at launch.
let macOSCanKeepPlaying = dlsym(UnsafeMutableRawPointer(bitPattern: -2),   // RTLD_DEFAULT
                                "$s9Wallpaper0A25PresentationModeAssertionC08takeIdleD0ACXDyYaKFZ") != nil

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
    static func source(of file: URL) -> String? { read("SourceURL", file) }
    static func etag(of file: URL) -> String? { read("LastETag", file) }

    private static func read(_ name: String, _ file: URL) -> String? {
        let size = getxattr(file.path, name, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard getxattr(file.path, name, &bytes, size, 0, 0) == size else { return nil }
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

// MARK: - macOS's aerial engine, seen from outside

/// What the process that plays the aerials is up to. Everything here only looks.
enum Engine {
    static func pids() -> [pid_t] {
        var all = [pid_t](repeating: 0, count: 8192)
        let count = proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.size))
        return all.prefix(Int(max(0, count))).filter { pid in
            var name = [CChar](repeating: 0, count: 64)
            proc_name(pid, &name, UInt32(name.count))
            return String(cString: name) == "WallpaperAerialsExtension"
        }
    }

    static func openFiles(_ pid: pid_t) -> [String] {
        let need = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard need > 0 else { return [] }
        let one = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(need) / one + 16)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * one))
        return fds.prefix(Int(max(0, got)) / one).compactMap { fd in
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { return nil }
            var v = vnode_fdinfowithpath()
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &v,
                                 Int32(MemoryLayout<vnode_fdinfowithpath>.size)) > 0 else { return nil }
            return withUnsafeBytes(of: &v.pvip.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        }
    }

    /// Switching restarts the engine. In the middle of a download that would leave the unfinished
    /// file behind for good, so the app checks this first.
    static func isDownloading(_ pids: [pid_t] = pids()) -> Bool {
        pids.contains { openFiles($0).contains { $0.contains("/CFNetworkDownload_") } }
    }

    /// How much of its downloads is there so far; nil if there are none.
    static func downloadedSoFar() -> Int64? {
        let parts = pids().flatMap(openFiles).filter { $0.contains("/CFNetworkDownload_") }
        guard !parts.isEmpty else { return nil }
        return parts.reduce(0) { sum, path in
            var info = stat()
            return stat(path, &info) == 0 ? sum + Int64(info.st_size) : sum
        }
    }

    /// The aerial that is really on screen, also when macOS does its own shuffling.
    static func playing() -> String? {
        let ids = Set(pids().flatMap(openFiles).filter { $0.hasPrefix(videosDir.path) && $0.hasSuffix(".mov") }
            .map { assetID(URL(fileURLWithPath: $0)) })
        return ids.count == 1 ? ids.first : nil      // several: in between two, or different per display
    }

    /// Processor time used so far, in seconds. It keeps rising while an aerial plays.
    static func cpuSeconds() -> Double {
        var base = mach_timebase_info(); mach_timebase_info(&base)
        return pids().reduce(0) { sum, pid in
            var info = rusage_info_v2()
            let ok = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
            }
            return ok == 0 ? sum + Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom) / 1e9 : sum
        }
    }
}

/// Notices when the wallpaper should be moving but isn't, and says when to start it again.
struct Watchdog {
    enum Verdict: Equatable { case fine, restart, givenUp }
    private var last: (cpu: Double, at: Date)?
    private(set) var tries = 0
    /// Share of one processor core. On an M2, playing takes about 10% and a still picture under 0.4%.
    static let still = 0.015

    /// Forget the last measurement (playback was paused, or an aerial just switched).
    mutating func pause() { last = nil }

    mutating func check(cpu: Double, at now: Date) -> Verdict {
        guard let before = last, cpu >= before.cpu else { last = (cpu, now); return .fine }   // first look, or a new engine
        let secs = now.timeIntervalSince(before.at)
        guard secs >= 20 else { return tries > 3 ? .givenUp : .fine }
        last = (cpu, now)
        if (cpu - before.cpu) / secs > Watchdog.still { tries = 0; return .fine }
        tries += 1
        return tries <= 3 ? .restart : .givenUp      // it may be covered by a full-screen app: don't keep at it
    }
}

// MARK: - Time of day

/// How dark or light an aerial is, and what suits the light outside.
enum Mood: Int {
    case night, twilight, day

    /// From Apple's own naming where that says it ("Tahoe Night"), else from how bright its picture is.
    static func of(words: String, brightness: Double?) -> Mood? {
        let w = Set(words.uppercased().components(separatedBy: CharacterSet.letters.inverted))
        if !w.isDisjoint(with: ["NIGHT", "AURORA", "DARK"]) { return .night }
        if !w.isDisjoint(with: ["SUNSET", "SUNRISE", "EVENING", "MORNING", "DUSK", "DAWN"]) { return .twilight }
        if !w.isDisjoint(with: ["DAY", "LIGHT"]) { return .day }
        return brightness.map { $0 < 0.21 ? .night : $0 < 0.30 ? .twilight : .day }
    }

    static func now(_ date: Date = Date(), zone: TimeZone = .current) -> Mood {
        let p = Sun.place(of: zone)
        let height = Sun.height(at: date, latitude: p.latitude, longitude: p.longitude)
        return height < -4 ? .night : height < 8 ? .twilight : .day
    }

    /// Average brightness of a picture, 0 (black) to 1 (white).
    static func brightness(ofPicture file: URL) -> Double? {
        guard let src = CGImageSourceCreateWithURL(file as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        var px = [UInt8](repeating: 0, count: 16 * 10 * 4)
        guard let c = CGContext(data: &px, width: 16, height: 10, bitsPerComponent: 8, bytesPerRow: 64,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.draw(img, in: CGRect(x: 0, y: 0, width: 16, height: 10))
        var sum = 0.0
        for i in stride(from: 0, to: px.count, by: 4) {
            sum += 0.2126 * Double(px[i]) + 0.7152 * Double(px[i + 1]) + 0.0722 * Double(px[i + 2])
        }
        return sum / 160 / 255
    }
}

enum Sun {
    /// Height of the sun above the horizon, in degrees (good to a fraction of a degree).
    static func height(at date: Date, latitude: Double, longitude: Double) -> Double {
        let rad = Double.pi / 180
        let d = date.timeIntervalSince1970 / 86400 - 10957.5                 // days since noon, January 1, 2000
        let g = (357.529 + 0.98560028 * d) * rad
        let l = (280.459 + 0.98564736 * d + 1.915 * sin(g) + 0.020 * sin(2 * g)) * rad
        let tilt = (23.439 - 0.00000036 * d) * rad
        let declination = asin(sin(tilt) * sin(l))
        let ascension = atan2(cos(tilt) * sin(l), cos(l))
        let sidereal = (18.697374558 + 24.06570982441908 * d).truncatingRemainder(dividingBy: 24) * 15 * rad
        let hour = sidereal + longitude * rad - ascension
        return asin(sin(latitude * rad) * sin(declination) + cos(latitude * rad) * cos(declination) * cos(hour)) / rad
    }

    /// Roughly where this Mac is: the main city of its time zone, from a table that's part of macOS.
    /// Close enough for daylight, and it needs no location permission.
    static func place(of zone: TimeZone) -> (latitude: Double, longitude: Double) {
        let table = (try? String(contentsOfFile: "/usr/share/zoneinfo/zone.tab", encoding: .utf8)) ?? ""
        for line in table.split(separator: "\n") where !line.hasPrefix("#") {
            let f = line.split(separator: "\t")
            if f.count >= 3, f[2] == zone.identifier, let p = parse(String(f[1])) { return p }
        }
        let standard = Double(zone.secondsFromGMT()) - zone.daylightSavingTimeOffset()
        return (35, standard / 240)                                          // 15 degrees per hour
    }

    /// "+415100-0873900" or "+1924-09909"
    static func parse(_ s: String) -> (latitude: Double, longitude: Double)? {
        guard let split = s.dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }) else { return nil }
        func degrees(_ part: Substring, _ digits: Int) -> Double? {
            let n = part.dropFirst()
            guard let deg = Double(n.prefix(digits)), let min = Double(n.dropFirst(digits).prefix(2)) else { return nil }
            let v = deg + min / 60 + (Double(n.dropFirst(digits + 2)) ?? 0) / 3600
            return part.first == "-" ? -v : v
        }
        guard let lat = degrees(s[..<split], 2), let lon = degrees(s[split...], 3) else { return nil }
        return (lat, lon)
    }
}

// MARK: - Shuffling

/// Picks at random, but lets every aerial have its turn before one comes back.
struct Shuffler {
    /// Aerials that had their turn, longest ago first.
    var played: [String] = []

    mutating func next(from pool: [String]) -> String? {
        guard !pool.isEmpty else { return nil }
        let had = Set(played)
        var fresh = pool.filter { !had.contains($0) }
        if fresh.isEmpty {                       // all had a turn: start again, but not with the latest ones
            let inPool = Set(pool)
            fresh = Array(played.filter(inPool.contains).prefix(max(1, pool.count / 2)))
            let again = Set(fresh)
            played.removeAll(where: again.contains)
        }
        return fresh.randomElement()
    }

    mutating func showed(_ id: String) {
        played.removeAll { $0 == id }
        played.append(id)
    }
}

// MARK: - Apple's aerial catalog

struct Group { let id: String; let name: String; let order: Int }
struct Category { let group: Group; let places: [Group] }
struct Asset {
    let id: String; let name: String; let groups: Set<String>; let url: URL?
    /// Made for rotated displays; stretched on a normal one.
    var portrait = false
    /// Apple's own names for it, which often give away the time of day.
    var words = ""
}

enum Selection: Equatable {
    case all, favorites, category(String), place(String)
    var key: String {
        switch self { case .all: return "all"; case .favorites: return "favorites"; case .category(let i): return "cat:" + i; case .place(let i): return "place:" + i }
    }
    init(key: String) {
        if key.hasPrefix("cat:") { self = .category(String(key.dropFirst(4))) }
        else if key.hasPrefix("place:") { self = .place(String(key.dropFirst(6))) }
        else { self = key == "favorites" ? .favorites : .all }
    }
}

final class Catalog {
    var categories: [Category] = []     // every category/place in Apple's catalog
    var assets: [String: Asset] = [:]   // every aerial in Apple's catalog
    var downloaded: Set<String> = []
    /// Aerials that were on this Mac and have since been deleted (macOS purges them for space).
    var removed: Set<String> = Set(defaults.stringArray(forKey: "removedAerials") ?? [])
    /// Downloaded aerials macOS would download again if we played them (see DownloadTags).
    var outdated: Set<String> = []
    var favorites: Set<String> = Set(defaults.stringArray(forKey: "favorites") ?? []) {
        didSet { defaults.set(favorites.sorted(), forKey: "favorites") }
    }
    /// "Never Show This One": left out of shuffling and of downloads.
    var hidden: Set<String> = Set(defaults.stringArray(forKey: "hidden") ?? []) {
        didSet { defaults.set(hidden.sorted(), forKey: "hidden") }
    }
    private var brightness: [String: Double] = (defaults.dictionary(forKey: "brightness") as? [String: Double]) ?? [:]
    private var manifestDate: Date?

    init() { load() }

    var isReadable: Bool { !assets.isEmpty }

    /// See what's on disk, and read Apple's list again if it changed.
    func load() {
        downloaded = Set(allVideos().map(assetID))
        var seen = Set(defaults.stringArray(forKey: "seenAerials") ?? [])
        let gone = seen.subtracting(downloaded).subtracting(removed)
        if !gone.isEmpty { logLine("\(gone.count) aerials are gone, probably removed by macOS (\(gb(freeSpace())) free)") }
        removed.formUnion(gone)
        removed.subtract(downloaded)            // downloaded again
        seen.formUnion(downloaded)
        seen.subtract(removed)
        defaults.set(Array(seen), forKey: "seenAerials")
        defaults.set(Array(removed), forKey: "removedAerials")
        readList()
        findOutdated()
    }

    private func readList() {
        let list = manifestDir.appendingPathComponent("entries.json")
        let date = (try? fm.attributesOfItem(atPath: list.path))?[.modificationDate] as? Date
        guard assets.isEmpty || date != manifestDate else { return }
        // If it can't be read (macOS may be replacing it), keep what we had.
        guard let data = try? Data(contentsOf: list),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = json["assets"] as? [[String: Any]], !entries.isEmpty else { return }
        manifestDate = date
        categories = []; assets = [:]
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

        for a in entries {
            guard let id = a["id"] as? String else { continue }
            let variant = a["variant"] as? [String: Any]
            let words = [a["accessibilityLabel"], a["shotID"], variant?["appearance"]].compactMap { $0 as? String }
            var name = text(a["localizedNameKey"])
            if name == a["localizedNameKey"] as? String, let label = a["accessibilityLabel"] as? String { name = label }
            assets[id] = Asset(id: id, name: name,
                               groups: Set((a["categories"] as? [String] ?? []) + (a["subcategories"] as? [String] ?? [])),
                               url: Catalog.videoAddress(a),
                               portrait: variant?["orientation"] as? String == "portrait",
                               words: words.joined(separator: " "))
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
    }

    /// Apple may rename this field one day, as it did before; then take the closest one.
    static func videoAddress(_ entry: [String: Any]) -> URL? {
        let names = entry.keys.filter { $0.hasPrefix("url-4K") }.sorted()
        let name = names.first { $0 == "url-4K-SDR-240FPS" } ?? names.first { $0.contains("SDR") } ?? names.first
        return name.flatMap { entry[$0] as? String }.flatMap(URL.init(string:))
    }

    // MARK: time of day

    func thumbnail(_ id: String) -> URL { aerialsDir.appendingPathComponent("thumbnails/\(id).png") }

    func mood(of id: String) -> Mood? { assets[id].flatMap { Mood.of(words: $0.words, brightness: brightness[id]) } }

    /// Measure how bright each aerial is, from Apple's thumbnails. Takes a moment once, then it's remembered.
    func learnBrightness(then: @escaping () -> Void = {}) {
        let todo = assets.keys.filter { brightness[$0] == nil }.map { ($0, thumbnail($0)) }
        guard !todo.isEmpty else { return then() }
        DispatchQueue.global(qos: .utility).async {
            let found = todo.compactMap { id, file in Mood.brightness(ofPicture: file).map { (id, $0) } }
            DispatchQueue.main.async {
                self.brightness.merge(found) { _, new in new }
                defaults.set(self.brightness, forKey: "brightness")
                then()
            }
        }
    }

    /// The ones that suit the light outside; if that's only a few, the next closest too.
    func fitting(_ now: Mood, _ ids: [String]) -> [String] {
        for distance in 0...1 {
            let fit = ids.filter { id in mood(of: id).map { abs($0.rawValue - now.rawValue) <= distance } ?? false }
            if fit.count >= min(3, ids.count) { return fit }
        }
        return ids
    }

    // MARK: tags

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
        assets.values.filter { !$0.portrait && (group == nil || $0.groups.contains(group!)) }
    }
    func missing(in group: String?) -> [Asset] {
        members(of: group).filter { needsDownload($0.id) && $0.url != nil && !hidden.contains($0.id) }
    }
    /// Deleted by macOS to make room.
    var removedByMacOS: [Asset] { missing(in: nil).filter { removed.contains($0.id) } }

    /// What can be shown for this choice. Never empty while there's any aerial at all.
    func videos(for sel: Selection) -> [URL] {
        let all = allVideos().filter { assets[assetID($0)]?.portrait != true }   // macOS sometimes fetches one by itself
        let pick = all.filter { url in
            switch sel {
            case .all: return true
            case .favorites: return favorites.contains(assetID(url))
            case .category(let g), .place(let g): return assets[assetID(url)]?.groups.contains(g) == true
            }
        }
        let wanted = pick.isEmpty ? all : pick
        let shown = wanted.filter { !hidden.contains(assetID($0)) }
        return shown.isEmpty ? wanted : shown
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

    enum Desktop: Equatable {
        case aerial(String)
        case other          // a photo, a color, ...
        case unknown        // can't read macOS's settings
    }

    /// What the desktop is set to show.
    static func desktop() -> Desktop {
        guard let root = read() else { return .unknown }
        // Normally one setting for everything; otherwise one per display or Space.
        var parts = root["AllSpacesAndDisplays"].map(desktopParts) ?? []
        if parts.isEmpty { parts = ["Displays", "Spaces"].compactMap { root[$0] }.flatMap(desktopParts) }
        guard !parts.isEmpty else { return .unknown }
        let choices = parts.flatMap(aerialChoices)
        guard !choices.isEmpty else { return .other }
        return choices.lazy.compactMap(assetID(of:)).first.map(Desktop.aerial) ?? .unknown
    }

    private static func desktopParts(in obj: Any) -> [Any] {
        guard let d = obj as? NSDictionary else { return [] }
        // "Linked": the desktop and the screen saver share one setting.
        return d.flatMap { key, value in ["Desktop", "Linked"].contains(key as? String) ? [value] : desktopParts(in: value) }
    }

    /// Point every aerial choice at `id`, then restart WallpaperAgent so it shows it.
    @discardableResult
    static func set(_ id: String) -> Bool {
        guard let root = read() else { return false }
        let choices = aerialChoices(in: root)
        guard !choices.isEmpty,
              let cfg = try? PropertyListSerialization.data(fromPropertyList: ["assetID": id], format: .binary, options: 0) else { return false }
        choices.forEach { $0["Configuration"] = cfg }
        guard let out = try? PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0) else { return false }
        return write(out)
    }

    /// Replace macOS's wallpaper settings, and restart WallpaperAgent so it reads them.
    @discardableResult
    static func write(_ settings: Data) -> Bool {
        guard (try? settings.write(to: indexPlist, options: .atomic)) != nil else { return false }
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
/// Files that aren't complete yet, one per aerial. They're written here from the first byte, so
/// they can be continued after quitting, a crash or a restart, and nothing is left anywhere else.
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

final class Downloader: NSObject, URLSessionDataDelegate {
    var pending: [Asset] = []
    var active: Asset?
    private var output: FileHandle?     // the active file, while the server is sending it
    private var startedAt: Int64 = 0    // how much of it we already had when we asked
    private var wholeSize: Int64?       // what the server says the complete file is
    private var accepted = false        // the server sent (the rest of) the file, not something else
    var done = 0, total = 0
    /// Files Apple's server refused, until a retry works.
    private var failedIDs: Set<String> = []
    var failedCount: Int { failedIDs.count }
    var failed: [Asset] = []
    var retryRound = 0
    var onUpdate: (() -> Void)?
    var onFinished: ((Asset) -> Void)?
    lazy var session: URLSession = {
        let c = URLSessionConfiguration.default
        c.urlCache = nil                // the videos go into their own file, not into a cache as well
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }()
    var task: URLSessionDataTask?
    var freeSpaceNow: () -> Int64 = freeSpace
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
    var spaceCheckEvery: Double = 60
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
        let new = assets.filter { !onTheWay.contains($0.id) && $0.url != nil }
        pending += new; total += new.count
        totalBytes += size(of: new)
        retryRound = 0                      // asked again: failed files get their retries again
        saveQueue()
        if active == nil { startNext() }
        onUpdate?()
    }

    func cancel() {
        stopTask()
        pending = []; active = nil; failed = []
        discardParts()
        stopWaiting()
        resetCounters()
        saveQueue()
        onUpdate?()
    }

    private func stopTask() {
        task?.cancel(); task = nil
        try? output?.close(); output = nil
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

    /// Called when the app quits. What's downloaded so far of the current file is already on disk.
    func suspendForQuit() {
        saveQueue()
        stopTask()
    }

    // MARK: files that aren't complete yet

    private func partFile(_ a: Asset) -> URL { partsDir.appendingPathComponent(a.id + ".part") }

    private func fileSize(_ file: URL) -> Int64 {
        ((try? fm.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// How much of this file is already here, if it can be continued. The server's tag (ETag) goes
    /// with the request, so if Apple replaced the video in the meantime, it's sent from the start.
    private func usablePart(_ a: Asset) -> Int64 {
        let part = partFile(a)
        guard DownloadTags.source(of: part) == a.url?.absoluteString,
              let etag = DownloadTags.etag(of: part), !etag.hasPrefix("W/") else { return 0 }
        return fileSize(part)
    }

    /// Delete the parts of files that won't be continued.
    func discardParts(except keep: [Asset] = []) {
        discardOldParts()
        let keep = Set(keep.map { $0.id + ".part" })
        for name in (try? fm.contentsOfDirectory(atPath: partsDir.path)) ?? [] where !keep.contains(name) {
            try? fm.removeItem(at: partsDir.appendingPathComponent(name))
        }
    }

    /// Before version 2.0 the parts were in the temp folder, and a note here (a keyed archive) named each one.
    private func discardOldParts() {
        let notes = ((try? fm.contentsOfDirectory(atPath: partsDir.path)) ?? []).filter { !$0.hasSuffix(".part") }
        for note in notes.map(partsDir.appendingPathComponent) + [supportDir.appendingPathComponent("resume.data")] {
            guard let data = try? Data(contentsOf: note) else { continue }
            if let u = try? NSKeyedUnarchiver(forReadingFrom: data) {
                u.requiresSecureCoding = false
                let info = u.decodeObject(forKey: "NSKeyedArchiveRootObjectKey") as? [String: Any]
                if let name = info?["NSURLSessionResumeInfoTempFileName"] as? String,
                   name.hasPrefix("CFNetworkDownload_"), !name.contains("/") {
                    try? fm.removeItem(at: fm.temporaryDirectory.appendingPathComponent(name))
                }
            }
            try? fm.removeItem(at: note)
        }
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
        guard hasRoom(for: a) else { return pauseForSpace(a) }
        let have = usablePart(a)
        active = a; written = have; startedAt = have; wholeSize = nil; accepted = false
        expected = size(of: a); lastSample = nil
        var r = URLRequest(url: a.url!)
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if have > 0 {
            r.setValue("bytes=\(have)-", forHTTPHeaderField: "Range")
            r.setValue(DownloadTags.etag(of: partFile(a)), forHTTPHeaderField: "If-Range")
        }
        task = session.dataTask(with: r)
        task?.resume()
        saveQueue()
        onUpdate?()
    }

    private func hasRoom(for a: Asset) -> Bool {
        freeSpaceNow() - max(0, size(of: a) - usablePart(a)) >= downloadReserve
    }

    private func pauseForSpace(_ a: Asset) {
        stopTask()
        pending.insert(a, at: 0)
        active = nil; written = 0; speed = 0
        pausedForSpace = true
        logLine("downloads paused, \(gb(freeSpaceNow())) free")
        saveQueue(); onUpdate?()
        spaceTimer?.invalidate()
        spaceTimer = Timer.scheduledTimer(withTimeInterval: spaceCheckEvery, repeats: true) { [weak self] _ in
            guard let self, self.pausedForSpace, self.active == nil else { return }
            if self.pending.first.map(self.hasRoom) ?? true { self.startNext() }
        }
    }

    private func giveUpOn(_ a: Asset, _ why: String) {
        logLine("download failed for \(a.name): \(why)")
        try? fm.removeItem(at: partFile(a))
        failed.append(a)
        failedIDs.insert(a.id)
        written = 0
        startNext()
    }

    // MARK: receiving

    func urlSession(_ s: URLSession, dataTask t: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler answer: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard t === task, let a = active, let source = a.url, let h = response as? HTTPURLResponse else { return answer(.cancel) }
        let part = partFile(a)
        // "bytes 1000-1999/5000", or "bytes */5000" when there's nothing left to send
        let range = h.value(forHTTPHeaderField: "Content-Range")
        let total = range?.split(separator: "/").last.flatMap { Int64($0) }
        switch h.statusCode {
        case 200:                                   // the whole file, from the start
            written = 0; startedAt = 0
            wholeSize = h.expectedContentLength > 0 ? h.expectedContentLength : nil
            try? fm.createDirectory(at: partsDir, withIntermediateDirectories: true)
            try? fm.removeItem(at: part)
            // Tagged from the start, so macOS never sees an untagged file (it would download it again).
            guard fm.createFile(atPath: part.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                  DownloadTags.write(source: source.absoluteString, etag: h.value(forHTTPHeaderField: "ETag"), to: part) else { break }
            output = try? FileHandle(forWritingTo: part)
            accepted = output != nil
        case 206 where range?.hasPrefix("bytes \(startedAt)-") == true && fileSize(part) == startedAt:
            wholeSize = total
            output = try? FileHandle(forWritingTo: part)
            _ = try? output?.seekToEnd()
            accepted = output != nil
        case 416:
            wholeSize = total                       // we may have all of it already: finish() checks
            accepted = total != nil
        default: break                              // refused
        }
        if let wholeSize { expected = wholeSize }
        answer(.allow)
    }

    func urlSession(_ s: URLSession, dataTask t: URLSessionDataTask, didReceive data: Data) {
        guard t === task, let a = active, let output else { return }     // no file: an error page, ignore it
        do { try output.write(contentsOf: data) } catch {
            logLine("could not write \(a.name): \(error.localizedDescription)")
            stopTask()
            if (error as NSError).isDiskFull || freeSpaceNow() < downloadReserve { pauseForSpace(a) }
            else { giveUpOn(a, "can't write to disk") }
            return
        }
        written += Int64(data.count)
        networkDelay = firstNetworkDelay
        let now = Date()
        if let last = lastSample {
            let dt = now.timeIntervalSince(last.time)
            if dt >= 0.5 {
                let instant = Double(written - last.bytes) / dt
                speed = speed == 0 ? instant : speed * 0.7 + instant * 0.3   // smooth it
                lastSample = (now, written)
                // Something else is filling the disk: stop before macOS starts deleting aerials.
                if freeSpaceNow() < downloadReserve { return pauseForSpace(a) }
            }
        } else {
            lastSample = (now, written)
        }
        onUpdate?()
    }

    func urlSession(_ s: URLSession, task t: URLSessionTask, didCompleteWithError error: Error?) {
        guard t === task, let a = active else { return }
        stopTask()
        if let error, !Downloader.hopeless.contains((error as? URLError)?.code ?? .unknown) {
            // The connection dropped (or the Mac slept). That isn't the file's fault, and the next
            // file would fail too, so keep the whole queue and try again in a moment.
            logLine("connection problem at \(a.name): \(error.localizedDescription)")
            // Continue the same file, unless it got nothing this time: then let another go first.
            pending.insert(a, at: written > startedAt ? 0 : pending.count)
            active = nil
            return waitForNetwork()
        }
        if let problem = error?.localizedDescription ?? finish(a, t.response) { return giveUpOn(a, problem) }
        done += 1
        doneBytes += size(of: a)
        failedIDs.remove(a.id)
        written = 0
        onFinished?(a)
        startNext()
    }

    /// Trying the same thing again won't help with these.
    private static let hopeless: Set<URLError.Code> = [.badURL, .unsupportedURL, .badServerResponse, .httpTooManyRedirects,
                                                       .redirectToNonExistentLocation, .cannotParseResponse]

    /// Move a complete video into macOS's folder. Returns what's wrong if it can't.
    private func finish(_ a: Asset, _ response: URLResponse?) -> String? {
        let part = partFile(a), status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard accepted else { return "the server answered \(status)" }
        // Only a complete video may reach macOS's folder.
        let size = fileSize(part)
        guard size > 0, wholeSize == nil || size == wholeSize else { return "incomplete: \(size) of \(wholeSize ?? 0) bytes" }
        guard Downloader.isVideo(part) else { return "that's not a video" }      // e.g. a Wi-Fi sign-in page
        guard DownloadTags.source(of: part) == a.url?.absoluteString else { return "not tagged" }
        // Replaces an older copy in one step, so there's no moment without the file.
        guard rename(part.path, videoURL(a.id).path) == 0 else { return "can't save it: \(String(cString: strerror(errno)))" }
        return nil
    }

    /// QuickTime files say so in their first bytes.
    static func isVideo(_ file: URL) -> Bool {
        guard let f = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? f.close() }
        guard let head = try? f.read(upToCount: 8), head.count == 8 else { return false }
        return ["ftyp", "moov", "wide", "mdat", "free", "skip"].contains(String(decoding: head.suffix(4), as: UTF8.self))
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

extension NSError {
    var isDiskFull: Bool {
        (domain == NSPOSIXErrorDomain && code == Int(ENOSPC)) || (domain == NSCocoaErrorDomain && code == NSFileWriteOutOfSpaceError)
            || (userInfo[NSUnderlyingErrorKey] as? NSError)?.isDiskFull == true
    }
}

// MARK: - Rotation timer

/// Fires once, after a delay that takes a moment to look up (the video's length). Scheduling
/// again or cancelling also stops a lookup in progress, so there is never more than one pending.
@MainActor
final class RotationTimer {
    private var timer: Timer?
    private var generation = 0
    /// When the next aerial comes, once that's known.
    var fireDate: Date? { timer?.isValid == true ? timer?.fireDate : nil }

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
    /// A WallpaperPresentationModeAssertion. (Not named as the type: if macOS drops that type,
    /// merely having a property of it would crash.)
    private var assertion: AnyObject?
    private var taking = false
    var wanted = false { didSet { wanted ? take() : release() } }
    var isHeld: Bool { assertion != nil }

    func take() {
        guard macOSCanKeepPlaying, wanted, assertion == nil, !taking else { return }
        taking = true
        Task { @MainActor in
            defer { taking = false }
            do {
                let a = try await WallpaperPresentationModeAssertion.takeIdleAssertion()
                if wanted { assertion = a }   // if no longer wanted, `a` is dropped and released
            } catch {
                logLine("could not take idle assertion: \(error)")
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
        if status != noErr { logLine("shortcut \(id) is taken by another app (\(status))") }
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

// MARK: - Stills

/// A picture of the aerial that's playing, for the menu and Control Center. Only the latest is kept.
@MainActor
final class Stills {
    private var latest: (id: String, image: NSImage)?
    private var loading: String?
    private var failed = (id: "", at: Date.distantPast)
    var onLoad: (() -> Void)?

    func image(of id: String?) -> NSImage? {
        guard let id else { return nil }
        if let latest, latest.id == id { return latest.image }
        load(id)
        return nil
    }

    private func load(_ id: String) {
        guard loading != id, failed.id != id || Date().timeIntervalSince(failed.at) > 600 else { return }
        loading = id
        Task { @MainActor in
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: videoURL(id)))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 640, height: 640)
            let made = try? await gen.image(at: CMTime(seconds: 8, preferredTimescale: 600))
            guard loading == id else { return }
            guard let cg = made?.image else { loading = nil; failed = (id, Date()); return }      // try again later
            latest = (id, NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
            loading = nil
            onLoad?()
        }
    }
}

// MARK: - The card at the top of the menu

final class CardView: NSView {
    private var title = "", detail = ""
    private var image: NSImage?
    static let size = NSSize(width: 300, height: 172)

    init() {
        super.init(frame: NSRect(origin: .zero, size: CardView.size))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(title: String, detail: String, image: NSImage?) {
        self.title = title; self.detail = detail; self.image = image
        setAccessibilityLabel("Now playing: \(title), \(detail)")
        needsDisplay = true
    }

    override func draw(_ dirty: NSRect) {
        let box = bounds.insetBy(dx: 10, dy: 4)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).addClip()
        NSColor.darkGray.setFill()
        box.fill()
        if let image, image.size.width > 0, image.size.height > 0 {      // fill the card, cut off what sticks out
            let scale = max(box.width / image.size.width, box.height / image.size.height)
            let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: NSRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2, width: size.width, height: size.height))
        }
        NSGradient(starting: NSColor.black.withAlphaComponent(0.75), ending: .clear)?
            .draw(in: NSRect(x: box.minX, y: box.minY, width: box.width, height: 80), angle: 90)
        let line = NSMutableParagraphStyle()
        line.lineBreakMode = .byTruncatingTail
        for (text, font, y, height) in [(title, NSFont.systemFont(ofSize: 15, weight: .semibold), 25.0, 20.0),
                                        (detail, NSFont.systemFont(ofSize: 11), 9.0, 15.0)] {
            (text as NSString).draw(in: NSRect(x: box.minX + 12, y: box.minY + y, width: box.width - 24, height: height),
                                    withAttributes: [.font: font, .foregroundColor: NSColor.white, .paragraphStyle: line])
        }
    }
}

// MARK: - Control Center ("Now Playing")

/// Shows the aerial in macOS's Now Playing controls (Control Center, Touch Bar), with
/// Repeat On/Off underneath. ⏯ pauses/resumes, ⏮ and ⏭ are Previous and Next Aerial.
/// Not on the lock screen: as of macOS 27.4 the Mac's lock screen doesn't show media controls.
@MainActor
final class NowPlaying {
    private var lastKey = ""
    var onToggle: (() -> Void)?
    var onSetPaused: ((Bool) -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onRepeat: ((Bool) -> Void)?

    init() {
        let c = MPRemoteCommandCenter.shared()
        c.togglePlayPauseCommand.addTarget { [weak self] _ in self?.onToggle?(); return .success }
        c.playCommand.addTarget { [weak self] _ in self?.onSetPaused?(false); return .success }
        c.pauseCommand.addTarget { [weak self] _ in self?.onSetPaused?(true); return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in self?.onNext?(); return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in self?.onPrevious?(); return .success }
        c.changeRepeatModeCommand.addTarget { [weak self] e in
            self?.onRepeat?(((e as? MPChangeRepeatModeCommandEvent)?.repeatType ?? .off) != .off); return .success
        }
        for cmd in [c.skipBackwardCommand, c.skipForwardCommand,
                    c.seekForwardCommand, c.seekBackwardCommand, c.changePlaybackPositionCommand,
                    c.changeShuffleModeCommand, c.changePlaybackRateCommand] { cmd.isEnabled = false }
    }

    func update(title: String, image: NSImage?, paused: Bool, repeatOn: Bool, canGoBack: Bool, enabled: Bool) {
        let key = "\(title)|\(image.map { "\(ObjectIdentifier($0))" } ?? "-")|\(paused)|\(repeatOn)|\(canGoBack)|\(enabled)"
        guard key != lastKey else { return }
        lastKey = key
        let center = MPNowPlayingInfoCenter.default()
        let c = MPRemoteCommandCenter.shared()
        for cmd in [c.togglePlayPauseCommand, c.playCommand, c.pauseCommand, c.nextTrackCommand, c.changeRepeatModeCommand] {
            cmd.isEnabled = enabled
        }
        c.previousTrackCommand.isEnabled = enabled && canGoBack
        guard enabled else { center.nowPlayingInfo = nil; center.playbackState = .stopped; return }
        c.changeRepeatModeCommand.currentRepeatType = repeatOn ? .one : .off
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: repeatOn ? "🔁 Repeat On" : "Repeat Off",
            MPMediaItemPropertyAlbumTitle: "Aerial Desktop",
            MPNowPlayingInfoPropertyPlaybackRate: paused ? 0.0 : 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
        ]
        if let image { info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image } }
        center.nowPlayingInfo = info
        center.playbackState = paused ? .paused : .playing
    }
}

// MARK: - Mac state

enum Mac {
    static var isLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
    static var isDisplayAsleep: Bool { CGDisplayIsAsleep(CGMainDisplayID()) != 0 }
    static var isOnBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return source as String == kIOPSBatteryPowerValue
    }
}

/// "Open at Login": the same small file build.sh --login makes.
enum LoginItem {
    static let file = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/local.aerialdesktop.plist")
    static var isOn: Bool { fm.fileExists(atPath: file.path) }

    static func set(_ on: Bool) {
        guard on else { try? fm.removeItem(at: file); return }
        let job: [String: Any] = ["Label": "local.aerialdesktop", "RunAtLoad": true,
                                  "ProgramArguments": ["/usr/bin/open", "-a", Bundle.main.bundlePath]]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0) else { return }
        try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

// MARK: - App

/// A submenu that's only filled in when it opens.
final class LazyMenu: NSMenu, NSMenuDelegate {
    private var fill: ((NSMenu) -> Void)?
    convenience init(_ fill: @escaping (NSMenu) -> Void) {
        self.init(title: "")
        self.fill = fill
        delegate = self
    }
    func menuNeedsUpdate(_ menu: NSMenu) { removeAllItems(); fill?(self) }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let player = Player()
    var statusItem: NSStatusItem!
    var pausedByUser = defaults.bool(forKey: "paused")
    /// Keep playing the current aerial instead of moving on when its video ends.
    var repeatOne = defaults.bool(forKey: "repeat")
    /// Show in the Now Playing controls (Control Center, Touch Bar).
    var showNowPlaying = defaults.object(forKey: "nowPlaying") as? Bool ?? true
    var matchDaylight = defaults.bool(forKey: "matchDaylight")
    var pauseOnBattery = defaults.bool(forKey: "pauseOnBattery")
    /// Seconds between aerials; 0 = when the video ends.
    var changeEvery = defaults.double(forKey: "changeEvery")
    static let intervals: [(String, Double)] = [("When Its Video Ends", 0), ("Every 30 Minutes", 1800), ("Every Hour", 3600),
                                                ("Every 3 Hours", 10800), ("Once a Day", 86400)]
    let nowPlaying = NowPlaying()
    let stills = Stills()
    let card = CardView()
    var locked = false, asleep = false, onBattery = false
    let downloader = Downloader()
    let hotKeys = HotKeys()
    let progressView = DownloadProgressView()
    var lastUIUpdate = Date.distantPast
    /// Specific aerial we set (nil while macOS's own "Shuffle All" is in charge).
    var current: String?
    /// What's on screen, also when macOS picked it.
    var onScreen: String? { current ?? (desktopIsAerial ? Engine.playing() : nil) }
    var shuffler = Shuffler(played: defaults.stringArray(forKey: "played") ?? [])
    /// For Previous Aerial, latest last.
    var history = defaults.stringArray(forKey: "history") ?? []
    var shownAt = defaults.object(forKey: "shownAt") as? Date ?? Date()
    /// What we last wrote to the native store; anything else there came from System Settings.
    var lastWritten: String?
    /// False while the desktop shows a photo or a color. Then there's nothing to play or switch.
    var desktopIsAerial = true
    /// macOS's wallpaper settings aren't in a form the app understands.
    var settingsUnreadable = false
    let rotation = RotationTimer()
    var watchdog = Watchdog()
    var seemsStuck = false

    func applicationDidFinishLaunching(_ note: Notification) {
        // A second copy (say, from another folder) would fight the first one over the wallpaper.
        let me = NSRunningApplication.current
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .contains(where: { $0 != me && ($0.launchDate ?? .distantPast) <= (me.launchDate ?? .distantFuture) }) {
            logLine("another copy is already running, quitting this one")
            exit(0)
        }
        logLine("started, version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?"), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        if !macOSCanKeepPlaying { logLine("this macOS no longer has the call that keeps the wallpaper playing") }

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
        stills.onLoad = { [weak self] in
            guard let self else { return }
            self.refreshNowPlaying()
            if self.card.window != nil { self.updateCard() }
        }

        switch NativeWallpaper.desktop() {
        case .aerial(let id):
            lastWritten = id
            if !id.hasPrefix("shuffle") { current = id }
            apply(selection, restart: false)
        case .other: desktopIsAerial = false
        case .unknown: settingsUnreadable = true; logLine("can't read macOS's wallpaper settings")
        }
        locked = Mac.isLocked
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

        // Follow System Settings > Wallpaper, and check that all is well.
        let ticker = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        ticker.tolerance = 0.5
        catalog.repairTags { [weak self] in self?.downloader.fetchSizes(catalog.missing(in: nil)) {} }
        catalog.learnBrightness()

        // Shortcuts that work anywhere: ⌃⌥⌘N = Next, ⌃⌥⌘B = Previous (back), ⌃⌥⌘P = Pause / Resume, ⌃⌥⌘R = Repeat.
        hotKeys.register(keyCode: kVK_ANSI_N, id: 1) { [weak self] in self?.pressed("Next", "shortcut"); self?.nextVideo() }
        hotKeys.register(keyCode: kVK_ANSI_P, id: 2) { [weak self] in self?.pressed("Pause/Resume", "shortcut"); self?.togglePause() }
        hotKeys.register(keyCode: kVK_ANSI_R, id: 3) { [weak self] in self?.pressed("Repeat", "shortcut"); self?.toggleRepeat() }
        hotKeys.register(keyCode: kVK_ANSI_B, id: 4) { [weak self] in self?.pressed("Previous", "shortcut"); self?.previousVideo() }

        nowPlaying.onToggle = { [weak self] in self?.pressed("Pause/Resume", "media controls"); self?.togglePause() }
        nowPlaying.onSetPaused = { [weak self] paused in
            guard let self, paused != self.pausedByUser else { return }
            self.pressed(paused ? "Pause" : "Resume", "media controls")
            self.togglePause()
        }
        nowPlaying.onNext = { [weak self] in self?.pressed("Next", "media controls"); self?.nextVideo() }
        nowPlaying.onPrevious = { [weak self] in self?.pressed("Previous", "media controls"); self?.previousVideo() }
        nowPlaying.onRepeat = { [weak self] on in
            guard let self, on != self.repeatOne else { return }
            self.pressed("Repeat", "media controls")
            self.toggleRepeat()
        }
        refreshNowPlaying()

        // Continue downloads that were running when the app last quit.
        let saved = (defaults.stringArray(forKey: "downloadQueue") ?? [])
            .compactMap { catalog.assets[$0] }.filter { catalog.needsDownload($0.id) && $0.url != nil }
        if catalog.isReadable { downloader.discardParts(except: saved) }
        if !saved.isEmpty { downloader.fetchSizes(saved) { [weak self] in self?.downloader.enqueue(saved) } }
    }

    func applicationWillTerminate(_ note: Notification) { logLine("quitting"); downloader.suspendForQuit() }

    /// Also shows whether shortcuts and media keys get through while the Mac is locked.
    private func pressed(_ what: String, _ how: String) { logLine("\(what) pressed (\(how)\(locked ? ", while locked" : ""))") }

    // MARK: playing state

    /// Play whenever the user hasn't paused and the Mac is awake.
    func updatePlaying() {
        // Keep holding the idle assertion through the lock screen: when you unlock, the login
        // window drops its own assertion, and if ours isn't already there the engine briefly
        // falls back to its normal mode and the video visibly slows toward a stop.
        let play = !pausedByUser && !asleep && !onBattery && desktopIsAerial
        if play != player.wanted {
            player.wanted = play
            watchdog.pause()
        }
        updateIcon()
        refreshNowPlaying()
    }

    func name(of id: String?) -> String {
        id.map(catalog.displayName) ?? (desktopIsAerial ? "Shuffle (picked by macOS)" : "Not an aerial")
    }

    func refreshNowPlaying() {
        let id = onScreen
        nowPlaying.update(title: name(of: id), image: showNowPlaying && desktopIsAerial ? stills.image(of: id) : nil,
                          paused: pausedByUser || onBattery, repeatOn: repeatOne, canGoBack: !history.isEmpty,
                          enabled: showNowPlaying && desktopIsAerial)
    }

    var agentPID: pid_t = 0
    var storeDate: Date?
    func tick() {
        // WallpaperAgent restarted (crash, update, or our own switch): our assertion died with it.
        let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.wallpaper.agent").first?.processIdentifier ?? 0
        if pid != 0 && agentPID != 0 && pid != agentPID && !switching { player.renew(after: 1) }
        agentPID = pid
        // A lock, wake or power notification can get lost; the Mac itself knows best.
        if Mac.isLocked != locked { locked ? didUnlock() : didLock() }
        if asleep && !Mac.isDisplayAsleep { didWake() }
        let battery = pauseOnBattery && Mac.isOnBattery
        if battery != onBattery { onBattery = battery; updatePlaying() }

        if !switching { player.take() }
        checkPlaying()
        if let id = waitingToShow { show(id, goingBack: waitingGoesBack) }
        if !locked && !asleep { checkCurrentStillExists() }
        refreshNowPlaying()
        followSystemSettings()
    }

    /// Start the wallpaper again if it stands still while it should be playing.
    private func checkPlaying() {
        guard player.isHeld, !switching, !locked, !asleep else { return watchdog.pause() }
        switch watchdog.check(cpu: Engine.cpuSeconds(), at: Date()) {
        case .fine: seemsStuck = false
        case .restart:
            logLine("the wallpaper isn't moving, starting it again (\(watchdog.tries))")
            player.renew(after: 1)
        case .givenUp: seemsStuck = true
        }
    }

    /// macOS deletes aerials when the disk fills up, also the one on screen.
    /// Not one that was never there: macOS may still have to download what you pick in System Settings.
    private func checkCurrentStillExists() {
        guard let id = current, !switching, waitingToShow == nil, !id.hasPrefix("shuffle") else { return }
        if fm.fileExists(atPath: videoURL(id).path) { sawFile = id; reportedMissing = nil; return }
        // Just back at the Mac: don't change the wallpaper right away.
        guard sawFile == id, Date().timeIntervalSince(backAt) > 60, !macOSIsDownloading() else { return }
        if reportedMissing != id {
            reportedMissing = id
            logLine("macOS removed \(catalog.displayName(id)), moving on")
            catalog.load()
        }
        playNext(orAny: true)
    }
    private var sawFile: String?, reportedMissing: String?
    /// When you last unlocked or woke the Mac.
    var backAt = Date.distantPast

    private func followSystemSettings() {
        guard !locked, !switching, Date() > ignoreStoreUntil else { return }
        let date = (try? fm.attributesOfItem(atPath: indexPlist.path))?[.modificationDate] as? Date
        guard date != storeDate else { return }
        storeDate = date
        let desktop = NativeWallpaper.desktop()
        settingsUnreadable = desktop == .unknown
        if case .aerial(let id) = desktop, id == lastWritten, desktopIsAerial { return }
        guard desktop != .unknown, desktopIsAerial || desktop != .other else { return }
        // Changed in System Settings: go along with it.
        rotation.cancel()
        waitingToShow = nil
        switch desktop {
        case .unknown: break
        case .other:
            logLine("the desktop isn't an aerial any more, standing by")
            desktopIsAerial = false; current = nil; lastWritten = nil
        case .aerial(let id) where id.hasPrefix("shuffle"):
            // Shuffle picked in System Settings: let macOS shuffle (it keeps playing via our
            // idle assertion). Next Aerial / Category take over again when used.
            desktopIsAerial = true; current = nil; lastWritten = id
            selection = .all
            defaults.set(selection.key, forKey: "selection")
        case .aerial(let id):
            desktopIsAerial = true; lastWritten = id
            nowShowing(id)          // one aerial picked in System Settings: keep it, go on from there
        }
        updatePlaying()
    }

    // MARK: switching aerials

    var switching = false
    var ignoreStoreUntil = Date.distantPast
    /// Next in line, while macOS is busy.
    var waitingToShow: String?
    private var waitingGoesBack = false

    /// A switch that's still waiting would happen just as you unlock, so forget it.
    private func dropWaiting() {
        guard waitingToShow != nil else { return }
        waitingToShow = nil
        if repeatOne && current == nil {        // Repeat was waiting to take over from macOS's own shuffle
            repeatOne = false
            defaults.set(false, forKey: "repeat")
        }
    }

    /// How far macOS's own download is; nil if it isn't downloading. (Tests replace this.)
    var macOSDownload: () -> Int64? = Engine.downloadedSoFar
    private var lastSize: Int64?, grewAt = 0.0, lookedAt = 0.0
    var downloadPatience = 1800.0

    /// Is macOS downloading an aerial? One that hasn't moved for half an hour doesn't count.
    private func macOSIsDownloading() -> Bool {
        guard let size = macOSDownload() else { lastSize = nil; return false }
        let now = ProcessInfo.processInfo.systemUptime      // stands still while the Mac sleeps
        // Only time spent watching counts: a gap says nothing about whether it moved.
        if size != lastSize || now - lookedAt > 10 { lastSize = size; grewAt = now }
        lookedAt = now
        return now - grewAt < downloadPatience
    }

    /// Show this aerial. If macOS is in the middle of a switch or a download, do it right after:
    /// switching restarts its engine, which would cut the download off and leave the rest behind.
    func show(_ id: String, goingBack: Bool = false) {
        if switching || macOSIsDownloading() {
            if waitingToShow == nil && !switching { logLine("macOS is downloading, switching when it's done") }
            waitingToShow = id
            waitingGoesBack = goingBack
            return
        }
        waitingToShow = nil
        guard fm.fileExists(atPath: videoURL(id).path) else { catalog.load(); return playNext() }
        let before = (current, lastWritten, history, shuffler, shownAt)
        let wasAway = locked || asleep
        if goingBack, let i = history.lastIndex(of: id) { history.removeSubrange(i...) }
        if !goingBack, let old = onScreen, old != id { history = (history.filter { $0 != id } + [old]).suffix(50) }
        nowShowing(id)
        setNative(id) { [self] in       // a download began at the last moment: as if nothing happened, and wait
            (current, lastWritten, history, shuffler, shownAt) = before
            saveShowing()
            scheduleRotation()
            refreshNowPlaying()
            // Unless you locked the Mac meanwhile: then it would change around unlocking.
            if waitingToShow == nil, wasAway || !(locked || asleep) { waitingToShow = id; waitingGoesBack = goingBack }
        }
    }

    private func nowShowing(_ id: String) {
        current = id
        sawFile = fm.fileExists(atPath: videoURL(id).path) ? id : nil
        shownAt = Date()
        shuffler.showed(id)
        saveShowing()
        scheduleRotation()
    }

    private func saveShowing() {
        defaults.set(shownAt, forKey: "shownAt")
        defaults.set(shuffler.played, forKey: "played")
        defaults.set(history, forKey: "history")
    }

    /// Point macOS's wallpaper (desktop + lock screen) at `id`.
    /// Order matters: releasing our assertion makes WallpaperAgent save its settings, so we
    /// release first, wait for that save, then write ours and force-restart the agent.
    private func setNative(_ id: String, orWait: @escaping () -> Void) {
        guard id != lastWritten, !switching else { return }
        switching = true
        lastWritten = id
        ignoreStoreUntil = Date().addingTimeInterval(10)
        watchdog.pause()
        player.release()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
            if macOSIsDownloading() {
                logLine("macOS just began downloading, switching when it's done")
                switching = false
                player.take()
                return orWait()
            }
            logLine("showing \(catalog.displayName(id))")
            let before = try? Data(contentsOf: indexPlist)
            settingsUnreadable = !NativeWallpaper.set(id)
            if settingsUnreadable { logLine("could not change macOS's wallpaper settings") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                if let before { putBackIfUnreadable(before) }
                switching = false
                agentPID = 0            // the restart was ours, so tick() shouldn't react to it
                player.take()
                if let next = waitingToShow { show(next, goingBack: waitingGoesBack) }
            }
        }
    }

    private func putBackIfUnreadable(_ before: Data) {
        guard NativeWallpaper.desktop() == .unknown else { return }
        if macOSIsDownloading() {
            return DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [self] in putBackIfUnreadable(before) }
        }
        logLine("macOS's wallpaper settings can't be read after the change, putting them back")
        NativeWallpaper.write(before)
    }

    func apply(_ sel: Selection, restart: Bool = true) {
        selection = sel
        defaults.set(sel.key, forKey: "selection")
        rotation.cancel()
        // macOS's own shuffle ignores "skip" requests, so we always do the shuffling:
        // set one specific aerial, then move to the next when its video ends.
        let stays = !restart && current.map { id in
            repeatOne ? fm.fileExists(atPath: videoURL(id).path) : catalog.videos(for: sel).map(assetID).contains(id)
        } ?? false
        if !stays {
            playNext()
        } else {
            scheduleRotation()
        }
    }

    /// Next aerial within the chosen category/place (we do the shuffling).
    /// `orAny`: from all of them if there's nothing else in that category.
    func playNext(orAny: Bool = false) {
        guard desktopIsAerial else { return }
        func others(_ sel: Selection) -> [String] {
            catalog.videos(for: sel).map(assetID).filter { $0 != current && !catalog.outdated.contains($0) }
        }
        var pool = others(selection)
        if pool.isEmpty && orAny { pool = others(.all) }
        if matchDaylight { pool = catalog.fitting(.now(), pool) }
        guard let id = shuffler.next(from: pool) else { return scheduleRotation() }
        show(id)
    }

    func scheduleRotation() {
        rotation.cancel()
        guard let id = current, !repeatOne else { return }
        let every = changeEvery, since = shownAt
        rotation.schedule(after: {
            // At least a minute, so it doesn't change the moment you come back to the Mac.
            if every > 0 { return max(60, since.addingTimeInterval(every).timeIntervalSinceNow) }
            let secs = (try? await AVURLAsset(url: videoURL(id)).load(.duration).seconds) ?? 300
            return max(60, secs.isFinite ? secs : 300)
        }) { [weak self] in
            guard let self else { return }
            if self.locked || !self.player.wanted || self.waitingToShow != nil { self.scheduleRotation() } else { self.playNext() }
        }
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        catalog.load()
        let id = onScreen
        addProblems(to: menu)
        if desktopIsAerial {
            let top = NSMenuItem()
            top.view = card
            updateCard()
            menu.addItem(top)
        }
        menu.addItem(.separator())
        add(menu, "Next Aerial", #selector(nextVideo), "n").keyEquivalentModifierMask = HotKeys.menuModifiers
        let back = add(menu, "Previous Aerial", #selector(previousVideo), "b")
        back.keyEquivalentModifierMask = HotKeys.menuModifiers
        back.isEnabled = !history.isEmpty
        let rep = add(menu, "Repeat This Aerial", #selector(toggleRepeat), "r")
        rep.keyEquivalentModifierMask = HotKeys.menuModifiers
        rep.state = repeatOne ? .on : .off
        rep.isEnabled = id != nil || repeatOne
        if let id, catalog.assets[id] != nil {
            let fav = add(menu, "Favorite", #selector(toggleFavorite(_:)), "")
            fav.representedObject = id
            fav.state = catalog.favorites.contains(id) ? .on : .off
            let hide = add(menu, "Never Show This One", #selector(hideAerial(_:)), "")
            hide.representedObject = id
            hide.toolTip = "Leaves it out from now on. You can bring it back under Category > Hidden."
        }
        menu.addItem(.separator())
        menu.addItem(submenu("Pick an Aerial", pickMenu()))
        menu.addItem(submenu("Category", categoryMenu()))
        menu.addItem(downloadMenuItem())
        menu.addItem(submenu("Options", optionsMenu()))
        add(menu, pausedByUser ? "Resume" : "Pause", #selector(togglePause), "p").keyEquivalentModifierMask = HotKeys.menuModifiers
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit Aerial Desktop", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.subtitle = "To reopen: ⌘Space, type Aerial Desktop"
        menu.autoenablesItems = false
    }

    /// Say it when something is wrong, instead of just not working.
    private func addProblems(to menu: NSMenu) {
        if !macOSCanKeepPlaying {
            say(menu, "This macOS version changed something the app needs")
            add(menu, "Look for a New Version on GitHub…", #selector(openGitHub), "")
        } else if settingsUnreadable {
            say(menu, "Can't change macOS's wallpaper settings")
            add(menu, "Look for a New Version on GitHub…", #selector(openGitHub), "")
        } else if !desktopIsAerial {
            say(menu, "Your desktop isn't using an aerial right now")
            add(menu, "Choose One in Wallpaper Settings…", #selector(openWallpaperSettings), "")
        } else if seemsStuck && player.wanted {
            say(menu, "The wallpaper doesn't seem to be moving")
            add(menu, "Try Again", #selector(startAgain), "")
        }
        if !catalog.isReadable { say(menu, "Can't read Apple's list of aerials") }
    }

    private func updateCard() {
        let id = onScreen, asset = id.flatMap { catalog.assets[$0] }
        var notes: [String] = []
        if let asset, let c = catalog.categories.first(where: { asset.groups.contains($0.group.id) }) { notes.append(c.group.name) }
        if let id, catalog.favorites.contains(id) { notes.append("★ Favorite") }
        if waitingToShow != nil { notes.append(switching ? "Switching…" : "Next one when macOS finishes downloading") }
        else if pausedByUser { notes.append("Paused") }
        else if onBattery { notes.append("Paused on battery") }
        else if repeatOne { notes.append("Repeating") }
        else if let next = rotation.fireDate { notes.append("Next in \(formatDuration(max(1, next.timeIntervalSinceNow)))") }
        card.show(title: asset?.name ?? name(of: id), detail: notes.joined(separator: "  ·  "),
                  image: stills.image(of: id) ?? id.flatMap { NSImage(contentsOf: catalog.thumbnail($0)) })
    }

    /// Category > place > each aerial, with its picture.
    private func pickMenu() -> NSMenu {
        let m = NSMenu()
        func list(_ title: String, _ assets: [Asset]) -> NSMenuItem {
            submenu("\(title)  (\(assets.count))", LazyMenu { [weak self] sub in
                for a in assets.sorted(by: { ($0.name, $0.id) < ($1.name, $1.id) }) { self?.addAerial(a, to: sub) }
            })
        }
        let here = catalog.members(of: nil).filter { catalog.downloaded.contains($0.id) }
        let favorites = here.filter { catalog.favorites.contains($0.id) }
        if !favorites.isEmpty { m.addItem(list("★ Favorites", favorites)); m.addItem(.separator()) }
        for c in catalog.categories {
            let have = here.filter { $0.groups.contains(c.group.id) }
            guard !have.isEmpty else { continue }
            let places = c.places.map { p in (p, have.filter { $0.groups.contains(p.id) }) }.filter { !$0.1.isEmpty }
            if places.count < 2 { m.addItem(list(c.group.name, have)); continue }
            let sub = NSMenu()
            for (p, assets) in places { sub.addItem(list(p.name, assets)) }
            m.addItem(submenu("\(c.group.name)  (\(have.count))", sub))
        }
        if m.items.isEmpty { say(m, "No aerials on this Mac yet") }
        return m
    }

    private func addAerial(_ a: Asset, to menu: NSMenu) {
        let i = add(menu, a.name + (catalog.favorites.contains(a.id) ? "  ★" : ""), #selector(pickAerial(_:)), "")
        i.representedObject = a.id
        i.state = a.id == onScreen ? .on : .off
        if let image = NSImage(contentsOf: catalog.thumbnail(a.id)) {
            image.size = NSSize(width: 72, height: 72 * image.size.height / max(1, image.size.width))
            i.image = image
        }
    }

    private func categoryMenu() -> NSMenu {
        let cats = NSMenu()
        let here = catalog.members(of: nil).filter { catalog.downloaded.contains($0.id) && !catalog.hidden.contains($0.id) }
        cats.addItem(choice("Shuffle All", .all, count: here.count))
        let favorites = here.filter { catalog.favorites.contains($0.id) }
        if !favorites.isEmpty { cats.addItem(choice("★ Favorites", .favorites, count: favorites.count)) }
        cats.addItem(.separator())
        for c in catalog.categories {
            let have = here.filter { $0.groups.contains(c.group.id) }
            guard !have.isEmpty else { continue }
            let sub = NSMenu()
            sub.addItem(choice("All " + c.group.name, .category(c.group.id), count: have.count))
            let places = c.places.filter { p in have.contains { $0.groups.contains(p.id) } }
            if !places.isEmpty { sub.addItem(.separator()) }
            for p in places {
                sub.addItem(choice(p.name, .place(p.id), count: have.filter { $0.groups.contains(p.id) }.count))
            }
            let item = submenu(c.group.name, sub)
            let inThis = selection == .category(c.group.id) || c.places.contains { selection == .place($0.id) }
            item.state = inThis ? .mixed : .off
            cats.addItem(item)
        }
        let hidden = catalog.hidden.compactMap { catalog.assets[$0] }
        if !hidden.isEmpty {
            cats.addItem(.separator())
            cats.addItem(submenu("Hidden  (\(hidden.count))", LazyMenu { [weak self] sub in
                self?.say(sub, "Click one to show it again")
                for a in hidden.sorted(by: { ($0.name, $0.id) < ($1.name, $1.id) }) {
                    self?.addAerial(a, to: sub)
                    sub.items.last?.action = #selector(AppDelegate.unhideAerial(_:))
                }
            }))
        }
        return cats
    }

    private func optionsMenu() -> NSMenu {
        let m = NSMenu()
        func option(_ title: String, _ on: Bool, _ action: Selector, _ tip: String) {
            let i = add(m, title, action, "")
            i.state = on ? .on : .off
            i.toolTip = tip
        }
        option("Match the Time of Day", matchDaylight, #selector(toggleDaylight),
               "Bright aerials by day, dark ones at night, and in-between ones around sunrise and sunset. Counts whenever a new aerial is picked, so while Repeat is on, the current one stays.")
        let every = NSMenu()
        for (title, secs) in AppDelegate.intervals {
            let i = add(every, title, #selector(setInterval(_:)), "")
            i.representedObject = secs
            i.state = secs == changeEvery ? .on : .off
        }
        m.addItem(submenu("Change Aerial", every))
        m.addItem(.separator())
        option("Pause on Battery", pauseOnBattery, #selector(toggleBattery), "Playing 4K video all the time uses some battery.")
        option("Show in Control Center", showNowPlaying, #selector(toggleNowPlaying),
               "Shows the aerial, Repeat On/Off, and pause/next buttons with the media controls in Control Center and the Touch Bar. The Mac's lock screen doesn't show media controls.")
        option("Open at Login", LoginItem.isOn, #selector(toggleLogin), "Start Aerial Desktop when you log in.")
        return m
    }

    @discardableResult
    func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let i = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    /// A line of text that can't be clicked.
    @discardableResult
    private func say(_ menu: NSMenu, _ text: String) -> NSMenuItem {
        let i = menu.addItem(withTitle: text, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.submenu = menu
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

    @objc func pickAerial(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String, id != current { show(id) }
    }

    @objc func nextVideo() { playNext() }

    @objc func previousVideo() {
        guard desktopIsAerial, !switching else { return }
        guard let id = history.last(where: { $0 != current && fm.fileExists(atPath: videoURL($0).path) }) else { return NSSound.beep() }
        show(id, goingBack: true)       // takes it off the history once it's on screen
    }

    @objc func toggleFavorite(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        if catalog.favorites.remove(id) == nil { catalog.favorites.insert(id) }
        if catalog.favorites.isEmpty && selection == .favorites { apply(.all, restart: false) }
    }

    @objc func hideAerial(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        catalog.hidden.insert(id)
        catalog.favorites.remove(id)
        history.removeAll { $0 == id }
        if repeatOne { toggleRepeat() }
        if id == onScreen { playNext() }
    }

    @objc func unhideAerial(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { catalog.hidden.remove(id) }
    }

    @objc func toggleDaylight() {
        matchDaylight.toggle()
        defaults.set(matchDaylight, forKey: "matchDaylight")
        // If what's on doesn't suit the light outside, go to one that does right away.
        guard matchDaylight, !repeatOne else { return }
        catalog.learnBrightness { [weak self] in
            guard let self, let id = self.current, catalog.mood(of: id) != Mood.now() else { return }
            self.playNext()
        }
    }

    @objc func setInterval(_ sender: NSMenuItem) {
        guard let secs = sender.representedObject as? Double else { return }
        changeEvery = secs
        defaults.set(secs, forKey: "changeEvery")
        scheduleRotation()
    }

    @objc func toggleBattery() {
        pauseOnBattery.toggle()
        defaults.set(pauseOnBattery, forKey: "pauseOnBattery")
        onBattery = pauseOnBattery && Mac.isOnBattery
        updatePlaying()
    }

    @objc func toggleLogin() { LoginItem.set(!LoginItem.isOn) }

    @objc func toggleNowPlaying() {
        showNowPlaying.toggle()
        defaults.set(showNowPlaying, forKey: "nowPlaying")
        refreshNowPlaying()
    }

    @objc func toggleRepeat() {
        // In macOS's own shuffle, take over with the aerial that's on screen.
        guard let id = onScreen ?? (repeatOne ? "" : nil) else { NSSound.beep(); return }
        repeatOne.toggle()
        defaults.set(repeatOne, forKey: "repeat")
        logLine(repeatOne ? "repeat on" : "repeat off")
        if repeatOne && current != nil { waitingToShow = nil }      // keep this one, not the next in line
        if repeatOne && current == nil { show(id) }
        scheduleRotation()          // off: move on when this video ends; on: stay
        refreshNowPlaying()
    }

    @objc func togglePause() {
        pausedByUser.toggle()
        defaults.set(pausedByUser, forKey: "paused")
        logLine(pausedByUser ? "paused" : "resumed")
        updatePlaying()
    }

    @objc func startAgain() { seemsStuck = false; watchdog = Watchdog(); player.renew(after: 1) }

    @objc func openGitHub() { NSWorkspace.shared.open(URL(string: "https://github.com/MoCodesHeavy/aerial-desktop")!) }

    @objc func openWallpaperSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension")!)
    }

    func downloadMenuItem() -> NSMenuItem {
        let m = NSMenu()
        if downloader.isBusy {
            let t = NSMenuItem()
            t.view = progressView          // live: bars, speed and time left update while the menu is open
            progressView.update(downloader)
            m.addItem(t)
            add(m, "Cancel Downloads", #selector(cancelDownloads), "")
            m.addItem(.separator())
        } else if downloader.pausedForSpace || downloader.waitingForNetwork {
            say(m, downloader.pausedForSpace ? "Downloads paused: disk almost full" : "Waiting for the connection…")
            say(m, "\(downloader.pending.count) waiting · " + (downloader.pausedForSpace
                ? "resumes when \(gb(downloadReserve))+ is free" : "continues by itself"))
            add(m, "Cancel Downloads", #selector(cancelDownloads), "")
            m.addItem(.separator())
        } else if downloader.failedCount > 0 {
            say(m, "\(downloader.failedCount) couldn't be downloaded. Try again later.")
        }
        say(m, "\(gb(freeSpace())) free on disk (downloads keep \(gb(downloadReserve)) free)")
        let removed = catalog.removedByMacOS
        if !removed.isEmpty {
            say(m, "\(removed.count) removed by macOS to free space").toolTip =
                "macOS treats aerials as purgeable and deletes them when the disk runs low."
            m.addItem(downloadChoice("Download Removed Again", removed))
            m.addItem(.separator())
        }
        let allMissing = catalog.missing(in: nil)
        if allMissing.isEmpty {
            say(m, catalog.isReadable ? "All aerials are downloaded" : "Can't read Apple's list of aerials")
        } else {
            m.addItem(downloadChoice("Everything Missing", allMissing))
            m.addItem(.separator())
            for c in catalog.categories {
                let missing = allMissing.filter { $0.groups.contains(c.group.id) }
                guard !missing.isEmpty else { continue }
                let sub = NSMenu()
                sub.addItem(downloadChoice("All Missing " + c.group.name, missing))
                let places = c.places.map { p in (p, missing.filter { $0.groups.contains(p.id) }) }.filter { !$0.1.isEmpty }
                if !places.isEmpty { sub.addItem(.separator()) }
                for (p, assets) in places { sub.addItem(downloadChoice(p.name, assets)) }
                m.addItem(submenu(c.group.name + " (\(missing.count) missing)", sub))
            }
        }
        let progress = "\(Int(downloader.overallProgress * 100))%  ·  \(downloader.speed > 0 ? formatBytes(Int64(downloader.speed)) + "/s" : "starting…")"
        return submenu(downloader.isBusy ? "Download Aerials — \(progress)" : "Download Aerials", m)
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
        let name = !macOSCanKeepPlaying ? "exclamationmark.triangle"
            : downloader.isBusy ? "arrow.down.circle"
            : downloader.pausedForSpace ? "externaldrive.badge.exclamationmark"
            : downloader.waitingForNetwork ? "wifi.exclamationmark"
            : (pausedByUser || onBattery ? "pause.rectangle" : "play.tv")
        guard name != iconName, let button = statusItem?.button else { return }   // called often; redrawing isn't free
        iconName = name
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: "Aerial Desktop")
    }

    // While you're away the rotation clock stops, so the wallpaper doesn't change the moment
    // you come back; the aerial gets a full play after unlock before the next one.
    @objc func didLock() { logLine("locked"); locked = true; rotation.cancel(); dropWaiting(); updatePlaying() }
    @objc func didUnlock() { logLine("unlocked"); locked = false; backAt = Date(); dropWaiting(); scheduleRotation(); updatePlaying() }
    @objc func didSleep() { asleep = true; rotation.cancel(); dropWaiting(); updatePlaying() }
    @objc func didWake() { asleep = false; backAt = Date(); if !locked { scheduleRotation() }; updatePlaying() }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
