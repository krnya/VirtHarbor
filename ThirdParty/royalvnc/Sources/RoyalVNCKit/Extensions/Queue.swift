import Foundation

/// Shared by AppKit input callbacks and the connection's background send task.
final class Queue<Element> {
    private let lock = NSLock()
    private var elements: [Element] = []

    func enqueue(_ element: Element) {
        lock.withLock { elements.append(element) }
    }

    func dequeue() -> Element? {
        lock.withLock { elements.isEmpty ? nil : elements.removeFirst() }
    }

    func clear() {
        lock.withLock { elements.removeAll() }
    }
}
