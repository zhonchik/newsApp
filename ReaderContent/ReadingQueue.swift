import Foundation

public enum ReadingQueue {
    /// Retain the reader's sequence even when read status changes the library sort.
    /// Keep temporarily absent keys so partial cloud snapshots cannot reorder them.
    public static func preservingOrder<T>(_ items: [T], key: (T) -> String,
                                         order: inout [String]) -> [T] {
        var known = Set(order)
        var byKey: [String: T] = [:]
        for item in items {
            let id = key(item)
            if byKey[id] == nil { byKey[id] = item }
            if known.insert(id).inserted { order.append(id) }
        }
        return order.compactMap { byKey[$0] }
    }

    public static func ordered<T>(_ items: [T], isRead: (T) -> Bool, readPosition: (T) -> Int, queuePosition: (T) -> Int) -> [T] {
        // Read each model's sort keys once, then compare plain values.
        items.enumerated().map { offset, item in
            let read = isRead(item)
            return (element: item, offset: offset, read: read,
                    position: read ? readPosition(item) : queuePosition(item))
        }.sorted { left, right in
            if left.read != right.read { return left.read }
            return left.position == right.position
                ? left.offset < right.offset : left.position < right.position
        }.map(\.element)
    }
}
