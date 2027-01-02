import Foundation

public enum ReadingQueue {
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
