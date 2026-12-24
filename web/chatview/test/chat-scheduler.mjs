// The time of a chat in tests (src/ChatScheduler.js): it stands still until a test moves it.

export class TestScheduler {
    #time;
    #elapsed = 0;
    #actions = new Map();

    constructor(time = 1_783_695_600_000) { // 2026-07-10T15:00:00Z
        this.#time = time;
    }

    /** The keys of the actions that wait. */
    get waiting() {
        return [...this.#actions.keys()];
    }

    now() {
        return this.#time;
    }

    elapsed() {
        return this.#elapsed;
    }

    /** Sets the time of day, as a user or the network can. What waits is due as long from now as before. */
    setClock(time) {
        for (const waiting of this.#actions.values()) waiting.due += time - this.#time;
        this.#time = time;
    }

    schedule(key, delay, action) {
        this.#actions.delete(key); // so that a renewed one goes to the end
        this.#actions.set(key, { due: this.#time + delay, action });
    }

    cancel(key) {
        this.#actions.delete(key);
    }

    /** Moves the time and runs what falls due on the way, each action at its own time, also those the actions add. */
    advance(milliseconds) {
        const end = this.#time + milliseconds;
        const elapsedAtEnd = this.#elapsed + milliseconds;
        for (;;) {
            const next = [...this.#actions].filter(([, { due }]) => due <= end).sort(([, a], [, b]) => a.due - b.due)[0];
            if (!next) break;
            const [key, { due, action }] = next;
            this.#actions.delete(key);
            this.#time = Math.max(this.#time, due);
            this.#elapsed = elapsedAtEnd - (end - this.#time);
            action();
        }
        this.#time = end;
        this.#elapsed = elapsedAtEnd;
    }
}
