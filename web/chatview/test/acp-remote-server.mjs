// A WebSocket server on 127.0.0.1 for the tests of acp-remote, whose messages a test writes by hand. Node has a client for
// WebSocket and no server, so the few frames that are needed are made here (RFC 6455).

import { createHash } from "node:crypto";
import { once } from "node:events";
import { createServer } from "node:http";

const TEXT = 1, CLOSE = 8, PING = 9;

function frame(opcode, payload) {
    const { length } = payload;
    const size = length < 126 ? 0 : length < 65_536 ? 2 : 8;
    const head = Buffer.alloc(2 + size);
    head[0] = 0x80 | opcode;
    head[1] = size === 0 ? length : size === 2 ? 126 : 127;
    if (size === 2) head.writeUInt16BE(length, 2);
    if (size === 8) head.writeBigUInt64BE(BigInt(length), 2);
    return Buffer.concat([head, payload]);
}

/** One client. `next()` waits for its next message, or fails after 5 seconds. */
class Client {
    #socket;
    #bytes = Buffer.alloc(0);
    #received = [];
    #readers = [];
    pings = 0;

    constructor(socket, request) {
        this.#socket = socket;
        this.headers = request.headers;
        this.path = request.url;
        this.closed = new Promise((resolve, reject) => {
            const timer = setTimeout(() => reject(new Error("the connection is still open after 15 seconds")), 15_000).unref();
            socket.on("close", () => { clearTimeout(timer); resolve(); });
        });
        this.closed.catch(() => {}); // many tests do not wait for it
        socket.on("error", () => {});
        socket.on("data", (bytes) => {
            this.#bytes = Buffer.concat([this.#bytes, bytes]);
            while (this.#takeFrame());
        });
    }

    #takeFrame() {
        const bytes = this.#bytes;
        if (bytes.length < 6) return false;
        let length = bytes[1] & 0x7F;
        let at = 2;
        if (length === 126) { length = bytes.readUInt16BE(2); at = 4; }
        else if (length === 127) { if (bytes.length < 10) return false; length = Number(bytes.readBigUInt64BE(2)); at = 10; }
        if (bytes.length < at + 4 + length) return false;
        const mask = bytes.subarray(at, at + 4);
        const payload = Buffer.from(bytes.subarray(at + 4, at + 4 + length)).map((byte, index) => byte ^ mask[index % 4]);
        this.#bytes = bytes.subarray(at + 4 + length);
        const opcode = bytes[0] & 0x0F;
        if (opcode === CLOSE) this.drop();
        if (opcode === PING) this.pings += 1;
        if (opcode === TEXT) {
            const message = JSON.parse(payload.toString());
            const reader = this.#readers.shift();
            if (reader) reader(message); else this.#received.push(message);
        }
        return true;
    }

    /** What has come and has not been read. */
    get unread() {
        return this.#received;
    }

    next() {
        if (this.#received.length > 0) return Promise.resolve(this.#received.shift());
        return new Promise((resolve, reject) => {
            const timer = setTimeout(() => reject(new Error("the client has sent nothing for 5 seconds")), 5_000);
            this.#readers.push((message) => { clearTimeout(timer); resolve(message); });
        });
    }

    /** The next message, which has to be a request or notification of this method. */
    async expect(method) {
        const message = await this.next();
        if (message.method !== method) throw new Error(`expected ${method}, got ${JSON.stringify(message)}`);
        return message;
    }

    /** Sends messages, together in one piece as a fast server does. */
    send(...messages) {
        this.sendText(...messages.map((message) => JSON.stringify({ jsonrpc: "2.0", ...message })));
    }

    sendText(...texts) {
        this.#socket.write(Buffer.concat(texts.map((text) => frame(TEXT, Buffer.from(text)))));
    }

    sendBinary(bytes) {
        this.#socket.write(frame(2, Buffer.from(bytes)));
    }

    /** Ends the connection without a word. */
    drop() {
        this.#socket.destroy();
    }
}

/** A server with `client()`, the next one to connect, and `count`, how many have. */
export async function startServer() {
    const clients = [];
    const readers = [];
    const all = [];
    const http = createServer((_, response) => response.writeHead(404).end());
    const server = {
        count: 0,
        isRefusing: false,
        client() {
            if (clients.length > 0) return Promise.resolve(clients.shift());
            return new Promise((resolve, reject) => {
                const timer = setTimeout(() => reject(new Error("nobody has connected for 5 seconds")), 5_000);
                readers.push((client) => { clearTimeout(timer); resolve(client); });
            });
        },
        /** Forgets the clients of the last test. */
        clear() {
            for (const client of all.splice(0)) client.drop();
            clients.length = 0;
            readers.length = 0;
            server.count = 0;
            server.isRefusing = false;
        },
        stop() {
            server.clear();
            http.close();
        },
    };
    http.on("upgrade", (request, socket) => {
        server.count += 1;
        if (server.isRefusing) {
            socket.destroy();
            return;
        }
        const accept = createHash("sha1").update(`${request.headers["sec-websocket-key"]}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest("base64");
        socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
        const client = new Client(socket, request);
        all.push(client);
        const reader = readers.shift();
        if (reader) reader(client); else clients.push(client);
    });
    http.listen(0, "127.0.0.1");
    await once(http, "listening");
    server.port = http.address().port;
    return server;
}

/** Waits until `condition` holds, for what comes over the network and has no other sign. */
export async function until(condition, what = "the condition") {
    const end = performance.now() + 5_000;
    while (!condition()) {
        if (performance.now() > end) throw new Error(`waited 5 seconds for ${what}`);
        await new Promise((resolve) => setTimeout(resolve, 1));
    }
}
