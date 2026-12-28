import Foundation
import RTCore
import RTModel

/// 会议记录：普通文本 UTF-8，一句一行，Tab 分隔，`#` 开头为标记行。
/// 合并/单源：HH:mm:ss.SSS\t原文\t译文；分开识别：HH:mm:ss.SSS\t来源\t原文\t译文。
/// 每次变更整文件重写（会议规模小），改译文时按日志行号原位替换。
public final class MeetingRecordWriter: @unchecked Sendable {

    public struct Entry: Equatable {
        public var marker: String?
        public var stamp: String
        public var origin: String?
        public var source: String
        public var target: String
        public var logRow: Int?
        /// C：历史标记 id（与 Cue 共用同一 mark；旧调用/旧行为 nil）
        public var markID: Int64? = nil
    }

    public let fileURL: URL
    public var separateColumn: Bool
    public var onWriteError: ((String) -> Void)?

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var rowIndex: [Int: Int] = [:]
    private var finished = false

    public init(folderURL: URL, separateColumn: Bool = false) {
        self.fileURL = folderURL.appendingPathComponent("会议记录.txt")
        self.separateColumn = separateColumn
        // B-5：会议目录 0700、记录文件 0600（仅当前用户可读）
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folderURL.path)
        persistLocked()
    }

    public static func timeStamp(_ date: Date, withMillis: Bool) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = withMillis ? "HH:mm:ss.SSS" : "HH:mm:ss"
        return f.string(from: date)
    }

    // MARK: 标记行

    public func marker(_ text: String, at date: Date = Date()) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        entries.append(Entry(marker: "\(Self.timeStamp(date, withMillis: false)) \(text)",
                             stamp: "", origin: nil, source: "", target: "", logRow: nil))
        persistLocked()
        lock.unlock()
    }

    public func markLateMeetingStart(at date: Date = Date()) {
        marker("会议模式在暂停期间打开（此前未录音）", at: date)
    }

    public func markStart(at date: Date = Date(), collection: String, recognition: String, meetingOn: Bool = true) {
        marker("开始｜采集：\(collection)｜识别：\(recognition)｜会议模式：\(meetingOn ? "开" : "关")", at: date)
    }

    public func markPause(at date: Date = Date()) {
        marker("暂停", at: date)
    }

    public func markModify(_ change: String, at date: Date = Date()) {
        marker("修改：\(change)", at: date)
    }

    public func markResume(at date: Date = Date(), collection: String, recognition: String, meetingOn: Bool) {
        marker("继续｜采集：\(collection)｜识别：\(recognition)｜会议模式：\(meetingOn ? "开" : "关")", at: date)
    }

    @discardableResult
    public func markStop(at date: Date = Date(), durationSeconds: Int? = nil) -> Int {
        lock.lock()
        guard !finished else { let c = cueCountLocked; lock.unlock(); return c }
        let count = cueCountLocked
        let dur = durationSeconds ?? 0
        let mins = dur / 60
        let secs = dur % 60
        let text = count == 0 ? "停止｜时长 \(mins) 分 \(secs) 秒｜共 0 句"
                              : "停止｜时长 \(mins) 分 \(secs) 秒｜共 \(count) 句"
        entries.append(Entry(marker: "\(Self.timeStamp(date, withMillis: false)) \(text)",
                             stamp: "", origin: nil, source: "", target: "", logRow: nil))
        finished = true
        persistLocked()
        lock.unlock()
        return count
    }

    // MARK: 字幕行

    public func appendCue(logRow: Int, at date: Date, source: String, target: String, origin: CaptureSourceTag?,
                          markID: Int64? = nil) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        let entry = Entry(marker: nil,
                          stamp: Self.timeStamp(date, withMillis: true),
                          origin: separateColumn ? (origin?.displayName ?? "—") : nil,
                          source: sanitize(source), target: sanitize(target), logRow: logRow,
                          markID: markID)
        let idx = entries.count
        entries.append(entry)
        rowIndex[logRow] = idx
        persistLocked()
        lock.unlock()
    }

    @discardableResult
    public func updateTarget(logRow: Int, target: String) -> Bool {
        lock.lock()
        guard let idx = rowIndex[logRow], idx < entries.count, entries[idx].marker == nil else {
            lock.unlock(); return false
        }
        entries[idx].target = sanitize(target)
        persistLocked()
        lock.unlock()
        return true
    }

    @discardableResult
    public func replaceRow(logRow: Int, source: String? = nil, target: String? = nil) -> Bool {
        lock.lock()
        guard let idx = rowIndex[logRow], idx < entries.count, entries[idx].marker == nil else {
            lock.unlock(); return false
        }
        if let source { entries[idx].source = sanitize(source) }
        if let target { entries[idx].target = sanitize(target) }
        persistLocked()
        lock.unlock()
        return true
    }

    public var cueCount: Int {
        lock.lock(); defer { lock.unlock() }
        return cueCountLocked
    }

    private var cueCountLocked: Int {
        entries.reduce(0) { $0 + (($1.marker == nil && $1.logRow != nil) ? 1 : 0) }
    }

    public func textSnapshot() -> String {
        lock.lock(); defer { lock.unlock() }
        return renderLocked()
    }

    public func entriesSnapshot() -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }

    public var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }

    private func sanitize(_ s: String) -> String {
        s.replacingOccurrences(of: "\t", with: " ")
         .replacingOccurrences(of: "\r", with: " ")
         .replacingOccurrences(of: "\n", with: " ")
    }

    private func renderLocked() -> String {
        var lines: [String] = []
        lines.reserveCapacity(entries.count)
        for e in entries {
            if let m = e.marker {
                lines.append("# \(m)")
            } else {
                // C：会议记录行尾增加「历史标记」列（与 Cue 共用同一 mark，验收页逐行可见）；旧行无标记保持老格式
                let mark = e.markID.map { "\t#mark=\($0)" } ?? ""
                if let origin = e.origin {
                    lines.append("\(e.stamp)\t\(origin)\t\(e.source)\t\(e.target)\(mark)")
                } else {
                    lines.append("\(e.stamp)\t\(e.source)\t\(e.target)\(mark)")
                }
            }
        }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    private func persistLocked() {
        let text = renderLocked()
        do {
            try text.write(to: fileURL, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            Log.write("meeting: 会议记录写入失败 \(error)")
            onWriteError?("会议记录写入失败：\(error.localizedDescription)")
        }
    }
}