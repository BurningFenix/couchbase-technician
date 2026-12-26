import Foundation

/// On-device text embeddings via Qwen3-Embedding-0.6B running on Core AI.
/// The model is ~1.2 GB and loads once; always use the shared instance.
actor EmbeddingService {
    static let shared = EmbeddingService()

    /// Bump when the embedding model changes: stored chunk vectors are
    /// only comparable to queries embedded by the same model.
    static let modelVersion = "qwen3-embedding-0.6b-f16-s512"

    private var embedder: QwenTextEmbedder?
    private var loadTask: Task<Void, Error>?
    private(set) var dimension: Int = 0
    var isLoaded: Bool { embedder != nil }

    private init() {}

    /// Idempotent: concurrent callers share one load. The actor suspends
    /// while the model loads, so a plain `embedder == nil` check would let a
    /// second caller start a second ~1.2 GB load alongside the first.
    func load() async throws {
        guard embedder == nil else { return }
        if let loadTask { return try await loadTask.value }
        let task = Task { try await self.performLoad() }
        loadTask = task
        defer { loadTask = nil }
        try await task.value
    }

    private func performLoad() async throws {

        guard let modelURL = Self.bundledModelURL() else {
            throw EmbeddingError.modelNotBundled
        }
        guard let tokenizerURL = Bundle.main.url(forResource: "Qwen3Tokenizer", withExtension: nil) else {
            throw EmbeddingError.tokenizerNotBundled
        }

        print("[EmbeddingService] Loading \(modelURL.lastPathComponent)...")
        let start = Date()
        let embedder = try await QwenTextEmbedder(
            modelAt: modelURL,
            tokenizerAt: tokenizerURL,
            // Not the Neural Engine: iOS 27.3.1 can't compile this model for
            // it, and the app then sat on its loading screen for over 15
            // minutes. On an iPhone 17 Pro the GPU takes about a minute the
            // first time, then uses the cached copy.
            computeUnits: .gpu,
            prompts: .qwen3Embedding
        )
        print("[EmbeddingService] Loaded in \(String(format: "%.1f", Date().timeIntervalSince(start)))s, dim=\(embedder.dimension), seqLen=\(embedder.sequenceLength)")
        self.dimension = embedder.dimension
        self.embedder = embedder
    }

    /// Finds the bundled model: the AOT-compiled .aimodelc that Xcode
    /// produces from the .aimodel resource, or the raw .aimodel.
    private static func bundledModelURL() -> URL? {
        let name = "qwen3-embedding-0.6b_float16_s512_static"
        return Bundle.main.url(forResource: name, withExtension: "aimodelc")
            ?? Bundle.main.url(forResource: name, withExtension: "aimodel")
    }

    func embedQuery(_ text: String) async throws -> [Float] {
        guard let embedder else { throw EmbeddingError.modelNotLoaded }
        return try await embedder.embed(query: text)
    }

    func embedDocument(_ text: String) async throws -> [Float] {
        guard let embedder else { throw EmbeddingError.modelNotLoaded }
        return try await embedder.embed(document: text)
    }

    enum EmbeddingError: LocalizedError {
        case modelNotBundled
        case tokenizerNotBundled
        case modelNotLoaded

        var errorDescription: String? {
            switch self {
            case .modelNotBundled:
                "Qwen3 embedding model not found in the app bundle."
            case .tokenizerNotBundled:
                "Qwen3 tokenizer folder not found in the app bundle."
            case .modelNotLoaded:
                "Embedding model is not loaded. Call load() first."
            }
        }
    }
}
