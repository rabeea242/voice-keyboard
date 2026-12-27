import Foundation

/// On-device LLM for Ai Enhance. Two Qwen2.5-Instruct Q4_K_M options:
/// Fast 1.5B (~1.0 GB, default — Rabee: 3B took ~20s, target 1-2s) and
/// Smart 3B (~2.1 GB, best restructuring). Downloaded once into
/// Documents, then fully offline; text never leaves the device.
final class EnhanceModelManager: NSObject, ObservableObject {
    static let shared = EnhanceModelManager()

    @Published var progress: Double = 0
    @Published var isDownloading = false
    @Published var isDownloaded = false       // selected model present
    @Published var fastDownloaded = false
    @Published var smartDownloaded = false
    @Published var errorMessage: String?
    /// "fast" (1.5B) or "smart" (3B); fast is the default for speed.
    @Published var selected: String =
        UserDefaults.standard.string(forKey: "vk.enhanceModel") ?? "fast" {
        didSet { UserDefaults.standard.set(selected, forKey: "vk.enhanceModel"); refresh() }
    }

    private var task: URLSessionDownloadTask?
    private lazy var session: URLSession = {
        URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    }()

    private var docs: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    var fastURL: URL { docs.appendingPathComponent("qwen2.5-1.5b-instruct-q4_k_m.gguf") }
    var smartURL: URL { docs.appendingPathComponent("qwen2.5-3b-instruct-q4_k_m.gguf") }
    /// Model Enhance actually runs: selected if present, else whichever
    /// is downloaded (fast preferred), else the selected path.
    var modelURL: URL {
        if selected == "smart", Self.isValidModel(at: smartURL, minBytes: 1_500_000_000) { return smartURL }
        if Self.isValidModel(at: fastURL, minBytes: 700_000_000) { return fastURL }
        if Self.isValidModel(at: smartURL, minBytes: 1_500_000_000) { return smartURL }
        return selected == "smart" ? smartURL : fastURL
    }
    var hasAnyModel: Bool { fastDownloaded || smartDownloaded }
    private var remoteURL: URL {
        URL(string: selected == "smart"
            ? "https://huggingface.co/Qwen/Qwen2.5-3B-Instruct-GGUF/resolve/main/qwen2.5-3b-instruct-q4_k_m.gguf"
            : "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/main/qwen2.5-1.5b-instruct-q4_k_m.gguf")!
    }
    private var downloadTarget: URL { selected == "smart" ? smartURL : fastURL }
    private var downloadMinBytes: Int64 { selected == "smart" ? 1_500_000_000 : 700_000_000 }

    override init() {
        super.init()
        // Lazy: no filesystem/model work at init or launch. Call
        // refresh() from the UI after it appears.
    }

    func refresh() {
        fastDownloaded = Self.isValidModel(at: fastURL, minBytes: 700_000_000)
        smartDownloaded = Self.isValidModel(at: smartURL, minBytes: 1_500_000_000)
        isDownloaded = selected == "smart" ? smartDownloaded : fastDownloaded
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
        try? FileManager.default.removeItem(at: downloadTarget)
        refresh()
        progress = 0
    }

    /// A truncated download must never be treated as a usable model.
    static func isValidModel(at url: URL, minBytes: Int64 = 700_000_000) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber
        return (size?.int64Value ?? 0) > minBytes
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
            if FileManager.default.fileExists(atPath: downloadTarget.path) {
                try FileManager.default.removeItem(at: downloadTarget)
            }
            try FileManager.default.moveItem(at: location, to: downloadTarget)
            guard Self.isValidModel(at: downloadTarget, minBytes: downloadMinBytes) else {
                try? FileManager.default.removeItem(at: downloadTarget)
                errorMessage = "Download was incomplete — please download again."
                isDownloading = false
                return
            }
            refresh()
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
