// swift-tools-version: 6.0
//
// ChatView - a standalone, transport-pluggable chat component for SwiftUI (macOS / iOS /
// visionOS). A transcript above a composer; a ChatTransport (the only layer that knows a
// wire protocol) emits normalized ChatEvents and accepts normalized ChatCommands, the
// store routes them onto the transcript and the agentic surfaces (thoughts, tool cards,
// permission gate, plan panel, session status), and the same view backs AI-agent chat and
// person-to-person / group chat. Built-in transports: `local` (scripted echo / markdown /
// agentic demo) and `local-p2p` (scripted person-to-person / group demo). Separate
// products add `acp` (Agent Client Protocol subprocess, macOS) and `openai-sse`
// (OpenAI-compatible /v1/chat/completions streaming), plus `acp-remote` (an ACP agent hosted
// on ANOTHER machine, reached over a WebSocket - the one agentic transport that runs on iOS,
// since it owns no subprocess). Its server half, `chatview-acp-bridge`, is an executable in
// this package. Extracted from the ActionUI ActionUIChat add-on, which now wraps this package
// as its `Chat` element.

// On Linux and Windows the ChatView module holds everything but the SwiftUI view: the model, the configuration,
// the store, the search and the two scripted transports, over FoundationEssentials only. On Linux it has a GTK 4 view
// too (Gtk/: ChatGtkView). On Windows a host draws them, with the interface marked @_spi(ChatViewHost). It is for such a
// view only, and changes without notice.
// The ChatViewOpenAI and ChatViewACP products are on both too, the second with acp-remote only. On Linux they use
// libsoup 3: building them needs its development package, and https and wss need glib-networking when they run. The core
// needs neither. On Windows they use WinHTTP, a part of the system.

import PackageDescription

// What a view outside this package uses: @_spi(ChatViewHost).
let hostTests: Target = .testTarget(name: "ChatViewHostTests", dependencies: ["ChatView"], path: "Tests/HostTests")

#if os(Linux) || os(Windows)
let openAITests: Target = .testTarget(
    name: "ChatViewOpenAITests",
    dependencies: ["ChatViewOpenAI", "ChatViewNetwork", "ChatViewLoopback", "ChatView"],
    path: "Tests/OpenAITests",
    exclude: [   // over URLSession
        "OpenAITransportTests.swift",
        "StubURLProtocol.swift",
    ]
)
let acpTests: Target = .testTarget(
    name: "ChatViewACPTests",
    dependencies: ["ChatViewACP", "ChatViewNetwork", "ChatViewLoopback", "ChatView"],
    path: "Tests/ACPTests"
)
#if os(Linux)
// GTK 4's C API, for the view. RichText needs GTK as well.
let viewTargets: [Target] = [.systemLibrary(name: "CChatViewGtk", pkgConfig: "gtk4")]
let viewDependencies: [Target.Dependency] = [
    "CChatViewGtk",
    .product(name: "DiffView", package: "DiffView"),
    .product(name: "AsyncImageCache", package: "AsyncImageCache"),
]
let viewPackages: [Package.Dependency] = [
    // The changes of a file in a tool card. It has had a GTK view since 0.2.0.
    .package(url: "https://github.com/abra-code/DiffView", from: "0.3.2"),
    // The pictures that are messages of their own. RichText requires this version too.
    .package(url: "https://github.com/abra-code/AsyncImageCache", from: "0.2.8"),
]
let otherPlatformsView: [String] = []
let transportProducts: [Product] = [
    .library(name: "ChatViewACP", targets: ["ChatViewACP"]),
    .library(name: "ChatViewOpenAI", targets: ["ChatViewOpenAI"]),
]
let transportTargets: [Target] = [
    // libsoup 3's C API. Linked dynamically.
    .systemLibrary(name: "CChatViewSoup", path: "Sources/CChatViewSoup", pkgConfig: "libsoup-3.0"),
    // libsoup on a thread of its own, for the network transports.
    .target(name: "ChatViewNetwork", dependencies: ["CChatViewSoup"], path: "Sources/Network"),
    .target(name: "ChatViewACP", dependencies: ["ChatView", "ChatViewNetwork"], path: "Sources/ACP"),
    .target(name: "ChatViewOpenAI", dependencies: ["ChatView", "ChatViewNetwork"], path: "Sources/OpenAI"),
    // The server for the tests of the two.
    .target(name: "ChatViewLoopback", path: "Tests/Loopback"),
    acpTests,
    openAITests,
]
#else
let viewTargets: [Target] = []
let viewDependencies: [Target.Dependency] = [
    .product(name: "DiffView", package: "DiffView"),
    .product(name: "AsyncImageCache", package: "AsyncImageCache"),
]
let viewPackages: [Package.Dependency] = [
    // How the changes of a file are worked out, for the permission card. The host draws them.
    .package(url: "https://github.com/abra-code/DiffView", from: "0.3.2"),
    // Whether a picture is in the cache, so it shows without a click. 0.2.7 is its first version with a Windows engine.
    .package(url: "https://github.com/abra-code/AsyncImageCache", from: "0.2.8"),
]
let otherPlatformsView = ["Gtk"]   // the Linux view and its tests
let transportProducts: [Product] = [
    .library(name: "ChatViewACP", targets: ["ChatViewACP"]),
    .library(name: "ChatViewOpenAI", targets: ["ChatViewOpenAI"]),
]
let transportTargets: [Target] = [
    // WinHTTP, which is part of Windows.
    .systemLibrary(name: "CChatViewWinHTTP", path: "Sources/CChatViewWinHTTP"),
    .target(name: "ChatViewNetwork", dependencies: ["CChatViewWinHTTP"], path: "Sources/Network"),
    .target(name: "ChatViewOpenAI", dependencies: ["ChatView", "ChatViewNetwork"], path: "Sources/OpenAI"),
    .target(name: "ChatViewACP", dependencies: ["ChatView", "ChatViewNetwork"], path: "Sources/ACP"),
    .target(name: "ChatViewLoopback", path: "Tests/Loopback"),
    acpTests,
    openAITests,
]
#endif

let package = Package(
    name: "ChatView",
    products: [
        .library(name: "ChatView", targets: ["ChatView"]),
    ] + transportProducts,
    dependencies: [
        // The Markdown parser and the search engine. 0.6.5 adds the rule for local images, and
        // with 0.6.6 a refused one does not show from the image cache either. With 0.7.1 a file on another
        // computer counts as a remote image on Windows.
        .package(url: "https://github.com/abra-code/RichText", from: "0.7.1"),
    ] + viewPackages,
    targets: [
        .target(
            name: "ChatView",
            dependencies: [.product(name: "RichText", package: "RichText")] + viewDependencies,
            path: "Sources/ChatView",
            exclude: [   // the SwiftUI view
                "ChatDualTranscript.swift",
                "ChatFindBar.swift",
                "ChatPermissionCard.swift",
                "ChatPicture.swift",
                "ChatTranscriptScroller.swift",
                "ChatView.swift",
                "ChatViewDiagnostics.swift",
            ] + otherPlatformsView
        ),
        .testTarget(
            name: "ChatViewTests",
            dependencies: ["ChatView", .product(name: "RichText", package: "RichText")] + viewDependencies,
            path: "Tests/ChatViewTests",
            exclude: [   // the view's tests
                "ChatDualSnapshotTests.swift",
                "ChatPermissionCardTests.swift",
                "ChatTranscriptScrollerTests.swift",
            ] + otherPlatformsView
        ),
        hostTests,
    ] + viewTargets + transportTargets
)
#else
let package = Package(
    name: "ChatView",
    platforms: [
        .macOS("14.6"),
        .iOS("17.6"),
        .visionOS("2.6"),
    ],
    products: [
        .library(name: "ChatView", targets: ["ChatView"]),
        .library(name: "ChatViewACP", targets: ["ChatViewACP"]),
        .library(name: "ChatViewOpenAI", targets: ["ChatViewOpenAI"]),
        // A standalone SwiftUI demo app (macOS): `swift run ChatViewDemo`. Wires ChatView directly
        // across People / Group / Agent / ReadOnly screens - the Apple twin of the Kotlin android/demo module.
        .executable(name: "ChatViewDemo", targets: ["ChatViewDemo"]),
        // The bridge: re-hosts a local stdio ACP agent over a WebSocket so phones can drive it.
        // macOS only (it spawns the agent); this is the SERVER half of the `acp-remote` transport.
        .executable(name: "chatview-acp-bridge", targets: ["chatview-acp-bridge"]),
    ],
    dependencies: [
        // Sibling standalone components (github.com/abra-code), consumed as versioned releases.
        // RichText 0.2 adds the find engine, the draw-only highlights and the current-match anchor the
        // transcript find is built on; a host that stays below it has no ChatSearch and no find bar.
        // 0.2.4 adds remoteImages, which ChatConfiguration.remoteImages hands to every RichText it renders.
        // 0.6.3 adds RichTextDocument.renderedText, the text ChatSearch searches.
        // With 0.6.6 a refused local image does not show from the image cache either.
        .package(url: "https://github.com/abra-code/RichText", from: "0.7.1"),          // renders message Markdown
        // DO NOT COMMIT: local path dependency so an unreleased RichText can be built
        // .package(path: "../RichText"),
        .package(url: "https://github.com/abra-code/DiffView", from: "0.1.0"),          // renders tool-card diffs
        // 0.2.3 refuses an image that declares too large a size.
        .package(url: "https://github.com/abra-code/AsyncImageCache", from: "0.2.3"),   // CachedImage for image items
    ],
    targets: [
        .target(
            name: "ChatView",
            dependencies: [
                .product(name: "RichText", package: "RichText"),
                .product(name: "AsyncImageCache", package: "AsyncImageCache"),
                .product(name: "DiffView", package: "DiffView"),
            ],
            path: "Sources/ChatView",
            exclude: ["Gtk"]   // the Linux view
        ),
        // The ACP transport: launches an Agent Client Protocol agent as a subprocess (macOS).
        // Depends on ChatView for the transport contract; registers the `acp` factory.
        .target(name: "ChatViewACP", dependencies: ["ChatView"], path: "Sources/ACP"),
        // The OpenAI SSE transport: streams /v1/chat/completions (llama-server, mlx_lm.server,
        // any OpenAI-compatible endpoint). Cross-platform (URLSession). Registers `openai-sse`.
        .target(name: "ChatViewOpenAI", dependencies: ["ChatView"], path: "Sources/OpenAI"),
        // The standalone demo app (macOS). Bundles transcript-v2-group.json (copied from Fixtures)
        // as the ReadOnly screen's restored transcript.
        // Demo screens shared by BOTH demo apps. The iOS app (Examples/ChatViewDemoiOS, an
        // xcodegen project, since SwiftPM cannot build an iOS app bundle) compiles the same
        // source files directly. One screen, two platforms: a screen that drifted between them
        // would stop being evidence that the transport behaves the same on each.
        .target(name: "ChatViewDemoShared", dependencies: ["ChatView", "ChatViewACP"],
                path: "Examples/Shared"),
        .executableTarget(
            name: "ChatViewDemo",
            // ChatViewACP so the demo can register `acp-remote` and drive a real bridge.
            dependencies: ["ChatView", "ChatViewACP", "ChatViewDemoShared"],
            path: "Examples/ChatViewDemo",
            resources: [.process("transcript-v2-group.json")]
        ),
        // The bridge core: session registry, seq-stamped event log, WebSocket listener, and the
        // routing that re-hosts one stdio ACP agent for many network clients. It reuses
        // ChatViewACP's `package`-visible ACPConnection for the subprocess half rather than
        // re-implementing stdio framing. Every file inside is `#if os(macOS)`.
        .target(name: "ACPBridgeCore", dependencies: ["ChatView", "ChatViewACP"], path: "Sources/ACPBridge"),
        .executableTarget(name: "chatview-acp-bridge", dependencies: ["ACPBridgeCore"], path: "Sources/ACPBridgeCLI"),
        .testTarget(name: "ChatViewTests", dependencies: ["ChatView"], path: "Tests/ChatViewTests", exclude: ["Gtk"]),
        hostTests,
        // The demo screen is the REFERENCE host implementation of the checkpoint contract, and
        // a non-atomic host is the one failure the design cannot close in code. A
        // reference that is only checked by eye is not a reference, so its persistence is tested.
        .testTarget(name: "ChatViewDemoSharedTests", dependencies: ["ChatViewDemoShared", "ChatView"],
                    path: "Tests/DemoSharedTests"),
        .testTarget(name: "ACPBridgeTests", dependencies: ["ACPBridgeCore", "ChatViewACP", "ChatView"], path: "Tests/ACPBridgeTests"),
        .testTarget(name: "ChatViewACPTests", dependencies: ["ChatViewACP", "ChatView"], path: "Tests/ACPTests"),
        .testTarget(name: "ChatViewOpenAITests", dependencies: ["ChatViewOpenAI", "ChatView"], path: "Tests/OpenAITests"),
    ]
)
#endif
