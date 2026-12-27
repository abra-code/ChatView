package com.abracode.chatview.openai

import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.concurrent.thread

/** Gives each connection to [serve], on a thread of its own. Serves until it is closed. */
internal class LoopbackServer(private val serve: (Socket) -> Unit) : AutoCloseable {
    private val listener = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
    val connections = CopyOnWriteArrayList<Socket>()
    val base get() = "http://127.0.0.1:${listener.localPort}"

    init {
        thread(isDaemon = true) {
            while (true) {
                val socket = try {
                    listener.accept()
                } catch (_: IOException) {
                    break
                }
                connections.add(socket)
                thread(isDaemon = true) {
                    try {
                        socket.use(serve)
                    } catch (_: IOException) {
                        // The client has gone.
                    }
                }
            }
        }
    }

    override fun close() {
        listener.close()
        connections.forEach { it.close() }
    }
}

/** The lines before the body, and the body. Null when the client has closed the connection. */
internal fun Socket.readRequest(): Pair<List<String>, ByteArray>? {
    val input = getInputStream()
    val head = StringBuilder()
    while (!head.endsWith("\r\n\r\n")) {
        val byte = input.read()
        if (byte < 0) {
            return null
        }
        head.append(byte.toChar())
    }
    val lines = head.trim().lines()
    val length = lines.firstOrNull { it.startsWith("Content-Length:", ignoreCase = true) }?.substringAfter(":")?.trim()?.toInt() ?: 0
    val body = ByteArray(length)
    var count = 0
    while (count < length) {
        val read = input.read(body, count, length - count)
        if (read < 0) {
            return null
        }
        count += read
    }
    return lines to body
}

internal fun Socket.write(text: String) = write(text.toByteArray())

internal fun Socket.write(bytes: ByteArray) {
    getOutputStream().write(bytes)
    getOutputStream().flush()
}

/** Waits until the client closes the connection. */
internal fun Socket.awaitEnd() {
    try {
        while (getInputStream().read() >= 0) {
            // Nothing more is expected.
        }
    } catch (_: IOException) {
        // Closed too.
    }
}
