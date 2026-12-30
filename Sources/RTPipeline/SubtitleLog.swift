import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

/// 运行期的字幕流水:实时追加写入一个本地 txt。
///
/// **为什么不写进 App 包内**:装到 /Applications 之后 bundle 是只读的,
/// 而且写入会破坏 codesign 的密封 —— ad-hoc 签名同样会失效,
/// 结果是下次启动可能被系统拒绝或签名校验失败。所以落点选在
/// `~/Library/Application Support/RealtimeCap/subtitle-history.txt`,
/// 语义与会话一致:运行期可读、正常退出即删、下次启动先清(异常退出的兜底)。
///
/// 内存里只留最近若干条给界面显示(主模型 `maxCuesInMemory`),
/// 全量流水走这里。写盘放在串行队列,不占主线程。
///
/// 2026-12-27(P0 落盘历史一致):每条流水有一个**行号**(`append` 的返回值,从 0 开始,会话内不变)。
/// 以前回填/补翻只改内存 `cues` 和屏幕,磁盘那行永远停在「原文当译文」——
/// 现在 主模型的 `Cue` 记住自己的行号,改译文时同步调 `updateTarget(row:target:)`;
/// 碎句被改写合并时用 `replaceRow(row:source:target:)` 整行替换。行号不变、顺序不乱。
public final class SubtitleLog {

    /// 隔离验收可用 `RTCAP_HISTORY_PATH` 指向临时文件；生产未设置时路径与旧版一致。
    public static let shared: SubtitleLog = {
        if let p = ProcessInfo.processInfo.environment["RTCAP_HISTORY_PATH"], !p.isEmpty {
            return SubtitleLog(url: URL(fileURLWithPath: p))
        }
        return SubtitleLog()
    }()

    /// 流水的一行（验收页「历史与落盘」逐行比对用）。
    public struct Row: Equatable {
        public let stamp: String
        public let source: String
        public let target: String
        /// 分开识别模式下来源标签（电脑/现场）；合并/单源为 nil，落盘格式与老版本逐字一致。
        public let origin: CaptureSourceTag?
        /// C：历史标记 id（进历史必非 nil；旧行/旧调用兼容为 nil）
        public let markID: Int64?

        public init(stamp: String, source: String, target: String, origin: CaptureSourceTag? = nil,
                    markID: Int64? = nil) {
            self.stamp = stamp; self.source = source; self.target = target; self.origin = origin
            self.markID = markID
        }
    }

    /// 会议模式镜像钩子（由 SessionController 接到当前 MeetingRecordWriter；nil 时不写）。
    public var onAppend: ((Int, Date, String, String, CaptureSourceTag?, Int64?) -> Void)?
    public var onUpdateTarget: ((Int, String) -> Void)?
    public var onReplaceRow: ((Int, String, String) -> Void)?

    /// 会话文件路径
    public let url: URL

    private let queue = DispatchQueue(label: "com.realtimecap.subtitle-log")
    private var handle: FileHandle?
    /// 会话内全部流水（与磁盘内容一一对应；回填时按行号改这一份再整体重写文件）
    private var rows: [Row] = []
    private let formatter: DateFormatter
    /// 行号分配：`append` 是同步返回行号的，所以行号计数器单独加锁（文件写入仍在串行队列上）。
    private let indexLock = NSLock()
    private var nextRow = 0

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        url = base.appendingPathComponent("RealtimeCap", isDirectory: true)
                  .appendingPathComponent("subtitle-history.txt")
        formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
    }

    /// 单测用：独立临时文件实例（不碰用户真实流水）。
    public static func testing(url: URL) -> SubtitleLog {
        let log = SubtitleLog(url: url)
        return log
    }

    private init(url: URL) {
        self.url = url
        formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
    }

    /// 开始一次会话。
    ///
    /// **先删后建**:上一次如果是崩溃/强杀退出,`endSession` 没跑到,文件会残留;
    /// 这里无条件删掉,就是"异常退出下次启动清空"的兜底。
    public func beginSession() {
        indexLock.lock(); nextRow = 0; indexLock.unlock()
        queue.sync {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                    withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
            try? fm.removeItem(at: url)
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            handle = try? FileHandle(forWritingTo: url)
            rows = []
        }
    }

    /// 追加一条。时间戳 + 原文 + 译文,制表符分隔,便于事后用脚本核对。
    /// 返回这一条的行号(会话内从 0 起,后续 `updateTarget(row:target:)` / `replaceRow` 用它定位)。
    @discardableResult
    public func append(source: String, target: String, origin: CaptureSourceTag? = nil,
                       markID: Int64? = nil) -> Int {
        indexLock.lock()
        let row = nextRow
        nextRow += 1
        indexLock.unlock()
        queue.async { [weak self] in
            guard let self, let handle = self.handle else { return }
            // DateFormatter is mutable and not thread-safe. Use it on the same
            // serial queue that owns the file handle.
            let stamp = self.formatter.string(from: Date())
            let line = Row(stamp: stamp, source: source, target: target, origin: origin, markID: markID)
            // 行号是同步分配的、串行队列按序消费 —— 不齐时按行号补齐（正常不会发生）。
            while self.rows.count < row { self.rows.append(Row(stamp: "", source: "", target: "")) }
            if self.rows.count == row { self.rows.append(line) } else { self.rows[row] = line }
            let text = Self.lineText(line)
            guard let data = text.data(using: .utf8) else { return }
            handle.write(data)
        }
        onAppend?(row, Date(), source, target, origin, markID)
        return row
    }

    /// 按行号回填/替换译文（补翻、迟到译文、重复定稿拿到更完整译文时用）。
    /// 行号越界或内容没变时静默跳过。
    public func updateTarget(row: Int, target: String) {
        onUpdateTarget?(row, target)
        queue.async { [weak self] in
            guard let self, self.rows.indices.contains(row) else { return }
            guard self.rows[row].target != target else { return }
            let old = self.rows[row]
            // C：回填/替换译文保留原历史标记 id
            self.rows[row] = Row(stamp: old.stamp, source: old.source, target: target, origin: old.origin, markID: old.markID)
            self.rewriteOnQueue()
        }
    }

    /// 草稿历史行升终稿时补写历史标记 id（行号/原文/译文/来源不变，仅追加 #mark=）。
    public func setMarkID(row: Int, markID: Int64) {
        queue.async { [weak self] in
            guard let self, self.rows.indices.contains(row) else { return }
            let old = self.rows[row]
            guard old.markID != markID else { return }
            self.rows[row] = Row(stamp: old.stamp, source: old.source, target: old.target,
                                 origin: old.origin, markID: markID)
            self.rewriteOnQueue()
        }
    }

    /// 整行替换：碎句被改写合并（「Welcome.」→「Welcome to today's technology news.」）时，
    /// 把上一行换成完整句的原文和译文，不新开一行。
    public func replaceRow(row: Int, source: String, target: String) {
        onReplaceRow?(row, source, target)
        queue.async { [weak self] in
            guard let self, self.rows.indices.contains(row) else { return }
            let old = self.rows[row]
            guard old.source != source || old.target != target else { return }
            self.rows[row] = Row(stamp: old.stamp, source: source, target: target, origin: old.origin, markID: old.markID)
            self.rewriteOnQueue()
        }
    }

    /// 把内存里的流水整体重写回文件（回填/替换后调用；会话流水最多几百行，开销可忽略）。
    private func rewriteOnQueue() {
        guard let handle else { return }
        let text = rows.map { Self.lineText($0) }.joined()
        guard let data = text.data(using: .utf8) else { return }
        do {
            try handle.truncate(atOffset: 0)
            try handle.seek(toOffset: 0)
            handle.write(data)
        } catch {
            Log.write("subtitlelog: 重写流水失败 \(error)")
        }
    }

    private static func lineText(_ row: Row) -> String {
        let markSuffix = row.markID.map { "\t#mark=\($0)" } ?? ""
        if let origin = row.origin {
            return "[\(origin.displayName)]\t\(row.stamp)\t\(row.source)\t\(row.target)\(markSuffix)\n"
        }
        return "\(row.stamp)\t\(row.source)\t\(row.target)\(markSuffix)\n"
    }

    /// 兼容旧行（无 #mark 字段）：解析一行得到 Row（验收/恢复历史用）。
    public static func parseLine(_ raw: String) -> Row? {
        let line = raw.trimmingCharacters(in: .newlines)
        guard !line.isEmpty else { return nil }
        var fields = line.components(separatedBy: "\t")
        var origin: CaptureSourceTag? = nil
        if let first = fields.first, first.hasPrefix("["), first.hasSuffix("]") {
            let name = String(first.dropFirst().dropLast())
            origin = CaptureSourceTag.allCases.first(where: { $0.displayName == name })
            fields.removeFirst()
        }
        guard fields.count >= 3 else { return nil }
        var markID: Int64? = nil
        if let last = fields.last, last.hasPrefix("#mark=") {
            markID = Int64(last.dropFirst("#mark=".count))
            fields.removeLast()
        }
        guard fields.count >= 3 else { return nil }
        let stamp = fields.removeFirst()
        let source = fields.removeFirst()
        let target = fields.joined(separator: "\t")
        return Row(stamp: stamp, source: source, target: target, origin: origin, markID: markID)
    }

    /// 正常退出:关句柄,并删掉文件(记录不保留)。
    public func endSession() {
        Log.write("subtitlelog: endSession 删除会话流水")
        queue.sync {
            try? handle?.close()
            handle = nil
            try? FileManager.default.removeItem(at: url)
            rows = []
        }
        indexLock.lock(); nextRow = 0; indexLock.unlock()
    }

    /// 当前已写入的行数(验收用)。
    public var lineCount: Int {
        queue.sync { rows.count }
    }

    /// 磁盘上文件的实际行数。读文件而不是内部计数 —— 验收要的是落地证据。
    public func lineCountOnDisk() -> Int {
        queue.sync {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
            return text.split(separator: "\n", omittingEmptySubsequences: true).count
        }
    }

    /// 当前流水的快照（顺序 = 落盘顺序）。验收页「历史与落盘」用它逐行核对内存 cues。
    public func snapshot() -> [Row] {
        queue.sync { rows }
    }
}