import Foundation
import RTModel

/// 下载器：真实报告进度、支持取消（抛 CancellationError）、失败保留错误给上层重试。
public final class ModelPackDownloader: NSObject, URLSessionDownloadDelegate {
    private var progressHandler: ((Double) -> Void)?
    private var continuation: CheckedContinuation<URL, Error>?
    private var session: URLSession?
    private var destination: URL?
    private var failure: Error?

    public func download(from url: URL, to destination: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if url.isFileURL {
            let src = url
            guard fm.fileExists(atPath: src.path) else {
                throw ModelPackError.io("下载源文件不存在：\(src.path)")
            }
            let size = (try? fm.attributesOfItem(atPath: src.path)[.size] as? NSNumber)?.int64Value ?? 0
            if fm.fileExists(atPath: destination.path) { try? fm.removeItem(at: destination) }
            FileManager.default.createFile(atPath: destination.path, contents: nil)
            let out = try FileHandle(forWritingTo: destination)
            let input = try FileHandle(forReadingFrom: src)
            defer { try? out.close(); try? input.close() }
            var written: Int64 = 0
            while true {
                try Task.checkCancellation()
                let chunk = try input.read(upToCount: 1_048_576) ?? Data()
                if chunk.isEmpty { break }
                try out.write(contentsOf: chunk)
                written += Int64(chunk.count)
                if size > 0 { progress(min(1, Double(written) / Double(size))) }
            }
            progress(1)
            return destination
        }
        self.destination = destination
        self.progressHandler = progress
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60 * 6
        let s = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        session = s
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
                self.continuation = cont
                s.downloadTask(with: url).resume()
            }
        } onCancel: {
            s.invalidateAndCancel()
        }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                           didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                           totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            progressHandler?(min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                           didFinishDownloadingTo location: URL) {
        guard let dest = destination else { return }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
            try fm.moveItem(at: location, to: dest)
        } catch {
            failure = ModelPackError.io("保存下载文件失败：\(error.localizedDescription)")
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { continuation = nil; self.session = nil }
        if let failure {
            continuation?.resume(throwing: failure); return
        }
        if let error {
            continuation?.resume(throwing: error); return
        }
        if let dest = destination {
            progressHandler?(1)
            continuation?.resume(returning: dest)
        } else {
            continuation?.resume(throwing: ModelPackError.io("下载完成但没有输出文件"))
        }
    }
}
