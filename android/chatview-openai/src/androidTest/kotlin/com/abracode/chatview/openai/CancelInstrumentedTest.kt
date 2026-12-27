package com.abracode.chatview.openai

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicInteger

/**
 * On a device only. In the Java library of a computer, disconnect() clears a field that the thread of the request may be about
 * to use, and about one connection in a thousand is lost that way before its request is sent. Android's keeps the object and
 * marks it as canceled.
 */
class CancelInstrumentedTest {

    @Test
    fun aCancelAtAnyMomentLeavesNoConnection() = runBlocking {
        val open = AtomicInteger()
        val answered = AtomicInteger()
        val server = LoopbackServer { socket ->
            open.incrementAndGet()
            try {
                if (socket.readRequest() != null) {
                    answered.incrementAndGet()
                    socket.write("HTTP/1.1 200 OK\r\n\r\ndata: one\n")
                    socket.awaitEnd()
                }
            } finally {
                open.decrementAndGet()
            }
        }
        val client = UrlConnectionHttpClient()
        var early = 0
        repeat(1000) { round ->
            var isAnswered = false
            val reader = CoroutineScope(Dispatchers.Default).launch {
                val response = client.send(ChatHttpRequest("POST", server.base, emptyMap(), "{}".toByteArray()))
                isAnswered = true
                try {
                    awaitCancellation()
                } finally {
                    response.close()
                }
            }
            Thread.sleep(round % 4L, (round * 77_777) % 1_000_000)
            reader.cancelAndJoin()
            if (!isAnswered) {
                early += 1
            }
        }
        // A connection that was being made at the end can still arrive.
        var quiet = 0
        val end = System.nanoTime() + 5_000_000_000
        while (quiet < 20 && System.nanoTime() < end) {
            Thread.sleep(10)
            quiet = if (open.get() == 0) quiet + 1 else 0
        }
        assertEquals("connections that are still open", 0, open.get())
        assertTrue("$early canceled before the answer, ${answered.get()} answered", early in 1..999 && answered.get() > 0)
        server.close()
    }
}
