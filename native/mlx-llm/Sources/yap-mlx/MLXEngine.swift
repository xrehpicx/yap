import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import YapMLXCore

/// `ChatEngine` backed by mlx-swift-lm with:
/// - Persistent LRU KV/SSM prefix cache across requests (works for both attention and Mamba/hybrid models).
/// - Template static-prefix token caching (skips redundant Jinja rendering on repeated few-shot headers).
/// - Exact greedy prompt-lookup speculative decoding (4x-10x fewer forward passes for dictation cleanup,
///   mathematically identical greedy output).
/// - Priority, group-superseding GPU scheduling with cooperative cancellation between forward passes.
actor MLXEngine: ChatEngine {
    nonisolated let modelID: String
    private let cacheDir: URL
    private var container: ModelContainer?
    private var loading: Task<ModelContainer, Error>?
    private var trimTask: Task<Void, Never>?
    private let scheduler = GPUScheduler()
    private let cacheState = PrefixCacheState()

    /// Whether this model is a Mixture-of-Experts architecture where large verify batches activate
    /// many more experts per layer than dense models.
    private nonisolated let isMoE: Bool

    init(modelID: String, cacheDir: URL) {
        self.modelID = modelID
        self.cacheDir = cacheDir
        let lower = modelID.lowercased()
        self.isMoE = lower.contains("moe") || lower.contains("a1b")
        // Cap MLX's reusable Metal buffer pool to avoid pinning 500–1000 MB of temporary
        // activation/logit buffers between dictations while still avoiding allocator thrash.
        let memGB = ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)
        Memory.cacheLimit = memGB >= 24
            ? 512 * 1024 * 1024
            : (memGB >= 16 ? 384 * 1024 * 1024 : 192 * 1024 * 1024)
    }

    private func cancelIdleTrim() {
        trimTask?.cancel()
        trimTask = nil
    }

    /// Releases unreferenced Metal allocator buffers after a short quiet period without evicting
    /// model weights or warm KV prefixes. Acquires the GPU scheduler so it never races a forward pass.
    private func scheduleIdleTrim(delaySeconds: UInt64 = 15) {
        trimTask?.cancel()
        trimTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.trimMetalCacheNow()
        }
    }

    private func trimMetalCacheNow() async {
        guard container != nil else { return }
        if let lease = try? await scheduler.acquire(priority: .speculative) {
            if !lease.cancelFlag.isCancelled, container != nil {
                Memory.clearCache()
            }
            await scheduler.release(lease)
        }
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
        cancelIdleTrim()
        loading?.cancel()
        loading = nil
        // Wait for any running generation so its arrays are not freed underneath it.
        if let lease = try? await scheduler.acquire(priority: .final) {
            cacheState.clear()
            container = nil
            Memory.clearCache()
            await scheduler.release(lease)
        } else {
            cacheState.clear()
            container = nil
            Memory.clearCache()
        }
    }

    /// Pre-computes and stores the KV/SSM prefix cache for `request`'s static header so the very
    /// first real dictation request hits the warm cache with zero static-prompt prefill.
    func warmPrefix(_ request: ChatCompletionRequest) async throws -> Int {
        cancelIdleTrim()
        let container = try await loadedContainer()
        let lease = try await scheduler.acquire(priority: .speculative)
        let cacheState = self.cacheState
        let cachedCount: Int = await container.perform { (context: ModelContext) in
            let tokenized = Self.tokenizeRequest(request, context: context, cacheState: cacheState)
            let cut = tokenized.staticPrefixEnd > 0 ? tokenized.staticPrefixEnd : tokenized.tokens.count
            guard cut >= 16 else { return 0 }
            let prefixTokens = Array(tokenized.tokens[0..<cut])
            if cacheState.hasExactPrefix(prefixTokens) {
                return prefixTokens.count
            }
            let cache = context.model.newCache(parameters: nil)
            Self.prefillChunks(prefixTokens, model: context.model, cache: cache)
            cacheState.storeKVPrefix(tokens: prefixTokens, caches: cache)
            return prefixTokens.count
        }
        // Release temporary prefill activation buffers right away while keeping the warm KV cache.
        Memory.clearCache()
        await scheduler.release(lease)
        return cachedCount
    }

    func generate(_ request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        cancelIdleTrim()
        let container = try await loadedContainer()
        let lease = try await scheduler.acquire(
            priority: request.priority, group: request.requestGroup, seq: request.requestSeq)
        let scheduler = self.scheduler
        let cacheState = self.cacheState
        let isMoE = self.isMoE

        // Fast path: non-streaming greedy (temperature == 0) uses our Prefix KV Cache +
        // Exact Prompt-Lookup Speculative Decoder directly inside `container.perform`.
        if !request.stream && request.temperature == 0.0 {
            return AsyncThrowingStream { continuation in
                let task = Task { [weak self] in
                    do {
                        let text: String = try await container.perform { (context: ModelContext) in
                            try Self.runGreedy(
                                request: request,
                                context: context,
                                cacheState: cacheState,
                                cancelFlag: lease.cancelFlag,
                                isMoE: isMoE)
                        }
                        await scheduler.release(lease)
                        await self?.scheduleIdleTrim()
                        if !lease.cancelFlag.isCancelled && !Task.isCancelled {
                            if !text.isEmpty { continuation.yield(text) }
                            continuation.finish()
                        } else {
                            continuation.finish(throwing: CancellationError())
                        }
                    } catch {
                        await scheduler.release(lease)
                        await self?.scheduleIdleTrim()
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in
                    lease.cancelFlag.cancel()
                    task.cancel()
                }
            }
        }

        // Streaming / non-zero temperature path: still uses Prefix KV Cache + TokenIterator.
        let stream: AsyncStream<Generation>
        do {
            let parameters = GenerateParameters(
                maxTokens: request.maxTokens,
                temperature: Float(request.temperature),
                topP: Float(request.topP))
            stream = try await container.perform { (context: ModelContext) in
                let tokenized = Self.tokenizeRequest(request, context: context, cacheState: cacheState)
                let (workingCache, remainingTokens, _) = Self.prepareCache(
                    tokens: tokenized.tokens,
                    staticPrefixEnd: tokenized.staticPrefixEnd,
                    model: context.model,
                    cacheState: cacheState)
                let input = LMInput(tokens: MLXArray(remainingTokens))
                return try MLXLMCommon.generate(
                    input: input, cache: workingCache, parameters: parameters, context: context)
            }
        } catch {
            await scheduler.release(lease)
            scheduleIdleTrim()
            throw error
        }

        return AsyncThrowingStream { continuation in
            let task = Task { [weak self] in
                var filter = ThinkFilter()
                for await event in stream {
                    if lease.cancelFlag.isCancelled || Task.isCancelled { break }
                    if case .chunk(let text) = event {
                        let visible = filter.feed(text)
                        if !visible.isEmpty { continuation.yield(visible) }
                    }
                }
                let tail = filter.finish()
                if !tail.isEmpty, !lease.cancelFlag.isCancelled, !Task.isCancelled {
                    continuation.yield(tail)
                }
                await scheduler.release(lease)
                await self?.scheduleIdleTrim()
                if lease.cancelFlag.isCancelled || Task.isCancelled {
                    continuation.finish(throwing: CancellationError())
                } else {
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in
                lease.cancelFlag.cancel()
                task.cancel()
            }
        }
    }

    // MARK: - Greedy Prompt-Lookup Speculative Decoding

    private static func runGreedy(
        request: ChatCompletionRequest,
        context: ModelContext,
        cacheState: PrefixCacheState,
        cancelFlag: CancellationFlag,
        isMoE: Bool
    ) throws -> String {
        if cancelFlag.isCancelled || Task.isCancelled { throw CancellationError() }

        let trace = ProcessInfo.processInfo.environment["YAP_MLX_TRACE"] == "1"
        let t0 = CFAbsoluteTimeGetCurrent()
        let tokenized = tokenizeRequest(request, context: context, cacheState: cacheState)
        guard !tokenized.tokens.isEmpty else { return "" }
        let tTok = CFAbsoluteTimeGetCurrent()

        let (initialCache, remainingTokens, prefixHitLen) = prepareCache(
            tokens: tokenized.tokens,
            staticPrefixEnd: tokenized.staticPrefixEnd,
            model: context.model,
            cacheState: cacheState)
        let tCache = CFAbsoluteTimeGetCurrent()
        var workingCache = initialCache

        let stopTokenIds = buildStopTokenIds(context: context)
        let primaryEOS = cacheState.preferredEOS(stopTokenIds: stopTokenIds, tokenizer: context.tokenizer)

        // Build prompt-lookup candidates when enabled.
        var drafter: PromptLookupDrafter?
        if request.promptLookup {
            var candidates: [PromptLookupDrafter.Candidate] = []
            if let hint = request.draftHint, !hint.isEmpty {
                candidates.append(makeCandidate(text: hint, tokenizer: context.tokenizer))
            }
            if let lastContent = request.messages.last?.content {
                let source = PromptLookupDrafter.extractSourceText(from: lastContent)
                if !source.isEmpty {
                    if let cap = PromptLookupDrafter.capitalizedDraftVariant(of: source), cap != source {
                        candidates.append(makeCandidate(text: cap, tokenizer: context.tokenizer))
                    }
                    candidates.append(makeCandidate(text: source, tokenizer: context.tokenizer))
                }
            }
            if !candidates.isEmpty {
                drafter = PromptLookupDrafter(candidates: candidates, eosToken: primaryEOS)
            }
        }

        // Chunk any unusually long uncached suffix so a single forward never creates a massive
        // `[1, N, vocabSize]` logit tensor (critical for Gemma 4's 262k vocab).
        var pending = remainingTokens
        if pending.count > 128 {
            let head = Array(pending.dropLast())
            prefillChunks(head, model: context.model, cache: workingCache)
            pending = [pending.last!]
        }

        // Dense models verify long spans in a single memory-bound pass (covering p90+ dictations
        // in 1–2 forwards); MoE caps at 12 to limit active expert fan-out per verification pass.
        let hasSlidingWindow = workingCache.contains { $0.maxSize != nil }
        let kMax = isMoE ? 12 : (hasSlidingWindow ? 48 : 64)
        var outputTokens: [Int] = []
        outputTokens.reserveCapacity(min(request.maxTokens, 64))
        var lastEmittedPiece: String? = nil
        var modelState: LMOutput.State? = nil
        var rounds = 0
        var totalDrafted = 0
        var totalAccepted = 0

        while outputTokens.count < request.maxTokens {
            if cancelFlag.isCancelled || Task.isCancelled {
                throw CancellationError()
            }
            rounds += 1

            let remainingBudget = request.maxTokens - outputTokens.count
            let maxDraft = min(kMax, max(0, remainingBudget - 1))
            let draft: [Int]
            if maxDraft > 0, drafter != nil {
                draft = drafter!.propose(
                    emitted: outputTokens,
                    lastEmittedPiece: lastEmittedPiece,
                    maxDraft: maxDraft)
            } else {
                draft = []
            }
            totalDrafted += draft.count

            let inputTokens = draft.isEmpty ? pending : (pending + draft)
            // Trimmable caches (StandardKVCache / non-wrapped RotatingKVCache) rewind in O(1);
            // non-trimmable caches (MambaCache / wrapped RotatingKVCache) snapshot before verify.
            let canTrimAfter =
                !draft.isEmpty
                && canTrimPromptCache(workingCache)
                && workingCache.allSatisfy { cache in
                    guard let maxSize = cache.maxSize else { return true }
                    return cache.offset + inputTokens.count < maxSize
                }
            let preSnap: [KVCache]? = (!draft.isEmpty && !canTrimAfter)
                ? workingCache.map { $0.copy() }
                : nil

            let result = context.model(
                LMInput.Text(tokens: MLXArray(inputTokens))[text: .newAxis],
                cache: workingCache,
                state: modelState)
            modelState = result.state

            let startIdx = pending.count - 1
            let verifyLogits = result.logits[0, startIdx..<inputTokens.count, 0...]
            let preds = argMax(verifyLogits, axis: -1).asArray(Int.self)

            var accepted = 0
            var hitEOS = false
            while accepted < draft.count && preds[accepted] == draft[accepted] {
                let tok = draft[accepted]
                if stopTokenIds.contains(tok) {
                    cacheState.recordObservedEOS(tok)
                    hitEOS = true
                    break
                }
                outputTokens.append(tok)
                accepted += 1
                if outputTokens.count >= request.maxTokens {
                    hitEOS = true
                    break
                }
            }

            if !hitEOS {
                let nextTok = preds[accepted]
                if stopTokenIds.contains(nextTok) {
                    cacheState.recordObservedEOS(nextTok)
                    hitEOS = true
                } else {
                    outputTokens.append(nextTok)
                    if drafter != nil {
                        lastEmittedPiece = context.tokenizer.decode(tokenIds: [nextTok])
                    }
                }
            }
            totalAccepted += accepted

            if hitEOS || outputTokens.count >= request.maxTokens {
                break
            }

            let nextTok = preds[accepted]
            if accepted == draft.count {
                pending = [nextTok]
            } else if canTrimAfter {
                trimPromptCache(workingCache, numTokens: draft.count - accepted)
                pending = [nextTok]
            } else if let snap = preSnap {
                workingCache = snap
                modelState = nil
                pending.append(contentsOf: draft[0..<accepted])
                pending.append(nextTok)
                // Keep non-trimmable re-feed bounded on long multi-edit utterances.
                if pending.count > 48 {
                    let toCommit = Array(pending.dropLast())
                    prefillChunks(toCommit, model: context.model, cache: workingCache)
                    pending = [nextTok]
                }
            } else {
                pending = [nextTok]
            }
        }

        if cancelFlag.isCancelled || Task.isCancelled {
            throw CancellationError()
        }

        let decoded = context.tokenizer.decode(tokenIds: outputTokens)
        var filter = ThinkFilter()
        var visible = filter.feed(decoded)
        visible += filter.finish()
        if trace {
            let tEnd = CFAbsoluteTimeGetCurrent()
            let line = String(
                format: "yap-mlx-trace: total=%.1fms tok=%.1fms cache=%.1fms gen=%.1fms prompt=%d prefixHit=%d suffix=%d out=%d rounds=%d acc=%d/%d lookup=%@\n",
                (tEnd - t0) * 1000, (tTok - t0) * 1000, (tCache - tTok) * 1000, (tEnd - tCache) * 1000,
                tokenized.tokens.count, prefixHitLen, remainingTokens.count, outputTokens.count,
                rounds, totalAccepted, totalDrafted, request.promptLookup ? "on" : "off")
            FileHandle.standardError.write(Data(line.utf8))
        }
        return visible
    }

    // MARK: - Tokenization & Prefix KV Caching

    private struct TokenizedPrompt {
        let tokens: [Int]
        let staticPrefixEnd: Int
    }

    private static func tokenizeRequest(
        _ request: ChatCompletionRequest,
        context: ModelContext,
        cacheState: PrefixCacheState
    ) -> TokenizedPrompt {
        let prefill = request.assistantPrefill
        var extra: [String: any Sendable] = [:]
        if let thinking = request.enableThinking { extra["enable_thinking"] = thinking }
        let additional: [String: any Sendable]? = extra.isEmpty ? nil : extra

        // Fast template-prefix path for multi-message prompts (system + few-shot + final user):
        // cache the exact chat-template prefix & suffix tokens around the last message's content
        // after verifying piecewise equivalence against `applyChatTemplate`.
        if request.messages.count >= 2, let last = request.messages.last {
            let key = TemplatePrefixKey(
                prefixMessages: Array(request.messages.dropLast()),
                lastRole: last.role,
                enableThinking: request.enableThinking,
                assistantPrefill: prefill)

            if let entry = cacheState.templateEntry(for: key) {
                if entry.fastVerified {
                    let contentTokens = context.tokenizer.encode(text: last.content, addSpecialTokens: false)
                    var full: [Int] = []
                    full.reserveCapacity(entry.prefixTokens.count + contentTokens.count + entry.suffixTokens.count)
                    full.append(contentsOf: entry.prefixTokens)
                    full.append(contentsOf: contentTokens)
                    full.append(contentsOf: entry.suffixTokens)
                    return TokenizedPrompt(tokens: full, staticPrefixEnd: entry.prefixTokens.count)
                }
                let full = applyFullTemplate(request.messages, additional: additional, prefill: prefill, tokenizer: context.tokenizer)
                let cut = full.starts(with: entry.prefixTokens) ? entry.prefixTokens.count : 0
                return TokenizedPrompt(tokens: full, staticPrefixEnd: cut)
            }

            // First time seeing this static prefix: discover exact template boundaries with two
            // completely disjoint sentinels (zero shared prefix or suffix characters).
            let full = applyFullTemplate(request.messages, additional: additional, prefill: prefill, tokenizer: context.tokenizer)
            let prefixMessages = Array(request.messages.dropLast())
            let sentinelA = prefixMessages + [ChatMessage(role: last.role, content: "ALPHA9182X")]
            let sentinelB = prefixMessages + [ChatMessage(role: last.role, content: "ZEBRA4731Q")]
            let toksA = applyFullTemplate(sentinelA, additional: additional, prefill: prefill, tokenizer: context.tokenizer)
            let toksB = applyFullTemplate(sentinelB, additional: additional, prefill: prefill, tokenizer: context.tokenizer)
            let lcp = longestCommonPrefixLength(toksA, toksB)
            let lcs = longestCommonSuffixLength(toksA, toksB, excludingPrefix: lcp)
            if lcp >= 16 && lcs >= 1 {
                let prefixTokens = Array(toksA[0..<lcp])
                let suffixTokens = Array(toksA[(toksA.count - lcs)...])
                let contentTokens = context.tokenizer.encode(text: last.content, addSpecialTokens: false)
                let piecewise = prefixTokens + contentTokens + suffixTokens
                let verified = (piecewise == full)
                cacheState.storeTemplateEntry(
                    key: key,
                    entry: TemplatePrefixEntry(
                        prefixTokens: prefixTokens,
                        suffixTokens: suffixTokens,
                        fastVerified: verified))
                let cut = full.starts(with: prefixTokens) ? prefixTokens.count : 0
                return TokenizedPrompt(tokens: full, staticPrefixEnd: cut)
            }
            return TokenizedPrompt(tokens: full, staticPrefixEnd: 0)
        }

        let full = applyFullTemplate(request.messages, additional: additional, prefill: prefill, tokenizer: context.tokenizer)
        return TokenizedPrompt(tokens: full, staticPrefixEnd: 0)
    }

    private static func applyFullTemplate(
        _ messages: [ChatMessage],
        additional: [String: any Sendable]?,
        prefill: String?,
        tokenizer: any Tokenizer
    ) -> [Int] {
        let rawMessages: [[String: any Sendable]] = messages.map { ["role": $0.role, "content": $0.content] }
        var tokens: [Int]
        do {
            tokens = try tokenizer.applyChatTemplate(
                messages: rawMessages, tools: nil, additionalContext: additional)
        } catch {
            let text = messages.map(\.content).joined(separator: "\n\n")
            tokens = tokenizer.encode(text: text, addSpecialTokens: true)
        }
        if let prefill {
            tokens += tokenizer.encode(text: prefill, addSpecialTokens: false)
        }
        return tokens
    }

    private static func prepareCache(
        tokens: [Int],
        staticPrefixEnd: Int,
        model: any LanguageModel,
        cacheState: PrefixCacheState
    ) -> (cache: [KVCache], remainingTokens: [Int], prefixHitLen: Int) {
        // 1) Look for the longest cached KV prefix that strictly precedes `tokens`.
        if let match = cacheState.matchLongestPrefix(for: tokens) {
            return (match.caches.map { $0.copy() }, Array(tokens[match.prefixLength...]), match.prefixLength)
        }

        // 2) Cache miss: prefill and checkpoint the static prefix (e.g. system + 7-shot header)
        //    so every subsequent call with this prompt skips prefilling those ~340 tokens.
        let cache = model.newCache(parameters: nil)
        if staticPrefixEnd >= 16 && staticPrefixEnd < tokens.count {
            let prefixTokens = Array(tokens[0..<staticPrefixEnd])
            prefillChunks(prefixTokens, model: model, cache: cache)
            cacheState.storeKVPrefix(tokens: prefixTokens, caches: cache.map { $0.copy() })
            return (cache, Array(tokens[staticPrefixEnd...]), 0)
        }
        return (cache, tokens, 0)
    }

    /// Prefills `tokens` into `cache` in bounded 128-token chunks and evaluates the resulting cache
    /// arrays so lazy computation graphs are materialized and temporary logit buffers are freed.
    private static func prefillChunks(_ tokens: [Int], model: any LanguageModel, cache: [KVCache]) {
        guard !tokens.isEmpty else { return }
        let chunkSize = 128
        var offset = 0
        while offset < tokens.count {
            let end = min(tokens.count, offset + chunkSize)
            let slice = Array(tokens[offset..<end])
            _ = model(LMInput.Text(tokens: MLXArray(slice))[text: .newAxis], cache: cache, state: nil)
            eval(cache.flatMap { $0.innerState() })
            offset = end
        }
    }

    private static func makeCandidate(text: String, tokenizer: any Tokenizer) -> PromptLookupDrafter.Candidate {
        let tokens = tokenizer.encode(text: text, addSpecialTokens: false)
        let pieces = tokens.map { PromptLookupDrafter.normalizePiece(tokenizer.decode(tokenIds: [$0])) }
        return PromptLookupDrafter.Candidate(tokens: tokens, normalizedPieces: pieces)
    }

    private static func buildStopTokenIds(context: ModelContext) -> Set<Int> {
        var stopTokenIds = context.configuration.eosTokenIds
        if let tokenizerEOS = context.tokenizer.eosTokenId {
            stopTokenIds.insert(tokenizerEOS)
        }
        for token in context.configuration.extraEOSTokens {
            if let id = context.tokenizer.convertTokenToId(token) {
                stopTokenIds.insert(id)
            }
        }
        return stopTokenIds
    }
}

// MARK: - Prefix & Template Caches (exclusively accessed under GPUScheduler lease)

private struct TemplatePrefixKey: Hashable {
    let prefixMessages: [ChatMessage]
    let lastRole: String
    let enableThinking: Bool?
    let assistantPrefill: String?
}

private struct TemplatePrefixEntry {
    let prefixTokens: [Int]
    let suffixTokens: [Int]
    let fastVerified: Bool
}

private final class PrefixCacheState: @unchecked Sendable {
    private struct KVEntry {
        let tokens: [Int]
        let caches: [KVCache]
    }

    private let maxKVEntries = 2
    private let maxTemplateEntries = 8
    private var kvEntries: [KVEntry] = []
    private var templateEntries: [TemplatePrefixKey: TemplatePrefixEntry] = [:]
    private var templateOrder: [TemplatePrefixKey] = []
    private var lastObservedEOS: Int?

    func clear() {
        kvEntries.removeAll()
        templateEntries.removeAll()
        templateOrder.removeAll()
        lastObservedEOS = nil
    }

    func templateEntry(for key: TemplatePrefixKey) -> TemplatePrefixEntry? {
        templateEntries[key]
    }

    func storeTemplateEntry(key: TemplatePrefixKey, entry: TemplatePrefixEntry) {
        templateEntries[key] = entry
        templateOrder.removeAll { $0 == key }
        templateOrder.append(key)
        while templateOrder.count > maxTemplateEntries {
            let evicted = templateOrder.removeFirst()
            templateEntries.removeValue(forKey: evicted)
        }
    }

    func hasExactPrefix(_ tokens: [Int]) -> Bool {
        kvEntries.contains { $0.tokens == tokens }
    }

    func matchLongestPrefix(for tokens: [Int]) -> (prefixLength: Int, caches: [KVCache])? {
        var bestIdx: Int?
        var bestLen = 0
        for (idx, entry) in kvEntries.enumerated() {
            let len = entry.tokens.count
            if len > bestLen && len < tokens.count && tokens.starts(with: entry.tokens) {
                bestLen = len
                bestIdx = idx
            }
        }
        guard let idx = bestIdx else { return nil }
        // Promote to MRU.
        let hit = kvEntries.remove(at: idx)
        kvEntries.append(hit)
        return (bestLen, hit.caches)
    }

    func storeKVPrefix(tokens: [Int], caches: [KVCache]) {
        // Ensure all cached arrays are materialized before saving.
        eval(caches.flatMap { $0.innerState() })
        kvEntries.removeAll { $0.tokens == tokens }
        kvEntries.append(KVEntry(tokens: tokens, caches: caches))
        while kvEntries.count > maxKVEntries {
            kvEntries.removeFirst()
        }
    }

    func recordObservedEOS(_ token: Int) {
        lastObservedEOS = token
    }

    func preferredEOS(stopTokenIds: Set<Int>, tokenizer: any Tokenizer) -> Int? {
        if let observed = lastObservedEOS, stopTokenIds.contains(observed) {
            return observed
        }
        for name in ["<|im_end|>", "<turn|>", "<end_of_turn>", "<|eot_id|>"] {
            if let id = tokenizer.convertTokenToId(name), stopTokenIds.contains(id) {
                return id
            }
        }
        if let eos = tokenizer.eosTokenId, stopTokenIds.contains(eos) {
            return eos
        }
        return stopTokenIds.first
    }
}
