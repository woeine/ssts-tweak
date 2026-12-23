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
// ！！！字段类型是 Int（Int64）：宿主 TranscriptSegment 的 id/startMs/endMs 在
// Swift 元数据里是 `Si`（Swift.Int），struct 布局 8+8+8+16 = 40 字节。
public struct Seg {
    public var id: Int
    public var startMs: Int
    public var endMs: Int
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

@_silgen_name("ssts61_main_slide")
func cMainSlide() -> UInt64

@_silgen_name("ssts61_get_keypath")
func cGetKeypath(_ stub: UnsafeMutableRawPointer, _ pattern: UnsafeRawPointer) -> UnsafeMutableRawPointer?

@_silgen_name("ssts61_model_hook_addr")
func cModelHookAddr() -> UnsafeMutableRawPointer

@_silgen_name("ssts61_set_model_orig")
func cSetModelOrig(_ p: UnsafeMutableRawPointer)

@_silgen_name("ssts61_call_get")
func cCallGet(_ fn: UnsafeRawPointer, _ selfObj: UInt64, _ kp1: UInt64, _ kp2: UInt64, _ out: UnsafeMutableRawPointer)

@_silgen_name("ssts61_call_set")
func cCallSet(_ fn: UnsafeRawPointer, _ val: UnsafeRawPointer, _ selfObj: UInt64, _ kp1: UInt64, _ kp2: UInt64)

@_silgen_name("ssts61_release")
func cRelease(_ stub: UnsafeRawPointer, _ obj: UnsafeRawPointer)

@_silgen_name("ssts61_retain")
func cRetain(_ stub: UnsafeRawPointer, _ obj: UnsafeRawPointer)

// ---- 常量（主二进制未滑动时的静态 VA）----------------------------------------
// 注：cMainSlide() 返回 slide = _dyld_get_image_header(0) - 0x100000000，
//     运行时地址 = 静态 VA + slide，故下面一律直接 base + VA。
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
    return cMainSlide()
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
        // 3) script_current.json：只在 cid 命中本集 token 时采用。
        //    绝不能用「刚写入(mtime 新鲜)」兜底：番茄播完切到云听等无稿源时，
        //    script_current.json 仍是上一集番茄的且 mtime 很新，会造成串稿。
        let currents = docs.filter({ last($0.path) == "script_current.json" && !$0.lines.isEmpty })
        if let cur = currents.max(by: { $0.mtime < $1.mtime }) {
            let cidOk = !cur.cid.isEmpty && tokens.contains(cur.cid)
            if cidOk {
                if let ep = build(cur, sourceId: sourceId, bookUrl: bookUrl, episodeUrl: episodeUrl) {
                    log("plugin hit by script_current cid=\(cur.cid) lines=\(cur.lines.count)")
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
            let st64 = Int(max(0, min(st, 2_000_000_000)))
            let en64 = Int(max(0, min(en, 2_000_000_000)))
            segs.append(Seg(id: i, startMs: st64, endMs: en64, text: d.lines[i].x))
        }
        return EP(sourceId: sourceId,
                  bookUrl: bookUrl,
                  bookTitle: nil,
                  episodeUrl: episodeUrl,
                  episodeTitle: epName,
                  locale: "zh-CN",
                  engine: "plugin",
                  createdAt: d.mtime - 978_307_200.0,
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
    let orig = origCallWithSelf(a, b, c, selfVal)
    // 旧版本脚本兜底（fresh≤180s）可能把上一集番茄稿以本集 URL 写进宿主缓存；
    // 这种缓存 engine=="plugin" 而当前 PluginBridge 未命中，直接当未命中处理，让宿主重新识别。
    if let o = orig, o.engine == "plugin" {
        log("drop stale plugin cache engine=plugin")
        return nil
    }
    return orig
}

// ---- Pro 解锁（运行时改写 @Published 存储） ---------------------------------
// Pro 解锁：不直接改 @Published 包装器内存，而是通过宿主自己的 KeyPath 调用 Combine
// Published 的静态下标 getter/setter（_enclosingInstance:wrapped:storage:）。
// 关键细节（都是踩过的坑）：
//  1) getter 返回 24 字节（Published<Bool>.Storage），经 x8 间接缓冲写回 -> 缓冲给 32 字节；
//  2) 调用点对 enclosingInstance 是 +1 所有权：getter 借用（不 retain），setter 前必须
//     swift_retain(self)（否则对象被多释放一次悬垂，SwiftUI/下次读取时 swift_unknownObjectRetain 崩）；
//  3) KeyPath 每次 swift_getKeyPath 新建：getter 用后 swift_release；setter 消费（不 release）；
//  4) 全部在主线程串行执行：后台线程并发读 Published 会与宿主 UI 状态机竞争崩溃；
//  5) ssts61_call_get/set 是 naked 函数，blr 前必须保存 x30（否则 ret 自旋烧 CPU）。
private final class ProBridge {
    private static var base: UInt64 = 0
    private static var ready = false
    private static var stubGetKeyPath: UInt64 = 0
    private static var fnGet: UInt64 = 0
    private static var fnSet: UInt64 = 0
    private static var stubRelease: UInt64 = 0
    private static var stubRetain: UInt64 = 0
    private static var lastLogged = -2
    private static var objLogged: UInt64 = 0
    private static var ticks = 0
    private static var attempts = 0

    private static func hex(_ v: UInt64) -> String { String(v, radix: 16) }

    static func start(_ mainBase: UInt64) {
        base = mainBase
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { setup() }
    }

    // 每次新建 KeyPath（getter 借引用；setter 消费）
    private static func makeKps() -> (UInt64, UInt64)? {
        let stub = UnsafeMutableRawPointer(bitPattern: UInt(stubGetKeyPath))!
        guard let p1 = cGetKeypath(stub, UnsafeRawPointer(bitPattern: UInt(base + 0x101_b6e668))!),
              let p2 = cGetKeypath(stub, UnsafeRawPointer(bitPattern: UInt(base + 0x101_b6e690))!) else {
            return nil
        }
        return (UInt64(UInt(bitPattern: p1)), UInt64(UInt(bitPattern: p2)))
    }

    private static func setup() {
        stubGetKeyPath = base + 0x101_b5f264
        fnGet = base + 0x101_b5aa64
        fnSet = base + 0x101_b5aa70
        stubRelease = base + 0x101_b5f378
        stubRetain = base + 0x101_b5f390
        log("pro setup begin stub=\(hex(stubGetKeyPath)) pat=\(hex(base + 0x101_b6e668))/\(hex(base + 0x101_b6e690)) get=\(hex(fnGet)) set=\(hex(fnSet))")
        guard let (k1, k2) = makeKps() else {
            log("pro keypath create failed")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { setup() }
            return
        }
        log("pro keypath ok wrapped=\(hex(k1)) storage=\(hex(k2))")
        releaseKps(k1, k2)
        ready = true
        tick()
    }

    private static func releaseKps(_ k1: UInt64, _ k2: UInt64) {
        let rel = UnsafeRawPointer(bitPattern: UInt(stubRelease))!
        if let p = UnsafeMutableRawPointer(bitPattern: UInt(k1)) { cRelease(rel, UnsafeRawPointer(p)) }
        if let p = UnsafeMutableRawPointer(bitPattern: UInt(k2)) { cRelease(rel, UnsafeRawPointer(p)) }
    }

    private static func readIsPro(_ obj: UInt64) -> Int {
        guard let (k1, k2) = makeKps() else { return 0 }
        var buf = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        withUnsafeMutablePointer(to: &buf) { p in
            cCallGet(UnsafeRawPointer(bitPattern: UInt(fnGet))!, obj, k1, k2,
                     UnsafeMutableRawPointer(p))
        }
        releaseKps(k1, k2)
        return Int(buf.0 & 0xff)
    }

    private static func writeIsPro(_ obj: UInt64, _ value: UInt8) -> Int {
        guard let (k1, k2) = makeKps() else { return 0 }
        // 宿主编译器在 setter 前会 swift_retain(self)（enclosingInstance 为 +1 所有权）
        let rn = UnsafeRawPointer(bitPattern: UInt(stubRetain))!
        if let op = UnsafeMutableRawPointer(bitPattern: UInt(obj)) { cRetain(rn, UnsafeRawPointer(op)) }
        var v = value
        withUnsafePointer(to: &v) { p in
            cCallSet(UnsafeRawPointer(bitPattern: UInt(fnSet))!, UnsafeRawPointer(p),
                     obj, k1, k2)
        }
        return readIsPro(obj)
    }

    private static func tick() {
        guard ready else { return }
        ticks += 1
        let obj = readU64(base + kProSharedGlobal)
        if obj != objLogged {
            objLogged = obj
            log("pro tick #\(ticks) obj=\(hex(obj))")
        }
        guard obj >= 0x1_0000_0000, (obj & 7) == 0 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { tick() }
            return
        }
        let before = readIsPro(obj)
        if before == 1 {
            if lastLogged != 1 {
                lastLogged = 1
                log("pro isPro=1 (unlocked) obj=\(hex(obj))")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { tick() }
            return
        }
        let after = writeIsPro(obj, 1)
        attempts += 1
        if after != lastLogged || attempts <= 5 {
            lastLogged = after
            log("pro set isPro \(before)->\(after) try=\(attempts) obj=\(hex(obj))")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (after == 1 ? 5.0 : 1.5)) { tick() }
    }
}

// ---- 诊断：SenseVoiceRunner init 入参日志 ------------------------------------
// 宿主 0x1000efcc8 = runner 初始化（参数为若干 Swift String：模型路径/tokens 路径等）。
// boot 时把该函数入口改跳到这里，记录实际传入的路径与文件是否存在。
private func decodeSwiftStr(_ a: UInt64, _ b: UInt64) -> String? {
    func large(_ flags: UInt64, _ obj: UInt64) -> String? {
        let hi = UInt8((flags >> 56) & 0xff)
        if hi != 0xD && hi != 0xC && hi != 0xF && hi != 0xE { return nil }
        let cnt = Int(flags & 0xffff_ffff)
        if cnt <= 0 || cnt > 8192 { return nil }
        var p = obj & 0x7fff_ffff_ffff_ffff
        if p < 0x1_0000_0000 { return nil }
        p += 0x20
        guard let base = UnsafeRawPointer(bitPattern: UInt(p)) else { return nil }
        let buf = UnsafeRawBufferPointer(start: base, count: cnt)
        return String(bytes: buf, encoding: .utf8)
    }
    func small(_ chars: UInt64, _ flags: UInt64) -> String? {
        let fb = UInt8((flags >> 56) & 0xff)
        if (fb & 0xf0) != 0xe0 { return nil }
        let cnt = Int(fb & 0x0f)
        if cnt <= 0 { return nil }
        var bytes: [UInt8] = []
        var c = chars
        for _ in 0..<min(cnt, 8) { bytes.append(UInt8(c & 0xff)); c >>= 8 }
        if cnt > 8 {
            var f = flags
            for _ in 8..<cnt { bytes.append(UInt8(f & 0xff)); f >>= 8 }
        }
        return String(bytes: bytes, encoding: .utf8)
    }
    if let s = large(a, b) { return s }
    if let s = large(b, a) { return s }
    if let s = small(a, b) { return s }
    if let s = small(b, a) { return s }
    return nil
}

@_silgen_name("ssts61_log_model_args")
public func ssts61LogModelArgs(_ regs: UnsafePointer<UInt64>) {
    ModelConfigBridge.applyNow()
    let r = regs
    log("marg raw \(String(r[0], radix:16)) \(String(r[1], radix:16)) \(String(r[2], radix:16)) \(String(r[3], radix:16)) \(String(r[4], radix:16)) \(String(r[5], radix:16)) \(String(r[6], radix:16)) \(String(r[7], radix:16))")
    let fm = FileManager.default
    var i = 0
    while i + 1 < 8 {
        if let str = decodeSwiftStr(r[i], r[i + 1]) {
            var extra = ""
            if str.hasPrefix("/") {
                if let attrs = try? fm.attributesOfItem(atPath: str) {
                    let sz = (attrs[.size] as? NSNumber)?.int64Value ?? -1
                    extra = " exists size=\(sz)"
                } else {
                    extra = " MISSING"
                }
            }
            log("marg str\(i / 2): [\(str)]\(extra)")
        }
        i += 2
    }
    log("marg tail x6=\(r[6]) x7=\(r[7])")
    // 读取 x20 对象（0x102223610 单例）里 runner 配置字段（偏移变量 0x102176718/0x102176720）
    let base = cMainSlide()
    let obj = readU64(base + 0x1022_23610)
    let offA = readU64(base + 0x1021_76718)
    let offB = readU64(base + 0x1021_76720)
    log("marg obj=\(String(obj, radix: 16)) offA=\(String(offA, radix: 16)) offB=\(String(offB, radix: 16))")
    if obj >= 0x1_0000_0000, (obj & 7) == 0, offB < 0x4000, offA < 0x4000 {
        let pB = obj + offB
        let words = (0..<5).map { readU64(pB + UInt64($0 * 8)) }
        log("marg fB " + words.map { String($0, radix: 16) }.joined(separator: " "))
        if let s0 = decodeSwiftStr(words[0], words[1]) {
            var ex = ""
            if s0.hasPrefix("/") {
                if let a = try? fm.attributesOfItem(atPath: s0) {
                    ex = " exists size=\((a[.size] as? NSNumber)?.int64Value ?? -1)"
                } else { ex = " MISSING" }
            }
            log("marg modelPath: [\(s0)]\(ex)")
        }
        if let s1 = decodeSwiftStr(words[2], words[3]) {
            var ex = ""
            if s1.hasPrefix("/") {
                if let a = try? fm.attributesOfItem(atPath: s1) {
                    ex = " exists size=\((a[.size] as? NSNumber)?.int64Value ?? -1)"
                } else { ex = " MISSING" }
            }
            log("marg tokensPath: [\(s1)]\(ex)")
        }
        log("marg threads?=\(words[4])")
        let pA = obj + offA
        log("marg fA obj=\(String(readU64(pA), radix: 16))")
    }
}

// ---- 模型配置注入：把 runner 需要的 (modelPath, tokensPath, threads) 写进宿主单例 ----
// 宿主只有在 App 内下载模型成功(0x1000def0c 的配置异步函数)时才会填充该字段；
// 我们免下载内置模型时该字段保持默认空串 → SenseVoiceRunner init 收到空 modelPath → 创建
// OfflineRecognizer 失败（0x1000f02fc「识别模型初始化失败，请重新下载」）。
// 字段位置：[0x102223610] 单例 + 偏移变量 [0x102176720]；结构 = (String modelPath,
// String tokensPath, Int threads)。这里直接按 Swift String 布局写入并每 2s 自检维持。
private final class ModelConfigBridge {
    private static var base: UInt64 = 0
    private static var keepM = ""
    private static var keepT = ""

    static func start(_ b: UInt64) {
        base = b
        log("mcfg jit start rev=1")
    }

    private static func raw4(_ p: UInt64) -> String {
        return String(readU64(p), radix: 16) + " " + String(readU64(p + 8), radix: 16) + " " + String(readU64(p + 16), radix: 16) + " " + String(readU64(p + 24), radix: 16) + " " + String(readU64(p + 32), radix: 16)
    }

    // 在宿主读取 cfg 字段前同步调用：用原始 16 字节 copy 写入 (modelPath, tokensPath) + threads=2
    static func applyNow() {
        let obj = readU64(base + 0x1022_23610)
        let offB = readU64(base + 0x1021_76720)
        guard obj >= 0x1_0000_0000, (obj & 7) == 0, offB >= 0x8, offB < 0x4000 else {
            log("mcfg apply bad obj=\(String(obj, radix: 16)) offB=\(String(offB, radix: 16))")
            return
        }
        let dir = NSHomeDirectory() + "/Library/Application Support/ssts/models/sense-voice"
        let mp = dir + "/model.int8.onnx"
        let tp = dir + "/tokens.txt"
        let fm = FileManager.default
        guard fm.fileExists(atPath: mp), fm.fileExists(atPath: tp) else {
            log("mcfg apply files missing")
            return
        }
        let p = obj + offB
        let before = raw4(p)
        keepM = mp
        keepT = tp
        var w0: UInt64 = 0
        var w1: UInt64 = 0
        withUnsafeBytes(of: &keepM) { raw in
            w0 = raw.load(fromByteOffset: 0, as: UInt64.self)
            w1 = raw.load(fromByteOffset: 8, as: UInt64.self)
            UnsafeMutableRawPointer(bitPattern: UInt(p))!.copyMemory(from: raw.baseAddress!, byteCount: 16)
        }
        withUnsafeBytes(of: &keepT) { raw in
            UnsafeMutableRawPointer(bitPattern: UInt(p + 16))!.copyMemory(from: raw.baseAddress!, byteCount: 16)
        }
        // 额外给写入的字符串对象 +1 retain（宿主复位释放字段时不会把存储弄坏）
        let retainStub = base + 0x101_b5f390
        let objWord = (w0 >> 60 == 0) ? w0 : w1
        if objWord >= 0x1_0000_0000, let op = UnsafeMutableRawPointer(bitPattern: UInt(objWord)) {
            cRetain(UnsafeRawPointer(bitPattern: UInt(retainStub))!, UnsafeRawPointer(op))
        }
        if let pi = UnsafeMutablePointer<Int>(bitPattern: UInt(p + 32)) { pi.pointee = 2 }
        log("mcfg apply before=[\(before)] after=[\(raw4(p))] s0=[\(w0) \(w1)]")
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
    log("boot slide=\(String(base, radix: 16)) slot=\(String(base + kSlotVA, radix: 16)) orig=\(String(base + kOrigAfterPrologue, radix: 16))")
    // 让 App 的 __TEXT 里被补丁过的函数入口跳到我们的 hook
    cSetSlot(UnsafeMutableRawPointer(bitPattern: UInt(base + kSlotVA))!, cHookAddr())
    cSetOrig(UnsafeMutableRawPointer(bitPattern: UInt(base + kOrigAfterPrologue))!)
    // 诊断 hook：SenseVoiceRunner init 入口（slot2 @ 0x10326bf08 -> 0x1000efcd4）
    cSetSlot(UnsafeMutableRawPointer(bitPattern: UInt(base + 0x1032_6bf08))!, cModelHookAddr())
    cSetModelOrig(UnsafeMutableRawPointer(bitPattern: UInt(base + 0x1000_efcd4))!)
    log("model hook slot2=\(String(base + 0x1032_6bf08, radix: 16))")
    log("boot base=\(String(base, radix: 16)) EP=\(MemoryLayout<EP>.size) Seg=\(MemoryLayout<Seg>.size) EPopt=\(MemoryLayout<EP?>.size)")

    // 模型拷贝、插件稿后台扫描都放到后台线程，避免阻塞启动
    DispatchQueue.global(qos: .userInitiated).async {
        ensureModelFiles()
    }
    PluginBridge.start()
    ProBridge.start(base)
    ModelConfigBridge.start(base)
}
