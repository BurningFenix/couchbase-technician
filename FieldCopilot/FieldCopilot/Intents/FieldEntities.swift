import AppIntents
import CoreSpotlight
import CoreTransferable
import SwiftUI

// The things Siri knows about: work orders, units and parts. Each is a
// Couchbase Lite document, and its id is the document id.
//
// Text with an `indexingKey` is copied into Apple's on-device search index,
// where it can go stale. So anything that changes during the day (status,
// next step, stock) is a `@DeferredProperty`, read from Couchbase Lite when
// Siri asks for it.

// MARK: - Work orders

struct JobEntity: IndexedEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Work Order"
    static let defaultQuery = JobQuery()

    let id: String
    @Property(title: "Work order number")
    var number: String
    @Property(title: "Job title")
    var name: String
    @Property(title: "Unit and its asset tag")
    var unit: String
    @Property(title: "Equipment model")
    var model: String
    @Property(title: "Site and building")
    var site: String
    @Property(title: "Priority: Emergency, High, Routine or Low")
    var priority: String
    @Property(title: "Reported problem", indexingKey: \.contentDescription)
    var reported: String

    @DeferredProperty(title: "Status right now")
    var status: String { get async throws { try await FieldTools.job(id).status } }
    @DeferredProperty(title: "Arrival window today")
    var window: String { get async throws { try await FieldTools.job(id).window } }
    @DeferredProperty(title: "Next checklist step")
    var nextStep: String { get async throws { try await FieldTools.job(id).nextStep?.text ?? "All steps done" } }

    init(_ job: Job) {
        id = job.id
        number = job.workOrderNumber
        name = job.title
        unit = "\(job.assetName) \(job.assetTag)"
        model = job.assetModel
        site = job.site
        priority = job.priority
        reported = job.reported
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(number) · \(unit)", image: .init(systemName: "wrench.and.screwdriver"))
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let a = defaultAttributeSet
        a.keywords = [number, unit, model, site, "job", "work order"]
        return a
    }
}

struct JobQuery: EntityStringQuery, IndexedEntityQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [JobEntity] {
        try FieldTools.database().allJobs().filter { identifiers.contains($0.id) }.map(JobEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [JobEntity] {
        let jobs = try FieldTools.database().allJobs()
        // Open jobs first: "the air handler job" means the one still to do.
        for list in [jobs.filter(\.isOpen), jobs] {
            let hits = FieldMatcher.best(string, in: list, names: { [$0.title, $0.workOrderNumber, $0.assetTag, $0.assetName] },
                                         details: { [$0.assetModel, $0.site, $0.priority, $0.reported] })
            if !hits.isEmpty { return hits.map(JobEntity.init) }
        }
        return []
    }

    @MainActor
    func suggestedEntities() async throws -> [JobEntity] { try FieldTools.openJobs().map(JobEntity.init) }

    func reindexEntities(for identifiers: [String], indexDescription: CSSearchableIndexDescription) async throws {
        await FieldIndex.rebuild()
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        await FieldIndex.rebuild()
    }
}

// MARK: - Units

struct AssetEntity: IndexedEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Equipment Unit"
    static let defaultQuery = AssetQuery()

    let id: String
    @Property(title: "Asset tag")
    var tag: String
    @Property(title: "Unit name")
    var name: String
    @Property(title: "Equipment model")
    var model: String
    @Property(title: "Location")
    var location: String
    @Property(title: "Specifications", indexingKey: \.contentDescription)
    var specs: String

    @DeferredProperty(title: "Condition right now")
    var condition: String { get async throws { try await AssetQuery.record(id).status } }
    @DeferredProperty(title: "Last service date")
    var lastService: String { get async throws { try await AssetQuery.record(id).lastService ?? "Unknown" } }

    init(_ asset: Asset) {
        id = asset.id
        tag = asset.assetTag
        name = asset.name
        model = asset.model
        location = asset.location
        let s = asset.specs
        specs = ([s.type, s.capacityTons.map { "\($0) tons" }, s.cfm.map { "\($0) CFM" }, s.refrigerant.map { "refrigerant \($0)" },
                  s.voltage, asset.serial.map { "serial \($0)" }, s.installedDate.map { "installed \($0)" }] as [String?])
            .compactMap(\.self).joined(separator: ", ")
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(tag) · \(model)", image: .init(systemName: "fanblades"))
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let a = defaultAttributeSet
        a.keywords = [tag, model, location, "unit", "equipment"]
        return a
    }
}

struct AssetQuery: EntityStringQuery, IndexedEntityQuery {
    @MainActor
    static func record(_ id: String) throws -> Asset {
        guard let asset = try FieldTools.database().allAssets().first(where: { $0.id == id }) else { throw FieldError.notFound("that unit") }
        return asset
    }

    @MainActor
    func entities(for identifiers: [String]) async throws -> [AssetEntity] {
        try FieldTools.database().allAssets().filter { identifiers.contains($0.id) }.map(AssetEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [AssetEntity] {
        FieldMatcher.best(string, in: try FieldTools.database().allAssets(), names: { [$0.assetTag, $0.name, $0.model] },
                          details: { [$0.location, $0.specs.type ?? "", $0.serial ?? ""] }).map(AssetEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [AssetEntity] { try FieldTools.database().allAssets().map(AssetEntity.init) }

    func reindexEntities(for identifiers: [String], indexDescription: CSSearchableIndexDescription) async throws {
        await FieldIndex.rebuild()
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        await FieldIndex.rebuild()
    }
}

// MARK: - Parts

struct PartEntity: IndexedEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Part"
    static let defaultQuery = PartQuery()

    let id: String
    @Property(title: "Part number")
    var number: String
    @Property(title: "Part description", indexingKey: \.contentDescription)
    var name: String

    @DeferredProperty(title: "Quantity on hand")
    var onHand: Int { get async throws { try await PartQuery.record(id).quantityOnHand } }
    @DeferredProperty(title: "Quantity in the warehouse")
    var inWarehouse: Int { get async throws { try await PartQuery.record(id).warehouseQty ?? 0 } }
    @DeferredProperty(title: "Shelf or bin")
    var bin: String { get async throws { try await PartQuery.record(id).binLocation } }

    init(_ part: Part) {
        id = part.id
        number = part.partNumber
        name = part.description
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(number)", image: .init(systemName: "shippingbox"))
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let a = defaultAttributeSet
        a.keywords = [number, "part", "stock"]
        return a
    }
}

struct PartQuery: EntityStringQuery, IndexedEntityQuery {
    @MainActor
    static func record(_ id: String) throws -> Part {
        guard let part = try FieldTools.database().allParts().first(where: { $0.id == id }) else { throw FieldError.notFound("that part") }
        return part
    }

    @MainActor
    func entities(for identifiers: [String]) async throws -> [PartEntity] {
        try FieldTools.database().allParts().filter { identifiers.contains($0.id) }.map(PartEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [PartEntity] {
        FieldMatcher.best(string, in: try FieldTools.database().allParts(), names: { [$0.partNumber, $0.description] },
                          details: { [$0.binLocation] }).map(PartEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [PartEntity] { try FieldTools.database().allParts().map(PartEntity.init) }

    func reindexEntities(for identifiers: [String], indexDescription: CSSearchableIndexDescription) async throws {
        await FieldIndex.rebuild()
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        await FieldIndex.rebuild()
    }
}

// MARK: - Same id on every device, and sharing as text

// Document ids stay the same when they sync, so Siri can carry "this job"
// from the iPhone to another device.
extension JobEntity: SyncableEntity {}
extension AssetEntity: SyncableEntity {}
extension PartEntity: SyncableEntity {}

/// "Text this job to BJ."
extension JobEntity: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: { job in "\(job.number): \(job.name). \(job.unit), \(job.site). \(job.reported)" })
    }
}

extension AssetEntity: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: { unit in "\(unit.name) \(unit.tag), \(unit.model). \(unit.location). \(unit.specs)" })
    }
}

extension PartEntity: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: { part in "\(part.name), part number \(part.number)" })
    }
}

// MARK: - What's on screen

extension View {
    /// Tells Siri which record a row shows, so "open the second one" works.
    func siriEntity(job id: String) -> some View { appEntityIdentifier(EntityIdentifier(for: JobEntity.self, identifier: id)) }
    func siriEntity(asset id: String) -> some View { appEntityIdentifier(EntityIdentifier(for: AssetEntity.self, identifier: id)) }
    func siriEntity(part id: String) -> some View { appEntityIdentifier(EntityIdentifier(for: PartEntity.self, identifier: id)) }

    /// The one thing a whole screen is about: "this job", "this unit".
    func siriFocus(job id: String) -> some View { siriFocus(EntityIdentifier(for: JobEntity.self, identifier: id)) }
    func siriFocus(asset id: String) -> some View { siriFocus(EntityIdentifier(for: AssetEntity.self, identifier: id)) }

    private func siriFocus(_ entity: EntityIdentifier) -> some View {
        userActivity("\(Bundle.main.bundleIdentifier ?? "FieldCopilot").viewing") { $0.appEntityIdentifier = entity }
    }
}

// MARK: - Apple's search index

/// Keeps Siri's and Spotlight's copy of the entities in step with Couchbase
/// Lite. Only the signed-in tech's work orders are in it.
@MainActor
enum FieldIndex {
    /// What was last indexed, so the clock's frequent saves cost nothing.
    private static var indexed: Int?
    /// Core Spotlight wants one change at a time.
    private static var last: Task<Void, Never>?

    /// Call after any change; does nothing when no indexed text changed.
    static func refresh() {
        guard let content = content(), content.signature != indexed else { return }
        indexed = content.signature
        let previous = last
        last = Task {
            await previous?.value
            do {
                // Local to each task: the class isn't Sendable.
                let index = CSSearchableIndex(name: "FieldCopilot", protectionClass: .completeUntilFirstUserAuthentication)
                // Cleared first, so a finished sync, a reset or the other
                // tech's jobs leave nothing behind.
                try await index.deleteAppEntities(ofType: JobEntity.self)
                try await index.deleteAppEntities(ofType: AssetEntity.self)
                try await index.deleteAppEntities(ofType: PartEntity.self)
                try await index.indexAppEntities(content.jobs)
                try await index.indexAppEntities(content.assets)
                try await index.indexAppEntities(content.parts)
                print("[FieldIndex] Indexed \(content.jobs.count) jobs, \(content.assets.count) units, \(content.parts.count) parts")
            } catch {
                print("[FieldIndex] Update failed: \(error)")
                indexed = nil  // try again at the next change
            }
        }
    }

    /// iOS lost its copy and asks for everything again.
    static func rebuild() async {
        indexed = nil
        refresh()
        await last?.value
    }

    /// nil when the database can't be read: that must not empty the index.
    private static func content() -> (jobs: [JobEntity], assets: [AssetEntity], parts: [PartEntity], signature: Int)? {
        guard let db = try? FieldTools.database(), let jobs = try? db.allJobs(),
              let assets = try? db.allAssets(), let parts = try? db.allParts() else { return nil }
        var hasher = Hasher()
        for j in jobs { hasher.combine([j.id, j.workOrderNumber, j.title, j.assetName, j.assetTag, j.assetModel, j.site, j.priority, j.reported]) }
        for a in assets { hasher.combine([a.id, a.assetTag, a.name, a.model, a.location]) }
        for p in parts { hasher.combine([p.id, p.partNumber, p.description]) }
        return (jobs.map(JobEntity.init), assets.map(AssetEntity.init), parts.map(PartEntity.init), hasher.finalize())
    }
}
