import Foundation

// ============================================================================
// iOS 6.1 改造（文稿增强）运行库
//  1. 解除 Pro/免费次数限制：
//       - 二进制补丁：识别权限检查放行、试用流程强制走 begin(许可检查) 并强制成功
//       - 运行时：把 ProLicenseManager.shared 的 @Published isPro 存储置 true（并持续维持）
//  2. 免下载识别模型：启动时把 App 包内的 Models/{model.int8.onnx,tokens.txt}
//     拷到 <家目录>/Library/Application Support/ssts/models/sense-voice/
//  3. 插件稿优先：hook TranscriptStore 的缓存读取函数（0x100119f90）
//       (String sourceId, String bookUrl, String episodeUrl) -> EpisodeTranscript?
//     命中插件写的 script_<cid>.json / script_current.json 时直接构造文稿返回。
// ============================================================================

// ---- 与宿主 App 内存布局一致的结构体镜像 -----------------------------------
// TranscriptSegment: Int32 id + Int32 startMs + Int32 endMs + String text
//   对齐 8：0,4,8,(pad 12..16),16..32 => size 32 stride 32
public struct Seg {
    public var id: Int32
    public var startMs: Int32
    public var endMs: Int32
    public var text: String
}

// EpisodeTranscript: 7 × String(16B) + Double + Array = 0x80 字节
//   bookTitle 实则 String?（布局同为 16B）
public struct EP {
    public var sourceId: String
    public var bookUrl: String
    public var bookTitle: String?
    public var episodeUrl: String
    public var episodeTitle: String
    public var locale: String
    public var engine: String
    public var createdAt: Double
    public var segments: [Seg]
}

// ---- C 侧符号 --------------------------------------------------------------
@_silgen_name("orig_call_with_self")
func origCallWithSelf(_ a: String, _ b: String, _ c: String, _ selfVal: UInt64) -> EP?

@_silgen_name("ssts61_set_orig")
func cSetOrig(_ p: UnsafeMutableRawPointer)

@_silgen_name("ssts61_set_slot")
func cSetSlot(_ slot: UnsafeMutableRawPointer, _ fn: UnsafeMutableRawPointer)

@_silgen_name("ssts61_hook_addr")
func cHookAddr() -> UnsafeMutableRawPointer

@_silgen_name("_dyld_get_image_header")
func cDyldImageHeader(_ index: UInt32) -> UnsafeMutableRawPointer?

// ---- 常量（基于 0x100000000 的静态 VA）--------------------------------------
private let kMainBase: UInt64 = 0x1000_0000
private let kOrigAfterPrologue: UInt64 = 0x1001_19f9c // 0x100119f90 + 12
private let kSlotVA: UInt64 = 0x1032_6bf00       // __common 尾部空闲槽
private let kIsProOffsetGlobal: UInt64 = 0x1021_766d0
private let kFreeRemainOffsetGlobal: UInt64 = 0x1021_766d8
private let kProSharedGlobal: UInt64 = 0x1022_23610

// ---- 工具 -------------------------------------------------------------------
private let gLogLock = NSLock()
private func log(_ msg: String) {
    let line = "[ssts61] \(msg)\n"
    let path = NSHomeDirectory() + "/tmp/ssts61.log"
    gLogLock.lock()
    defer { gLogLock.unlock() }
    if let h = FileHandle(forWritingAtPath: path) {
        h.seekToEndOfFile()
        if let d = line.data(using: .utf8) { h.write(d) }
        h.closeFile()
    } else {
        try? line.write(toFile: path, atomically: true, encoding: .utf8)
    }
    NSLog("%@", line)
}

@inline(__always)
private func readU64(_ va: UInt64) -> UInt64 {
    guard let p = UnsafePointer<UInt64>(bitPattern: UInt(va)) else { return 0 }
    return p.pointee
}

@inline(__always)
private func writeU64(_ va: UInt64, _ v: UInt64) {
    guard let p = UnsafeMutablePointer<UInt64>(bitPattern: UInt(va)) else { return }
    p.pointee = v
}

@inline(__always)
private func readU8(_ va: UInt64) -> UInt8 {
    guard let p = UnsafePointer<UInt8>(bitPattern: UInt(va)) else { return 0 }
    return p.pointee
}

@inline(__always)
private func writeU8(_ va: UInt64, _ v: UInt8) {
    guard let p = UnsafeMutablePointer<UInt8>(bitPattern: UInt(va)) else { return }
    p.pointee = v
}

private func slideBase() -> UInt64 {
    guard let hdr = cDyldImageHeader(0) else { return kMainBase }
    let actual = UInt64(UInt(bitPattern: hdr))
    return actual &- kMainBase
}

// ---- 插件稿桥接 -------------------------------------------------------------
private struct ScriptLine {
    let t: Double
    let x: String
}

private struct ScriptDoc {
    let path: String
    let mtime: Double
    let cid: String
    let ep: String
    let title: String
    let dur: Double
    let lines: [ScriptLine]
}

private final class PluginBridge {
    private static let scanLock = NSLock()
    private static var snapshot: [ScriptDoc] = []
    private static var snapshotReady = false
    private static var lastScan: Double = 0
    private static let scanInterval: Double = 0.8

    private static let parseLock = NSLock()
    private static var parseCache: [String: (mtime: Double, doc: ScriptDoc?)] = [:]

    // 启动后台扫描（不占主线程）
    static func start() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) {
            scanLoop()
        }
    }

    private static func scanLoop() {
        let t0 = Date().timeIntervalSince1970
        let docs = scan(now: t0)
        scanLock.lock()
        snapshot = docs
        snapshotReady = true
        lastScan = t0
        scanLock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + scanInterval) {
            scanLoop()
        }
    }

    private static func currentDocs(now: Double) -> [ScriptDoc] {
        scanLock.lock()
        let ready = snapshotReady
        let docs = snapshot
        let last = lastScan
        scanLock.unlock()
        if ready && now - last < scanInterval * 4 { return docs }
        // 后台还没跑起来（极少见）：同步扫一次兜底
        let d = scan(now: now)
        scanLock.lock()
        snapshot = d
        snapshotReady = true
        lastScan = now
        scanLock.unlock()
        return d
    }

    // ---- 公共入口：被 hook 调用（参数顺序与宿主一致）----
    static func transcript(_ s1: String, _ s2: String, _ s3: String) -> EP? {
        let t0 = Date().timeIntervalSince1970
        var sourceId = s1
        var bookUrl = s2
        var episodeUrl = s3
        let all = [s1, s2, s3]
        let urls = all.filter { $0.contains("://") }
        let nonurl = all.first { !$0.contains("://") }
        if urls.count >= 2 {
            sourceId = nonurl ?? s1
            bookUrl = urls[0]
            episodeUrl = urls[1]
        } else if urls.count == 1 {
            episodeUrl = urls[0]
            sourceId = nonurl ?? s1
            bookUrl = ""
        }

        var tokens = digitTokens(episodeUrl)
        for tk in digitTokens(bookUrl) where !tokens.contains(tk) { tokens.append(tk) }

        let docs = currentDocs(now: t0)
        guard !docs.isEmpty else { return nil }

        func last(_ p: String) -> String { (p as NSString).lastPathComponent }

        // 1) script_<token>.json（按文件名）
        for tk in tokens {
            let name = "script_\(tk).json"
            if let d = docs.first(where: { last($0.path) == name }), !d.lines.isEmpty {
                if let ep = build(d, sourceId: sourceId, bookUrl: bookUrl, episodeUrl: episodeUrl) {
                    log("plugin hit by file \(name) lines=\(d.lines.count)")
                    return ep
                }
            }
        }
        // 2) 任意 script_*.json 的 cid 命中 token（新的优先）
        for d in docs where !d.lines.isEmpty {
            if !d.cid.isEmpty && tokens.contains(d.cid) {
                if let ep = build(d, sourceId: sourceId, bookUrl: bookUrl, episodeUrl: episodeUrl) {
                    log("plugin hit by cid \(d.cid) file=\(last(d.path)) lines=\(d.lines.count)")
                    return ep
                }
            }
        }
        // 3) script_current.json：cid 命中 token，或刚刚写入（≤180s，视为当前播放集）
        let currents = docs.filter({ last($0.path) == "script_current.json" && !$0.lines.isEmpty })
        if let cur = currents.max(by: { $0.mtime < $1.mtime }) {
            let cidOk = !cur.cid.isEmpty && tokens.contains(cur.cid)
            let fresh = t0 - cur.mtime >= 0 && t0 - cur.mtime <= 180
            if cidOk || fresh {
                if let ep = build(cur, sourceId: sourceId, bookUrl: bookUrl, episodeUrl: episodeUrl) {
                    log("plugin hit by script_current cid=\(cur.cid) fresh=\(fresh) lines=\(cur.lines.count)")
                    return ep
                }
            }
        }
        return nil
    }

    private static func build(_ d: ScriptDoc, sourceId: String, bookUrl: String, episodeUrl: String) -> EP? {
        let n = d.lines.count
        if n == 0 { return nil }
        let epName = !d.ep.isEmpty ? d.ep : d.title
        var durMs: Double = 0
        if d.dur > 0 { durMs = d.dur > 100000 ? d.dur : d.dur * 1000 }
        var segs: [Seg] = []
        segs.reserveCapacity(n)
        for i in 0..<n {
            let st = d.lines[i].t
            var en: Double
            if i + 1 < n {
                let nt = d.lines[i + 1].t
                en = nt > st ? nt : st + 3000
            } else {
                let le = durMs > st ? durMs : st + 15000
                en = le > st ? le : st + 15000
            }
            let st32 = Int32(max(0, min(st, 2_000_000_000)))
            let en32 = Int32(max(0, min(en, 2_000_000_000)))
            segs.append(Seg(id: Int32(i), startMs: st32, endMs: en32, text: d.lines[i].x))
        }
        return EP(sourceId: sourceId,
                  bookUrl: bookUrl,
                  bookTitle: nil,
                  episodeUrl: episodeUrl,
                  episodeTitle: epName,
                  locale: "zh-CN",
                  engine: "plugin",
                  createdAt: d.mtime,
                  segments: segs)
    }

    private static func digitTokens(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        for ch in s.unicodeScalars {
            let v = ch.value
            if v >= 48 && v <= 57 {
                cur.unicodeScalars.append(ch)
            } else {
                if cur.unicodeScalars.count >= 4 && !out.contains(cur) { out.append(cur) }
                cur = ""
            }
        }
        if cur.unicodeScalars.count >= 4 && !out.contains(cur) { out.append(cur) }
        return out
    }

    static func normalize(_ s: String) -> String {
        var out = ""
        for ch in s.lowercased() {
            if ch.isLetter || ch.isNumber { out.append(ch) }
        }
        return out
    }

    // ---- 扫描沙盒里的 script_*.json ----
    private static func scan(now: Double) -> [ScriptDoc] {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        var stack: [String] = []
        for sub in ["Documents", "Library", "tmp"] {
            let p = home + "/" + sub
            if fm.fileExists(atPath: p) { stack.append(p) }
        }
        if stack.isEmpty { stack.append(home) }
        var found: [(String, Double)] = []
        var guardN = 0
        while let dir = stack.popLast(), guardN < 4000 {
            guardN += 1
            let items = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
            for it in items {
                if it.hasPrefix(".") { continue }
                let full = dir + "/" + it
                var isDir: ObjCBool = false
                if !fm.fileExists(atPath: full, isDirectory: &isDir) { continue }
                if isDir.boolValue {
                    if it == "lite_new_player_cache" || it == "com.apple.nsurlsessiond" { continue }
                    if full.split(separator: "/").count < 12 { stack.append(full) }
                    continue
                }
                if !it.hasPrefix("script_") || !it.hasSuffix(".json") { continue }
                let attrs = try? fm.attributesOfItem(atPath: full)
                let m = attrs?[.modificationDate] as? Date
                found.append((full, m?.timeIntervalSince1970 ?? 0))
            }
        }
        var out: [ScriptDoc] = []
        parseLock.lock()
        var freshCache: [String: (mtime: Double, doc: ScriptDoc?)] = [:]
        for (p, mt) in found {
            if let c = parseCache[p], c.mtime == mt {
                freshCache[p] = c
                if let d = c.doc { out.append(d) }
                continue
            }
            let d = parse(path: p, mtime: mt)
            freshCache[p] = (mt, d)
            if let d = d { out.append(d) }
        }
        parseCache = freshCache
        parseLock.unlock()
        return out
    }

    private static func numValue(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func strValue(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    private static func parse(path: String, mtime: Double) -> ScriptDoc? {
        guard let fm = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let size = (fm[.size] as? NSNumber)?.intValue ?? 0
        if size <= 8 || size > 8 * 1024 * 1024 { return nil }
        guard var data = FileManager.default.contents(atPath: path) else { return nil }
        if data.count >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF {
            data = data.subdata(in: 3..<data.count)
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let cid = strValue(obj["cid"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let ep = strValue(obj["ep"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let title = strValue(obj["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let dur = numValue(obj["dur"]) ?? 0
        var lines: [ScriptLine] = []
        if let arr = obj["lines"] as? [Any] {
            for item in arr {
                var t: Double?
                var x: String?
                if let dict = item as? [String: Any] {
                    t = numValue(dict["t"]) ?? numValue(dict["time"]) ?? numValue(dict["start"])
                    x = (dict["x"] as? String) ?? (dict["text"] as? String)
                    if x == nil, let v = dict["x"] { x = strValue(v) }
                } else if let a = item as? [Any], a.count >= 2 {
                    t = numValue(a[0])
                    x = (a[1] as? String) ?? strValue(a[1])
                }
                guard let tt = t, let xx0 = x else { continue }
                let xx = xx0.trimmingCharacters(in: .whitespacesAndNewlines)
                if xx.isEmpty { continue }
                lines.append(ScriptLine(t: tt, x: xx))
            }
        }
        if lines.isEmpty { return nil }
        // 稳定按时间升序
        let indexed = lines.enumerated().sorted { a, b in
            if a.element.t != b.element.t { return a.element.t < b.element.t }
            return a.offset < b.offset
        }
        let sorted = indexed.map { $0.element }
        return ScriptDoc(path: path, mtime: mtime, cid: cid, ep: ep, title: title, dur: dur, lines: sorted)
    }
}

// ---- hook 实现（被 boot.c 的 ssts61_hook_entry 尾跳转入）---------------------
// 参数：x0..x5 = 3 个 String（宿主原样），x6 = swiftself(TranscriptStore)，x8 = sret
@_silgen_name("ssts61_hook_swift")
public func ssts61Hook(_ a: String, _ b: String, _ c: String, _ selfVal: UInt64) -> EP? {
    if let ep = PluginBridge.transcript(a, b, c) {
        return ep
    }
    return origCallWithSelf(a, b, c, selfVal)
}

// ---- Pro 解锁（运行时改写 @Published 存储） ---------------------------------
private final class ProPatcher {
    private static var base: UInt64 = 0
    private static var valueOffset: UInt64 = 0x10   // Published<Value>.Storage.value
    private static var ready = false

    static func start(_ mainBase: UInt64) {
        base = mainBase
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
            tick()
        }
    }

    private static func tick() {
        defer {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.4) { tick() }
        }
        guard base != 0 else { return }
        if !ready {
            _ = tryPatch()
            return
        }
        // 防止 App 的许可刷新把值改回 false
        let obj = readU64(base + (kProSharedGlobal - kMainBase))
        if obj != 0 {
            let offPro = readU64(base + (kIsProOffsetGlobal - kMainBase))
            let st = readU64(obj + offPro)
            if st != 0 {
                let b = readU8(st + valueOffset)
                if b != 1 {
                    writeU8(st + valueOffset, 1)
                    log("isPro re-forced (was \(b))")
                }
            }
        }
    }

    private static func tryPatch() -> Bool {
        guard base != 0 else { return false }
        let obj = readU64(base + (kProSharedGlobal - kMainBase))
        if obj == 0 { return false } // shared 还没初始化，下个 tick 再看
        let offPro = readU64(base + (kIsProOffsetGlobal - kMainBase))
        let offFree = readU64(base + (kFreeRemainOffsetGlobal - kMainBase))
        if offPro == 0 || offFree == 0 || offPro > 0x1000 || offFree > 0x1000 {
            log("unexpected field offsets pro=\(offPro) free=\(offFree)")
            return false
        }
        let stPro = readU64(obj + offPro)
        let stFree = readU64(obj + offFree)
        if stPro == 0 || stFree == 0 {
            log("storage nil pro=\(stPro) free=\(stFree)")
            return false
        }
        // 校验 value 在 Storage 内的偏移：freeRemaining 初始为 3（0...1000 的整数）
        var vOff: UInt64 = 0
        let v10 = readU64(stFree + 0x10)
        if v10 <= 1000 {
            vOff = 0x10
        } else {
            var o: UInt64 = 0x18
            while o < 0x60 {
                let v = readU64(stFree + o)
                if v <= 1000 { vOff = o; break }
                o += 8
            }
        }
        if vOff == 0 {
            log("cannot locate Published value offset")
            return false
        }
        valueOffset = vOff
        let proByte = readU8(stPro + vOff)
        if proByte > 1 {
            log("isPro byte looks wrong: \(proByte) at +\(vOff), skip")
            return false
        }
        writeU8(stPro + vOff, 1)
        let freeBefore = readU64(stFree + vOff)
        writeU64(stFree + vOff, 9999)
        ready = true
        log("pro patched: valueOffset=\(vOff) isPro \(proByte)->1 freeRemaining \(freeBefore)->9999")
        return true
    }
}

// ---- 模型释放 ----------------------------------------------------------------
private func ensureModelFiles() {
    let fm = FileManager.default
    let home = NSHomeDirectory()
    let dir = home + "/Library/Application Support/ssts/models/sense-voice"
    do {
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    } catch {
        log("mkdir model dir failed: \(error)")
        return
    }
    let res = Bundle.main.resourcePath ?? Bundle.main.bundlePath
    let items: [(String, Int64)] = [("model.int8.onnx", 239_233_841), ("tokens.txt", 315_894)]
    for (name, size) in items {
        let dst = dir + "/" + name
        if let attrs = try? fm.attributesOfItem(atPath: dst),
           let sz = (attrs[.size] as? NSNumber)?.int64Value, sz == size {
            continue
        }
        let src = res + "/Models/" + name
        if !fm.fileExists(atPath: src) {
            log("bundled model missing: \(src)")
            continue
        }
        let tmp = dst + ".part"
        try? fm.removeItem(atPath: tmp)
        do {
            try fm.copyItem(atPath: src, toPath: tmp)
            if fm.fileExists(atPath: dst) { try? fm.removeItem(atPath: dst) }
            try fm.moveItem(atPath: tmp, toPath: dst)
            let attrs = try? fm.attributesOfItem(atPath: dst)
            let sz = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            log("model copied \(name) size=\(sz)")
        } catch {
            log("model copy failed \(name): \(error)")
        }
    }
}

// ---- 入口 --------------------------------------------------------------------
@_cdecl("ssts61_boot")
public func ssts61Boot() {
    let base = slideBase()
    // 让 App 的 __TEXT 里被补丁过的函数入口跳到我们的 hook
    cSetSlot(UnsafeMutableRawPointer(bitPattern: UInt(base + (kSlotVA - kMainBase)))!, cHookAddr())
    cSetOrig(UnsafeMutableRawPointer(bitPattern: UInt(base + (kOrigAfterPrologue - kMainBase)))!)
    log("boot base=\(String(base, radix: 16)) EP=\(MemoryLayout<EP>.size) Seg=\(MemoryLayout<Seg>.size) EPopt=\(MemoryLayout<EP?>.size)")

    // 模型拷贝、插件稿后台扫描都放到后台线程，避免阻塞启动
    DispatchQueue.global(qos: .userInitiated).async {
        ensureModelFiles()
    }
    PluginBridge.start()
    ProPatcher.start(base)
}
