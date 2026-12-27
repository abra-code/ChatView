package com.abracode.chatview.openai

// Port of Tests/OpenAITests/PlatformHTTPClientTests.swift: HttpURLConnection against a server of the tests' own. Runs as a
// unit test and on a device, as the library is not the same there.

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.UnknownHostException
import java.net.Socket
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.zip.GZIPOutputStream

class UrlConnectionHttpClientTest {

    private val servers = mutableListOf<LoopbackServer>()
    private val client = UrlConnectionHttpClient()

    private fun server(serve: (Socket) -> Unit) = LoopbackServer(serve).also { servers.add(it) }

    @After
    fun closeServers() = servers.forEach { it.close() }

    private fun post(base: String, headers: Map<String, String> = emptyMap(), body: String = "{}") =
        ChatHttpRequest("POST", "$base/v1/chat/completions?a=1", headers, body.toByteArray())

    private fun get(url: String) = ChatHttpRequest("GET", url, emptyMap(), null)

    private suspend fun failure(client: ChatHttpClient = this.client, request: ChatHttpRequest): String? = try {
        withTimeout(10_000) {
            val response = client.send(request)
            while (response.nextPiece() != null) {
                // Up to the end or the failure.
            }
        }
        null
    } catch (error: ChatHttpException) {
        error.message
    }

    @Test
    fun theRequestArrivesAsWritten() = runBlocking {
        val received = CopyOnWriteArrayList<Pair<List<String>, ByteArray>>()
        val server = server { socket ->
            while (true) {
                received.add(socket.readRequest() ?: break)
                socket.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
            }
        }
        val headers = mapOf("Content-Type" to "application/json", "Authorization" to "Bearer key")
        val body = "{\"text\":\"\u00FC\"}" + " ".repeat(300_000)
        val response = client.send(post(server.base, headers, body))
        assertEquals(200, response.status)
        assertEquals("ok", String(response.read(100)))
        assertEquals("ok", String(client.send(get(server.base + "/v1/models")).read(100)))

        val (lines, sent) = received[0]
        assertEquals("POST /v1/chat/completions?a=1 HTTP/1.1", lines.first())
        assertTrue("$lines", lines.contains("Authorization: Bearer key") && lines.contains("Content-Type: application/json"))
        assertArrayEquals(body.toByteArray(), sent)
        assertEquals("GET /v1/models HTTP/1.1", received[1].first.first())
        assertEquals("an answer read to its end leaves its connection to the next request", 1, server.connections.size)
    }

    @Test
    fun linesArriveWhileTheServerStillSends() = runBlocking {
        val goOn = CountDownLatch(1)
        val server = server { socket ->
            socket.readRequest()
            socket.write("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nb\r\ndata: one\n\n\r\n")
            goOn.await(5, TimeUnit.SECONDS)
            socket.write("9\r\ndata: two\r\n0\r\n\r\n")
        }
        val lines = ChatHttpLines(client.send(post(server.base)))
        assertEquals("data: one", withTimeout(4_000) { lines.next() })
        goOn.countDown()
        assertEquals("data: two", lines.next())
        assertNull(lines.next())
        assertNull(lines.next())
    }

    @Test
    fun anErrorStatusHasItsBody() = runBlocking {
        // Not 401: on a computer the library gives no body with it, as it cannot send the request again.
        for (status in listOf(400, 404, 429, 500)) {
            val server = server { socket ->
                socket.readRequest()
                socket.write("HTTP/1.1 $status No\r\nContent-Length: 6\r\n\r\nreason")
            }
            val response = client.send(post(server.base))
            assertEquals(status, response.status)
            assertEquals("reason", String(response.read(100)))
        }
        val server = server { socket ->
            socket.readRequest()
            socket.write("HTTP/1.1 401 No\r\nContent-Length: 0\r\n\r\n")
        }
        val refused = client.send(post(server.base))
        assertEquals(401, refused.status)
        assertEquals(0, refused.read(100).size)
    }

    // MARK: - The end of a request

    /** A server that is silent after [beginning], and tells when the client has gone. */
    private fun silentServer(beginning: String, isAsked: CountDownLatch, isLeft: CountDownLatch) = server { socket ->
        socket.readRequest()
        socket.write(beginning)
        isAsked.countDown()
        socket.awaitEnd()
        isLeft.countDown()
    }

    @Test
    fun aCancelEndsTheRequestWhileTheServerIsSilent() = runBlocking {
        for (beginning in listOf("", "HTTP/1.1 200 OK\r\n\r\ndata: one\n")) {
            val isAsked = CountDownLatch(1)
            val isLeft = CountDownLatch(1)
            val server = silentServer(beginning, isAsked, isLeft)
            val reader = CoroutineScope(Dispatchers.Default).launch {
                val response = client.send(post(server.base))
                try {
                    while (response.nextPiece() != null) {
                        // The second piece never comes.
                    }
                } finally {
                    response.close()
                }
            }
            assertTrue(isAsked.await(5, TimeUnit.SECONDS))
            withTimeout(2_000) { reader.cancelAndJoin() }
            assertTrue("the connection must close", isLeft.await(5, TimeUnit.SECONDS))
        }
    }

    @Test
    fun anUnreadAnswerEndsWhenItIsClosed() = runBlocking {
        val isLeft = CountDownLatch(1)
        val server = silentServer("HTTP/1.1 200 OK\r\n\r\ndata: one\n", CountDownLatch(1), isLeft)
        client.send(post(server.base)).close()
        assertTrue(isLeft.await(5, TimeUnit.SECONDS))
    }

    @Test
    fun aSlowReaderSlowsTheServer() = runBlocking {
        val total = 64 * 1024 * 1024
        var sent = 0
        val server = server { socket ->
            socket.readRequest()
            socket.write("HTTP/1.1 200 OK\r\nContent-Length: $total\r\n\r\n")
            val piece = ByteArray(64 * 1024)
            while (sent < total) {
                socket.write(piece)
                sent += piece.size
            }
        }
        val response = client.send(get(server.base))
        Thread.sleep(500)
        assertTrue("$sent bytes were sent before anybody read", sent < total / 2)
        var received = 0
        while (true) {
            received += (response.nextPiece() ?: break).size
        }
        assertEquals(total, received)
    }

    @Test
    fun aCompressedAnswerIsReadInPieces() = runBlocking {
        val size = 32 * 1024 * 1024
        val packed = ByteArrayOutputStream().also { output -> GZIPOutputStream(output).use { it.write(ByteArray(size)) } }.toByteArray()
        var isWanted = false
        val server = server { socket ->
            val (lines, _) = socket.readRequest() ?: return@server
            isWanted = lines.any { it.startsWith("Accept-Encoding:", ignoreCase = true) && it.contains("gzip") }
            socket.write("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: ${packed.size}\r\n\r\n")
            socket.write(packed)
        }
        val response = client.send(get(server.base))
        var received = 0
        while (true) {
            val piece = response.nextPiece() ?: break
            assertTrue(piece.size <= 64 * 1024)
            received += piece.size
        }
        // Android asks for compression and unpacks it by itself.
        assertEquals(if (isWanted) size else packed.size, received)
    }

    // MARK: - Failures

    @Test
    fun aDroppedConnectionIsAnError() = runBlocking {
        for (beginning in listOf(
            "", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nb\r\ndata: one\n\n\r\n",
        )) {
            val server = server { socket ->
                socket.readRequest()
                socket.write(beginning)
            }
            assertFalse("after \"$beginning\"", failure(request = post(server.base)).isNullOrEmpty())
            assertEquals("a prompt is not sent twice", 1, server.connections.size)
        }
    }

    @Test
    fun aRefusedConnectionAndASilentServer() = runBlocking {
        val port = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }
        assertEquals("the server cannot be reached, or refused the connection", failure(request = get("http://127.0.0.1:$port/")))
        val server = server { it.awaitEnd() }
        assertEquals("the server did not answer in time", failure(UrlConnectionHttpClient(timeout = 200), get(server.base)))
        // Without a request, as looking up a name asks a server elsewhere.
        assertEquals("the server's name was not found", UrlConnectionHttpClient.text(UnknownHostException("chat.example")))
    }

    @Test
    fun httpsToAPlainServerFails() = runBlocking {
        val server = server { socket ->
            socket.write("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
            socket.awaitEnd()
        }
        val message = failure(request = get(server.base.replace("http:", "https:")))
        assertTrue(message, message!!.startsWith("there is no secure connection to the server"))
    }

    @Test
    fun aHeaderThatCannotBeSentIsRefusedWithoutItsValue() = runBlocking {
        for ((value, problem) in listOf(
            "s3cret\r\nX-Other: 1" to "a line break in it", "s3cret\n" to "a line break in it", "s3\u0000cret" to "a line break in it",
            "\u201Cs3cret\u201D" to "a character that cannot be sent", "s3cret\t" to "a character that cannot be sent",
        )) {
            assertEquals("the Authorization header has $problem", failure(request = post("http://127.0.0.1:1", mapOf("Authorization" to value))))
        }
    }

    // MARK: - Redirects

    @Test
    fun aRedirectIsRefused() = runBlocking {
        val target = server { it.awaitEnd() }
        val elsewhere = "the server redirects to another address, which is not followed"
        for ((location, text) in listOf(
            "https://user:s3cret@api.example.com:8443/v1?key=s3cret#s3cret" to "the server redirects to https://api.example.com, which is not followed",
            "/elsewhere?key=s3cret" to "the server redirects to http://127.0.0.1, which is not followed",
            "//[2001:db8::1]/v1" to "the server redirects to http://[2001:db8::1], which is not followed",
            "${target.base}/v1" to "the server redirects to http://127.0.0.1, which is not followed",
            null to elsewhere,
            // A host that would put a line break or a direction mark in the text is not named.
            "https://api.example.com%0D%0Afake/v1" to elsewhere,
            "https://a%E2%80%AEb.example/v1" to elsewhere,
        )) {
            for (status in listOf(301, 302, 303, 307, 308)) {
                val isLeft = CountDownLatch(1)
                val server = server { socket ->
                    socket.readRequest()
                    // The body has no end, so it must not be read.
                    socket.write("HTTP/1.1 $status Moved\r\n" + (location?.let { "Location: $it\r\n" } ?: "") + "\r\n")
                    socket.awaitEnd()
                    isLeft.countDown()
                }
                assertEquals(text, failure(request = post(server.base, mapOf("Authorization" to "Bearer s3cret"))))
                assertTrue("the connection must close", isLeft.await(5, TimeUnit.SECONDS))
            }
        }
        assertEquals("nothing may go to the new address", 0, target.connections.size)
    }
}
