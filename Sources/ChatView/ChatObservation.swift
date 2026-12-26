// Sources/ChatView/ChatObservation.swift
//
// How the store reports its changes, and what a host hands back for a channel it lets the store observe.
//
// On Apple platforms both are Combine's: the store is an ObservableObject with @Published properties, and
// ChatObservation is AnyCancellable. Linux and Windows have no Combine. There the same names stand for the
// types below, so the store's source is the same everywhere, and a view tracks what it reads with
// withObservationTracking.

import Observation
#if canImport(Combine)
import Combine

/// An observation of a host channel; it ends when cancelled or released. Combine's AnyCancellable on
/// Apple platforms.
public typealias ChatObservation = AnyCancellable
#else
@_spi(ChatViewHost) public typealias ObservableObject = ChatObservableObject
@_spi(ChatViewHost) public typealias Published = ChatPublished

/// An observation of a host channel; it ends when cancelled or released (AnyCancellable on Apple platforms).
public final class ChatObservation {
    private var onCancel: (() -> Void)?

    public init(_ cancel: @escaping () -> Void) {
        onCancel = cancel
    }

    deinit {
        cancel()
    }

    /// Ends the observation. Only the first call does anything.
    public func cancel() {
        let action = onCancel
        onCancel = nil
        action?()
    }

    /// Keeps the observation in a set, as AnyCancellable does: it lasts as long as the set holds it.
    public func store(in set: inout Set<ChatObservation>) {
        set.insert(self)
    }

    /// Keeps the observation at the end of a collection.
    public func store<Observations: RangeReplaceableCollection>(in collection: inout Observations)
    where Observations.Element == ChatObservation {
        collection.append(self)
    }
}

// Two observations are equal only when they are the same one.
extension ChatObservation: Hashable {
    public static func == (first: ChatObservation, second: ChatObservation) -> Bool {
        first === second
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}
#endif

/// The stand-in for ObservableObject. Built on every platform, so its tests run on a Mac too; the store
/// conforms to it only where there is no Combine.
@_spi(ChatViewHost) public protocol ChatObservableObject: AnyObject, Observable {}

/// The stand-in for @Published: a read is tracked by Swift Observation and a write is reported to it.
/// Like @Published, the report comes before the new value is stored, so an observer that reads the
/// property right then still sees the old one.
@propertyWrapper
@_spi(ChatViewHost) public struct ChatPublished<Value> {
    private var value: Value
    private let registrar = ObservationRegistrar()

    public init(wrappedValue: Value) {
        value = wrappedValue
    }

    @available(*, unavailable, message: "@ChatPublished works only in a class that is a ChatObservableObject")
    public var wrappedValue: Value {
        get { fatalError("unavailable") }
        set { fatalError("unavailable") }
    }

    // Reaching the owner takes this underscored form of the subscript; it is how @Published works too.
    public static subscript<Owner: ChatObservableObject>(
        _enclosingInstance owner: Owner,
        wrapped wrapped: ReferenceWritableKeyPath<Owner, Value>,
        storage storage: ReferenceWritableKeyPath<Owner, ChatPublished<Value>>
    ) -> Value {
        get {
            owner[keyPath: storage].registrar.access(owner, keyPath: wrapped)
            return owner[keyPath: storage].value
        }
        set {
            let registrar = owner[keyPath: storage].registrar
            registrar.withMutation(of: owner, keyPath: wrapped) {
                owner[keyPath: storage].value = newValue
            }
        }
    }
}
