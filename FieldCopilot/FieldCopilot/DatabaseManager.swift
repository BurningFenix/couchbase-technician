import Foundation
import Observation
import CouchbaseLiteSwift

@Observable
@MainActor
final class DatabaseManager {
    /// One database for the screens and for Siri, which can run an action in
    /// the background before any screen exists.
    static let shared = DatabaseManager()

    private(set) var isReady = false
    private(set) var statusMessage = "Initializing..."
    private(set) var embeddingDimension: UInt = 0
    /// 0...1 launch progress: model load, then per-chunk seeding.
    private(set) var launchProgress: Double = 0

    // App-lifetime continuous sync (auto-started once the DB is ready).
    private(set) var syncActivity = "stopped"
    private(set) var syncError: String?
    private(set) var lastSyncDate: Date?
    private(set) var isSyncing = false
    /// App Services account the replicator is currently authenticated as,
    /// shown in Settings so it's obvious which technician's channels are in
    /// play.
    private(set) var syncingAs: String?
    /// Bumped on every change to the workOrders collection — a local edit OR
    /// a document pulled from Capella — so list views can re-query and mirror
    /// the synced state live.
    private(set) var workOrdersRevision = 0
    /// Bumped when a part is requested, so the Parts screen follows Siri.
    private(set) var partsRevision = 0

    private var database: Database?
    private var collections: [String: Collection] = [:]
    private var syncManager: SyncManager?
    private var workOrdersListener: ListenerToken?
    /// Set when a workOrders change arrives while the replicator is busy;
    /// flushed on idle. Keeps list-view queries off the DB during active
    /// pulls (concurrent reads race the replicator's Fleece encoder).
    private var pendingWorkOrdersBump = false

    /// `initialize()` runs once. Its caller is a view `.task`, which SwiftUI
    /// re-runs when the view's identity changes (e.g. when the launch screen
    /// swaps for the tab view, or a second window opens).
    private var initStarted = false

    private static let scopeName = "field"
    private static let collectionNames = ["assets", "manualChunks", "serviceHistory", "parts", "workOrders", "fieldNotes"]
    private static let embeddingVersionKey = "embeddingModelVersion"

    /// Opens the database and its collections, once. Siri calls this when it
    /// runs an action with the app closed: everything but vector search works
    /// from here, without waiting for the 1.2 GB embedding model.
    func openIfNeeded() throws {
        guard database == nil else { return }
        try Extension.enableVectorSearch()

        let logsDir = NSSearchPathForDirectoriesInDomains(.cachesDirectory, .userDomainMask, true).first!
            + "/cblogs"
        LogSinks.file = FileLogSink(level: .warning, directory: logsDir)

        let db = try Database(name: "fieldcopilot")
        var opened: [String: Collection] = [:]
        for name in Self.collectionNames {
            opened[name] = try db.createCollection(name: name, scope: Self.scopeName)
        }
        collections = opened
        database = db
    }

    /// False until the app has been opened once and loaded its data.
    var hasWorkOrders: Bool { (collections["workOrders"]?.count ?? 0) > 0 }

    func initialize() async {
        guard !initStarted else { return }
        initStarted = true
        do {
            statusMessage = "Opening database..."
            launchProgress = 0.02
            try openIfNeeded()

            // The 1.2 GB Qwen3 embedding model loads once, up front. An
            // AOT-compiled model specializes quickly; a raw .aimodel
            // compiles on-device the very first time (one-time cost).
            statusMessage = "Loading embedding model..."
            launchProgress = 0.05
            try await EmbeddingService.shared.load()
            let dim = await EmbeddingService.shared.dimension
            self.embeddingDimension = UInt(dim)
            launchProgress = 0.2

            let seededVersion = UserDefaults.standard.string(forKey: Self.embeddingVersionKey)
            let isEmpty = collections["assets"]!.count == 0

            if isEmpty {
                statusMessage = "Loading seed data..."
                try await loadSeedData()
            } else if seededVersion != EmbeddingService.modelVersion {
                // Embedding model changed: stored vectors live in a
                // different space and must all be regenerated.
                statusMessage = "New embedding model - re-indexing..."
                try deleteVectorIndex()
                try clearManualChunks()
                if let bundled = bundledSeedData() {
                    try await seedManualChunks(bundled.manualChunks)
                }
            } else if let bundled = bundledSeedData(),
                      collections["manualChunks"]!.count != UInt64(bundled.manualChunks.count) {
                // The bundled corpus changed since this device seeded:
                // rebuild the manualChunks collection.
                statusMessage = "Manual corpus changed - re-seeding..."
                try clearManualChunks()
                try await seedManualChunks(bundled.manualChunks)
            } else {
                statusMessage = "Creating vector index..."
                try createVectorIndex(dimension: UInt32(dim))
            }

            // Static demo data (assets, history, parts, jobs) upgrades in
            // place on every launch; jobs only seed when absent since the
            // user mutates them (checklist, clock).
            if let bundled = bundledSeedData() {
                for asset in bundled.assets where try collections["assets"]!.document(id: asset.id)?.string(forKey: "serial") == nil {
                    try saveCodable(asset, in: "assets")
                }
                for part in bundled.parts where try collections["parts"]!.document(id: part.id)?.value(forKey: "warehouseQty") == nil {
                    try saveCodable(part, in: "parts")
                }
                if collections["workOrders"]!.count == 0 {
                    for job in bundled.jobs ?? [] { try saveCodable(job, in: "workOrders") }
                }
            }

            UserDefaults.standard.set(EmbeddingService.modelVersion, forKey: Self.embeddingVersionKey)
            launchProgress = 1.0
            statusMessage = "Ready"
            isReady = true

            // Keep list views in step with the synced collection, and turn on
            // continuous sync automatically so every local change (create,
            // complete, reset) pushes and every remote change pulls.
            observeWorkOrders()
            startSync()
        } catch {
            initStarted = false  // let a later attempt retry
            statusMessage = "DB error: \(error.localizedDescription)"
        }
    }

    // MARK: - Sync (app-lifetime, continuous)

    private func observeWorkOrders() {
        guard workOrdersListener == nil, let col = collections["workOrders"] else { return }
        workOrdersListener = col.addChangeListener { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // Defer the UI refresh while a pull is in flight; a list-view
                // query during active inserts races the replicator and can
                // abort the process. Flush it once sync goes idle.
                if self.syncActivity == "busy" {
                    self.pendingWorkOrdersBump = true
                } else {
                    self.workOrdersRevision &+= 1
                }
            }
        }
    }

    func startSync() {
        guard SyncConfig.isConfigured, !isSyncing, database != nil else { return }
        let cols = getCollections()
        guard !cols.isEmpty else { return }
        let manager = SyncManager()
        let user = DemoUser.current
        syncingAs = SyncConfig.username(for: user)
        do {
            try manager.start(
                collections: cols,
                username: SyncConfig.username(for: user),
                password: SyncConfig.password(for: user)
            ) { [weak self, weak manager] activity, error in
                Task { @MainActor in
                    // Status hops to the main actor asynchronously, so events
                    // from a replicator already stopped (Stop, or a tech
                    // switch) can still arrive: only the current one counts.
                    guard let self, let manager, self.syncManager === manager else { return }
                    self.syncActivity = activity
                    self.syncError = error
                    if activity == "idle" {
                        self.lastSyncDate = Date()
                        // Batch caught up — safe to let views re-query now.
                        if self.pendingWorkOrdersBump {
                            self.pendingWorkOrdersBump = false
                            self.workOrdersRevision &+= 1
                        }
                    }
                }
            }
            syncManager = manager
            isSyncing = true
        } catch {
            syncError = error.localizedDescription
        }
    }

    func stopSync() {
        syncManager?.stop()
        syncManager = nil
        isSyncing = false
        syncingAs = nil
        syncActivity = "stopped"
    }

    /// Called when the technician switches in Settings: tear the replicator
    /// down and bring it back up as the other App Services user, so the new
    /// technician's channels take effect immediately. Also refreshes the job
    /// list, which is filtered per technician.
    func switchUser() {
        let wasSyncing = isSyncing
        stopSync()
        if wasSyncing || SyncConfig.isConfigured { startSync() }
        workOrdersRevision &+= 1
    }

    private func deleteVectorIndex() throws {
        guard let col = collections["manualChunks"] else { return }
        if try col.indexes().contains("embedding_index") {
            try col.deleteIndex(forName: "embedding_index")
        }
    }

    private func bundledSeedData() -> SeedData? {
        guard let url = Bundle.main.url(forResource: "seed-data", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(SeedData.self, from: data)
    }

    private func clearManualChunks() throws {
        try clearCollection("manualChunks")
    }

    /// Deletes every document in a collection.
    private func clearCollection(_ name: String) throws {
        guard let db = database, let col = collections[name] else { return }
        let q = try db.createQuery("SELECT META().id AS docid FROM field.\(name)")
        for row in try q.execute() {
            if let id = row.string(forKey: "docid"), let doc = try col.document(id: id) {
                try col.delete(document: doc)
            }
        }
    }

    /// Restores the mutable demo data to the bundled defaults: assets,
    /// service history, parts, and work orders are wiped and re-seeded, and
    /// all shared field notes are cleared. The expensive manualChunks
    /// collection (and its embeddings) is left intact — it never changes
    /// per user, so there's no need to re-embed 200+ chunks on a reset.
    func resetToSeed() throws {
        guard let bundled = bundledSeedData() else { return }
        try clearCollection("assets")
        try clearCollection("serviceHistory")
        try clearCollection("parts")
        try clearCollection("workOrders")
        try clearCollection("fieldNotes")
        for asset in bundled.assets { try saveCodable(asset, in: "assets") }
        for svc in bundled.serviceHistory { try saveCodable(svc, in: "serviceHistory") }
        for part in bundled.parts { try saveCodable(part, in: "parts") }
        for job in bundled.jobs ?? [] { try saveCodable(job, in: "workOrders") }
    }

    private func saveCodable<T: Identifiable & Encodable>(_ value: T, in collectionName: String) throws where T.ID == String {
        guard let col = collections[collectionName] else { return }
        let data = try JSONEncoder().encode(value)
        let doc = try MutableDocument(id: value.id, json: String(decoding: data, as: UTF8.self))
        try col.save(document: doc)
    }

    private func loadSeedData() async throws {
        guard let seed = bundledSeedData() else {
            statusMessage = "seed-data.json not found in bundle"
            return
        }

        for asset in seed.assets { try saveCodable(asset, in: "assets") }
        for svc in seed.serviceHistory { try saveCodable(svc, in: "serviceHistory") }
        for part in seed.parts { try saveCodable(part, in: "parts") }
        for job in seed.jobs ?? [] { try saveCodable(job, in: "workOrders") }

        statusMessage = "Generating embeddings for manual chunks..."
        try await seedManualChunks(seed.manualChunks)
    }

    private func seedManualChunks(_ chunks: [ManualChunk]) async throws {
        try await EmbeddingService.shared.load()
        let dim = await EmbeddingService.shared.dimension
        self.embeddingDimension = UInt(dim)

        for (index, chunk) in chunks.enumerated() {
            let doc = MutableDocument(id: chunk.id)
            doc.setString(chunk.manualTitle, forKey: "manualTitle")
            doc.setString(chunk.section, forKey: "section")
            doc.setInt(chunk.page, forKey: "page")
            doc.setString(chunk.assetModel, forKey: "assetModel")
            doc.setString(chunk.text, forKey: "text")

            let vector = try await EmbeddingService.shared.embedDocument(chunk.text)
            let arr = MutableArrayObject()
            for v in vector { arr.addFloat(v) }
            doc.setArray(arr, forKey: "embedding")

            try collections["manualChunks"]!.save(document: doc)

            statusMessage = "Embedding manuals (\(index + 1)/\(chunks.count))..."
            launchProgress = 0.2 + 0.78 * Double(index + 1) / Double(chunks.count)
        }

        try createVectorIndex(dimension: UInt32(dim))
    }

    private func createVectorIndex(dimension: UInt32) throws {
        guard let col = collections["manualChunks"] else { return }

        // centroids ~= sqrt(number of vectors); 223 chunks -> 15
        var config = VectorIndexConfiguration(
            expression: "embedding",
            dimensions: dimension,
            centroids: 15
        )
        config.metric = .cosine
        config.minTrainingSize = 100
        config.maxTrainingSize = 250

        // ENGINE QUIRK (verified on CBL 4.0.4 + vector search 2.x): index
        // names are effectively database-wide. Creating an index with the
        // same name on a second collection SILENTLY DELETES the first
        // collection's index - no error anywhere. Index names must
        // therefore be unique across collections.

        // One-time cleanup for databases touched by the earlier build
        // that used identical names on fieldNotes: drop the stale
        // fieldNotes indexes BEFORE creating the manuals ones, or the
        // manuals indexes could get clobbered again.
        if let notes = collections["fieldNotes"] {
            let stale = try notes.indexes()
            if stale.contains("embedding_index") { try notes.deleteIndex(forName: "embedding_index") }
            if stale.contains("textIndex") { try notes.deleteIndex(forName: "textIndex") }
        }

        try col.createIndex(withName: "embedding_index", config: config)

        try col.createIndex(withName: "textIndex", config: FullTextIndexConfiguration(["text"]))

        // Field notes are searched alongside the manuals. Tiny collection:
        // the index stays untrained and scans flat, which is fine.
        if let notes = collections["fieldNotes"] {
            var noteConfig = VectorIndexConfiguration(
                expression: "embedding",
                dimensions: dimension,
                centroids: 2
            )
            noteConfig.metric = .cosine
            noteConfig.minTrainingSize = 0
            noteConfig.maxTrainingSize = 64
            try notes.createIndex(withName: "notes_embedding_index", config: noteConfig)
            try notes.createIndex(withName: "notes_textIndex", config: FullTextIndexConfiguration(["text"]))
        }
    }

    // MARK: - Queries

    func allAssets() throws -> [Asset] {
        try allCodable(Asset.self, in: "assets").sorted { $0.assetTag < $1.assetTag }
    }

    private func allCodable<T: Decodable>(_ type: T.Type, in collectionName: String) throws -> [T] {
        guard let db = database, let col = collections[collectionName] else { return [] }
        let q = try db.createQuery("SELECT META().id AS docid FROM field.\(collectionName)")
        var results: [T] = []
        let decoder = JSONDecoder()
        for row in try q.execute() {
            guard let id = row.string(forKey: "docid"),
                  let doc = try col.document(id: id) else { continue }
            do {
                results.append(try decoder.decode(T.self, from: Data(doc.toJSON().utf8)))
            } catch {
                // e.g. a synced document missing a required field: skip it,
                // but say so instead of it silently vanishing from the app.
                print("[DatabaseManager] Skipped \(collectionName)/\(id): \(error)")
            }
        }
        return results
    }

    // MARK: - Manual

    /// All manual chunks for one asset model, in reading order (by page,
    /// then section). Used to stitch the full manual back together for the
    /// Documents reader. Embeddings are not fetched (not needed for display).
    func manualChunks(forModel model: String) throws -> [ManualChunk] {
        guard let db = database else { return [] }
        let q = try db.createQuery("""
            SELECT META().id AS id, manualTitle, section, page, text, assetModel
            FROM field.manualChunks WHERE assetModel = $model
            """)
        let params = Parameters()
        params.setString(model, forName: "model")
        q.parameters = params

        var out: [ManualChunk] = []
        for row in try q.execute() {
            out.append(ManualChunk(
                id: row.string(forKey: "id") ?? "",
                manualTitle: row.string(forKey: "manualTitle") ?? "",
                section: row.string(forKey: "section") ?? "",
                page: row.int(forKey: "page"),
                assetModel: row.string(forKey: "assetModel") ?? "",
                text: row.string(forKey: "text") ?? "",
                embedding: nil
            ))
        }
        return out.sorted { $0.page != $1.page ? $0.page < $1.page : $0.section < $1.section }
    }

    // MARK: - Jobs

    /// The technician currently signed in, read from the same UserDefaults
    /// key ChatEngine writes.
    private var activeUserName: String {
        DemoUser.current.displayName
    }

    /// Work orders belonging to the signed-in technician. Unassigned orders
    /// (e.g. created by the Mac dispatcher) are visible to everyone.
    ///
    /// This is the local half of the isolation story - App Services enforces
    /// the real one by channel, so another tech's orders never reach the
    /// device. Both matter: the filter keeps the UI honest even when one
    /// device has synced as both technicians.
    func allJobs() throws -> [Job] {
        let me = activeUserName
        return try allCodable(Job.self, in: "workOrders")
            .filter { $0.assignedTo == nil || $0.assignedTo == me }
            .sorted { $0.routeOrder < $1.routeOrder }
    }

    /// Every work order regardless of assignee - used only where the tech
    /// is opening a specific order by id.
    func allJobsUnfiltered() throws -> [Job] {
        try allCodable(Job.self, in: "workOrders").sorted { $0.routeOrder < $1.routeOrder }
    }

    func job(id: String) throws -> Job? {
        // Jobs are saved under their own id: one document read, not a scan
        // (the job screen saves every 15 s while clocked in).
        if let doc = try collections["workOrders"]?.document(id: id),
           let job = try? JSONDecoder().decode(Job.self, from: Data(doc.toJSON().utf8)), job.id == id {
            return job
        }
        return try allJobsUnfiltered().first { $0.id == id }
    }

    func saveJob(_ job: Job) throws {
        try saveCodable(job, in: "workOrders")
    }

    // MARK: - Parts

    func allParts() throws -> [Part] {
        try allCodable(Part.self, in: "parts").sorted { $0.partNumber < $1.partNumber }
    }

    func part(withNumber number: String) throws -> Part? {
        try allParts().first { $0.partNumber == number }
    }

    func setPartRequested(_ partId: String, requested: Bool) throws {
        guard let col = collections["parts"],
              let doc = try col.document(id: partId)?.toMutable() else { return }
        doc.setBoolean(requested, forKey: "requested")
        try col.save(document: doc)
        partsRevision &+= 1
    }

    // MARK: - Service history

    func serviceHistory(forAssetTag tag: String) throws -> [ServiceRecord] {
        try allCodable(ServiceRecord.self, in: "serviceHistory")
            .filter { $0.assetTag == tag }
            .sorted { $0.date > $1.date }
    }

    // MARK: - Field notes

    func fieldNoteCount() -> Int {
        Int(collections["fieldNotes"]?.count ?? 0)
    }

    /// Newest field notes, for one equipment model or (nil) all of them.
    /// Built field-by-field: the stored documents carry no "id" key, so the
    /// generic Codable reader can't decode them.
    func recentFieldNotes(forAssetModel model: String?, limit: Int = 3) throws -> [FieldNote] {
        guard let db = database else { return [] }
        // Superseded notes are filtered in the query, before LIMIT: filtered
        // afterwards, they ate into the limit and hid live notes.
        let filter = "WHERE supersededBy IS NOT VALUED " + (model == nil ? "" : "AND assetModel = $model ")
        let q = try db.createQuery(
            "SELECT META().id AS docid, text, author, assetModel, createdAt, confirmedBy, disputedBy, supersededBy, supersedes, faultCode, causeCategory, workOrder FROM field.fieldNotes \(filter)ORDER BY createdAt DESC LIMIT \(limit)")
        if let model {
            let params = Parameters()
            params.setString(model, forName: "model")
            q.parameters = params
        }
        return try q.execute().compactMap { row in
            guard let id = row.string(forKey: "docid"), let text = row.string(forKey: "text"),
                  row.string(forKey: "supersededBy") == nil else { return nil }
            return FieldNote(id: id, text: text,
                             author: row.string(forKey: "author") ?? "a tech",
                             assetModel: row.string(forKey: "assetModel") ?? "General",
                             createdAt: row.string(forKey: "createdAt") ?? "",
                             confirmedBy: Self.strings(row, "confirmedBy"),
                             disputedBy: Self.strings(row, "disputedBy"),
                             supersededBy: nil,
                             supersedes: row.string(forKey: "supersedes"),
                             faultCode: row.string(forKey: "faultCode"),
                             causeCategory: row.string(forKey: "causeCategory"),
                             workOrder: row.string(forKey: "workOrder"))
        }
    }

    private static func strings(_ row: CouchbaseLiteSwift.Result, _ key: String) -> [String] {
        (row.array(forKey: key)?.toArray() as? [String]) ?? []
    }

    /// Fetches notes by id (for consolidation), skipping replaced ones.
    func fieldNotes(ids: [String]) -> [FieldNote] {
        guard let col = collections["fieldNotes"] else { return [] }
        return ids.compactMap { id in
            guard let doc = try? col.document(id: id), doc.string(forKey: "supersededBy") == nil else { return nil }
            return FieldNote(id: id, text: doc.string(forKey: "text") ?? "",
                             author: doc.string(forKey: "author") ?? "a tech",
                             assetModel: doc.string(forKey: "assetModel") ?? "General",
                             createdAt: doc.string(forKey: "createdAt") ?? "",
                             confirmedBy: (doc.array(forKey: "confirmedBy")?.toArray() as? [String]) ?? [],
                             disputedBy: (doc.array(forKey: "disputedBy")?.toArray() as? [String]) ?? [],
                             faultCode: doc.string(forKey: "faultCode"),
                             causeCategory: doc.string(forKey: "causeCategory"),
                             workOrder: doc.string(forKey: "workOrder"))
        }
    }

    // MARK: - Team memory: confirm, dispute, supersede

    /// Records that `technician` found the note worked (or didn't). A tech
    /// is in at most one of the two lists; voting the same way again
    /// withdraws the vote.
    func voteOnFieldNote(id: String, technician: String, worked: Bool) throws {
        guard let col = collections["fieldNotes"],
              let doc = try col.document(id: id)?.toMutable() else { return }
        var confirmed = (doc.array(forKey: "confirmedBy")?.toArray() as? [String]) ?? []
        var disputed = (doc.array(forKey: "disputedBy")?.toArray() as? [String]) ?? []
        let alreadyThisWay = worked ? confirmed.contains(technician) : disputed.contains(technician)
        confirmed.removeAll { $0 == technician }
        disputed.removeAll { $0 == technician }
        if !alreadyThisWay {
            if worked { confirmed.append(technician) } else { disputed.append(technician) }
        }
        doc.setArray(MutableArrayObject(data: confirmed), forKey: "confirmedBy")
        doc.setArray(MutableArrayObject(data: disputed), forKey: "disputedBy")
        try col.save(document: doc)
    }

    /// Marks `oldId` as replaced by `newId`: it drops out of search and
    /// counts, but stays in the database for the record.
    func supersedeFieldNote(_ oldId: String, by newId: String) throws {
        guard let col = collections["fieldNotes"],
              let doc = try col.document(id: oldId)?.toMutable() else { return }
        doc.setString(newId, forKey: "supersededBy")
        try col.save(document: doc)
    }

    /// Closest notes to a vector, for consolidation on write.
    func nearestFieldNotes(to vector: [Float], limit: Int = 3) -> [(note: FieldNote, distance: Double)] {
        let hits = (try? vectorSearchFieldNotes(queryVector: vector, limit: limit + 3)) ?? []
        let notes = Dictionary(uniqueKeysWithValues: fieldNotes(ids: hits.map(\.chunkId)).map { ($0.id, $0) })
        return hits.compactMap { hit in notes[hit.chunkId].map { ($0, hit.distance ?? 1) } }.prefix(limit).map { $0 }
    }

    // MARK: - Unit memory

    /// What has fixed `faultCode` on this model before, counted across the
    /// team's completed jobs and field notes.
    func experience(faultCode: String, assetModel: String) -> Experience? {
        ExperienceMemory.build(
            faultCode: faultCode, assetModel: assetModel,
            records: (try? serviceHistory(forAssetModel: assetModel)) ?? [],
            notes: (try? recentFieldNotes(forAssetModel: assetModel, limit: 100)) ?? [])
    }

    func allServiceRecords() throws -> [ServiceRecord] {
        try allCodable(ServiceRecord.self, in: "serviceHistory")
    }

    func saveServiceRecord(_ record: ServiceRecord) throws {
        try saveCodable(record, in: "serviceHistory")
    }

    /// Every service record for units of `model` (for team experience).
    func serviceHistory(forAssetModel model: String) throws -> [ServiceRecord] {
        let tags = Set(try allAssets().filter { $0.model == model }.map(\.assetTag))
        return try allCodable(ServiceRecord.self, in: "serviceHistory")
            .filter { tags.contains($0.assetTag) }
            .sorted { $0.date > $1.date }
    }

    func saveFieldNote(_ note: FieldNote, embedding: [Float]) throws {
        guard let col = collections["fieldNotes"] else { return }
        let doc = MutableDocument(id: note.id)
        doc.setString(note.text, forKey: "text")
        doc.setString(note.author, forKey: "author")
        doc.setString(note.assetModel, forKey: "assetModel")
        doc.setString(note.createdAt, forKey: "createdAt")
        if let v = note.faultCode { doc.setString(v, forKey: "faultCode") }
        if let v = note.causeCategory { doc.setString(v, forKey: "causeCategory") }
        if let v = note.workOrder { doc.setString(v, forKey: "workOrder") }
        if let v = note.supersedes { doc.setString(v, forKey: "supersedes") }
        let arr = MutableArrayObject()
        for v in embedding { arr.addFloat(v) }
        doc.setArray(arr, forKey: "embedding")
        try col.save(document: doc)
        print("[DatabaseManager] Saved field note by \(note.author): \(note.text.prefix(60))...")
    }

    func vectorSearch(queryVector: [Float], assetModel: String?, limit: Int = 5) throws -> [SearchResult] {
        guard let db = database else { return [] }

        let vectorArr = MutableArrayObject()
        for v in queryVector { vectorArr.addFloat(v) }

        // A WHERE clause combined with APPROX_VECTOR_DISTANCE makes the
        // planner reject the vector index on this engine build, so the
        // asset filter is applied in memory over an over-fetched pool.
        let fetchLimit = (assetModel?.isEmpty ?? true) ? limit : max(limit * 6, 30)
        let sql = """
            SELECT META().id, manualTitle, section, page, text, assetModel,
                   APPROX_VECTOR_DISTANCE(embedding, $queryVec, "cosine") AS distance
            FROM field.manualChunks
            ORDER BY APPROX_VECTOR_DISTANCE(embedding, $queryVec, "cosine")
            LIMIT \(fetchLimit)
        """

        let q = try db.createQuery(sql)
        let params = Parameters()
        _ = params.setArray(vectorArr, forName: "queryVec")
        q.parameters = params

        var results: [SearchResult] = []
        for row in try q.execute() {
            if let model = assetModel, !model.isEmpty,
               row.string(forKey: "assetModel") != model {
                continue
            }
            results.append(SearchResult(
                chunkId: row.string(forKey: "id") ?? "",
                manualTitle: row.string(forKey: "manualTitle") ?? "",
                section: row.string(forKey: "section") ?? "",
                page: row.int(forKey: "page"),
                text: row.string(forKey: "text") ?? "",
                distance: row.double(forKey: "distance")
            ))
            if results.count == limit { break }
        }
        return results
    }

    /// Full-text keyword search over chunk text. Catches exact tokens
    /// (fault codes, part numbers) that mean-pooled vectors dilute.
    func keywordSearch(_ queryText: String, assetModel: String?, limit: Int = 10) throws -> [SearchResult] {
        guard let db = database else { return [] }

        let tokens = SearchTokenizer.tokens(from: queryText)
        guard !tokens.isEmpty else { return [] }

        // Tokens are alphanumeric-only at this point, safe to inline.
        let match = tokens.joined(separator: " OR ")

        // Asset filter applied in memory (see vectorSearch).
        let fetchLimit = (assetModel?.isEmpty ?? true) ? limit : max(limit * 6, 30)
        let sql = """
            SELECT META(mc).id, mc.manualTitle, mc.section, mc.page, mc.text, mc.assetModel
            FROM field.manualChunks AS mc
            WHERE MATCH(mc.textIndex, '\(match)')
            ORDER BY RANK(mc.textIndex) DESC LIMIT \(fetchLimit)
        """

        // Fail soft: an FTS parse error (e.g. the engine's tokenizer
        // erasing a term we emitted) must degrade to vector-only
        // retrieval, not fail the whole question.
        do {
            let q = try db.createQuery(sql)

            var results: [SearchResult] = []
            for row in try q.execute() {
                if let model = assetModel, !model.isEmpty,
                   row.string(forKey: "assetModel") != model {
                    continue
                }
                results.append(SearchResult(
                    chunkId: row.string(forKey: "id") ?? "",
                    manualTitle: row.string(forKey: "manualTitle") ?? "",
                    section: row.string(forKey: "section") ?? "",
                    page: row.int(forKey: "page"),
                    text: row.string(forKey: "text") ?? "",
                    distance: nil
                ))
                if results.count == limit { break }
            }
            return results
        } catch {
            print("[DatabaseManager] FTS query failed (\(error)) - continuing with vector results only")
            return []
        }
    }

    /// Vector search over the shared field-notes collection. The
    /// embedding must be referenced unqualified (no collection alias):
    /// CBL matches the query expression against the index expression
    /// literally, and the index was created on "embedding".
    private func vectorSearchFieldNotes(queryVector: [Float], limit: Int = 3) throws -> [SearchResult] {
        guard let db = database, fieldNoteCount() > 0 else { return [] }
        let vectorArr = MutableArrayObject()
        for v in queryVector { vectorArr.addFloat(v) }
        // Over-fetch, then drop replaced notes in memory (see vectorSearch
        // on WHERE + APPROX_VECTOR_DISTANCE).
        let sql = """
            SELECT META().id, text, author, confirmedBy, disputedBy, supersededBy,
                   APPROX_VECTOR_DISTANCE(embedding, $queryVec, "cosine") AS distance
            FROM field.fieldNotes
            ORDER BY APPROX_VECTOR_DISTANCE(embedding, $queryVec, "cosine")
            LIMIT \(limit + 5)
        """
        do {
            let q = try db.createQuery(sql)
            let params = Parameters()
            _ = params.setArray(vectorArr, forName: "queryVec")
            q.parameters = params
            var results: [SearchResult] = []
            for row in try q.execute() where row.string(forKey: "supersededBy") == nil {
                let author = row.string(forKey: "author") ?? "another tech"
                let confirmed = Self.strings(row, "confirmedBy")
                let disputed = Self.strings(row, "disputedBy")
                // Team trust nudges ranking: each confirmation pulls a note
                // a little closer, each "didn't work" pushes it away.
                let raw = row.double(forKey: "distance")
                let adjusted = max(0, raw - 0.02 * Double(confirmed.count) + 0.04 * Double(disputed.count))
                results.append(SearchResult(
                    chunkId: row.string(forKey: "id") ?? "",
                    manualTitle: "Shared field note",
                    section: "Saved by \(author)",
                    page: 0,
                    text: row.string(forKey: "text") ?? "",
                    distance: adjusted,
                    fieldNoteAuthor: author,
                    noteConfirmedBy: confirmed,
                    noteDisputedBy: disputed
                ))
            }
            return Array(results.sorted { ($0.distance ?? 1) < ($1.distance ?? 1) }.prefix(limit))
        } catch {
            // Fail soft: a notes-search problem must not kill the question.
            print("[DatabaseManager] Field-note vector search failed (\(error)) - continuing with manuals only")
            return []
        }
    }

    /// FTS over field notes; fail-soft like the manuals FTS.
    private func keywordSearchFieldNotes(_ queryText: String, limit: Int = 3) throws -> [SearchResult] {
        guard let db = database, fieldNoteCount() > 0 else { return [] }
        let tokens = SearchTokenizer.tokens(from: queryText)
        guard !tokens.isEmpty else { return [] }
        let match = tokens.joined(separator: " OR ")
        let sql = """
            SELECT META(fn).id, fn.text, fn.author, fn.confirmedBy, fn.disputedBy, fn.supersededBy
            FROM field.fieldNotes AS fn
            WHERE MATCH(fn.notes_textIndex, '\(match)')
            ORDER BY RANK(fn.notes_textIndex) DESC LIMIT \(limit)
        """
        do {
            let q = try db.createQuery(sql)
            var results: [SearchResult] = []
            for row in try q.execute() where row.string(forKey: "supersededBy") == nil {
                let author = row.string(forKey: "author") ?? "another tech"
                results.append(SearchResult(
                    chunkId: row.string(forKey: "id") ?? "",
                    manualTitle: "Shared field note",
                    section: "Saved by \(author)",
                    page: 0,
                    text: row.string(forKey: "text") ?? "",
                    distance: nil,
                    fieldNoteAuthor: author,
                    noteConfirmedBy: Self.strings(row, "confirmedBy"),
                    noteDisputedBy: Self.strings(row, "disputedBy")
                ))
            }
            return results
        } catch {
            print("[DatabaseManager] Field-note FTS failed (\(error))")
            return []
        }
    }

    /// Runs vector and keyword search once, returns the union with each
    /// chunk's position in all three rankings (vector, FTS, hybrid RRF)
    /// so the UI can re-sort by mode without re-searching. Field notes
    /// are searched alongside the manuals and merged into both pools.
    /// `queryVector` is nil when Siri asks with the app closed and the
    /// embedding model isn't loaded: the ranking is then full text only.
    func rankedSearch(queryVector: [Float]?, queryText: String, assetModel: String?, poolSize: Int = 10) throws -> [RankedSearchResult] {
        var vectorResults = try queryVector.map { try vectorSearch(queryVector: $0, assetModel: assetModel, limit: poolSize) } ?? []
        let noteVectorResults = try queryVector.map { try vectorSearchFieldNotes(queryVector: $0) } ?? []
        if !noteVectorResults.isEmpty {
            // Cosine distances are comparable across collections: merge
            // and re-sort so a close note outranks distant chunks.
            vectorResults = Array((vectorResults + noteVectorResults)
                .sorted { ($0.distance ?? 1) < ($1.distance ?? 1) }
                .prefix(poolSize))
        }

        var keywordResults = try keywordSearch(queryText, assetModel: assetModel, limit: poolSize)
        let noteKeywordResults = try keywordSearchFieldNotes(queryText)
        if !noteKeywordResults.isEmpty {
            // FTS ranks are not comparable across collections; personal
            // notes are few and high-signal, so they lead the list.
            keywordResults = Array((noteKeywordResults + keywordResults).prefix(poolSize))
        }

        var byId: [String: SearchResult] = [:]
        var vectorRanks: [String: Int] = [:]
        var ftsRanks: [String: Int] = [:]
        var scores: [String: Double] = [:]
        // Small k makes fusion top-heavy: a #1 in either list (1/2 = 0.5)
        // outscores a chunk at mid-rank in both (e.g. #5+#5 = 0.33). The
        // textbook k=60 is tuned for large corpora; with 10-item pools it
        // buried exact-match winners at hybrid #4-6, where the small
        // on-device model attends to them unreliably.
        let k = 1.0

        for (i, r) in vectorResults.enumerated() {
            vectorRanks[r.chunkId] = i + 1
            scores[r.chunkId, default: 0] += 1.0 / (k + Double(i + 1))
            byId[r.chunkId] = r
        }
        for (i, r) in keywordResults.enumerated() {
            ftsRanks[r.chunkId] = i + 1
            scores[r.chunkId, default: 0] += 1.0 / (k + Double(i + 1))
            if byId[r.chunkId] == nil { byId[r.chunkId] = r }
        }

        var finalOrder = scores.sorted { $0.value > $1.value }.map(\.key)

        // RRF favors chunks present in BOTH lists: two mid-rank scores sum
        // higher than a single #1 score. For exact-identifier queries
        // (fault codes, part numbers) the right chunk is often #1 in FTS
        // only, and dual-listed near-misses crowd it out of the top 5
        // that reach the LLM. Guarantee each mode's #1 a top-5 seat.
        // Field notes get a guaranteed seat too. They are few, deliberately
        // written by a technician, and the whole point of the sharing story -
        // but RRF favors manual chunks that appear in BOTH lists, so a
        // matching note could land at hybrid #6+ and never reach the model at
        // all (it would show in the sources sheet and nowhere else).
        // ...unless the team has flagged it as not working more than it
        // has confirmed it.
        let bestNoteId = finalOrder.first {
            guard let r = byId[$0], r.isFieldNote else { return false }
            return r.noteConfirmedBy.count >= r.noteDisputedBy.count
        }

        var guaranteed: [String] = []
        for id in [keywordResults.first?.chunkId, vectorResults.first?.chunkId, bestNoteId].compactMap(\.self)
        where !guaranteed.contains(id) {
            guaranteed.append(id)
        }

        var promoted: [String] = []
        for id in guaranteed {
            if let idx = finalOrder.firstIndex(of: id), idx >= 5 {
                finalOrder.remove(at: idx)
                promoted.append(id)
            }
        }
        // Insert at ascending positions ending at 4, so every promoted item
        // lands inside the top 5 and later inserts cannot push earlier ones
        // back out (2 promotions -> 3,4; 3 promotions -> 2,3,4).
        let start = max(0, 5 - promoted.count)
        for (i, id) in promoted.enumerated() {
            finalOrder.insert(id, at: min(start + i, finalOrder.count))
        }

        return finalOrder.enumerated().compactMap { i, id in
            guard let result = byId[id] else { return nil }
            return RankedSearchResult(
                result: result,
                ftsRank: ftsRanks[id],
                vectorRank: vectorRanks[id],
                hybridRank: i + 1
            )
        }
    }

    // MARK: - Stats

    func totalDocumentCount() -> Int {
        collections.values.reduce(0) { $0 + Int($1.count) }
    }

    func getCollections() -> [Collection] {
        Self.collectionNames.compactMap { collections[$0] }
    }
}
