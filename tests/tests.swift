
// ---- tests (added after the app's own code by run.sh) ----

let group = CommandLine.arguments[1]
func check(_ what: String, _ ok: Bool, _ note: String = "") { print(ok ? "PASS" : "FAIL", what, ok ? "" : note) }
func spin(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
@discardableResult
func wait(_ secs: Double = 20, until done: () -> Bool) -> Bool {
    let e = Date().addingTimeInterval(secs); while !done() && Date() < e { spin(0.02) }; return done()
}

var server: Process?
func startServer() {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    p.arguments = ["-I", "tests/server.py", testHome.path]; try! p.run(); server = p
    wait(5) { (try? Data(contentsOf: base.appendingPathComponent("up"))) != nil }
}
func stopServer() { if let s = server { kill(s.processIdentifier, SIGKILL); s.waitUntilExit() }; server = nil }
func file(_ name: String) -> URL { testHome.appendingPathComponent(name) }
var base: URL { URL(string: "http://127.0.0.1:\((try? String(contentsOf: file("port"), encoding: .utf8)) ?? "1")/")! }
func hits(_ id: String) -> [String] {
    ((try? String(contentsOf: file("hits.log"), encoding: .utf8)) ?? "").split(separator: "\n")
        .filter { $0.hasPrefix("/\(id) ") }.map { String($0.dropFirst(id.count + 2)) }
}
func recover(_ on: Bool) { on ? _ = fm.createFile(atPath: file("recovered").path, contents: nil) : try? fm.removeItem(at: file("recovered")) }
func parts() -> [String] { (try? fm.contentsOfDirectory(atPath: partsDir.path)) ?? [] }
func tag(_ n: String, _ f: URL) -> String? {
    let c = getxattr(f.path, n, nil, 0, 0, 0); guard c > 0 else { return nil }
    var b = [UInt8](repeating: 0, count: c); getxattr(f.path, n, &b, c, 0, 0); return String(decoding: b, as: UTF8.self)
}
func asset(_ id: String, path: String? = nil) -> Asset { Asset(id: id, name: id, groups: ["g"], url: base.appendingPathComponent(path ?? id)) }
let movie = Data([0, 0, 0, 0x14]) + Data("ftypqt  ".utf8)

func setUp(_ ids: [String]) -> Downloader {
    catalog.assets = [:]; catalog.downloaded = []; try? fm.removeItem(at: file("hits.log"))
    try? fm.createDirectory(at: videosDir, withIntermediateDirectories: true)
    for i in ids { catalog.assets[i] = asset(i) }
    let d = Downloader(); for i in ids { d.sizes[i] = 640_000 }
    d.firstNetworkDelay = 0.3; d.freeSpaceNow = { 100_000_000_000 }
    d.onFinished = { catalog.downloaded.insert($0.id); catalog.findOutdated() }
    return d
}
/// Same steps as the menu items (AppDelegate.startDownload).
func click(_ d: Downloader, _ ids: [String]) {
    let a = ids.compactMap { catalog.assets[$0] }.filter { catalog.needsDownload($0.id) }
    d.fetchSizes(a) { d.enqueue(a) }
}
func finish(_ d: Downloader) { wait(30) { !d.isBusy && d.pending.isEmpty && !d.waitingForNetwork } }
func isWhole(_ id: String) -> Bool { (try? Data(contentsOf: videoURL(id)))?.count == 640_012 && tag("SourceURL", videoURL(id)) != nil }

/// macOS's wallpaper settings, in the shapes they come in.
func store(_ provider: String, _ id: String, shape: String = "individual") {
    let config = try! PropertyListSerialization.data(fromPropertyList: ["assetID": id], format: .binary, options: 0)
    let part: [String: Any] = ["Content": ["Choices": [["Provider": provider, "Files": [], "Configuration": config]]]]
    let both: [String: Any] = shape == "linked" ? ["Type": "linked", "Linked": part] : ["Type": "individual", "Desktop": part, "Idle": part]
    let root: [String: Any] = shape == "spaces" ? ["Spaces": ["A": ["Default": both]], "Displays": [String: Any](), "SystemDefault": both]
        : ["AllSpacesAndDisplays": both, "SystemDefault": both]
    try! fm.createDirectory(at: indexPlist.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0).write(to: indexPlist)
}

func logic() {
    // shuffling
    var s = Shuffler(); let pool = (1...20).map(String.init); var order: [String] = []
    for _ in 0..<200 { let n = s.next(from: pool)!; s.showed(n); order.append(n) }
    check("every aerial gets a turn before any repeats", Set(order.prefix(20)).count == 20)
    check("never the same one within 9 aerials", (0..<200).allSatisfy { i in !order[(i + 1)..<min(200, i + 10)].contains(order[i]) })
    check("all keep coming back", pool.allSatisfy { p in order.filter { $0 == p }.count >= 8 })
    check("works with one aerial, and with none", s.next(from: ["7"]) == "7" && s.next(from: ["7"]) == "7" && s.next(from: []) == nil)

    // the sun, against published times for Chicago
    let at = { (t: String) in ISO8601DateFormatter().date(from: t)! }, chicago = TimeZone(identifier: "America/Chicago")!
    let p = Sun.place(of: chicago)
    check("time zone gives the place", abs(p.latitude - 41.85) < 0.01 && abs(p.longitude + 87.65) < 0.01, "\(p)")
    for (what, t) in [("winter sunrise", "2026-12-21T13:15:00Z"), ("winter sunset", "2026-12-21T22:23:00Z"),
                      ("summer sunrise", "2026-06-21T10:16:00Z"), ("summer sunset", "2026-06-22T01:29:00Z")] {
        let h = Sun.height(at: at(t), latitude: p.latitude, longitude: p.longitude)
        check("\(what) is where it should be", abs(h + 0.83) < 0.5, "\(h)")
    }
    check("night, twilight and day", Mood.now(at("2026-12-22T07:00:00Z"), zone: chicago) == .night
          && Mood.now(at("2026-12-22T13:20:00Z"), zone: chicago) == .twilight && Mood.now(at("2026-12-22T18:00:00Z"), zone: chicago) == .day)
    check("southern and eastern places", Mood.now(at("2026-12-22T02:00:00Z"), zone: TimeZone(identifier: "Australia/Sydney")!) == .day)
    check("a time zone without a city still works", Mood.now(at("2026-06-21T12:00:00Z"), zone: TimeZone(secondsFromGMT: 0)!) == .day)
    check("Apple's names decide first", Mood.of(words: "Africa Night GMT312_AFRICA_NIGHT", brightness: 0.6) == .night
          && Mood.of(words: "Tahoe Morning", brightness: 0.1) == .twilight && Mood.of(words: "Himalayas Day ANN0090", brightness: 0.1) == .day)
    check("then the picture", Mood.of(words: "Iceland", brightness: 0.1) == .night && Mood.of(words: "Iceland", brightness: 0.25) == .twilight
          && Mood.of(words: "Iceland", brightness: 0.5) == .day && Mood.of(words: "Iceland", brightness: nil) == nil)

    // watchdog
    var w = Watchdog(); let t0 = Date(); var cpu = 100.0
    func after(_ i: Int, _ used: Double) -> Watchdog.Verdict { cpu += used; return w.check(cpu: cpu, at: t0.addingTimeInterval(Double(i) * 21)) }
    check("playing is fine", (0..<5).allSatisfy { after($0, 1.8) == .fine })
    check("standing still: three restarts, then it stops trying", (5..<10).map { after($0, 0.01) } == [.restart, .restart, .restart, .givenUp, .givenUp])
    check("moving again clears it", after(10, 1.8) == .fine && after(11, 0) == .restart)
    w.pause(); check("a pause isn't standing still", after(20, 0) == .fine)
    cpu = 0; check("a new engine isn't standing still", w.check(cpu: 0.1, at: t0.addingTimeInterval(900)) == .fine)

    // Apple's list
    let v: ([String: Any]) -> String? = { Catalog.videoAddress($0)?.lastPathComponent }
    check("finds the video's address", v(["url-4K-SDR-240FPS": "http://x/a", "url-4K-HDR": "http://x/b"]) == "a")
    check("also if Apple renames it", v(["url-4K-SDR-480FPS": "http://x/c", "url-4K-HDR": "http://x/b"]) == "c" && v(["id": "x"]) == nil)

    // macOS's settings
    store(aerialsProvider, "ONE"); check("reads one setting for everything", NativeWallpaper.desktop() == .aerial("ONE"))
    store(aerialsProvider, "TWO", shape: "linked"); check("reads a shared desktop and screen saver", NativeWallpaper.desktop() == .aerial("TWO"))
    check("and changes it", NativeWallpaper.set("NEW") && NativeWallpaper.desktop() == .aerial("NEW"))
    store(aerialsProvider, "THREE", shape: "spaces"); check("reads settings per Space", NativeWallpaper.desktop() == .aerial("THREE"))
    store("com.apple.wallpaper.choice.image", "x"); check("sees a photo", NativeWallpaper.desktop() == .other)
    let before = try! Data(contentsOf: indexPlist)
    check("leaves a photo alone", !NativeWallpaper.set("NEW") && (try! Data(contentsOf: indexPlist)) == before)
    try! Data("junk".utf8).write(to: indexPlist); check("survives settings it can't read", NativeWallpaper.desktop() == .unknown && !NativeWallpaper.set("NEW"))

    // seeing a download in another process
    let part = file("CFNetworkDownload_abc.tmp"); fm.createFile(atPath: part.path, contents: nil)
    check("no download, no waiting", !Engine.isDownloading([getpid()]))
    let open = FileHandle(forReadingAtPath: part.path)
    check("sees a download in progress", Engine.isDownloading([getpid()])); try? open?.close()

    MainActor.assumeIsolated {
        var fired = 0; let r = RotationTimer()
        for _ in 0..<3 { r.schedule(after: { try? await Task.sleep(for: .milliseconds(100)); return 0.3 }) { fired += 1 } }
        spin(1); check("overlapping schedules switch once", fired == 1, "\(fired)")
        r.schedule(after: { try? await Task.sleep(for: .milliseconds(100)); return 0.1 }) { fired += 1 }; r.cancel()
        spin(0.6); check("cancel works even before the video length is known", fired == 1, "\(fired)")
    }
}

func tags() {
    let d = setUp(["NEW"]); d.enqueue([catalog.assets["NEW"]!]); finish(d)
    let f = videoURL("NEW")
    check("download saved", isWhole("NEW"))
    check("tagged like macOS does it", tag("SourceURL", f) == base.absoluteString + "NEW" && tag("LastETag", f) == "\"T\"")
    check("no other tags of ours", Set((try? fm.attributesOfItem(atPath: f.path)[.init("NSFileExtendedAttributes")] as? [String: Any])?.keys.map { $0 } ?? [])
        .isSubset(of: ["SourceURL", "LastETag", "com.apple.quarantine", "com.apple.provenance"]))
    check("same permissions as macOS", (try? fm.attributesOfItem(atPath: f.path)[.posixPermissions]) as? Int == 0o600)
    let body = try! Data(contentsOf: f)
    try! body.write(to: videoURL("OLD"))                    // saved by the first version: no tags
    try! movie.write(to: videoURL("STALE"))                 // no tags, and not what the server has now
    try! body.write(to: videoURL("bad")); DownloadTags.write(source: "http://old/", etag: nil, to: videoURL("bad"))   // moved, and the new address fails
    for i in ["OLD", "STALE", "bad"] { catalog.assets[i] = asset(i) }
    catalog.downloaded = ["NEW", "OLD", "STALE", "bad"]; catalog.findOutdated()
    check("untagged and changed files are outdated, the tagged one isn't", catalog.outdated == ["OLD", "STALE", "bad"])
    var done = false; catalog.repairTags { done = true }; wait { done }
    check("repairs the tags of the matching file only", catalog.outdated == ["STALE", "bad"] && tag("LastETag", videoURL("OLD")) == "\"T\"")
    check("outdated files are offered for download", Set(catalog.missing(in: "g").map(\.id)) == ["STALE", "bad"])
    click(d, ["STALE", "bad"]); spin(0.3); finish(d); catalog.findOutdated()
    check("downloading again fixes an outdated file", catalog.outdated == ["bad"] && isWhole("STALE"))
    check("a failed refresh keeps the old file", d.failedCount == 1 && (try? Data(contentsOf: videoURL("bad"))) == body)
}

func clicks() {
    do {
        let ids = (1...5).map { "ok\($0)" }; let d = setUp(ids)
        click(d, ids); wait { d.written > 0 }; let first = d.active?.id
        for _ in 0..<5 { click(d, ids); spin(0.02) }                    // Everything Missing, 5 more times
        click(d, Array(ids.suffix(3)))                                 // Download Removed Again (overlaps)
        check("the current file isn't restarted", d.active?.id == first && hits(first!).count == 1)
        check("the total stays the same", d.total == 5, "\(d.total)")
        spin(0.8); click(d, ids); finish(d)
        check("every file is fetched exactly once", ids.allSatisfy { hits($0).count == 1 && isWhole($0) }, "\(ids.map(hits))")
    }
    do {
        let ids = ["flakyA", "okA"]; let d = setUp(ids)
        click(d, ids); wait { d.active?.id == "okA" }; recover(true); click(d, ids); finish(d)
        check("a file waiting for a retry isn't fetched twice", hits("flakyA") == ["503", "from 0"], "\(hits("flakyA"))"); recover(false)
    }
    do {
        let d = setUp(["flakyB"]); click(d, ["flakyB"]); spin(0.3); finish(d)
        check("a refused file is tried 3 times, then left", hits("flakyB").count == 3 && d.failedCount == 1, "\(hits("flakyB"))")
        recover(true); click(d, ["flakyB"]); spin(0.3); finish(d)
        check("clicking again fetches it once", hits("flakyB").count == 4 && isWhole("flakyB")); recover(false)
    }
    do {
        let ids = ["bad1", "k1"]; let d = setUp(ids); click(d, ids); wait { d.active?.id == "k1" }
        check("a failed file stays in the saved queue", (defaults.stringArray(forKey: "downloadQueue") ?? []).sorted() == ids); finish(d)
    }
    do {
        let d = setUp(["bad2"]); d.sizes = [:]; var ok = false
        d.fetchSizes([catalog.assets["bad2"]!]) { ok = true }; wait { ok }
        check("an error page's size isn't taken for the video's", d.sizes["bad2"] == nil)
    }
    do {
        let ids = ["signin", "short", "good"]; let d = setUp(ids); click(d, ids); spin(0.3); finish(d)
        check("a Wi-Fi sign-in page isn't saved as a video", !fm.fileExists(atPath: videoURL("signin").path))
        check("nor is the wrong part of a file", !fm.fileExists(atPath: videoURL("short").path))
        check("the rest still arrives, and nothing is left behind", isWhole("good") && parts().isEmpty, "\(parts())")
    }
    do {
        let d = setUp(["fine"]); catalog.assets["nourl"] = Asset(id: "nourl", name: "nourl", groups: ["g"], url: nil)
        click(d, ["nourl", "fine"]); spin(0.3); finish(d)
        check("an aerial without an address can't crash it", isWhole("fine") && d.failedCount == 0)
    }
}

func outage() {
    do {
        let ids = (1...4).map { "n\($0)" }; let d = setUp(ids)
        click(d, ids); wait { catalog.downloaded.count == 1 && d.written > 200_000 }
        stopServer(); spin(2); check("shows it's waiting for the connection", d.waitingForNetwork && !d.isBusy); startServer()
        wait(30) { catalog.downloaded.count == 4 }
        check("the queue survives an outage", ids.allSatisfy(isWhole))
        check("the cut-off file continues", hits("n2").count >= 2 && hits("n2").last != "from 0", "\(hits("n2"))")
        check("and is identical to a normal one", (try? Data(contentsOf: videoURL("n1"))) == (try? Data(contentsOf: videoURL("n2"))))
        check("nothing counts as failed", d.failedCount == 0)
    }
    do {
        let ids = ["q1", "q2"]; let d = setUp(ids)
        click(d, ids); wait { d.written > 200_000 }; stopServer(); wait { d.waitingForNetwork }; d.cancel(); startServer(); spin(1)
        check("cancel while waiting really stops", !d.isBusy && d.pending.isEmpty && catalog.downloaded.isEmpty && parts().isEmpty)
        click(d, ids); wait { d.written > 200_000 }; stopServer(); wait { d.waitingForNetwork }; try? fm.removeItem(at: file("hits.log"))
        startServer(); click(d, ids); spin(0.2); let total = d.total; finish(d)
        check("clicking while waiting makes no duplicates", total == 2 && hits("q1").count == 1 && hits("q2").count == 1, "\(total) \(hits("q1")) \(hits("q2"))")
    }
}

func restart(_ how: String, _ phase: String) {
    let ids = ["pa", "pb", how == "changed" ? "changed" : "pc"], first = how == "changed" ? "changed" : "pa"
    if phase == "stop" {
        for f in ["hits.log"] { try? fm.removeItem(at: file(f)) }
        for f in [videosDir, partsDir] { try? fm.removeItem(at: f) }; recover(false)
        let d = setUp(ids); d.enqueue((ids.filter { $0 == first } + ids.filter { $0 != first }).map { catalog.assets[$0]! })
        wait { d.active?.id == first && d.written > 200_000 }
        if how == "kill" { kill(getpid(), SIGKILL) }                                   // force quit, mid-download
        if how == "cancel" { d.cancel(); return }
        if how == "crash" { stopServer(); wait { d.waitingForNetwork }; kill(getpid(), SIGKILL) }
        d.suspendForQuit()
        let part = partsDir.appendingPathComponent(first + ".part")
        if how == "shortened", let f = FileHandle(forWritingAtPath: part.path) { try! f.truncate(atOffset: 100_000) }
        if how == "complete" { var r = Data(); r = try! Data(contentsOf: base.appendingPathComponent("whole")); try! overwrite(part, r) }
        if how == "longer" { try! overwrite(part, Data(count: 700_000)) }
        if how == "updated" {       // an unfinished download noted by a version before 2.0
            let temp = fm.temporaryDirectory.appendingPathComponent("CFNetworkDownload_test\(getpid()).tmp"); try! movie.write(to: temp)
            let k = NSKeyedArchiver(requiringSecureCoding: false)
            k.encode(["NSURLSessionResumeInfoTempFileName": temp.lastPathComponent] as NSDictionary, forKey: "NSKeyedArchiveRootObjectKey"); k.finishEncoding()
            try! k.encodedData.write(to: partsDir.appendingPathComponent("SOME-ID")); try! Data(temp.path.utf8).write(to: file("oldpart"))
        }
        return
    }
    if how == "changed" { recover(true) }
    let had = parts(); try? fm.removeItem(at: file("hits.log"))
    let d = setUp(ids); if how == "moved" { catalog.assets[first] = asset(first, path: "elsewhere") }
    // Same steps as applicationDidFinishLaunching.
    let saved = (defaults.stringArray(forKey: "downloadQueue") ?? []).compactMap { catalog.assets[$0] }
    d.discardParts(except: saved); if !saved.isEmpty { d.enqueue(saved) }; finish(d)
    let at = hits(how == "moved" ? "elsewhere" : first)
    switch how {
    case "cancel": check("cancel: nothing left, nothing continues", had.isEmpty && saved.isEmpty); return
    case "quit", "crash", "kill": check("\(how): continues where it was", at.count == 1 && at[0] != "from 0", "\(at)")
    case "shortened": check("shortened part: continues from what's there", at == ["from 100000"], "\(at)")
    case "complete": check("a part that's already complete is used as it is", at == ["from 640012"], "\(at)")
    case "longer": check("a part that's too long is thrown away", at.last == "from 0", "\(at)")
    case "changed": check("Apple replaced the video: starts over", at == ["from 0"] && tag("LastETag", videoURL(first)) == "\"NEW\"", "\(at)")
    case "moved": check("Apple moved the video: starts over at the new address", at == ["from 0"], "\(at)")
    case "updated":
        let old = String(decoding: (try? Data(contentsOf: file("oldpart"))) ?? Data(), as: UTF8.self)
        check("cleans up what older versions left", !old.isEmpty && !fm.fileExists(atPath: old) && !parts().contains("SOME-ID"))
    default: break
    }
    check("\(how): all arrive intact, nothing left behind", ids.allSatisfy(isWhole) && Set(ids.map { try! Data(contentsOf: videoURL($0)) }).count == 1 && parts().isEmpty, "\(parts())")
}
func overwrite(_ f: URL, _ d: Data) throws { let h = try FileHandle(forWritingTo: f); try h.truncate(atOffset: 0); try h.write(contentsOf: d); try h.close() }

func space() {
    let ids = ["s1", "s2"]; let d = setUp(ids); var free: Int64 = 15_000_100_000
    d.freeSpaceNow = { free }; d.spaceCheckEvery = 0.3
    click(d, ids); wait { d.pausedForSpace }
    check("waits when there isn't room", d.pausedForSpace && hits("s1").isEmpty)
    free = 20_000_000_000; wait { d.written > 100_000 }; check("starts by itself once there is", d.isBusy && !d.pausedForSpace)
    free = 14_000_000_000; wait { d.pausedForSpace }
    check("stops when something else fills the disk", d.pausedForSpace && !d.isBusy && d.pending.count == 2)
    free = 20_000_000_000; spin(0.5); finish(d)
    check("and continues without losing anything", ids.allSatisfy(isWhole) && hits("s1").count == 2 && hits("s1")[1] != "from 0", "\(hits("s1"))")
}

@MainActor func items(_ m: NSMenu) -> [NSMenuItem] {
    (m as? LazyMenu)?.menuNeedsUpdate(m); return m.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) }
}
@MainActor func menu(_ a: AppDelegate) -> [NSMenuItem] { let m = NSMenu(); a.menuNeedsUpdate(m); return items(m) }
@MainActor func press(_ a: AppDelegate, _ title: String) {
    guard let i = menu(a).first(where: { $0.title.hasPrefix(title) && $0.action != nil }) else { return check("menu has \(title)", false) }
    _ = a.perform(i.action, with: i)
}
/// A small catalog: 6 night aerials in one place, 6 day ones in another, one portrait.
func fakeCatalog() {
    try! fm.createDirectory(at: manifestDir, withIntermediateDirectories: true); try! fm.createDirectory(at: videosDir, withIntermediateDirectories: true)
    var assets: [[String: Any]] = (0..<12).map { ["id": "A\($0)", "accessibilityLabel": $0 < 6 ? "City Night" : "Coast Day", "shotID": "X\($0)", "localizedNameKey": "N\($0)",
        "categories": ["C"], "subcategories": [$0 < 6 ? "P1" : "P2"], "url-4K-SDR-240FPS": "http://127.0.0.1:1/A\($0)"] }
    assets.append(["id": "TALL", "accessibilityLabel": "Tall", "variant": ["orientation": "portrait"], "categories": ["C"], "subcategories": ["P1"], "url-4K-SDR-240FPS": "http://127.0.0.1:1/T"])
    let cats: [[String: Any]] = [["id": "C", "localizedNameKey": "Places", "subcategories": [["id": "P1", "localizedNameKey": "City"], ["id": "P2", "localizedNameKey": "Coast"]]]]
    try! JSONSerialization.data(withJSONObject: ["assets": assets, "categories": cats]).write(to: manifestDir.appendingPathComponent("entries.json"))
    for a in assets { let id = a["id"] as! String; try! movie.write(to: videoURL(id)); DownloadTags.write(source: a["url-4K-SDR-240FPS"] as! String, etag: nil, to: videoURL(id)) }
    catalog.load()
}

@MainActor func appTests() {
    fakeCatalog(); store(aerialsProvider, "A0")
    let a = AppDelegate(); a.lastWritten = "A0"; a.current = "A0"; a.macOSDownload = { nil }
    let settled = { _ = wait(6) { !a.switching && a.waitingToShow == nil } }
    check("the portrait aerial isn't shuffled or offered", !catalog.videos(for: .all).map(assetID).contains("TALL") && catalog.missing(in: nil).isEmpty)
    a.nextVideo(); let one = a.current!; settled()
    check("Next switches macOS's own setting", one != "A0" && NativeWallpaper.desktop() == .aerial(one))
    a.nextVideo(); let two = a.current!; a.nextVideo(); a.nextVideo()
    check("pressing Next during a switch waits its turn", a.waitingToShow != nil && a.current == two); settled()
    let three = a.current!; check("then it switches", three != two && NativeWallpaper.desktop() == .aerial(three))
    a.previousVideo(); settled(); check("Previous goes back", a.current == two && NativeWallpaper.desktop() == .aerial(two))
    a.previousVideo(); settled(); check("and back again", a.current == one)

    press(a, "Favorite"); check("Favorite marks the current one", catalog.favorites == [one])
    check("favorites show up in the menus", menu(a).contains { $0.title == "★ Favorites  (1)" })
    press(a, "Never Show This One"); settled()
    check("Never Show moves on and leaves it out", a.current != one && catalog.hidden == [one] && !catalog.videos(for: .all).map(assetID).contains(one) && catalog.favorites.isEmpty)
    press(a, one < "A6" ? "City Night" : "Coast Day")
    let bring = menu(a).first { $0.action == #selector(AppDelegate.unhideAerial(_:)) }
    if let bring { a.unhideAerial(bring) }; settled(); check("Hidden brings it back", catalog.hidden.isEmpty)
    let pick = menu(a).first { $0.action == #selector(AppDelegate.pickAerial(_:)) && $0.representedObject as? String == "A7" }!
    a.pickAerial(pick); settled(); check("picking one shows exactly that one", a.current == "A7" && NativeWallpaper.desktop() == .aerial("A7"))

    check("at night, night aerials", Set(catalog.fitting(.night, (0..<12).map { "A\($0)" })) == Set((0..<6).map { "A\($0)" }))
    check("too few that fit: the others help out", catalog.fitting(.night, ["A1", "A7", "A8", "A9"]).count == 4)
    a.changeEvery = 3600; a.shownAt = Date().addingTimeInterval(-600); a.scheduleRotation(); wait(3) { a.rotation.fireDate != nil }
    check("every hour counts from when it was shown", abs((a.rotation.fireDate?.timeIntervalSinceNow ?? 0) - 3000) < 5)
    a.shownAt = .distantPast; a.scheduleRotation(); wait(3) { a.rotation.fireDate != nil }
    check("but never within a minute of coming back", abs((a.rotation.fireDate?.timeIntervalSinceNow ?? 0) - 60) < 5)
    a.toggleRepeat(); spin(0.2); check("Repeat stops the clock", a.repeatOne && a.rotation.fireDate == nil); a.toggleRepeat()

    // macOS deletes the one on screen
    a.locked = Mac.isLocked; a.ignoreStoreUntil = .distantPast
    try! fm.removeItem(at: videoURL("A7")); a.player.wanted = false
    if !a.locked { a.tick(); settled(); check("moves on when macOS deletes the current aerial", a.current != "A7" && catalog.removedByMacOS.map(\.id) == ["A7"]) }

    if !a.locked {      // the same while repeating
        a.repeatOne = true; let id = a.current!; let kept = try! Data(contentsOf: videoURL(id)); a.ignoreStoreUntil = .distantPast
        try! fm.removeItem(at: videoURL(id)); a.tick(); settled()
        check("also with Repeat on, and repeats the new one", a.current != id && a.repeatOne && a.rotation.fireDate == nil)
        a.repeatOne = false; try! kept.write(to: videoURL(id)); catalog.load()
    }

    // macOS starts downloading between the first look and the restart
    var looks = 0, size: Int64? = 5
    a.macOSDownload = { looks += 1; return looks == 1 ? nil : size }
    let was = a.current!, wasHistory = a.history, wasPlayed = a.shuffler.played; let file = try! Data(contentsOf: indexPlist)
    a.nextVideo(); wait(3) { !a.switching }
    check("a download that just began isn't cut off", a.current == was && a.history == wasHistory && a.shuffler.played == wasPlayed
          && a.lastWritten == was && (try! Data(contentsOf: indexPlist)) == file && a.waitingToShow != nil)
    let next = a.waitingToShow; size = nil; if let next { a.show(next) }; settled()
    check("and the switch follows when it's done", a.current == next && NativeWallpaper.desktop() == .aerial(next ?? "-"))
    size = 5; a.nextVideo(); check("waits for a download", a.waitingToShow != nil)
    a.didLock(); check("locking drops a waiting switch", a.waitingToShow == nil)
    size = nil; let shown = a.current; a.didUnlock(); a.locked = Mac.isLocked; spin(0.3)
    check("nothing changes at unlock", a.current == shown && !a.switching)
    a.locked = true; a.nextVideo(); settled(); check("Next works while locked when you press it", a.current != shown); a.locked = Mac.isLocked
    a.macOSDownload = { nil }

    // a switch in line, and what happens meanwhile
    a.locked = Mac.isLocked; a.asleep = false
    let ready = { size = nil; a.macOSDownload = { size }; _ = wait(6) { !a.switching }; a.waitingToShow = nil }
    ready(); size = 7; a.nextVideo(); a.toggleRepeat(); check("Repeat keeps the current one, not the next in line", a.repeatOne && a.waitingToShow == nil); a.toggleRepeat()
    ready(); let trail = a.history; size = 7; a.previousVideo()
    check("Previous in line keeps its place in the history", a.waitingToShow != nil && a.history == trail)
    let target = a.waitingToShow!; size = nil; a.tick(); settled()
    check("and still goes back afterwards", a.current == target && a.history == Array(trail[..<trail.lastIndex(of: target)!]))
    ready(); looks = 0; size = 7; a.macOSDownload = { looks += 1; return looks == 1 ? nil : size }
    a.nextVideo(); a.didLock(); wait(3) { !a.switching }
    check("locked in the middle of it: nothing left in line", a.waitingToShow == nil); a.didUnlock(); a.locked = Mac.isLocked
    ready(); size = 7; a.nextVideo(); let line = a.waitingToShow; a.downloadPatience = 0.2; spin(0.4); a.show(line!); settled()
    check("a download that's stuck doesn't block switching forever", a.current == line); a.downloadPatience = 1800

    // files that go missing
    if !a.locked {
        ready(); a.ignoreStoreUntil = .distantPast; a.backAt = Date(); let here = a.current!; let bytes = try! Data(contentsOf: videoURL(here))
        a.tick(); try! fm.removeItem(at: videoURL(here)); a.tick(); check("doesn't move on right after unlocking", a.current == here && !a.switching)
        a.backAt = .distantPast; try! bytes.write(to: videoURL(here)); catalog.load()
        a.ignoreStoreUntil = .distantPast; store(aerialsProvider, "NOTYET"); a.storeDate = nil; a.tick(); a.tick(); spin(0.2)
        check("one that macOS still has to download is left alone", a.current == "NOTYET" && !a.switching && a.waitingToShow == nil)
        a.show("A1"); settled(); a.ignoreStoreUntil = .distantPast; a.backAt = .distantPast
        catalog.favorites = ["A1"]; selection = .favorites; try! fm.removeItem(at: videoURL("A1")); a.tick(); settled()
        check("nothing else in the category: any other aerial", a.current != "A1" && a.current != nil)
        catalog.favorites = []; selection = .all; try! bytes.write(to: videoURL("A1")); catalog.load()
    }
    ready(); a.macOSDownload = { nil }

    // opening the app again
    let far = a.current!; a.repeatOne = true; a.apply(.place(far < "A6" ? "P2" : "P1"), restart: false); spin(0.2)
    check("a repeated aerial stays when the app opens", a.current == far && !a.switching)
    a.repeatOne = false; a.apply(.all, restart: false)

    let log = (try? String(contentsOf: LogFile.url, encoding: .utf8)) ?? ""
    check("the log file says what happened", ["showing ", "locked", "unlocked", "aerials are gone", "just began downloading"].allSatisfy(log.contains))
    LogFile.limit = 2000; for i in 0..<200 { logLine("line \(i)") }
    let short = try! String(contentsOf: LogFile.url, encoding: .utf8)
    check("and stays small", short.utf8.count < 2200 && short.hasSuffix("line 199\n") && short.hasPrefix("20"), "\(short.utf8.count)")
    LogFile.limit = 300_000
    for _ in 0..<50 { logLine("same problem") }
    check("one problem can't flood it", (try! String(contentsOf: LogFile.url, encoding: .utf8)).components(separatedBy: "same problem").count == 2)

    // the user picks a photo, then an aerial again
    if !a.locked {
        a.ignoreStoreUntil = .distantPast; store("com.apple.wallpaper.choice.image", "x"); let photo = try! Data(contentsOf: indexPlist); a.tick()
        a.nextVideo(); spin(1); check("a photo is left alone", !a.desktopIsAerial && a.rotation.fireDate == nil && (try! Data(contentsOf: indexPlist)) == photo)
        check("and the menu says so", menu(a).contains { $0.title.hasPrefix("Your desktop isn't using an aerial") })
        spin(1.1); store(aerialsProvider, "A3"); a.tick(); check("it picks up again after that", a.desktopIsAerial && a.current == "A3")
    }
    let titles = menu(a).map(\.title)
    check("the menu is complete", ["Next Aerial", "Previous Aerial", "Repeat This Aerial", "Pick an Aerial", "Category", "Download Aerials", "Options",
        "Match the Time of Day", "Change Aerial", "Pause on Battery", "Show in Control Center", "Open at Login", "Quit Aerial Desktop"].allSatisfy(titles.contains))
    a.toggleLogin(); let job = NSDictionary(contentsOf: LoginItem.file)
    check("Open at Login writes and removes its file", (job?["ProgramArguments"] as? [String])?.first == "/usr/bin/open"); a.toggleLogin(); check("(removed)", !LoginItem.isOn)
}

/// Apple's real list on this Mac, read only.
@MainActor func realList() {
    let real = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AERIAL_TEST_REAL"]!)
    guard fm.fileExists(atPath: real.appendingPathComponent("manifest/entries.json").path) else { return print("(no aerials on this Mac, skipped)") }
    try! fm.createDirectory(at: videosDir, withIntermediateDirectories: true)
    for f in ["manifest", "thumbnails"] { try! fm.createSymbolicLink(at: aerialsDir.appendingPathComponent(f), withDestinationURL: real.appendingPathComponent(f)) }
    catalog.load(); let all = catalog.members(of: nil)
    for a in all { try! movie.write(to: videoURL(a.id)); DownloadTags.write(source: a.url!.absoluteString, etag: nil, to: videoURL(a.id)) }
    var t = Date(); catalog.load(); let loadTime = Date().timeIntervalSince(t)
    check("reads Apple's list", all.count > 100 && all.allSatisfy { $0.url != nil && !$0.name.isEmpty } && catalog.categories.count >= 4, "\(all.count)")
    var ok = false; catalog.learnBrightness { ok = true }; wait { ok }
    let moods = Dictionary(grouping: all) { catalog.mood(of: $0.id) }.mapValues(\.count)
    check("knows the time of day of every aerial", moods[nil] == nil && [Mood.night, .twilight, .day].allSatisfy { (moods[$0] ?? 0) >= 10 }, "\(moods)")
    let a = AppDelegate(); a.current = all[0].id
    let menuTime = (0..<3).map { _ in t = Date(); a.menuNeedsUpdate(NSMenu()); return Date().timeIntervalSince(t) }.min()!   // best of 3: the Mac may be busy
    check("the menu opens quickly", menuTime < 0.15, "\(menuTime)")
    print("     \(all.count) aerials, night/twilight/day: \(moods[.night] ?? 0)/\(moods[.twilight] ?? 0)/\(moods[.day] ?? 0), list \(Int(loadTime * 1000)) ms, menu \(Int(menuTime * 1000)) ms")
}

defaults.dictionaryRepresentation().keys.filter { ["paused", "repeat", "hidden", "favorites", "played", "history"].contains($0) }.forEach(defaults.removeObject)
if ["tags", "clicks", "outage", "restart", "space"].contains(group) { startServer() }
switch group {
case "logic": check("this macOS has the call the app needs", macOSCanKeepPlaying); logic()
case "gone": MainActor.assumeIsolated {
    check("opens without the call the app needs", !macOSCanKeepPlaying)
    fakeCatalog(); let a = AppDelegate(); a.current = "A0"; a.player.wanted = true; a.player.take(); spin(0.5)
    check("doesn't crash trying to play", !a.player.isHeld)
    check("the menu says what's wrong", menu(a).first?.title.hasPrefix("This macOS version changed") == true)
}
case "tags": tags()
case "clicks": clicks()
case "outage": outage()
case "restart": restart(CommandLine.arguments[2], CommandLine.arguments[3])
case "space": space()
case "app": MainActor.assumeIsolated { appTests() }
case "reallist": MainActor.assumeIsolated { realList() }
default: print("FAIL unknown group \(group)")
}
stopServer()
