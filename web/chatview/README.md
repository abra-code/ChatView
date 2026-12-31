# chatview (web)

ChatView in plain JavaScript (ES modules), for browsers: a conversation with an agent or between people, with the same settings, transcripts, transports and events as the SwiftUI and Compose views. It has no build step. RichText and DiffView, which it needs, are copied beside it in `web/richtext` and `web/diffview`.

```html
<link rel="stylesheet" href="web/richtext/richtext.css">
<link rel="stylesheet" href="web/diffview/diffview.css">
<link rel="stylesheet" href="web/chatview/src/chatview.css">
<script type="module">
import { ChatContent, ChatView, chatConfiguration } from "./web/chatview/src/ChatView.js";

const content = new ChatContent({ config: { protocol: "local", transport: { reply: "agentic" } } });
const chat = new ChatView(chatConfiguration({ input: { placeholder: "Ask anything" } }), { contentSource: content });
document.body.style.margin = "0";
chat.node.style.height = "100vh";
document.body.append(chat.node);
</script>
```

The page links all three stylesheets. A chat whose own one is missing says so in the log.

The chat is as wide as it is offered. Give it a height, or `flex: 1` in a column: the transcript scrolls in it. The font family is that of the page.

`demo.html` shows an agent, two people, a group and a saved conversation, all without a chat server. Browsers load modules over HTTP only: run `python3 -m http.server --bind 127.0.0.1` in the root of the repository and open `http://127.0.0.1:8000/web/chatview/demo.html`.

## The view

`new ChatView(configuration, host)`

- **`node`** is the element for the page. The session with the transport begins when it is in the page and ends when it is taken out. A node that comes back goes on with its conversation, in a new session. A page that is only hidden keeps the session.
- **`isEnabled`** is true at first. With false nothing can be clicked or written. One can still scroll and select.
- **`sizeClass`** is `"compact"` for the look of an iPhone, `"regular"` for that of a Mac, or undefined to follow the screen.

The configuration comes from `chatConfiguration(settings, logger)`. The settings are those of the other platforms, and [ChatConfiguration.js](src/ChatConfiguration.js) lists them. Two more are for the host and are added to the result:

```js
const configuration = { ...chatConfiguration({ input: { placeholder: "Ask anything" } }), emitsEntryEvents: true, attachEnabled: true };
```

- `emitsEntryEvents`: the host saves the conversation, and gets each finished item.
- `attachEnabled`: the composer has a button for files. The host lets the user pick one and gives it to its transport.

## The host

Each of the five members may be left out, or be null. One of another kind is refused with a `TypeError`.

| Member | What it is | Without it |
|---|---|---|
| `logger` | `log(message, level)`. The level is `"error"`, `"warning"`, `"info"`, `"debug"` or `"verbose"` | The console |
| `contentSource` | What the chat shows and is connected to: a `ChatContent`, or an object of your own | The chat stays empty |
| `hostEvents` | A function that gets each event, `{ event, json? }` | Nothing is told |
| `allowsLink` | A function that gets an address and returns true when it may be opened. It is asked when the link is drawn | http, https, mailto and tel open. No other scheme ever does |
| `remoteImageRule` | A function that gets the address of a picture from the web and returns `"automatic"`, `"on-click"` or `"never"` for it, or nothing. It is asked when the picture is drawn, for a picture in Markdown and for one that is a message; not for an avatar | Every picture follows `remoteImages` |

### Content

`content.set(name, value)` gives the chat a value while it runs. Values can be objects or JSON text.

| Name | What it is |
|---|---|
| `config` | The transport and its settings: `{ protocol, transport }` |
| `content` | A whole transcript, such as a saved one. It takes the place of the one on screen |
| `append` | One item for the end. While the chat is not in the page only the last one is kept, so give several of them as `content` |
| `lead` | Items that go in front of the user's next message |
| `search` | A text to look for |

[ChatChannels.js](src/ChatChannels.js) has the details. An object of your own has any of `observeChatConfig`, `observeChatContent`, `observeChatAppend`, `observeChatLead` and `observeChatSearch`. Each takes a handler, calls it with the present value and with each new one, and returns a function that ends this.

**A `config` may come from the page itself only.** It names a server and can hold a key. A page that shows documents of others must not let them reach the content source of a chat. Whatever a page has, everyone who can open it can read, a key too: a public page needs a server of its own in between that adds the key.

### Events

`send`, `attach`, `stop`, `messageFinalized`, `error`, `toolApprovalRequested`, `entry` and `resumeCheckpoint`. The last two have `json`, a text to be saved, and come only with `emitsEntryEvents`. Save a checkpoint together with the entries before it: one that is ahead of them loses what is between. [ChatHostEvents.js](src/ChatHostEvents.js) describes them.

## Transports

`local` and `local-p2p` play a script and are always there. The others are modules of their own. A page imports the ones it wants before it makes the first chat:

```js
import "./web/chatview/src/transports/OpenAIChatTransport.js";  // "openai-sse": a server with the chat completions API of OpenAI
import "./web/chatview/src/transports/AcpRemoteTransport.js";   // "acp-remote": an agent behind chatview-acp-bridge
```

The beginning of each file lists its settings. For a protocol of your own, extend `ChatTransport` and register it. [ChatTransport.js](src/ChatTransport.js) has the contract. This one repeats what the user writes:

```js
import { ChatContent, ChatTransport, ChatView, chatConfiguration, registerTransport } from "./web/chatview/src/ChatView.js";

class EchoTransport extends ChatTransport {
    #emit;
    start(emit) {
        this.#emit = emit;
        emit({ event: "sessionReady", sessionID: "echo", configOptions: [] });
    }
    send(command) {
        if (command.command !== "prompt") return;
        const itemID = `echo-${Date.now()}-${Math.random()}`; // unique in the whole transcript, also after a reload
        this.#emit({ event: "messageStart", itemID, role: "agent" });
        this.#emit({ event: "messageDelta", itemID, text: command.text });
        this.#emit({ event: "messageEnd", itemID, stopReason: "end_turn" });
    }
}

// `config.settings` is the `transport` object of the `config`, and `logger` that of the chat.
registerTransport("echo", (config, logger) => new EchoTransport());
const content = new ChatContent({ config: { protocol: "echo" } });
document.body.append(new ChatView(chatConfiguration(), { contentSource: content }).node);
```

## Pictures

Pictures are fetched as soon as a message is drawn, a picture sent as a message like one in a message's text. An address can carry data out to its server, so with a model or with people you do not know set `remoteImages` to `"on-click"` or `"never"`. A host can answer for single pictures with `remoteImageRule`, so that the pictures of a server it knows load at once where the others wait for a click; an answer that is none of the three names, or a rule that throws, holds the picture for a click, or does not load it where `remoteImages` is `"never"`. An avatar does not follow that setting: it is loaded unless `remoteAvatars` is `"never"`. The text of a message never becomes HTML.

## Colors and sizes

A page sets any of these variables on the chat or on an element around it. The defaults are the system colors of macOS and iOS, and follow light and dark mode.

| Variable | What it is for |
|---|---|
| `--cv-font-size` | The size of the body text: 13px, compact 17px |
| `--cv-accent` | Buttons |
| `--cv-link` | Links |
| `--cv-red` | What refuses or removes, and errors |
| `--cv-green` | A step that is done |
| `--cv-orange` | A context that waits to be sent |
| `--cv-secondary` | Text of less weight |
| `--cv-placeholder` | The hint in the empty field, compact |
| `--cv-separator` | Lines and borders |
| `--cv-fill` | Buttons without a color |
| `--cv-focus` | The ring around what has the keyboard |
| `--cv-selection` | The row chosen in a menu |
| `--cv-surface` | Menus and questions |
| `--cv-background` | What is behind the chat: set it to the color of the page |

The texts, links and diffs of messages take their colors from these. What else RichText and DiffView let a page set is at the top of `richtext.css` and `diffview.css`.

## Tests

`node --test "test/*.test.mjs"` in this folder. The transcripts and scenarios in `Fixtures/` check that the store does what the Swift one does. The tests of the transports listen on 127.0.0.1.
