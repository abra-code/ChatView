// Sources/ChatView/Gtk/ChatGtkStyle.swift
//
// The view's CSS classes, and the one provider that draws them. Colors are libadwaita's variables, each with a value
// for a program that uses GTK alone. A text's color is mixed with the text color around it, which makes it darker in a
// light window and lighter in a dark one. The hues libadwaita has no variable for are ActionUI's variables, with the same
// kind of value.

import CChatViewGtk

@MainActor
enum ChatGtkStyle {
    static let transcript = "chatview-transcript"
    static let card = "chatview-card"
    static let caption = "chatview-caption"
    static let secondary = "chatview-secondary"
    static let error = "chatview-error"
    static let success = "chatview-success"
    static let thought = "chatview-thought"
    static let tool = "chatview-tool"
    static let toolTitle = "chatview-tool-title"
    static let code = "chatview-code"
    static let picture = "chatview-picture"
    /// A picture's place while there is no picture.
    static let emptyPicture = "chatview-picture-empty"
    static let pictureNote = "chatview-picture-note"
    static let permission = "chatview-permission"
    static let plan = "chatview-plan"
    static let planPending = "chatview-plan-pending"
    static let planDone = "chatview-plan-done"
    static let commands = "chatview-commands"
    static let commandName = "chatview-command-name"
    static let moreCommands = "chatview-commands-more"
    static let composer = "chatview-composer"
    static let statusLine = "chatview-status-line"
    static let contextDot = "chatview-context"
    static let contextSynced = "chatview-context-synced"
    static let contextPending = "chatview-context-pending"
    static let field = "chatview-field"
    static let day = "chatview-day"
    static let bubble = "chatview-bubble"
    /// The row of a bubble that the user has sent.
    static let own = "chatview-own"
    static let deleted = "chatview-deleted"
    static let avatar = "chatview-avatar"
    static let read = "chatview-read"
    static let retry = "chatview-retry"
    /// The bubble of a picture with its caption.
    static let captioned = "chatview-captioned"
    static let file = "chatview-file"
    static let cancel = "chatview-cancel"
    static let loading = "chatview-loading"
    static let reactions = "chatview-reactions"
    static let ownReaction = "chatview-own-reaction"
    static let quote = "chatview-quote"
    static let quoteSender = "chatview-quote-sender"
    static let highlighted = "chatview-highlighted"
    static let quickReactions = "chatview-quick-reactions"
    static let composerBar = "chatview-composer-bar"
    static let question = "chatview-question"
    static let typing = "chatview-typing"
    static let typingDot = "chatview-typing-dot"

    /// The class of a tint token (the SwiftUI view's ChatTint has the same tokens). An unknown one is "secondary".
    static func tint(_ token: String) -> String {
        let name = token.lowercased()
        return "chatview-tint-" + (tints[name] == nil ? "secondary" : name)
    }

    /// The class of the disc behind initials.
    static func disc(_ token: String) -> String {
        "chatview-disc-" + token
    }

    /// The ground of a reaction. It lies over a bubble and over the window, so nothing may shine through.
    private static func chip(_ part: Double, of color: String = "currentColor") -> String {
        "color-mix(in srgb, \(color) \(Int(part * 100))%, var(--window-bg-color, @theme_bg_color))"
    }

    private static let quiet = "alpha(currentColor, 0.55)"
    private static let tints: [String: String] = [
        "accent": "var(--accent-color, #0461be)",
        "primary": "currentColor",
        "secondary": quiet,
        "tertiary": quiet,
        "red": "var(--red-3, #e01b24)",
        "orange": "var(--orange-3, #ff7800)",
        "yellow": "var(--yellow-3, #f6d32d)",
        "green": "var(--green-4, #2ec27e)",
        "blue": "var(--blue-3, #3584e4)",
        "purple": "var(--purple-3, #9141ac)",
        "mint": "var(--actionui-mint, #00c8b3)",
        "teal": "var(--actionui-teal, #00c3d0)",
        "indigo": "var(--actionui-indigo, #6155f5)",
        "pink": "var(--actionui-pink, #ff2d55)",
        "gray": "var(--actionui-gray, #8e8e93)",
        "grey": "var(--actionui-gray, #8e8e93)",
    ]

    /// A text of the view that wraps.
    static func label(_ text: String, classes: [String]) -> UnsafeMutablePointer<GtkWidget> {
        let label = gtk_label_new(text)!
        gtk_label_set_xalign(OpaquePointer(label), 0)
        gtk_label_set_wrap(OpaquePointer(label), 1)
        gtk_label_set_wrap_mode(OpaquePointer(label), PANGO_WRAP_WORD_CHAR)
        for name in classes {
            gtk_widget_add_css_class(label, name)
        }
        return label
    }

    private static var isInstalled = false

    static func install() {
        guard !isInstalled, let display = gdk_display_get_default(), let provider = gtk_css_provider_new() else {
            return
        }
        isInstalled = true
        let cards = tints.keys.sorted().map { name in
            """
            .\(card).chatview-tint-\(name) { background-color: alpha(\(tints[name]!), 0.12); }
            .\(bubble).chatview-tint-\(name) { background-color: alpha(\(tints[name]!), 0.22); }
            .\(disc(name)) { background-color: alpha(\(tints[name]!), 0.25);
                color: color-mix(in srgb, \(tints[name]!) 70%, currentColor); }
            """
        }
        gtk_css_provider_load_from_string(provider, """
            .\(transcript) { padding: 12px; }
            .\(card) { border-radius: 12px; padding: 12px; }
            .\(tool) { border: 1px solid alpha(currentColor, 0.12); border-radius: 12px; padding: 9px;
                background-color: alpha(currentColor, 0.05); }
            .\(toolTitle) { font-weight: 500; }
            .\(code) { font-family: monospace; }
            .\(thought) { opacity: 0.75; }
            .\(transcript) textview, .\(transcript) textview > text { background: none; }
            .\(picture), .\(picture) + button { border-radius: 10px; }
            .\(emptyPicture) { background-color: alpha(currentColor, 0.12); }
            .\(picture) + button { padding: 0; font-weight: normal; }
            .\(pictureNote) { padding: 12px; }
            .\(caption) { font-size: 82%; }
            .\(secondary) { color: \(quiet); }
            .\(error) { color: var(--error-color, color-mix(in srgb, #e01b24 50%, currentColor)); }
            .\(success) { color: var(--success-color, color-mix(in srgb, #2ec27e 60%, currentColor)); }
            .\(permission) { padding: 12px; border-top: 1px solid alpha(currentColor, 0.12);
                background-color: alpha(currentColor, 0.05); }
            .\(permission) flowboxchild { padding: 0; }
            .\(plan) { padding: 6px 12px; border-bottom: 1px solid alpha(currentColor, 0.12); }
            .\(planPending) { min-width: 10px; min-height: 10px; margin: 2px; border: 1px solid \(quiet); border-radius: 50%; }
            .\(planDone) { color: \(quiet); text-decoration: line-through; }
            .\(commands) { border-top: 1px solid alpha(currentColor, 0.12); }
            .\(commands) button { padding: 5px 12px; min-height: 0; border-radius: 0; }
            .\(commandName) { font-family: monospace; font-weight: 500; }
            .\(commands) button .\(secondary) { font-size: 82%; font-weight: normal; }
            .\(moreCommands) { padding: 3px 12px 5px 12px; }
            .\(statusLine) { padding: 4px 12px; border-top: 1px solid alpha(currentColor, 0.12); }
            .\(statusLine) menubutton > button { padding: 0 4px; margin: 0 -4px; min-height: 20px; font-weight: normal; }
            .\(contextDot) { min-width: 7px; min-height: 7px; border-radius: 50%; background-color: \(quiet); }
            .\(contextSynced) { background-color: \(tints["green"]!); }
            .\(contextPending) { background-color: \(tints["orange"]!); }
            .\(composer) { padding: 6px 12px 12px 12px; }
            .\(field) { background-color: alpha(currentColor, 0.1); border-radius: 6px;
                outline: 0 solid transparent; outline-offset: 2px; }
            .\(field):focus-within { outline: 2px solid alpha(var(--accent-color, #3584e4), 0.5); outline-offset: -2px; }
            .\(field) > textview, .\(field) > textview > text { background: none; }
            .\(field):disabled { opacity: 0.5; }
            .\(day) { padding: 3px 10px; margin: 6px 0; border-radius: 99px; font-weight: 500;
                background-color: alpha(currentColor, 0.08); }
            .\(bubble) { border-radius: 14px; padding: 7px 10px; background-color: alpha(currentColor, 0.1); }
            .\(bubble).\(captioned) { padding: 0; }
            .\(captioned) > box:last-child { padding: 7px 10px; }
            .\(captioned) .\(picture) { border-radius: 0; }
            .\(bubble).\(file) { min-width: 160px; }
            .\(cancel) { min-width: 20px; min-height: 20px; padding: 0; }
            .\(deleted) { font-style: italic; }
            .\(loading) { padding: 6px 0; }
            .\(reactions) button { padding: 1px 7px; min-width: 0; min-height: 22px; border: none; border-radius: 99px; box-shadow: none;
                font-size: 90%; font-weight: normal; color: inherit; background: \(chip(0.12)); }
            .\(reactions) button:hover { background: \(chip(0.2)); }
            .\(reactions) button.\(ownReaction) { background: \(chip(0.35, of: "var(--accent-color, #3584e4)")); }
            .\(quickReactions) button { padding: 0; min-width: 34px; min-height: 34px; font-weight: normal; font-size: 120%; }
            .\(quickReactions) button.\(ownReaction) { background: alpha(var(--accent-color, #3584e4), 0.35); }
            .\(question) { padding: 30px 30px 24px 30px; min-width: 260px; }
            .\(composerBar) { padding: 4px 4px 4px 10px; border-radius: 8px; background: alpha(currentColor, 0.08); }
            .\(quote) { padding: 1px 6px; margin: 1px 0; min-height: 0; border-radius: 3px; border-left: 3px solid alpha(var(--accent-color, #3584e4), 0.6);
                font-size: 82%; font-weight: normal; color: \(quiet); }
            .\(quote):dir(rtl) { border-left: none; border-right: 3px solid alpha(var(--accent-color, #3584e4), 0.6); }
            .\(quoteSender) { font-weight: 600; }
            .\(highlighted) { outline: 2px solid var(--accent-color, #3584e4); outline-offset: -2px; }
            .\(typing) { padding: 9px 12px; }
            @keyframes chatview-typing { 0% { opacity: 1; } 33% { opacity: 1; } 34% { opacity: 0.3; } 100% { opacity: 0.3; } }
            .\(typingDot) { min-width: 6px; min-height: 6px; border-radius: 50%; background-color: \(quiet); opacity: 0.3;
                animation: chatview-typing 1.05s linear infinite; }
            .\(typingDot):nth-child(2) { animation-delay: 0.35s; }
            .\(typingDot):nth-child(3) { animation-delay: 0.7s; }
            .\(avatar) { border-radius: 50%; font-size: 75%; font-weight: 600; }
            .\(read) { color: var(--accent-color, color-mix(in srgb, #3584e4 60%, currentColor)); }
            .\(retry) { padding: 0 4px; margin: 0 -4px; min-height: 20px; font-weight: normal; }
            \(cards.joined(separator: "\n"))
            """)
        gtk_style_context_add_provider_for_display(display, OpaquePointer(provider),
                                                   guint(GTK_STYLE_PROVIDER_PRIORITY_APPLICATION))
        g_object_unref(UnsafeMutableRawPointer(provider))
    }
}
