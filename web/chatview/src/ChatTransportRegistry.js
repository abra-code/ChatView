// The transports a page has, by protocol name. `local` and `local-p2p`, which play a script, are always there; a host can put
// another one in the place of `local-p2p`. Every other one is a module of its own, or the host's, that registers itself when it
// is imported. A port of ChatTransportRegistry.swift of the ChatView package.

import { errorText } from "./ChatTransport.js";
import { LocalChatTransport } from "./LocalChatTransport.js";
import { LocalP2PTransport } from "./LocalP2PTransport.js";

const LOCAL = "local";
const METHODS = ["start", "send", "stop", "primeHistory", "reserveIDs"];

export class ChatTransportRegistry {
    #factories = new Map([["local-p2p", (config) => new LocalP2PTransport(config)]]);

    /** For what goes wrong while registering; `make` gets the logger of the chat. */
    logger = { log: (message, level) => (level === "warning" ? console.warn(message) : undefined) };

    /**
     * Registers `factory(config, logger)`, which returns a ChatTransport (ChatTransport.js) or throws when the
     * configuration is not complete. `config` is `{ protocolName, settings }`. The latest registration of a name counts.
     */
    register(name, factory) {
        if (name === LOCAL) {
            this.logger.log("Chat: transport name 'local' is reserved (the built-in transport); ignoring registration", "warning");
            return;
        }
        if (typeof name !== "string" || name === "") {
            this.logger.log("Chat: a transport name must be non-empty; ignoring registration", "warning");
            return;
        }
        if (this.#factories.has(name)) {
            this.logger.log(`Chat: transport '${name}' re-registered; the latest registration wins`, "info");
        }
        this.#factories.set(name, factory);
    }

    isRegistered(name) {
        return name === LOCAL || this.#factories.has(name);
    }

    /**
     * The transport for a configuration. A name nobody registered will not be there later either, so it gives `local`,
     * with a warning. null when the factory throws: the configuration is not complete yet, and the chat waits for another. null
     * too when the factory returns something else than a transport.
     */
    make(protocolName, settings, logger) {
        const config = { protocolName, settings };
        if (protocolName === LOCAL) return new LocalChatTransport(config);
        const factory = this.#factories.get(protocolName);
        if (!factory) {
            logger.log(`Chat transport '${protocolName}' is not registered (import its module, or call registerTransport); using 'local'`, "warning");
            return new LocalChatTransport(config);
        }
        try {
            const transport = factory(config, logger);
            if (METHODS.every((method) => typeof transport?.[method] === "function")) return transport;
            logger.log(`Chat transport '${protocolName}': its factory returned no ChatTransport (an async factory returns a promise)`, "error");
            return null;
        } catch (error) {
            logger.log(`Chat transport '${protocolName}' not viable yet (${errorText(error)}); awaiting a complete config`, "verbose");
            return null;
        }
    }
}

/** The registry every chat of the page uses. */
export const transportRegistry = new ChatTransportRegistry();

export const registerTransport = (name, factory) => transportRegistry.register(name, factory);
