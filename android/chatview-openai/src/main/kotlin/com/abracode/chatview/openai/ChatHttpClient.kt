package com.abracode.chatview.openai

// Port of Sources/OpenAI/ChatHTTPClient.swift: what the transport needs from an HTTP library, so that the tests can put a
// scripted one there.

import java.io.ByteArrayOutputStream

internal class ChatHttpRequest(
    val method: String,
    val url: String,
    val headers: Map<String, String>,
    val body: ByteArray?,
)

internal fun interface ChatHttpClient {
    /**
     * Returns once the status is known. Canceling the calling coroutine ends the request at once, also while the answer is
     * read. Any other failure is a [ChatHttpException].
     */
    suspend fun send(request: ChatHttpRequest): ChatHttpResponse
}

/** An answer, to be read once, and closed. */
internal interface ChatHttpResponse {
    val status: Int

    /**
     * The next bytes, or null at the end. Nothing is read ahead, so a slow reader slows the server down, and the answer does
     * not pile up here.
     */
    suspend fun nextPiece(): ByteArray?

    /** Ends the request if the answer has not been read to its end. */
    fun close()
}

/** A failed request, with a sentence for people. */
internal class ChatHttpException(message: String) : Exception(message)

/** The lines of an answer as they arrive, without the empty ones. */
internal class ChatHttpLines(private val response: ChatHttpResponse) {
    private val splitter = ChatLineSplitter()
    private val ready = ArrayDeque<String>()
    private var isAtEnd = false

    /** Null at the end. */
    suspend fun next(): String? {
        while (ready.isEmpty() && !isAtEnd) {
            val piece = response.nextPiece()
            if (piece != null) {
                ready.addAll(splitter.add(piece))
            } else {
                isAtEnd = true
                splitter.finish()?.let { ready.add(it) }
            }
        }
        return ready.removeFirstOrNull()
    }
}

/** The first [limit] bytes, or as many as arrived before the end or a failure. */
internal suspend fun ChatHttpResponse.read(limit: Int): ByteArray {
    val collected = ByteArrayOutputStream()
    try {
        while (collected.size() < limit) {
            val piece = nextPiece() ?: break
            collected.write(piece, 0, minOf(piece.size, limit - collected.size()))
        }
    } catch (_: ChatHttpException) {
        // What arrived before the failure is the answer.
    }
    return collected.toByteArray()
}

/**
 * Cuts pieces of UTF-8 text into lines, at LF, CR LF or CR, as server-sent events do. It works on bytes, since a character
 * can be cut between two pieces, and holds back a line until its end is there. It leaves empty lines out.
 */
internal class ChatLineSplitter(private val maximumLineSize: Int = MAXIMUM_LINE_SIZE) {
    private val line = ByteArrayOutputStream()

    fun add(piece: ByteArray): List<String> {
        val lines = mutableListOf<String>()
        var start = 0
        // A CR LF counts as two ends with an empty line between them, which is left out.
        for (index in piece.indices) {
            if (piece[index] == LF || piece[index] == CR) {
                append(piece, start, index)
                finish()?.let { lines.add(it) }
                start = index + 1
            }
        }
        append(piece, start, piece.size)
        return lines
    }

    /** The last line, when the text does not end with a line end. */
    fun finish(): String? {
        if (line.size() == 0) {
            return null
        }
        val text = String(line.toByteArray(), Charsets.UTF_8)
        line.reset()
        return text
    }

    private fun append(piece: ByteArray, start: Int, end: Int) {
        if (end - start > maximumLineSize - line.size()) {
            throw ChatHttpException("the answer has a line longer than ${maximumLineSize / (1024 * 1024)} MB")
        }
        line.write(piece, start, end - start)
    }

    companion object {
        const val MAXIMUM_LINE_SIZE = 16 * 1024 * 1024
        private const val LF = '\n'.code.toByte()
        private const val CR = '\r'.code.toByte()
    }
}
