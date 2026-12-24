// Sources/Network/SoupThread.swift
//
// The thread that libsoup runs on, with its own GMainContext and sessions. libsoup calls back on the thread that sent
// a request, through that thread's context. GTK's main loop is not used: a program without a window has none, and a
// busy window would hold up the stream.
//
// Who keeps what alive: the running thread holds this object, so the owner has to call `end()`. Each closure handed to
// GLib is in a box of its own, which GLib gives back exactly once.

#if os(Linux)

import CChatViewSoup
import Synchronization

/// What runs on the thread until it calls `remove`.
protocol SoupWork: AnyObject {
    /// Ends it soon. Called on the thread, when that ends.
    func abort()
}

package final class SoupThread: @unchecked Sendable {

    package enum Refusal {
        /// `end()` was called.
        case ended
        /// The system gave no thread.
        case noThread
    }

    private enum State {
        case idle, running, ended
    }

    private let context: OpaquePointer = g_main_context_new()
    private let timeout: UInt32
    private let state = Mutex(State.idle)

    // Below: only on the thread.
    private var loop: OpaquePointer?
    private var session: UnsafeMutablePointer<SoupSession>?
    private var directSession: UnsafeMutablePointer<SoupSession>?
    private var active: [ObjectIdentifier: any SoupWork] = [:]
    private var isEnding = false

    /// `timeout`: how long a connection may stay silent, in seconds.
    package init(timeout: UInt32) {
        self.timeout = timeout
    }

    deinit {
        g_main_context_unref(context)
    }

    /// Runs `work` on the thread, in the order of the calls, or says why not. The first call starts the thread.
    package func run(_ work: @escaping @Sendable () -> Void) -> Refusal? {
        // Posted under the lock, so nothing comes after the work that ends the thread.
        state.withLock { state in
            switch state {
            case .ended:
                return .ended
            case .idle:
                guard startThread() else {
                    return .noThread
                }
                state = .running
            case .running:
                break
            }
            post(work)
            return nil
        }
    }

    /// Cancels what still runs and then ends the thread and its sessions. Returns at once.
    package func end() {
        state.withLock { state in
            if state == .running {
                post { [self] in
                    isEnding = true
                    for work in active.values {
                        work.abort()
                    }
                    quitWhenDone()
                }
            }
            state = .ended
        }
    }

    // MARK: On the thread

    func add(_ work: any SoupWork) {
        active[ObjectIdentifier(work)] = work
    }

    func remove(_ work: any SoupWork) {
        active[ObjectIdentifier(work)] = nil
        quitWhenDone()
    }

    /// Runs `work` once nothing of the usual priority is waiting.
    func runWhenIdle(_ work: @escaping @Sendable () -> Void) {
        post(work, priority: G_PRIORITY_DEFAULT_IDLE)
    }

    /// GLib still owes everything active a callback, which comes only while the loop runs.
    private func quitWhenDone() {
        if isEnding, active.isEmpty {
            g_main_loop_quit(loop)
        }
    }

    /// The session for a host. One on this machine is reached without the system's proxy, which could not reach it.
    func session(forHost host: String) -> UnsafeMutablePointer<SoupSession> {
        if Self.isThisMachine(host) {
            if let directSession {
                return directSession
            }
            let made = makeSession()
            soup_session_set_proxy_resolver(made, nil)
            directSession = made
            return made
        }
        if let session {
            return session
        }
        let made = makeSession()
        session = made
        return made
    }

    private func makeSession() -> UnsafeMutablePointer<SoupSession> {
        let session = soup_session_new()!
        SoupLive.track(session)
        soup_session_set_timeout(session, timeout)
        // Some servers refuse a request without one. The space makes libsoup add its own name.
        soup_session_set_user_agent(session, "ChatView ")
        return session
    }

    static func isThisMachine(_ host: String) -> Bool {
        let name = host.lowercased()
        // "localhost." is the same name. "127.0.0.1." is not an address: it is looked up as a name.
        let withoutRootDot = name.hasSuffix(".") ? String(name.dropLast()) : name
        if withoutRootDot == "localhost" || withoutRootDot.hasSuffix(".localhost") {
            return true
        }
        guard let address = g_inet_address_new_from_string(name) else {
            return false
        }
        defer {
            g_object_unref(address)
        }
        if g_inet_address_get_is_loopback(address) != 0 {
            return true
        }
        // An IPv4 address written as IPv6, such as ::ffff:127.0.0.1.
        let bytes = UnsafeBufferPointer(start: g_inet_address_to_bytes(address), count: Int(g_inet_address_get_native_size(address)))
        return bytes.count == 16 && bytes[..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF && bytes[12] == 127
    }

    private func main() {
        g_main_context_push_thread_default(context)
        loop = g_main_loop_new(context, 0)
        g_main_loop_run(loop)
        for session in [session, directSession] {
            if let session {
                soup_session_abort(session)
                g_object_unref(session)
            }
        }
        session = nil
        directSession = nil
        // What closing the connections has left to do.
        while g_main_context_iteration(context, 0) != 0 {}
        g_main_loop_unref(loop)
        loop = nil
        g_main_context_pop_thread_default(context)
    }

    // MARK: Starting and posting

    private func startThread() -> Bool {
        let retained = Unmanaged.passRetained(self)
        let thread = g_thread_try_new("chatview-http", { data in
            Unmanaged<SoupThread>.fromOpaque(data!).takeRetainedValue().main()
            return nil
        }, retained.toOpaque(), nil)
        guard let thread else {
            retained.release()
            return false
        }
        g_thread_unref(thread)   // nobody waits for it
        return true
    }

    /// Not g_main_context_invoke: before the thread runs its loop, that would run the work on the caller's thread.
    private func post(_ work: @escaping @Sendable () -> Void, priority: Int32 = G_PRIORITY_DEFAULT) {
        let source = g_idle_source_new()!
        g_source_set_priority(source, priority)
        g_source_set_callback(source, { data in
            Unmanaged<SoupBox<Void>>.fromOpaque(data!).takeUnretainedValue().run(())
            return 0   // once
        }, SoupBox { work() }.retainedPointer, { data in
            // GLib calls this when it lets go of the source, whether it ran or not.
            Unmanaged<SoupBox<Void>>.fromOpaque(data!).release()
        })
        g_source_attach(source, context)
        g_source_unref(source)
    }
}

/// A closure for a C callback.
final class SoupBox<Argument> {
    let run: (Argument) -> Void

    init(_ run: @escaping (Argument) -> Void) {
        self.run = run
        SoupLive.add(1)
    }

    deinit {
        SoupLive.add(-1)
    }

    /// Retained for the callback, which has to release it.
    var retainedPointer: gpointer {
        Unmanaged.passRetained(self).toOpaque()
    }
}

/// The callback of a GIO call, which GIO makes exactly once for each call. Its data is a SoupBox.
let soupReady: @convention(c) (UnsafeMutablePointer<GObject>?, OpaquePointer?, gpointer?) -> Void = { _, result, data in
    Unmanaged<SoupBox<OpaquePointer?>>.fromOpaque(data!).takeRetainedValue().run(result)
}

/// Counts what has to be released: the boxes, the requests and the GLib objects. For the tests, in debug builds only.
package enum SoupLive {
    #if DEBUG
    private static let live = Mutex(0)

    package static var count: Int {
        live.withLock { $0 }
    }
    #endif

    static func add(_ change: Int) {
        #if DEBUG
        live.withLock { $0 += change }
        #endif
    }

    static func track(_ object: UnsafeMutableRawPointer) {
        #if DEBUG
        add(1)
        g_object_weak_ref(object.assumingMemoryBound(to: GObject.self), { _, _ in SoupLive.add(-1) }, nil)
        #endif
    }
}

#endif
