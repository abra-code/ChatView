// The clock and the timers of a chat. The store and the transports take theirs from here, so that a test can give one
// whose time it moves by hand (test/chat-scheduler.mjs) instead of waiting. A port of ChatScheduler.swift of the ChatView
// package, in milliseconds.

export class ChatScheduler {
    #timers = new Map();

    /** Milliseconds since 1970. */
    now() {
        return Date.now();
    }

    /**
     * Milliseconds from some moment in the past, on a clock that only runs forward: for how long something has been so.
     * The time of day can be set back meanwhile.
     */
    elapsed() {
        return performance.now();
    }

    /** Calls `action` once, `delay` milliseconds from now. A later call with the same key takes the place of this one. */
    schedule(key, delay, action) {
        this.cancel(key);
        this.#timers.set(key, setTimeout(() => {
            this.#timers.delete(key);
            action();
        }, delay));
    }

    /** Drops the waiting action of a key, if there is one. */
    cancel(key) {
        clearTimeout(this.#timers.get(key));
        this.#timers.delete(key);
    }
}
