// Sources/ChatView/Gtk/ChatGtkSignals.swift
//
// Swift closures for GObject signals and idle sources, and small helpers for widgets. A closure travels in a retained
// box as the handler's data, and GLib releases the box with the handler.

import CChatViewGtk

@MainActor
private final class Handler {
    let run: @MainActor () -> Void
    init(_ run: @escaping @MainActor () -> Void) {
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

private let releaseWithClosure: @convention(c) (gpointer?, UnsafeMutablePointer<GClosure>?) -> Void = { data, _ in
    if let data {
        Unmanaged<Handler>.fromOpaque(data).release()
    }
}

@MainActor
enum ChatGtkSignals {
    /// Runs `run` at each `signal` of `object`, one that has no arguments, until the object goes.
    static func on(_ object: UnsafeMutableRawPointer, _ signal: String, _ run: @escaping @MainActor () -> Void) {
        let data = Unmanaged.passRetained(Handler(run)).toOpaque()
        let id = g_signal_connect_data(object, signal, unsafeBitCast(signalTrampoline, to: GCallback.self), data,
                                       releaseWithClosure, GConnectFlags(rawValue: 0))
        if id == 0 {
            // No such signal, which GLib has logged: nothing releases the box later.
            Unmanaged<Handler>.fromOpaque(data).release()
        }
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
        var property = GTK_ACCESSIBLE_PROPERTY_LABEL
        var value = GValue()
        gtk_accessible_property_init_value(property, &value)
        g_value_set_string(&value, label)
        gtk_accessible_update_property_value(OpaquePointer(self), 1, &property, &value)
        g_value_unset(&value)
    }
}
