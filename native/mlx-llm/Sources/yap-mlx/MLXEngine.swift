import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import YapMLXCore

/// `ChatEngine` backed by mlx-swift-lm. Loads lazily, runs one generation at a time, and can drop
/// the model to hand unified memory back to macOS.
actor MLXEngine: ChatEngine {
    nonisolated let modelID: String
    private let cacheDir: URL
    private var container: ModelContainer?
    private var loading: Task<ModelContainer, Error>?
    private let gpu = AsyncSemaphore(permits: 1)

    init(modelID: String, cacheDir: URL) {
        self.modelID = modelID
        self.cacheDir = cacheDir
        // Keep MLX's buffer cache modest: Yap's prompts are short and memory goes back between calls.
        Memory.cacheLimit = 256 * 1024 * 1024
    }

    func isLoaded() -> Bool { container != nil }

    func load() async throws {
        _ = try await loadedContainer()
    }

    private func loadedContainer() async throws -> ModelContainer {
        if let container { return container }
        if let loading { return try await loading.value }
        let modelID = modelID
        let downloader = HubDownloader(cacheDir: cacheDir)
        let task = Task<ModelContainer, Error> {
            let started = Date()
            let configuration = LLMModelFactory.shared.configuration(id: modelID)
            let container = try await LLMModelFactory.shared.loadContainer(
                from: downloader, using: TransformersTokenizerLoader(), configuration: configuration)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            FileHandle.standardError.write(Data("yap-mlx: loaded \(modelID) in \(ms) ms\n".utf8))
            return container
        }
        loading = task
        do {
            let loaded = try await task.value
            container = loaded
            loading = nil
            return loaded
        } catch {
            loading = nil
            throw error
        }
    }

    func unload() async {
        loading?.cancel()
        loading = nil
        // Wait for any running generation so its arrays are not freed underneath it.
        await gpu.wait()
        container = nil
        Memory.clearCache()
        await gpu.signal()
    }

    func generate(_ request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        let container = try await loadedContainer()
        await gpu.wait()
        let gpu = self.gpu
        let input: LMInput
        let stream: AsyncStream<Generation>
        do {
            let messages: [[String: any Sendable]] = request.messages.map { ["role": $0.role, "content": $0.content] }
            var extra: [String: any Sendable] = [:]
            if let thinking = request.enableThinking { extra["enable_thinking"] = thinking }
            let additional: [String: any Sendable]? = extra.isEmpty ? nil : extra
            let prefill = request.assistantPrefill
            let tokens: [Int] = try await container.perform { (context: ModelContext) in
                var tokens: [Int]
                do {
                    tokens = try context.tokenizer.applyChatTemplate(
                        messages: messages, tools: nil, additionalContext: additional)
                } catch MLXLMCommon.TokenizerError.missingChatTemplate {
                    let text = messages.compactMap { $0["content"] as? String }.joined(separator: "\n\n")
                    tokens = context.tokenizer.encode(text: text, addSpecialTokens: true)
                }
                if let prefill {
                    tokens += context.tokenizer.encode(text: prefill, addSpecialTokens: false)
                }
                return tokens
            }
            input = LMInput(tokens: MLXArray(tokens))
            let parameters = GenerateParameters(
                maxTokens: request.maxTokens,
                temperature: Float(request.temperature),
                topP: Float(request.topP))
            stream = try await container.generate(input: input, parameters: parameters)
        } catch {
            await gpu.signal()
            throw error
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                var filter = ThinkFilter()
                for await event in stream {
                    if Task.isCancelled { break }
                    if case .chunk(let text) = event {
                        let visible = filter.feed(text)
                        if !visible.isEmpty { continuation.yield(visible) }
                    }
                }
                let tail = filter.finish()
                if !tail.isEmpty, !Task.isCancelled { continuation.yield(tail) }
                await gpu.signal()
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
