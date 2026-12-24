// What a chat tells its host: `{ event }`, one of
//
//   "send"                    the user sent a message
//   "attach"                  the user wants to send a file: the host lets them pick it, and gives it to its transport
//   "stop"                    the user stopped the turn
//   "messageFinalized"        a message, a picture or a file is complete
//   "error"                   an error was added to the transcript
//   "toolApprovalRequested"   the agent asks for permission
//   "entry"                   with `json`: a finished item, for a host that saves the conversation
//   "resumeCheckpoint"        with `json`, { afterSeq, sessionId }: how far the saved entries reach. To be saved together
//                             with them: a later position loses what is between
//
// An entry is `{ data, id?, lead?, sequence, type, updated? }` with sorted keys, as ChatView writes it on every platform.
// `data` is the item (or the plan, usage or session), `id` its id, for a host that keeps the latest of each, and
// `sequence` counts from 1 without a gap. No entry is sent for text that is still arriving. A tool call is sent again when
// something changes after its end. `updated` marks a change of an item sent before; `lead` holds the items the host had
// asked to put in front of a message.
//
// The host is called inline and may answer by calling the chat, for example to switch the transport. Whoever sends an
// event in the middle of its work has to look afterwards at what is still true (`sessionNumber` of the store).

import { sortedJSON } from "./ChatModel.js";

export class ChatHostEvents {
    #onEvent;
    #sendsEntries;
    #logger;
    #sequence = 0;

    constructor(onEvent, sendsEntries, logger) {
        this.#onEvent = onEvent;
        this.#sendsEntries = sendsEntries && onEvent !== undefined;
        this.#logger = logger;
    }

    emit(event) {
        try {
            this.#onEvent?.(event);
        } catch (error) {
            // Not its message, which can quote an address or a key.
            this.#logger.log(`Chat: the host failed on the event "${event.event}" (${error?.name ?? typeof error})`, "error");
        }
    }

    /** `more` is `{ updated: true }` or `{ lead: [<ChatItem>] }`, written, with what applies. */
    entry(type, id, data, more) {
        if (!this.#sendsEntries) return;
        this.#sequence += 1;
        this.emit({ event: "entry", json: sortedJSON({ sequence: this.#sequence, type, id, data, ...more }) });
    }

    resumeCheckpoint(sessionId, afterSeq) {
        // Without the entries it belongs to, a position would make the host skip what came before it.
        if (!this.#sendsEntries) {
            this.#logger.log("Chat: dropping a resume checkpoint; the host is not saving entries (set emitsEntryEvents to receive it)", "verbose");
            return;
        }
        this.emit({ event: "resumeCheckpoint", json: sortedJSON({ sessionId, afterSeq }) });
    }
}
