// The `local` transport: no wire, but replies from a script, for demos and tests. A port of LocalChatTransport and
// ChatReplyContent in ChatTransport.swift of the ChatView package.
//
// Settings: `reply` is "echo" (the default: the prompt again), "markdown" (a sample of everything Markdown draws) or
// "agentic" (a whole turn of an agent: a thought, a plan, tool calls, a permission request, an answer). `chunkMs` is the
// time between two pieces, 45 by default. With `echo` false, prompts get no reply. A prompt with the word "image" gets a
// picture too, from an outside server.

import { ChatScheduler } from "./ChatScheduler.js";
import { ChatTransport } from "./ChatTransport.js";

// What a script yields between events: a pause, or `{ permission: requestID }` to wait for the user's choice, which the
// yield then returns, undefined for none.
const PAUSE = Symbol("pause");

export class LocalChatTransport extends ChatTransport {
    #replyStyle;
    #hasReplies;
    #pace;
    #scheduler;
    #emit = null;
    #configOptions = [];
    #replyCount = 0;
    #turns = new Set();

    constructor(config, scheduler = new ChatScheduler()) {
        super();
        // A configuration without a `transport` object has the defaults.
        const settings = typeof config?.settings === "object" && config.settings !== null ? config.settings : {};
        this.#replyStyle = typeof settings.reply === "string" ? settings.reply : "echo";
        this.#hasReplies = typeof settings.echo === "boolean" ? settings.echo : true;
        this.#pace = Number.isFinite(settings.chunkMs) ? Math.max(0, Math.trunc(settings.chunkMs)) : 45;
        this.#scheduler = scheduler;
    }

    start(emit) {
        this.#emit = emit;
        const isAgent = this.#replyStyle === "agentic";
        this.#configOptions = isAgent ? agentOptions() : [];
        emit({ event: "sessionReady", sessionID: "local", configOptions: this.#configOptions });
        if (isAgent) this.#emit?.({ event: "commandsAvailable", commands: AGENT_COMMANDS });
    }

    send(command) {
        if (!this.#emit) return;
        switch (command.command) {
            case "prompt":
                if (this.#hasReplies) this.#beginTurn(command.text);
                break;
            case "cancel":
                for (const turn of [...this.#turns]) this.#cancel(turn);
                break;
            case "permissionResponse":
                for (const turn of [...this.#turns]) {
                    if (turn.waitsFor === command.requestID) this.#advance(turn, command.optionID ?? undefined);
                }
                break;
            case "setConfigOption":
                this.#setOption(command.optionID, command.value);
                break;
            default: // no capabilities, so no other command is meant for it
        }
    }

    stop() {
        for (const turn of this.#turns) this.#scheduler.cancel(turn.id);
        this.#turns.clear();
        this.#emit = null;
    }

    // The replies count on from the highest number in the transcript, in the ids of their thoughts and tools too.
    reserveIDs(ids) {
        for (const id of ids) {
            const number = Number(/^agent-(\d{1,15})(?:-|$)/.exec(id)?.[1] ?? 0);
            this.#replyCount = Math.max(this.#replyCount, number);
        }
    }

    // MARK: A turn is a script, advanced from one pause to the next

    #beginTurn(prompt) {
        this.#replyCount += 1;
        const turn = { id: `agent-${this.#replyCount}`, isCancelled: false, waitsFor: null, script: null };
        turn.script = this.#replyStyle === "agentic" ? this.#agentTurn(turn, prompt) : this.#plainTurn(turn, prompt);
        this.#turns.add(turn);
        this.#advance(turn);
    }

    #advance(turn, answer) {
        turn.waitsFor = null;
        let step = turn.script.next(answer);
        while (!step.done && this.#emit) { // whoever got an event may have stopped it
            // A canceled turn waits for nothing; its script goes on to its end.
            if (!turn.isCancelled) {
                if (step.value !== PAUSE) {
                    turn.waitsFor = step.value.permission;
                    return;
                }
                if (this.#pace > 0) {
                    this.#scheduler.schedule(turn.id, this.#pace, () => this.#advance(turn));
                    return;
                }
            }
            step = turn.script.next();
        }
        this.#turns.delete(turn);
    }

    #cancel(turn) {
        turn.isCancelled = true;
        this.#scheduler.cancel(turn.id);
        this.#advance(turn);
    }

    *#pieces(turn, text, event) {
        for (const piece of streamingChunks(text)) {
            if (turn.isCancelled) return;
            yield PAUSE;
            this.#emit?.({ ...event, text: piece });
        }
    }

    *#plainTurn(turn, prompt) {
        const itemID = turn.id;
        this.#emit?.({ event: "messageStart", itemID, role: "agent" });
        yield* this.#pieces(turn, replyText(this.#replyStyle, prompt), { event: "messageDelta", itemID });
        this.#emit?.({ event: "messageEnd", itemID, stopReason: turn.isCancelled ? "cancelled" : "end_turn" });
        if (!turn.isCancelled && prompt.toLowerCase().includes("image")) {
            this.#emit?.({ event: "image", itemID: `${itemID}-image`, role: "agent", image: sampleImage(itemID) });
        }
    }

    *#agentTurn(turn, prompt) {
        const itemID = turn.id;
        const update = (id, fields) => this.#emit?.({ event: "toolCallUpdate", update: { id, ...fields } });

        yield* this.#pieces(turn, agentThought(prompt), { event: "thoughtDelta", itemID: `${itemID}-thought` });
        this.#emitPlan("in_progress", "pending", "pending");

        // A tool call that runs without asking.
        const search = `${itemID}-tool-search`;
        this.#emit?.({
            event: "toolCall",
            toolCall: {
                id: search, title: "Search the workspace for greetings", kind: "search", status: "pending", contentText: "",
                rawInput: "{ \"query\": \"greeting\" }",
            },
        });
        yield PAUSE;
        update(search, { status: "in_progress" });
        yield PAUSE;
        update(search, {
            status: "completed", contentText: "Found `greet(_:)` in `Sources/Greeting.swift` (2 call sites).", rawOutput: "{ \"matches\": 2 }",
        });
        this.#emitPlan("completed", "in_progress", "pending");

        // One that changes a file, and asks first.
        const edit = `${itemID}-tool-edit`;
        const requestID = `${itemID}-permission`;
        this.#emit?.({
            event: "toolCall",
            toolCall: { id: edit, title: "Edit Sources/Greeting.swift", kind: "edit", status: "pending", contentText: "", diff: AGENT_DIFF },
        });
        this.#emit?.({
            event: "permissionRequest",
            request: {
                id: requestID, toolCallID: edit, title: "Allow the agent to edit Sources/Greeting.swift?",
                options: [
                    { id: "allow-once", name: "Allow once", kind: "allow_once" },
                    { id: "allow-always", name: "Always allow", kind: "allow_always" },
                    { id: "reject-once", name: "Reject", kind: "reject_once" },
                ],
            },
        });
        const choice = yield { permission: requestID };
        if (turn.isCancelled) {
            update(edit, { status: "failed" });
            this.#emit?.({ event: "messageEnd", itemID, stopReason: "cancelled" });
            return;
        }
        const isAllowed = choice === "allow-once" || choice === "allow-always";
        if (isAllowed) {
            update(edit, { status: "in_progress" });
            yield PAUSE;
            update(edit, { status: "completed", contentText: "Applied the change to `Sources/Greeting.swift`." });
        } else {
            update(edit, { status: "failed" });
        }
        this.#emitPlan("completed", "completed", "in_progress");

        this.#emit?.({ event: "messageStart", itemID, role: "agent" });
        yield* this.#pieces(turn, agentSummary(isAllowed), { event: "messageDelta", itemID });
        this.#emitPlan("completed", "completed", "completed");
        this.#emit?.({ event: "usage", usage: { used: 2350, size: 200_000, costAmount: 0, costCurrency: "USD" } });
        this.#emit?.({ event: "messageEnd", itemID, stopReason: turn.isCancelled ? "cancelled" : "end_turn" });
    }

    #emitPlan(...statuses) {
        const steps = ["Find the greeting call sites", "Edit Sources/Greeting.swift", "Summarize the change"];
        this.#emit?.({ event: "plan", plan: steps.map((content, id) => ({ id, content, status: statuses[id] })) });
    }

    // Confirmed like an agent does it: with all the options, and only for a value there is.
    #setOption(optionID, value) {
        const option = this.#configOptions.find(({ id }) => id === optionID);
        if (!option?.options.some((choice) => choice.value === value)) return;
        option.currentValue = value;
        this.#emit?.({ event: "configOptionsChanged", configOptions: this.#configOptions });
    }
}

// MARK: - What the script says

const agentOptions = () => [
    { id: "model", name: "Model", category: "model", currentValue: "demo/scripted", options: [{ value: "demo/scripted", name: "Scripted Demo" }] },
    {
        id: "mode", name: "Mode", category: "mode", currentValue: "build",
        options: [
            { value: "build", name: "build", description: "Executes tools based on permissions." },
            { value: "plan", name: "plan", description: "Read-only planning mode." },
        ],
    },
];

const AGENT_COMMANDS = [
    { name: "review", description: "Review the current changes" },
    { name: "test", description: "Run the test suite" },
    { name: "commit", description: "Draft a commit message" },
];

const AGENT_DIFF = {
    path: "Sources/Greeting.swift",
    oldText: "func greet(_ name: String) -> String {\n    return \"Hello, \\(name)!\"\n}",
    newText: "func greet(_ name: String) -> String {\n    return \"Hello, \\(name)! Welcome back.\"\n}",
};

const oneLine = (text) => text.replaceAll("\n", " ").trim();

const agentThought = (prompt) => `The user asked: "${oneLine(prompt)}". I should search the workspace first to see what is `
    + "there, then propose a small edit. The edit needs approval before it runs.";

const agentSummary = (isAllowed) => (isAllowed
    ? `Done. I searched the workspace, found \`greet(_:)\` in \`Sources/Greeting.swift\`, and applied the approved edit:

\`\`\`swift
func greet(_ name: String) -> String {
    return "Hello, \\(name)! Welcome back."
}
\`\`\`

Both call sites pick the new greeting up unchanged.`
    : "Understood - I did not apply the edit. The search results are still in the tool card above if you want to revisit; "
        + "nothing in the workspace was changed.");

/** The reply in the style "markdown", or the prompt again in any other. */
export const replyText = (style, prompt) => (style === "markdown" ? markdownSample(prompt) : `You said: ${prompt}`);

/** A picture of a known size. Its server is not the page's: the view asks remoteImages before it loads it. */
export const sampleImage = (seed) => ({
    url: `https://picsum.photos/seed/${seed.replaceAll("/", "-")}/480/320`, alt: "A sample image", pixelWidth: 480, pixelHeight: 320,
});

const markdownSample = (prompt) => `## Streaming Markdown

> ${(oneLine(prompt) || "(empty message)").replace(/[\\`*_[\]()#~|]/g, "\\$&")}

Here are the basics, **streamed** chunk by chunk:

- **bold**, *italic*, ~~strike~~, and \`inline code\`
- a [link](https://www.swift.org)
- a nested list:
  - sub item one
  - sub item two

> A short blockquote, to show quoting.

---

Code and tables render too:

\`\`\`swift
func greet(_ name: String) -> String {
    return "Hello, \\(name)!"
}
\`\`\`

| Feature  | Status |
| -------- | :----: |
| Headings | ok     |
| Code     | ok     |
| Tables   | ok     |

That is all.`;

/** The text in pieces of a word and the blanks after it; together they are the text again. */
export const streamingChunks = (text) => text.match(/[^ \n\t]+[ \n\t]*|[ \n\t]+/g) ?? [];
