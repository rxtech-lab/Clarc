import Foundation
import NaturalLanguage
import RxCodeCore
import os

/// On-device semantic search across past chat threads. Embeds thread content
/// when the thread finalizes and stores L2-normalised vectors in SwiftData via
/// `ThreadStore`. Search runs in-memory using cosine similarity (which reduces
/// to a dot product on normalised vectors), then collapses to one hit per
/// thread (max-scoring chunk wins) and groups by project.
actor ThreadSearchService {

    // MARK: - Public types

    struct Hit: Sendable, Equatable {
        let threadId: String
        let projectId: UUID
        let score: Float
        let snippet: String
        let chunkIndex: Int
    }

    struct Group: Sendable, Equatable {
        let projectId: UUID
        let hits: [Hit]
    }

    struct DiagnosticStats: Sendable, Equatable {
        let threadCount: Int
        let chunkCount: Int
    }

    /// Literal substring match inside the currently-open thread. Distinct from
    /// `Hit` because we surface the matched message rather than a cosine-ranked
    /// chunk, and we keep the surrounding text window so the overlay can
    /// render a highlight.
    struct InThreadHit: Sendable, Equatable, Identifiable {
        let messageId: UUID
        let role: Role
        let snippet: String
        /// Range of the matched substring within `snippet`.
        let matchRange: Range<String.Index>
        let timestamp: Date
        var id: UUID { messageId }
    }

    // MARK: - Stored types

    private struct Chunk: Sendable {
        let index: Int
        let projectId: UUID
        let text: String
        let vector: [Float]
    }

    // MARK: - State

    private let logger = Logger(subsystem: "com.claudework", category: "ThreadSearchService")
    private var index: [String: [Chunk]] = [:]
    private var embedder: NLEmbedding?
    private var wordEmbedder: NLEmbedding?
    private var threadStore: ThreadStore?
    private var didStart = false

    /// Maximum characters per chunk. Sentence-embedding accepts longer input
    /// but quality degrades for very long passages.
    private let chunkSize = 480
    /// Backfill version sentinel. Bump when chunking or embedding model changes.
    private let backfillVersion = 2
    private let backfillKey = "com.idealapp.RxCode.searchIndex.backfillVersion"
    /// Session ids the backfill could not load (jsonl deleted, unreadable).
    /// Remembered so an interrupted backfill that re-runs on the next launch
    /// doesn't re-probe the same dead sessions every time.
    private let backfillUnloadableKey = "com.idealapp.RxCode.searchIndex.backfillUnloadable"
    private var workspaceDefaults = WorkspaceDefaults(workspaceID: AppWorkspace.personalID)

    init() {}

    func diagnosticStats() -> DiagnosticStats {
        DiagnosticStats(
            threadCount: index.count,
            chunkCount: index.values.reduce(0) { $0 + $1.count }
        )
    }

    func setWorkspaceDefaults(_ defaults: WorkspaceDefaults) async {
        workspaceDefaults = defaults
    }

    // MARK: - Lifecycle

    /// Load any existing chunk rows into memory.
    ///
    /// The chunks come through `reader` (a background context): every row
    /// carries its embedding vector, so hydrating a long-lived index this way
    /// keeps tens of megabytes of blob reads off the main thread at launch.
    func start(threadStore: ThreadStore, reader: ThreadStoreReader) async {
        guard !didStart else {
            logger.info("start() called again — already initialised, ignoring")
            return
        }
        didStart = true
        self.threadStore = threadStore
        embedder = NLEmbedding.sentenceEmbedding(for: .english)
        wordEmbedder = NLEmbedding.wordEmbedding(for: .english)
        logger.info("start(): sentenceEmbedder=\(self.embedder != nil), wordEmbedder=\(self.wordEmbedder != nil)")
        if embedder == nil && wordEmbedder == nil {
            logger.error("Both sentence and word embeddings unavailable; search disabled")
            return
        }
        let rows = await reader.loadEmbeddingChunkSnapshots()
        for row in rows {
            let chunk = Chunk(
                index: row.chunkIndex,
                projectId: row.projectId,
                text: row.text,
                vector: row.vector
            )
            index[row.threadId, default: []].append(chunk)
        }
        for key in index.keys {
            index[key]?.sort { $0.index < $1.index }
        }
        logger.info("Loaded \(rows.count) embedding chunks across \(self.index.count) threads")
    }

    func restart(threadStore: ThreadStore, reader: ThreadStoreReader) async {
        index.removeAll()
        didStart = false
        self.threadStore = nil
        await start(threadStore: threadStore, reader: reader)
    }

    func clearCachedIndex() {
        index.removeAll()
        workspaceDefaults.set(nil as String?, for: backfillKey)
        workspaceDefaults.set([String](), for: backfillUnloadableKey)
    }

    // MARK: - Indexing

    /// Index a thread's content. Replaces any prior chunks for that thread.
    /// Safe to call multiple times — re-indexing is idempotent.
    func indexThread(_ session: ChatSession) async {
        guard let store = threadStore else {
            logger.info("Skip index \(session.id, privacy: .public): threadStore not set (start() not called?)")
            return
        }
        guard embedder != nil || wordEmbedder != nil else {
            logger.info("Skip index \(session.id, privacy: .public): no embedder available")
            return
        }
        // Skip threads with no real content (placeholder rows, empty new chats).
        let texts = chunkTexts(for: session)
        guard !texts.isEmpty else {
            logger.info("Skip index \(session.id, privacy: .public): no chunkable content (messages=\(session.messages.count), title=\"\(session.title, privacy: .public)\")")
            await MainActor.run { store.deleteEmbeddingChunks(threadId: session.id) }
            index.removeValue(forKey: session.id)
            return
        }

        var newChunks: [Chunk] = []
        var embedFailures = 0
        for (i, text) in texts.enumerated() {
            guard let vec = embed(text) else {
                embedFailures += 1
                continue
            }
            newChunks.append(Chunk(index: i, projectId: session.projectId, text: text, vector: vec))
        }

        if newChunks.isEmpty {
            logger.error("Failed to index \(session.id, privacy: .public): all \(texts.count) chunk(s) failed to embed")
            return
        }

        index[session.id] = newChunks
        let threadId = session.id
        let encodedChunks = newChunks.map { (chunk: $0, data: ThreadEmbeddingChunk.encode($0.vector)) }
        await MainActor.run {
            let rows = encodedChunks.map { chunk, data in
                ThreadEmbeddingChunk(
                    id: ThreadEmbeddingChunk.makeId(threadId: threadId, index: chunk.index),
                    threadId: threadId,
                    projectId: chunk.projectId,
                    chunkIndex: chunk.index,
                    text: chunk.text,
                    vector: data,
                    dim: chunk.vector.count,
                    updatedAt: .now
                )
            }
            store.replaceEmbeddingChunks(threadId: threadId, chunks: rows)
        }
        logger.info("Indexed thread \(session.id, privacy: .public): \(newChunks.count) chunks (\(embedFailures) embed failures, \(session.messages.count) messages)")
    }

    /// Force a full reindex of every thread. Clears the in-memory index, wipes
    /// persisted chunks, resets the backfill sentinel, and re-embeds everything.
    /// Reports progress via the optional callback so the UI can show a spinner.
    func reindexAll(
        loadAll: @MainActor @Sendable () -> [ChatSession.Summary],
        loadFull: @MainActor @Sendable (ChatSession.Summary) async -> ChatSession?,
        progress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil
    ) async {
        guard let store = threadStore else {
            logger.error("Reindex aborted: threadStore not set")
            return
        }
        logger.info("Reindex starting: clearing index and embedding chunk store")
        index.removeAll()
        await MainActor.run { store.deleteAllEmbeddingChunks() }
        workspaceDefaults.set(nil as String?, for: backfillKey)
        workspaceDefaults.set([String](), for: backfillUnloadableKey)

        let summaries = await MainActor.run { loadAll() }
        let total = summaries.count
        logger.info("Reindex: \(total) thread summaries to embed")
        var done = 0
        var loadFailed = 0
        for summary in summaries {
            if let full = await loadFull(summary) {
                await indexThread(full)
            } else {
                loadFailed += 1
                logger.debug("Reindex: failed to load full session \(summary.id, privacy: .public)")
            }
            done += 1
            progress?(done, total)
            if done % 8 == 0 { await Task.yield() }
        }
        workspaceDefaults.set(backfillVersion, for: backfillKey)
        logger.info("Reindex complete: processed=\(done), loadFailed=\(loadFailed), total=\(total)")
    }

    func removeThread(id: String) async {
        index.removeValue(forKey: id)
        guard let store = threadStore else { return }
        await MainActor.run { store.deleteEmbeddingChunks(threadId: id) }
    }

    func removeProject(id: UUID) async {
        for (threadId, chunks) in index where chunks.first?.projectId == id {
            index.removeValue(forKey: threadId)
        }
        // ThreadStore.deleteAll(projectId:) already purges chunks at the same
        // time it removes the threads, so the disk side is handled there.
    }

    /// Drop every in-memory chunk whose project is no longer known. The disk
    /// rows are purged separately at launch (`ThreadStore.pruneOrphanThreads`);
    /// this keeps the live index consistent regardless of whether `start()`
    /// loaded before or after that prune ran.
    func pruneOrphans(knownProjectIds: Set<UUID>) async {
        let before = index.count
        for (threadId, chunks) in index {
            guard let projectId = chunks.first?.projectId else { continue }
            if !knownProjectIds.contains(projectId) {
                index.removeValue(forKey: threadId)
            }
        }
        let removed = before - index.count
        if removed > 0 {
            logger.info("Pruned \(removed) orphan thread(s) from in-memory search index")
        }
    }

    // MARK: - Search

    /// Return up to `limit` thread hits, grouped by project, sorted by descending score.
    func search(_ query: String, limit: Int = 50) async -> [Group] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let qvec = embed(trimmed) else { return [] }

        struct Best { var score: Float; var chunk: Chunk }
        var bestByThread: [String: Best] = [:]

        for (threadId, chunks) in index {
            for chunk in chunks {
                let score = dot(qvec, chunk.vector)
                if let prior = bestByThread[threadId] {
                    if score > prior.score {
                        bestByThread[threadId] = Best(score: score, chunk: chunk)
                    }
                } else {
                    bestByThread[threadId] = Best(score: score, chunk: chunk)
                }
            }
        }

        let ranked = bestByThread
            .map { (threadId, best) in
                Hit(
                    threadId: threadId,
                    projectId: best.chunk.projectId,
                    score: best.score,
                    snippet: best.chunk.text,
                    chunkIndex: best.chunk.index
                )
            }
            .sorted { $0.score > $1.score }
            .prefix(limit)

        // Group by project, preserving rank order within each group and
        // ordering groups by their best score.
        var groups: [UUID: [Hit]] = [:]
        var groupOrder: [UUID] = []
        for hit in ranked {
            if groups[hit.projectId] == nil { groupOrder.append(hit.projectId) }
            groups[hit.projectId, default: []].append(hit)
        }
        return groupOrder.map { Group(projectId: $0, hits: groups[$0] ?? []) }
    }

    // MARK: - Backfill

    /// Index every thread that does not have any cached chunks yet. Honoured
    /// once per `backfillVersion` (bump the constant if the embedding/chunking
    /// strategy changes and old vectors should be discarded).
    func backfillIfNeeded(
        loadAll: @Sendable () async -> [ChatSession.Summary],
        loadFull: @MainActor @Sendable (ChatSession.Summary) async -> ChatSession?
    ) async {
        guard threadStore != nil else {
            logger.info("Backfill skipped: threadStore not set")
            return
        }
        let stored = workspaceDefaults.int(for: backfillKey, default: 0)
        guard stored < backfillVersion else {
            logger.info("Backfill skipped: already ran at version \(stored) (current=\(self.backfillVersion))")
            return
        }

        let summaries = await loadAll()
        // Indexed threads persist their chunks immediately, so a backfill that
        // was killed mid-run resumes where it left off: already-indexed threads
        // are skipped via `index`, and known-unloadable ones via this set.
        var unloadable = Set(workspaceDefaults.stringArray(for: backfillUnloadableKey))
        let liveIds = Set(summaries.map(\.id))
        unloadable.formIntersection(liveIds)
        logger.info("Backfill starting: \(summaries.count) thread summaries to evaluate (\(unloadable.count) known unloadable)")
        var done = 0
        var alreadyIndexed = 0
        var skippedUnloadable = 0
        var loadFailed = 0
        for summary in summaries {
            if !index[summary.id, default: []].isEmpty {
                alreadyIndexed += 1
                continue
            }
            if unloadable.contains(summary.id) {
                skippedUnloadable += 1
                continue
            }
            guard let full = await loadFull(summary) else {
                loadFailed += 1
                unloadable.insert(summary.id)
                // Persist as we go so an interrupted run still remembers.
                workspaceDefaults.set(Array(unloadable), for: backfillUnloadableKey)
                logger.debug("Backfill: failed to load full session \(summary.id, privacy: .public)")
                continue
            }
            await indexThread(full)
            done += 1
            // Yield occasionally so we don't starve the cooperative pool.
            if done % 8 == 0 { await Task.yield() }
        }
        workspaceDefaults.set(Array(unloadable), for: backfillUnloadableKey)
        workspaceDefaults.set(backfillVersion, for: backfillKey)
        logger.info("Search backfill complete: indexed=\(done), alreadyIndexed=\(alreadyIndexed), skippedUnloadable=\(skippedUnloadable), loadFailed=\(loadFailed), total=\(summaries.count)")
    }

    // MARK: - Chunking

    /// Build the list of plain-text chunks to embed for a session. The first
    /// chunk is always the title so a title-only match still scores well; the
    /// rest are message text packed into ~`chunkSize`-character windows on
    /// message boundaries. Tool-call blocks are skipped — they're noisy and
    /// don't reflect the user's intent.
    private func chunkTexts(for session: ChatSession) -> [String] {
        var chunks: [String] = []
        let trimmedTitle = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty, trimmedTitle != ChatSession.defaultTitle {
            chunks.append(trimmedTitle)
        }

        var buffer = ""
        for message in session.messages {
            let raw = message.blocks.compactMap(\.text).joined(separator: " ")
            guard !raw.isEmpty else { continue }
            let cleaned = ChatSession.stripAttachmentMarkers(from: raw)
            guard !cleaned.isEmpty else { continue }

            let prefix = (message.role == .user) ? "User: " : "Assistant: "
            let piece = prefix + cleaned

            if buffer.isEmpty {
                buffer = piece
            } else if buffer.count + piece.count + 1 <= chunkSize {
                buffer += "\n" + piece
            } else {
                chunks.append(buffer)
                buffer = piece
            }

            // Hard-split overlong individual messages so we don't blow past the
            // window by an entire long assistant reply.
            while buffer.count > chunkSize {
                let cutIndex = buffer.index(buffer.startIndex, offsetBy: chunkSize)
                chunks.append(String(buffer[..<cutIndex]))
                buffer = String(buffer[cutIndex...])
            }
        }
        if !buffer.isEmpty { chunks.append(buffer) }

        // First-message-only threads: if the only chunk is the title, that's still useful.
        // If nothing at all, return empty so the caller skips indexing.
        return chunks
    }

    // MARK: - Embedding

    private func embed(_ text: String) -> [Float]? {
        SearchTextEmbedding.vector(for: text, sentence: embedder, word: wordEmbedder)
    }

    private func dot(_ a: [Float], _ b: [Float]) -> Float {
        let count = min(a.count, b.count)
        var s: Float = 0
        for i in 0..<count { s += a[i] * b[i] }
        return s
    }

    // MARK: - In-Thread Search

    /// Case-insensitive literal full-text search across the messages of an
    /// already-open thread. Produces one hit per matching message, in chat
    /// order, with a windowed snippet around the first match.
    nonisolated static func searchInThread(
        _ query: String,
        in messages: [ChatMessage],
        snippetRadius: Int = 60,
        limit: Int = 40
    ) -> [InThreadHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var hits: [InThreadHit] = []
        for message in messages {
            let raw = message.blocks.compactMap(\.text).joined(separator: " ")
            guard !raw.isEmpty else { continue }
            let cleaned = ChatSession.stripAttachmentMarkers(from: raw)
            guard !cleaned.isEmpty else { continue }

            guard let match = cleaned.range(of: trimmed, options: .caseInsensitive) else { continue }

            let (snippet, snippetRange) = makeSnippet(text: cleaned, match: match, radius: snippetRadius)
            hits.append(InThreadHit(
                messageId: message.id,
                role: message.role,
                snippet: snippet,
                matchRange: snippetRange,
                timestamp: message.timestamp
            ))
            if hits.count >= limit { break }
        }
        return hits
    }

    /// Build a `±radius` character window around `match` and return the snippet
    /// along with the matched range translated into the snippet's index space.
    /// Adds an ellipsis when either edge of the source string was clipped.
    private static func makeSnippet(
        text: String,
        match: Range<String.Index>,
        radius: Int
    ) -> (String, Range<String.Index>) {
        let lowerOffset = text.distance(from: text.startIndex, to: match.lowerBound)
        let upperOffset = text.distance(from: text.startIndex, to: match.upperBound)
        let total = text.count

        let startOffset = max(0, lowerOffset - radius)
        let endOffset = min(total, upperOffset + radius)
        let startIndex = text.index(text.startIndex, offsetBy: startOffset)
        let endIndex = text.index(text.startIndex, offsetBy: endOffset)

        var snippet = String(text[startIndex..<endIndex])
        var matchLowerInSnippet = lowerOffset - startOffset
        var matchUpperInSnippet = upperOffset - startOffset

        if startOffset > 0 {
            let prefix = "… "
            snippet = prefix + snippet
            matchLowerInSnippet += prefix.count
            matchUpperInSnippet += prefix.count
        }
        if endOffset < total {
            snippet += " …"
        }

        let lower = snippet.index(snippet.startIndex, offsetBy: matchLowerInSnippet)
        let upper = snippet.index(snippet.startIndex, offsetBy: matchUpperInSnippet)
        return (snippet, lower..<upper)
    }
}
