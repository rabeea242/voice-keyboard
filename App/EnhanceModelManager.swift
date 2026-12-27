import Foundation

/// On-device LLM for Ai Enhance (Qwen2.5-3B-Instruct Q4_K_M GGUF,
/// ~2.1 GB — balances Arabic quality, speed and memory on iPhone 16
/// Pro Max). Downloaded once on user request into Documents, then fully
/// offline; dictated text never leaves the device. Runs via the
/// llama.cpp runtime in LlamaBridge.cpp / LLMEnhancer.swift.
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

    var modelURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("qwen2.5-3b-instruct-q4_k_m.gguf")
    }
    private let remoteURL = URL(string:
        "https://huggingface.co/Qwen/Qwen2.5-3B-Instruct-GGUF/resolve/main/qwen2.5-3b-instruct-q4_k_m.gguf")!

    override init() {
        super.init()
        // Lazy: no filesystem/model work at init or launch. Call
        // refresh() from the UI after it appears.
    }

    func refresh() {
        isDownloaded = Self.isValidModel(at: modelURL)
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
        hams_llama_unload()
        try? FileManager.default.removeItem(at: modelURL)
        isDownloaded = false
        progress = 0
    }

    /// A truncated download must never be treated as a usable model.
    static func isValidModel(at url: URL) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber
        return (size?.int64Value ?? 0) > 1_500_000_000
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
            guard Self.isValidModel(at: modelURL) else {
                try? FileManager.default.removeItem(at: modelURL)
                errorMessage = "Download was incomplete — please download again."
                isDownloading = false
                return
            }
            isDownloaded = true
            progress = 1
        } catch {
            errorMessage = "Download failed — check your connection and try again."
        }
        isDownloading = false
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error = error, (error as NSError).code != NSURLErrorCancelled {
            errorMessage = "Download failed — check your connection and try again."
        }
        isDownloading = false
    }
}
