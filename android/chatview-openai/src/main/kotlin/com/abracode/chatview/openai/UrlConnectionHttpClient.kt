package com.abracode.chatview.openai

// ChatHttpClient with the system's HttpURLConnection. Redirects are refused, as on Linux and Windows: following one could
// hand the API key and the conversation to another server.

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asExecutor
import kotlinx.coroutines.suspendCancellableCoroutine
import java.io.IOException
import java.io.InputStream
import java.net.ConnectException
import java.net.HttpURLConnection
import java.net.NoRouteToHostException
import java.net.SocketTimeoutException
import java.net.URI
import java.net.URL
import java.net.UnknownHostException
import java.util.concurrent.Executor
import javax.net.ssl.SSLException
import kotlin.coroutines.resumeWithException

/** @param timeout How long the server may stay silent, in milliseconds. */
internal class UrlConnectionHttpClient(private val timeout: Int = 120_000) : ChatHttpClient {

    override suspend fun send(request: ChatHttpRequest): ChatHttpResponse {
        refusal(request.headers)?.let { throw ChatHttpException(it) }
        val connection = try {
            URL(request.url).openConnection() as? HttpURLConnection
        } catch (_: IOException) {
            null
        } ?: throw ChatHttpException("the address cannot be used for a request")
        val running = Running(connection)
        val status = running.blocking {
            connection.requestMethod = request.method
            connection.instanceFollowRedirects = false
            connection.useCaches = false
            connection.connectTimeout = timeout
            connection.readTimeout = timeout
            request.headers.forEach { (name, value) -> connection.setRequestProperty(name, value) }
            if (request.body != null) {
                connection.doOutput = true
                // Without it the library keeps the body, to send it again by itself when the connection breaks.
                connection.setFixedLengthStreamingMode(request.body.size)
            }
            connection.connect()
            // A cancel before this point found no connection to end.
            running.throwIfEnded()
            if (request.body != null) {
                connection.outputStream.use { it.write(request.body) }
            }
            val status = connection.responseCode
            redirect(status, connection.getHeaderField("Location"), request.url)?.let { throw ChatHttpException(it) }
            running.input = when {
                status < 0 -> throw ChatHttpException("the server's answer cannot be read")
                // getInputStream() throws for these.
                status >= 400 -> connection.errorStream
                else -> connection.inputStream
            }
            status
        }
        return Response(status, running)
    }

    private class Response(override val status: Int, private val running: Running) : ChatHttpResponse {
        private val buffer = ByteArray(16 * 1024)

        override suspend fun nextPiece(): ByteArray? = running.blocking {
            val count = running.input?.read(buffer) ?: -1
            if (count >= 0) {
                buffer.copyOf(count)
            } else {
                // Closed at its end, so that the connection can be used again.
                running.input?.close()
                running.isComplete = true
                null
            }
        }

        override fun close() = running.end()
    }

    /** A request that runs. Its calls block, so they are made on threads of their own. */
    private class Running(private val connection: HttpURLConnection) {
        @Volatile private var isEnded = false
        @Volatile var isComplete = false
        @Volatile var input: InputStream? = null

        /**
         * Waits for [call]. A cancel does not wait for its thread, so Stop takes effect at once. The request ends with any
         * failure.
         */
        suspend fun <T> blocking(call: () -> T): T = suspendCancellableCoroutine { continuation ->
            continuation.invokeOnCancellation { end() }
            threads.execute {
                try {
                    throwIfEnded()
                    val result = call()
                    // A cancel can have come too early to find what it ends, or can come before the coroutine goes on. Nobody
                    // will close the answer then.
                    if (isEnded) {
                        connection.disconnect()
                    }
                    continuation.resume(result) { _, _, _ -> end() }
                } catch (error: Exception) {
                    connection.disconnect()
                    continuation.resumeWithException(error as? ChatHttpException ?: ChatHttpException(text(error)))
                }
            }
        }

        fun throwIfEnded() {
            if (isEnded) {
                throw ChatHttpException("the request was canceled")
            }
        }

        fun end() {
            if (isComplete || isEnded) {
                return
            }
            isEnded = true
            // On another thread: closing a secure connection writes to the network, which the main thread may not do.
            threads.execute { connection.disconnect() }
        }
    }

    companion object {
        private val threads: Executor = Dispatchers.IO.asExecutor()

        /**
         * Why a request cannot have these headers, or null. A line break would start another header. The library refuses it
         * too, but with the value in its message.
         */
        private fun refusal(headers: Map<String, String>): String? {
            for ((name, value) in headers) {
                if (value.any { it == '\r' || it == '\n' || it == '\u0000' }) {
                    return "the $name header has a line break in it"
                }
                if (value.any { it !in ' '..'~' }) {
                    return "the $name header has a character that cannot be sent"
                }
            }
            return null
        }

        /**
         * A sentence about a redirect, or null if the answer is none. It names the new address by its scheme and host only.
         * The rest can hold a password or a key.
         */
        internal fun redirect(status: Int, location: String?, from: String): String? {
            if (status !in listOf(301, 302, 303, 307, 308)) {
                return null
            }
            val target = try {
                location?.let { URI(from).resolve(URI(it)) }
            } catch (_: Exception) {
                null
            }
            // The characters are the server's: anything unusual, such as a direction mark, stays out of the text.
            val host = target?.host?.takeIf { name -> name.isNotEmpty() && name.all { it in '!'..'~' } }
                ?: return "the server redirects to another address, which is not followed"
            return "the server redirects to ${target.scheme}://$host, which is not followed"
        }

        fun text(error: Exception): String = when (error) {
            is SocketTimeoutException -> "the server did not answer in time"
            is UnknownHostException -> "the server's name was not found"
            is ConnectException, is NoRouteToHostException -> "the server cannot be reached, or refused the connection"
            is SSLException -> "there is no secure connection to the server: ${error.message}"
            // Such as Android's sentence about http that the app does not allow.
            else -> error.message ?: error.javaClass.simpleName
        }
    }
}
