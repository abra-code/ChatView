// Sources/ChatView/Gtk/ChatGtkSignals.swift
//
// Swift closures for GObject signals and idle sources, and small helpers for widgets. A closure travels in a retained
// box as the handler's data, and GLib releases the box with the handler.

import CChatViewGtk
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@MainActor
private final class Handler {
    let run: @MainActor () -> Void
    init(_ run: @escaping @MainActor () -> Void) {
        self.run = run
    }
}

@MainActor
private final class TextHandler {
    let run: @MainActor (String) -> Void
    init(_ run: @escaping @MainActor (String) -> Void) {
        self.run = run
    }
}

@MainActor
private final class KeyHandler {
    let run: @MainActor (guint, GdkModifierType) -> Bool
    init(_ run: @escaping @MainActor (guint, GdkModifierType) -> Bool) {
        self.run = run
    }
}

private func runHandler(_ data: gpointer?) {
    guard let data else {
        return
    }
    let handler = Unmanaged<Handler>.fromOpaque(data).takeUnretainedValue()
    MainActor.assumeIsolated { handler.run() }
}

// A signal without arguments, such as "clicked" (object, user data).
private let signalTrampoline: @convention(c) (gpointer?, gpointer?) -> Void = { _, data in
    runHandler(data)
}

@MainActor
private final class FlagsHandler {
    let run: @MainActor (GtkStateFlags) -> Void
    init(_ run: @escaping @MainActor (GtkStateFlags) -> Void) {
        self.run = run
    }
}

// "notify" (object, the property's description, user data).
private let notifyTrampoline: @convention(c) (gpointer?, gpointer?, gpointer?) -> Void = { _, _, data in
    runHandler(data)
}

private let releaseWithClosure: @convention(c) (gpointer?, UnsafeMutablePointer<GClosure>?) -> Void = { data, _ in
    if let data {
        Unmanaged<Handler>.fromOpaque(data).release()
    }
}

private final class ShortcutHandler {
    let run: @MainActor () -> Bool
    init(_ run: @escaping @MainActor () -> Bool) { self.run = run }
}

@MainActor
enum ChatGtkSignals {
    /// Runs `run` at each `signal` of `object`, one that has no arguments, until the object goes or the handler with the
    /// returned id is disconnected.
    @discardableResult
    static func on(_ object: UnsafeMutableRawPointer, _ signal: String, flags: GConnectFlags = GConnectFlags(rawValue: 0),
                   _ run: @escaping @MainActor () -> Void) -> gulong {
        let data = Unmanaged.passRetained(Handler(run)).toOpaque()
        let id = g_signal_connect_data(object, signal, unsafeBitCast(signalTrampoline, to: GCallback.self), data,
                                       releaseWithClosure, flags)
        if id == 0 {
            // No such signal, which GLib has logged: nothing releases the box later.
            Unmanaged<Handler>.fromOpaque(data).release()
        }
        return id
    }

    /// Runs `run` after each change of a property of `object`.
    static func onNotify(_ object: UnsafeMutableRawPointer, _ property: String, _ run: @escaping @MainActor () -> Void) {
        g_signal_connect_data(object, "notify::" + property, unsafeBitCast(notifyTrampoline, to: GCallback.self),
                              Unmanaged.passRetained(Handler(run)).toOpaque(), releaseWithClosure, GConnectFlags(rawValue: 0))
    }

    /// The same as `on` for a signal with one string, such as a text view's "preedit-changed".
    static func onText(_ object: UnsafeMutableRawPointer, _ signal: String, _ run: @escaping @MainActor (String) -> Void) {
        let trampoline: @convention(c) (gpointer?, UnsafePointer<CChar>?, gpointer?) -> Void = { _, text, data in
            guard let data else {
                return
            }
            let handler = Unmanaged<TextHandler>.fromOpaque(data).takeUnretainedValue()
            let string = text.map { String(cString: $0) } ?? ""
            MainActor.assumeIsolated { handler.run(string) }
        }
        g_signal_connect_data(object, signal, unsafeBitCast(trampoline, to: GCallback.self),
                              Unmanaged.passRetained(TextHandler(run)).toOpaque(), { data, _ in
            if let data {
                Unmanaged<TextHandler>.fromOpaque(data).release()
            }
        }, GConnectFlags(rawValue: 0))
    }

    /// Runs `run` at each "activate" of an action that has a string for its parameter.
    static func onActivate(_ action: UnsafeMutableRawPointer, _ run: @escaping @MainActor (String) -> Void) {
        let trampoline: @convention(c) (gpointer?, OpaquePointer?, gpointer?) -> Void = { _, parameter, data in
            guard let parameter, let data else {
                return
            }
            let handler = Unmanaged<TextHandler>.fromOpaque(data).takeUnretainedValue()
            let string = String(cString: g_variant_get_string(parameter, nil))
            MainActor.assumeIsolated { handler.run(string) }
        }
        g_signal_connect_data(action, "activate", unsafeBitCast(trampoline, to: GCallback.self),
                              Unmanaged.passRetained(TextHandler(run)).toOpaque(), { data, _ in
            if let data {
                Unmanaged<TextHandler>.fromOpaque(data).release()
            }
        }, GConnectFlags(rawValue: 0))
    }

    /// Runs `run` at a GtkGestureClick's "pressed" or "released", which have a count and a place.
    static func onClick(_ gesture: UnsafeMutableRawPointer, _ signal: String, _ run: @escaping @MainActor () -> Void) {
        let trampoline: @convention(c) (gpointer?, gint, gdouble, gdouble, gpointer?) -> Void = { _, _, _, _, data in
            runHandler(data)
        }
        g_signal_connect_data(gesture, signal, unsafeBitCast(trampoline, to: GCallback.self),
                              Unmanaged.passRetained(Handler(run)).toOpaque(), releaseWithClosure, GConnectFlags(rawValue: 0))
    }

    /// The same for the "pressed" of a GtkGestureLongPress, which has a place.
    static func onLongPress(_ gesture: UnsafeMutableRawPointer, _ run: @escaping @MainActor () -> Void) {
        let trampoline: @convention(c) (gpointer?, gdouble, gdouble, gpointer?) -> Void = { _, _, _, data in
            runHandler(data)
        }
        g_signal_connect_data(gesture, "pressed", unsafeBitCast(trampoline, to: GCallback.self),
                              Unmanaged.passRetained(Handler(run)).toOpaque(), releaseWithClosure, GConnectFlags(rawValue: 0))
    }

    /// The same for "state-flags-changed", with the flags there were before.
    static func onFlags(_ object: UnsafeMutableRawPointer, _ signal: String, _ run: @escaping @MainActor (GtkStateFlags) -> Void) {
        let trampoline: @convention(c) (gpointer?, GtkStateFlags, gpointer?) -> Void = { _, flags, data in
            guard let data else {
                return
            }
            let handler = Unmanaged<FlagsHandler>.fromOpaque(data).takeUnretainedValue()
            MainActor.assumeIsolated { handler.run(flags) }
        }
        g_signal_connect_data(object, signal, unsafeBitCast(trampoline, to: GCallback.self),
                              Unmanaged.passRetained(FlagsHandler(run)).toOpaque(), { data, _ in
            if let data {
                Unmanaged<FlagsHandler>.fromOpaque(data).release()
            }
        }, GConnectFlags(rawValue: 0))
    }

    /// Runs `run` at each key a key controller gets. It says whether the key was used, so nobody else gets it.
    static func onKey(_ controller: UnsafeMutableRawPointer, _ run: @escaping @MainActor (guint, GdkModifierType) -> Bool) {
        let trampoline: @convention(c) (gpointer?, guint, guint, GdkModifierType, gpointer?) -> gboolean = { _, key, _, modifiers, data in
            guard let data else {
                return 0
            }
            let handler = Unmanaged<KeyHandler>.fromOpaque(data).takeUnretainedValue()
            return MainActor.assumeIsolated { handler.run(key, modifiers) } ? 1 : 0
        }
        g_signal_connect_data(controller, "key-pressed", unsafeBitCast(trampoline, to: GCallback.self),
                              Unmanaged.passRetained(KeyHandler(run)).toOpaque(), { data, _ in
            if let data {
                Unmanaged<KeyHandler>.fromOpaque(data).release()
            }
        }, GConnectFlags(rawValue: 0))
    }

    /// Runs `run` when the user presses `keys`, such as "<Control>f". It says whether they were used.
    static func addShortcut(_ keys: String, to controller: OpaquePointer, _ run: @escaping @MainActor () -> Bool) {
        let trampoline: @convention(c) (UnsafeMutablePointer<GtkWidget>?, OpaquePointer?, gpointer?) -> gboolean = { _, _, data in
            guard let data else {
                return 0
            }
            let handler = Unmanaged<ShortcutHandler>.fromOpaque(data).takeUnretainedValue()
            return MainActor.assumeIsolated { handler.run() } ? 1 : 0
        }
        let action = gtk_callback_action_new(trampoline, Unmanaged.passRetained(ShortcutHandler(run)).toOpaque(), { data in
            if let data {
                Unmanaged<ShortcutHandler>.fromOpaque(data).release()
            }
        })
        gtk_shortcut_controller_add_shortcut(controller, gtk_shortcut_new(gtk_shortcut_trigger_parse_string(keys), action))
    }

    /// Runs `run` once, on a later turn of the main loop.
    static func whenIdle(priority: Int32, _ run: @escaping @MainActor () -> Void) {
        g_idle_add_full(priority, { data in
            runHandler(data)
            return 0
        }, Unmanaged.passRetained(Handler(run)).toOpaque(), { data in
            if let data {
                Unmanaged<Handler>.fromOpaque(data).release()
            }
        })
    }

    /// Runs `run` once, that much later, unless the source it returns is removed before.
    static func after(milliseconds: guint, priority: Int32 = G_PRIORITY_DEFAULT, _ run: @escaping @MainActor () -> Void) -> guint {
        g_timeout_add_full(priority, milliseconds, { data in
            runHandler(data)
            return 0
        }, Unmanaged.passRetained(Handler(run)).toOpaque(), { data in
            if let data {
                Unmanaged<Handler>.fromOpaque(data).release()
            }
        })
    }
}

/// The pace of work that repeats and gets longer, such as showing an answer that grows: all of its text is parsed and
/// laid out each time. After each run comes a pause twice as long as the time the main thread was at work since, so a
/// long answer leaves it free most of the time. That time has GTK's layout in it, which comes after the run and is a
/// good part of the cost.
@MainActor
final class ChatGtkPace {
    private var latest: (@MainActor () -> Void)?
    private var timer: guint = 0
    /// The clocks at the start of the last run, in microseconds.
    private var last: (time: gint64, work: gint64)?

    /// However busy the main thread is with other things, a run waits no longer than this.
    private static let longest: gint64 = 1_000_000

    /// Runs `work` now, or when the pause is over. Then only the latest of those that came meanwhile runs.
    func run(_ work: @escaping @MainActor () -> Void) {
        latest = work
        if timer == 0 {
            runOrWait()
        }
    }

    /// Drops what waits.
    func cancel() {
        latest = nil
        if timer != 0 {
            g_source_remove(timer)
            timer = 0
        }
    }

    /// Drops what waits, and lets the next one run at once.
    func reset() {
        cancel()
        last = nil
    }

    isolated deinit {
        cancel()
    }

    private func runOrWait() {
        guard let work = latest else {
            return
        }
        let now = g_get_monotonic_time()
        if let last {
            let pauseEnd = last.time + min(3 * (Self.workTime() - last.work), Self.longest)
            if now < pauseEnd {
                timer = ChatGtkSignals.after(milliseconds: guint((pauseEnd - now) / 1000 + 1)) { [weak self] in
                    self?.timer = 0
                    self?.runOrWait()
                }
                return
            }
        }
        latest = nil
        last = (now, Self.workTime())
        work()
    }

    /// The processor time of this thread.
    private static func workTime() -> gint64 {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return gint64(time.tv_sec) * 1_000_000 + gint64(time.tv_nsec) / 1000
    }
}

@MainActor
extension UnsafeMutablePointer where Pointee == GtkWidget {
    /// The widget as one of its classes.
    func cast<Class>(to type: Class.Type) -> UnsafeMutablePointer<Class> {
        UnsafeMutableRawPointer(self).assumingMemoryBound(to: type)
    }

    /// Its role for assistive programs. To be set before the widget shows.
    func setRole(_ role: GtkAccessibleRole) {
        var value = GValue()
        g_value_init(&value, gtk_accessible_role_get_type())
        g_value_set_enum(&value, Int32(bitPattern: role.rawValue))
        g_object_set_property(UnsafeMutableRawPointer(self).assumingMemoryBound(to: GObject.self), "accessible-role", &value)
        g_value_unset(&value)
    }

    /// The name assistive programs read for it.
    func setAccessibleLabel(_ label: String) {
        setAccessible(GTK_ACCESSIBLE_PROPERTY_LABEL, label)
    }

    /// What they read after the name.
    func setAccessibleDescription(_ description: String) {
        setAccessible(GTK_ACCESSIBLE_PROPERTY_DESCRIPTION, description)
    }

    private func setAccessible(_ property: GtkAccessibleProperty, _ text: String) {
        var property = property
        var value = GValue()
        gtk_accessible_property_init_value(property, &value)
        g_value_set_string(&value, text)
        gtk_accessible_update_property_value(OpaquePointer(self), 1, &property, &value)
        g_value_unset(&value)
    }
}
