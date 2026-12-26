import Foundation

/// Optional on-device LLM for Ai Enhance (Qwen2.5-1.5B-Instruct Q4_K_M
/// GGUF, ~1 GB). Downloaded once on user request into Documents, then
/// fully offline; dictated text never leaves the device. The llama.cpp
/// runtime that runs this file lands in the next build — until then the
/// deterministic Enhance layer does the work and this is preparation
/// only, labelled as such in the UI.
final class EnhanceModelManager: NSObject, ObservableObject {
    static let shared = EnhanceModelManager()

    @Published var progress: Double = 0
    @Published var isDownloading = false
    @Published var isDownloaded = false
    @Published var errorMessage: String?

    private var task: URLSessionDownloadTask?
    private lazy var session: URLSession = {
        URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    }()

    private var modelURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("qwen2.5-1.5b-instruct-q4_k_m.gguf")
    }
    private let remoteURL = URL(string:
        "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/main/qwen2.5-1.5b-instruct-q4_k_m.gguf")!

    override init() {
        super.init()
        isDownloaded = FileManager.default.fileExists(atPath: modelURL.path)
    }

    func download() {
        guard !isDownloading, !isDownloaded else { return }
        errorMessage = nil
        progress = 0
        isDownloading = true
        task = session.downloadTask(with: remoteURL)
        task?.resume()
    }

    func cancel() {
        task?.cancel()
        task = nil
        isDownloading = false
        progress = 0
    }

    func deleteModel() {
        try? FileManager.default.removeItem(at: modelURL)
        isDownloaded = false
        progress = 0
    }
}

extension EnhanceModelManager: URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            if FileManager.default.fileExists(atPath: modelURL.path) {
                try FileManager.default.removeItem(at: modelURL)
            }
            try FileManager.default.moveItem(at: location, to: modelURL)
            isDownloaded = true
            progress = 1
        } catch {
            errorMessage = "ما قدرت احفظ النموذج: \(error.localizedDescription)"
        }
        isDownloading = false
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error = error, (error as NSError).code != NSURLErrorCancelled {
            errorMessage = "فشل التنزيل: \(error.localizedDescription)"
        }
        isDownloading = false
    }
}
