import Foundation
import SwiftData

/// Reads and retires the outbox (spec §6).
///
/// The repositories append items in the same transaction as the mutation they describe (§6
/// step 2); this is the other end — what the engine drains.
///
/// **The outbox records intent, not a snapshot.** `OutboxItem.payloadJSON` exists in the §5.1
/// schema but M1 writes it empty, and the engine reads the entity's *current* state at drain
/// time instead. That's the better half of the trade: a snapshot taken at enqueue time goes
/// stale the moment the user edits again, and you end up pushing a value the user already
/// replaced. Reading live state also makes coalescing correct — see `pending(coalesced:)`.
@MainActor
final class OutboxRepository: Repository {

    /// FIFO by `createdAt` (§6 step 4).
    func pending(limit: Int? = nil) throws -> [OutboxItem] {
        var descriptor = FetchDescriptor<OutboxItem>(
            sortBy: [SortDescriptor(\.createdAt, order: .forward)]
        )
        if let limit { descriptor.fetchLimit = limit }
        return try context.fetch(descriptor)
    }

    /// FIFO, but with at most one item per entity.
    ///
    /// Editing an entry five times offline queues five upserts for the same row. Since the push
    /// reads live state, all five would send identical bytes — so we keep the newest and drop
    /// the rest. A delete always supersedes any upsert queued before it, whatever the order.
    ///
    /// Ordering across *different* entities is preserved: each survivor keeps the position of
    /// the entity's earliest queued item, so a dog still pushes before the entry that points at
    /// it, and the FIFO guarantee §6 asks for holds where it actually matters.
    func pendingCoalesced() throws -> [CoalescedItem] {
        let items = try pending()
        var byEntity: [Key: CoalescedItem] = [:]
        var order: [Key] = []

        for item in items {
            let key = Key(entityType: item.entityTypeValue, entityId: item.entityId)
            if var found = byEntity[key] {
                found.superseded.append(item)
                // Last write wins within an entity, and a delete is absorbing.
                if found.operation != .delete {
                    found.operation = item.operationValue
                }
                found.attemptCount = max(found.attemptCount, item.attemptCount)
                found.lastAttemptAt = [found.lastAttemptAt, item.lastAttemptAt].compactMap { $0 }.max()
                byEntity[key] = found
            } else {
                order.append(key)
                byEntity[key] = CoalescedItem(
                    entityType: key.entityType,
                    entityId: key.entityId,
                    operation: item.operationValue,
                    attemptCount: item.attemptCount,
                    lastAttemptAt: item.lastAttemptAt,
                    representative: item,
                    superseded: []
                )
            }
        }

        return order.compactMap { byEntity[$0] }
    }

    /// Drops the item and everything it absorbed — the push covered all of them.
    func retire(_ item: CoalescedItem) throws {
        context.delete(item.representative)
        for superseded in item.superseded { context.delete(superseded) }
        try save()
    }

    /// Records a failed attempt so backoff can space the next one (§6 step 6).
    func recordFailure(_ item: CoalescedItem, error: any Error, now: Date = .now) throws {
        item.representative.attemptCount += 1
        item.representative.lastAttemptAt = now
        item.representative.lastError = error.localizedDescription
        try save()
    }

    /// Items that have given up, for Settings' "3 items failed to sync · Retry" (§6).
    func failedCount() throws -> Int {
        let max = Backoff.maxAttempts
        let descriptor = FetchDescriptor<OutboxItem>(
            predicate: #Predicate { $0.attemptCount >= max }
        )
        return try context.fetchCount(descriptor)
    }

    /// The Retry action: clears the backoff state so the next drain picks them up again.
    func resetFailures() throws {
        for item in try pending() where item.attemptCount > 0 {
            item.attemptCount = 0
            item.lastAttemptAt = nil
            item.lastError = nil
        }
        try save()
    }

    private struct Key: Hashable {
        let entityType: SyncEntityType
        let entityId: String
    }
}

/// One entity's worth of pending work, after coalescing.
struct CoalescedItem {
    let entityType: SyncEntityType
    let entityId: String
    var operation: SyncOperation
    var attemptCount: Int
    var lastAttemptAt: Date?
    /// The row that carries the retry bookkeeping.
    let representative: OutboxItem
    /// Rows this one absorbed; retired together with it.
    var superseded: [OutboxItem]
}

extension OutboxItem {
    var entityTypeValue: SyncEntityType {
        SyncEntityType(rawValue: entityType) ?? .entry
    }

    var operationValue: SyncOperation {
        SyncOperation(rawValue: operation) ?? .upsert
    }
}
