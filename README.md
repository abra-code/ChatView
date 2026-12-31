# ChatView

A standalone, transport-pluggable chat component for SwiftUI (macOS / iOS / visionOS), with a GTK view for Linux.

A transcript above a composer. A `ChatTransport` (the only layer that knows a wire protocol) emits normalized `ChatEvent`s and accepts normalized `ChatCommand`s; the store routes them onto the transcript and the agentic surfaces, and the same view backs AI-agent chat and person-to-person / group chat - the transport and appearance differ, not the view.

## Features

- Streaming Markdown message bodies (one selectable text view per message, via the RichText package) and standalone image items (via AsyncImageCache's CachedImage).
- Agentic surfaces: streamed reasoning folded behind a Thoughts disclosure, tool-call cards that mutate in place through their lifecycle, agent-proposed file diffs rendered as a real line diff (via the DiffView package), a permission gate pinned above the composer, the agent's plan pinned above the transcript, a session status bar (model / mode menus, token / cost usage), and a composer slash-command menu.
- Person-to-person / group chat (dual alignment): timestamps and day separators, sender names and avatars, delivery status with tap-to-retry, emoji reactions, replies, editing and deletion, member / call events, file and voice items, a typing indicator, and paged history.
- Transports behind a registry: `local` (scripted echo / markdown / agentic demo) and `local-p2p` (scripted person-to-person / group demo) are built in; the `ChatViewACP` product adds `acp` (any Agent Client Protocol agent as a subprocess, macOS) and `acp-remote` (an ACP agent hosted on another machine, every platform including iOS), the `ChatViewOpenAI` product adds `openai-sse` (any OpenAI-compatible /v1/chat/completions endpoint), and a host registers its own protocol with `ChatTransportRegistry.shared.register(_:factory:)`.
- Session restore in (through the `ChatContentSource` content channel) and incremental persistence out (one `.entry` host event per finalized transcript entry).
- Find in conversation: a Cmd-F bar over the whole transcript (matches painted inside Markdown bodies by RichText's highlight layer, next / previous walking across messages, thoughts and tool calls opt-in), a headless `ChatSearch` over the same model with the same rules so a host can search saved transcripts it never renders, and a `search` content-source channel through which a host's own search field opens a conversation with its term already lit.

## Platforms

macOS 14.6+, iOS 17.6+, visionOS 2.6+. Swift 6.

Linux: `ChatGtkView` (GTK 4) shows the transcript of the same store: messages, thoughts, tool calls, pictures, system notices and errors, with the end followed and a button back to it. Thoughts and tool calls are folded under a line of their own. A file's changes in a tool call are drawn by DiffView. Items of other kinds show one short line. Under it is the composer: Return sends, Shift+Return makes a new line, and Escape stops an answer. An agent's request for a permission shows in a card between the two. The agent's plan is over the transcript, its slash commands over the composer while a draft may become one, and the last line has the options of the session, the use of its context and the cost. A chat between people (the dual alignment) is drawn as bubbles, with days, names, avatars, times, delivery states and retry, and pictures and files with the progress of a transfer. It says who is typing, and asks for earlier history when the reader scrolls up to the beginning. A voice message cannot be played yet. The menu of a message (a right click, a long press, or the Menu key) has the quick reactions, Reply, Edit, Copy and Delete, as far as the server can do them. Control+F opens the find bar over the transcript, and Control+G goes on to the next match; what is found is marked in every kind of row, and a folded thought or tool call opens when the reader comes to a match in it. The program has to run Swift's main queue along with GLib's main loop, since the store applies streamed text in tasks; an ActionUI application does.

Windows: there is no view yet. The package builds there with everything but the view (the model, the store, the search, the two scripted transports), and with `ChatViewOpenAI` and `ChatViewACP` (`acp-remote` only) over WinHTTP.

Android: `android/` has the same chat in Kotlin with Compose (API 31+), a Gradle build of its own that an app includes with `includeBuild`. Each network transport is a module: `:chatview-acp` has `acp-remote` and brings OkHttp, and `:chatview-openai` has `openai-sse` and brings no library. Call `ChatViewAcpRemote.register()` or `ChatViewOpenAI.register()` at launch; the config JSON is the same as on the other platforms. The app needs the INTERNET permission, and Android refuses `http` addresses, also of a server on the device itself, unless the app's network security configuration allows them.

## Usage

```swift
import ChatView

ChatView(configuration: ChatConfiguration(),
         hostEvents: { event in
             // persist .entry payloads, react to .send / .stop / .error / ...
         })
```

The operational config (which transport, and its settings) is injected at runtime through your `ChatContentSource`'s config channel, never declared in static UI data: `{ "protocol": "local" }` is built in; link `ChatViewACP` / `ChatViewOpenAI` and call `ChatViewACP.register()` / `ChatViewOpenAI.register()` at launch for `"acp"` / `"openai-sse"`. A saved session restores through the same source's content channel; `readOnly` in the configuration makes a pure viewer.

Images in message Markdown are fetched from the network as soon as a message renders. That is also a way for a model or an agent to send data out: an image URL can carry anything, and the fetch delivers it. `"remoteImages": "on-click"` in the configuration shows a placeholder naming the image's host until the reader clicks it, and `"never"` never fetches (`"automatic"` is the default; a present but unrecognized value counts as `"on-click"`, so a typo never turns the protection off). It covers every Markdown surface of the transcript: messages, thoughts, tool-call details and captions (RichText's `remoteImages`), and also pictures that are messages of their own. A host can answer for single pictures from the web with `remoteImageRule`, a parameter of `ChatView` (a property of `ChatGtkView`, a member of the host on the web): its answer takes the place of `remoteImages` for that picture, in Markdown and for a picture that is a message, so the pictures of a server the host knows can load at once where the others wait for a click. An avatar has a setting of its own, as it is not what a message says and has nothing to click: `"remoteAvatars": "never"` shows the initials and fetches nothing (`"automatic"` is the default; a present but unrecognized value counts as `"never"`). Fetching an avatar tells its server that the reader is here, so a host that takes avatar addresses from the other side of a conversation as they come should set `"never"` or put in addresses of its own. Images from local files (`file:`) follow `remoteImages` too (an avatar's file follows `remoteAvatars`), as the other side of the conversation wrote their addresses. A host can refuse single files besides, with `allowsLocalImage` (a parameter of `ChatView`, a property of `ChatGtkView`): it gets the address, and false refuses. The web version never shows a local file. `data:` images always show, and so does an image that is already in the cache, except a local file that is refused. The Android port reads the same keys, with the same values and defaults.

A voice message plays its local file at a click. A host can refuse single files with `allowsLocalAudio`, a parameter of `ChatView` like `allowsLocalImage`; without it none is refused. Linux plays no voice messages yet, and the web version plays only addresses of the web.

### Find

The transcript find bar opens with Cmd-F, on Linux with Control+F (`showFindBar: false` in the configuration removes the bar and the shortcut). Matches inside Markdown are painted by RichText's draw-only highlight layer, so lighting up a long conversation re-lays-out nothing; next / previous walk the hits in transcript order across messages, opening a folded thought or tool card when the hit is inside it. The bar's menu widens the scope to thoughts and tool calls and toggles case, whole-word, diacritic and regular-expression matching (a pattern is matched field by field, so `^` and `$` bound one message's lines; a pattern that does not compile reads "Invalid expression").

The same search is available with no view. `ChatSearch.matches(in:query:)` takes items or a decoded `ChatTranscript` and returns hits (item id, field, UTF-16 range, snippet) with exactly the rules the bar uses - Markdown bodies are searched as RENDERED text, so a hit found headless is the range the view highlights when that conversation is opened. `ChatItem.searchableText(scope:)` / `ChatTranscript.searchableText(scope:)` give an indexer the plain text a reader sees. A host with its own search field (a chat list filtered by a term) drives the bar through the content source's `observeChatSearch` channel: a String query runs the search, highlights, and presents the bar; "" dismisses it.

The Android port has the same pieces (`ChatSearch`, `ChatFindState` on the store, the `showFindBar` key, the `search` channel); the bar is opened by a search button floated at the transcript's top edge instead of Cmd-F.

## Demo

A standalone SwiftUI demo app is bundled as an executable target (macOS):

```
swift run ChatViewDemo
```

Screens behind a segmented picker, including **Remote** - the `acp-remote` transport against a running bridge.

`swift run ChatViewDemo` is the quickest way to poke at a screen, but a SwiftPM executable is not an app bundle: it launches as a background accessory and has no Info.plist, entitlements, or sandbox. For the real thing there are two xcodegen projects, both compiling the SAME sources so they cannot drift from each other or from the package:

```
cd Examples/ChatViewDemoMac  && xcodegen generate && open ChatViewDemoMac.xcodeproj    # macOS, sandboxed
cd Examples/ChatViewDemoiOS  && xcodegen generate && open ChatViewDemoiOS.xcodeproj    # iOS
```

The generated `.xcodeproj` is gitignored; the `project.yml` beside it is the source of truth. Original three screens: People (a 1:1 `local-p2p` session), Group (the four-participant `local-p2p` scenario with member / call events), and ReadOnly (a restored group transcript, no composer). People / Group inject the transport config in code (`{ "protocol": "local-p2p", "transport": { "scenario": ... } }`), so nothing is declared in static UI data. It is the Apple twin of the Kotlin `android/demo` module.

## Local agent sessions (`acp`)

The `acp` transport launches an ACP agent as a subprocess (newline-delimited JSON-RPC over stdio), so it is macOS-only. It runs `initialize` (advertising no file-system or terminal services), opens a session with `session/new`, and maps the session's updates onto the transcript and the agentic surfaces.

```json
{ "protocol": "acp",
  "transport": { "command": ["opencode", "acp"], "cwd": "~/src/app",
                 "sessionConfig": { "mode": "plan" } } }
```

| Key | Default | Meaning |
|---|---|---|
| `command` | REQUIRED | the agent's argv; a bare name is found on `env`'s `PATH`, else the host's |
| `cwd` | host's current directory | the session root, sent in `session/new`; `~` expands, a relative path is anchored to the host's current directory |
| `env` | `{}` | string values merged over the inherited environment |
| `mcpServers` | `[]` | MCP server declarations, passed to the agent in `session/new` as they are |
| `startupTimeoutSeconds` | none | stops an agent that is not ready in time; absent or `0` waits indefinitely, since a local model may take minutes to load |
| `sessionConfig` | none | option id to value, set right after `session/new` and before the session is ready |

**`sessionConfig` is a requirement, not a preference.** The typical value is a permission mode. Each option is set with `session/set_config_option`, or the spec's `session/set_mode` / `session/set_model` when the agent lacks it, and the session starts only when the agent took every value. A value the agent does not offer, a refused request, or a different value reported back fails the start with an error that says which. An agent that accepted a restriction silently while running without it would be worse than no session. Options the user changes later, from the status line's menus, are not held to this: a refused change is reported in the transcript and the session goes on.

## Remote agent sessions (`acp-remote`)

The `acp` transport spawns an agent as a subprocess, so it is macOS-only. `acp-remote` owns no process, only a WebSocket, and runs everywhere ChatView does - including iOS. The agent lives on another machine and the phone becomes a remote control for it.

That needs a server, which ships in this package: `chatview-acp-bridge` owns one ordinary stdio ACP agent and re-hosts it.

```
swift build -c release --product chatview-acp-bridge
./Scripts/run-bridge-demo.sh          # a scripted agent, for trying it out; --lan for a real device
```

The bridge prints a ready-to-paste transport config. In your own host:

```json
{ "protocol": "acp-remote",
  "transport": { "url": "wss://my-mac.example:8737/acp", "token": "...", "session": "latest" } }
```

| Key | Default | Meaning |
|---|---|---|
| `url` | REQUIRED | `wss://host:port/acp`, or `ws://` to a private host |
| `token` | `""` | bridge token, sent in `initialize` |
| `session` | `"new"` | `"new"`, `"latest"`, or an explicit session id |
| `cwd` | bridge default | working directory for a new session |
| `allowInsecure` | `false` | permit `ws://` to a public host (development only) |
| `handshakeTimeoutSeconds` | `15` | connect + handshake watchdog; `0` disables |
| `resumeAfterSeq` | absent | cold-launch cursor; see below |

**Why this is not just a socket swap.** The connection is not the session. A turn keeps running on the bridge while the phone is backgrounded, killed, or off the network, and the client reattaches and receives exactly what it missed. Transcript item ids are derived from the bridge's sequence numbers, so two devices - and the same device after a relaunch - render identical ids with no reconciliation.

**Cold-launch resume, and the one rule a host must follow.** The transport emits a `.resumeCheckpoint` host event at turn boundaries, carrying `{"sessionId":..., "afterSeq":...}`. Persist it **atomically with the transcript you are already storing from `.entry`**, and on the next launch inject both: the transcript through your content source, and `"session"` + `"resumeAfterSeq"` through the transport config. Both halves or neither. A cursor stored without its transcript silently skips the history before it; a transcript without its cursor replays and duplicates. Storing neither is always safe - the client then replays the whole session, which is what a fresh device does. `Examples/Shared/RemoteAgentScreen.swift` is the reference implementation: it holds entries in memory and writes them together with the cursor in a single file write, so there is never a moment when one exists without the other.

**Android speaks the same protocol.** The Kotlin port ships the transport as its own Gradle module, `:chatview-acp` (`com.abracode:chatview-acp`), for the same reason Swift keeps transports in their own products: it is the only module that pulls OkHttp, so a host that does not drive a remote agent never links it. Add `implementation(project(":chatview-acp"))`, call `ChatViewAcpRemote.register()` at launch, and inject the identical config JSON - same keys, same defaults, same wire protocol against the same bridge. `android/demo`'s **Agent** screen is the Kotlin twin of `RemoteAgentScreen.swift`, checkpoint persistence included. An emulator reaches the bridge on its host at `10.0.2.2`; a real phone needs the Mac's LAN address (`--lan`).

**The token is a credential for code execution.** An ACP agent runs tools on the bridge host, so anyone with the token can run them. The bridge binds `127.0.0.1` by default and writes its token file `0600`; the client refuses cleartext `ws://` to anything that is not loopback, `.local`, RFC 1918, link-local, or CGNAT. Off your own network, put the bridge behind a VPN or a TLS proxy and use `wss://`. ChatView never persists the token: the host injects it at runtime, and should keep it in the Keychain.

**Other computers.** The bridge starts only on an address of this computer (`127.0.0.1`, the default, any other `127.x.x.x`, `::1` or `localhost`). To listen on an address other computers can reach, the config must say so twice, with the address and with `allowRemoteClients`:

```json
{ "agent": { "command": ["my-agent"] },
  "listen": "0.0.0.0:8737", "allowRemoteClients": true }
```

Without `allowRemoteClients` the bridge refuses to start and says why. The connection itself is not encrypted, so outside a private network put TLS in front of it.

**Websites.** A page in a browser can connect to a bridge on the same computer, whatever website it comes from, and only the token stops it. To let only your own pages connect, list them in the bridge's config:

```json
{ "agent": { "command": ["my-agent"] },
  "allowedOrigins": ["https://chat.example", "http://localhost:8000"] }
```

The bridge then refuses the pages of every other website before a connection opens. An empty list refuses all pages. Without the key every page may connect, as before. Apps are not limited by the list, as only browsers say which website they show, so the list is an addition to the token and does not replace it.

## Web

`web/chatview` has the chat as JavaScript modules, without a build step. RichText and DiffView, which it needs, are copied beside it.

```js
import { ChatContent, ChatView, chatConfiguration } from "./web/chatview/src/ChatView.js";

const content = new ChatContent({ config: { protocol: "local" } });
document.body.append(new ChatView(chatConfiguration(), { contentSource: content }).node);
```

It takes the same settings, transcripts and `config` as the SwiftUI view, tells its host the same events, and has the transports `local`, `local-p2p`, `openai-sse` and `acp-remote`. The page also links three stylesheets: the [README](web/chatview/README.md) shows how, and `web/chatview/demo.html` is a demo.

## ActionUI

ActionUI consumers get this component through the ActionUIChat add-on, whose `Chat` element wraps this view for JSON documents, maps element properties to `ChatConfiguration`, and routes host events to ActionUI action IDs.
