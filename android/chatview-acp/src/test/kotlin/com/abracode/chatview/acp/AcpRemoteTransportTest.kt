package com.abracode.chatview.acp

// Port of the transport half of Tests/ACPTests/ChatACPRemoteTests.swift. Same
// scenarios, same names camelCased, same assertions - the two suites are meant to be diffable, so a behavior that
// drifts on one platform shows up as a test that exists only on the other.
//
// The bridge these tests talk to is ScriptedBridge in TestSupport.kt, written from the wire spec
// rather than from the Swift bridge, which is what makes it a conformance check rather than a mirror.

import com.abracode.chatview.ChatCommand
import com.abracode.chatview.ChatEvent
import com.abracode.chatview.ChatTransportConfig
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AcpRemoteTransportTest {

    private class Harness(
        val transport: AcpRemoteTransport,
        val factory: ScriptedSocketFactory,
        val collector: EventCollector,
        val logger: RecordingLogger,
    )

    private fun makeTransport(
        settings: Map<String, Any?> = emptyMap(),
        bridge: ScriptedBridge,
        logger: RecordingLogger = RecordingLogger(),
        configure: ((Int, ScriptedSocket) -> Unit)? = null,
    ): Harness {
        val merged = buildJsonObject {
            put("url", "ws://127.0.0.1:8737/acp")
            put("token", "T")
            for ((key, value) in settings) {
                when (value) {
                    is String -> put(key, value)
                    is Int -> put(key, value)
                    is Double -> put(key, value)
                    is Boolean -> put(key, value)
                    else -> Unit
                }
            }
        }
        val factory = ScriptedSocketFactory { index, socket ->
            bridge.attachTo(socket)
            configure?.invoke(index, socket)
        }
        val transport = AcpRemoteTransport(
            config = ChatTransportConfig(protocolName = "acp-remote", settings = merged),
            logger = logger,
            webSocketFactory = factory,
        )
        val collector = EventCollector()
        collector.start(transport)
        return Harness(transport, factory, collector, logger)
    }

    /** Releases a harness built for a construction-only check: an unstopped transport leaks its channel + scope. */
    private fun Harness.close() = runBlocking {
        transport.stop()
        collector.stop()
    }

    private fun agentChunk(text: String): JsonObject = buildJsonObject {
        putJsonObject("update") {
            put("sessionUpdate", "agent_message_chunk")
            putJsonObject("content") {
                put("type", "text")
                put("text", text)
            }
        }
    }

    private fun permissionRequestFrame(id: Int, requestKey: String = "perm-1"): JsonObject = buildJsonObject {
        put("jsonrpc", "2.0")
        put("id", id)
        put("method", "session/request_permission")
        putJsonObject("params") {
            put("sessionId", "sess-1")
            put("requestKey", requestKey)
            putJsonObject("toolCall") {
                put("toolCallId", "call-1")
                put("title", "Edit main.kt")
            }
            putJsonArray("options") {
                add(
                    buildJsonObject {
                        put("optionId", "allow")
                        put("name", "Allow")
                        put("kind", "allow_once")
                    },
                )
                add(
                    buildJsonObject {
                        put("optionId", "deny")
                        put("name", "Deny")
                        put("kind", "reject_once")
                    },
                )
            }
        }
    }

    // MARK: - Config validation

    @Test(expected = AcpRemoteError::class)
    fun config_missingUrlThrows() {
        AcpRemoteTransport(ChatTransportConfig(settings = JsonObject(emptyMap())), RecordingLogger())
    }

    @Test
    fun config_insecureUrlPolicy() {
        fun make(vararg pairs: Pair<String, Any>): Result<AcpRemoteTransport> = runCatching {
            val settings = buildJsonObject {
                for ((key, value) in pairs) {
                    when (value) {
                        is String -> put(key, value)
                        is Boolean -> put(key, value)
                        else -> Unit
                    }
                }
            }
            AcpRemoteTransport(ChatTransportConfig(settings = settings), RecordingLogger())
        }

        // A token that is remote code execution must not go over cleartext to a public host.
        assertTrue("cleartext to a public host must be refused", make("url" to "ws://public.example/acp").isFailure)
        assertTrue(make("url" to "ws://192.168.1.10:8737/acp").isSuccess)
        assertTrue(make("url" to "ws://mac.local:8737/acp").isSuccess)
        assertTrue("Tailscale CGNAT is a private network", make("url" to "ws://100.72.1.4:8737/acp").isSuccess)
        assertTrue(make("url" to "wss://public.example/acp").isSuccess)
        assertTrue(make("url" to "ws://public.example/acp", "allowInsecure" to true).isSuccess)
        assertTrue("only ws/wss are transports here", make("url" to "http://mac.local/acp").isFailure)
        // A bracketed IPv6 literal is a perfectly ordinary loopback bridge address, and the gate runs on the host
        // the socket will actually be opened with - so it must see `::1`, not `[::1]`.
        assertTrue(make("url" to "ws://[::1]:8737/acp").isSuccess)
        assertTrue(make("url" to "ws://[fd00::5]:8737/acp").isSuccess)
        assertTrue("a public IPv6 host over cleartext is still refused", make("url" to "ws://[2606:4700::1]/acp").isFailure)
        // Rejected by the parser that will connect it, at construction, rather than thrown out of start().
        assertTrue("a port no URL can carry", make("url" to "ws://127.0.0.1:99999/acp").isFailure)
        assertTrue(make("url" to "not a url at all").isFailure)
    }

    @Test
    fun aRefusedAddressIsNotShown() {
        for (url in listOf(
            "ws://user:s3cret@[broken/acp?key=s3cret", "s3cret", "s3cret:pass@mac.local", "s3cret://mac.local",
            "http://user:s3cret@mac.local/acp", "ws://user:s3cret@public.example/acp?key=s3cret",
        )) {
            val config = ChatTransportConfig(settings = buildJsonObject { put("url", url) })
            val error = runCatching { AcpRemoteTransport(config, RecordingLogger()) }.exceptionOrNull()
            assertTrue(url, error is AcpRemoteError)
            assertFalse("$error", "$error".contains("s3cret"))
        }
    }

    @Test
    fun aConnectionErrorDoesNotShowTheAddress() {
        // Port 1 refuses the connection.
        val settings = buildJsonObject {
            put("url", "ws://user:s3cret@127.0.0.1:1/acp?key=s3cret")
            put("token", "s3cret")
        }
        val logger = RecordingLogger()
        val transport = AcpRemoteTransport(ChatTransportConfig(settings = settings), logger)
        val collector = EventCollector()
        collector.start(transport)
        runBlocking { transport.start() }
        collector.waitFor("the error") { collector.events().any { it is ChatEvent.Error } }
        runBlocking { transport.stop() }
        collector.stop()
        val shown = collector.events().toString() + logger.all()
        assertFalse(shown, shown.contains("s3cret"))
    }

    @Test
    fun config_spoofedHostsAreRefusedByTheFactory() {
        // The factory is the gate that matters: isPrivateHost is only as good as the value it is handed, and these
        // are the names that read as private to a sloppy parser.
        fun build(raw: String) = runCatching {
            AcpRemoteTransport(
                ChatTransportConfig(settings = buildJsonObject { put("url", raw) }),
                RecordingLogger(),
            )
        }

        for (raw in listOf(
            "ws://127.0.0.1.evil.com/acp",
            "ws://10.0.0.1.example.com/acp",
            "ws://127.0.0.1./acp",
            // Percent-encoded dot: the host OkHttp resolves is 127.0.0.1.evil.com, an address an attacker owns.
            "ws://127.0.0.1%2eevil.com/acp",
        )) {
            assertTrue("$raw must not get the token onto cleartext", build(raw).isFailure)
        }

        // Userinfo, by contrast, is ALLOWED - and that is the point of validating the URL that will be dialed
        // rather than a separately parsed copy. Whatever sits before the last '@', the socket opens to 127.0.0.1.
        assertTrue(
            "a loopback host is loopback however the authority is written",
            build("ws://a@b@127.0.0.1/acp").isSuccess,
        )
    }

    @Test
    fun config_privateHostClassification() {
        for (host in listOf(
            "127.0.0.1", "localhost", "mac.local", "10.0.0.5", "192.168.1.2",
            "172.16.0.1", "172.31.255.255", "169.254.1.1", "100.64.0.1",
        )) {
            assertTrue("$host should be private", AcpRemoteTransport.isPrivateHost(host))
        }
        // IPv6, and the trailing root dot of a name.
        for (host in listOf("::1", "fd00::1", "fe80::1%en0", "mac.local.", "localhost.", "a.localhost.")) {
            assertTrue("$host should be private", AcpRemoteTransport.isPrivateHost(host))
        }
        for (host in listOf("example.com", "8.8.8.8", "172.32.0.1", "100.128.0.1", "", "2606:4700::1")) {
            assertFalse("$host should NOT be private", AcpRemoteTransport.isPrivateHost(host))
        }
        // An address has no root dot: the system looks these up as names, so whoever answers chooses where they lead.
        for (host in listOf(
            "127.0.0.1.", "10.0.0.1.", "192.168.1.2.", "100.64.0.1.", "::1.", "fd00::1.", "127.0.0.1..", "localhost..",
            "mac.local..", ".",
        )) {
            assertFalse("$host must not read as private", AcpRemoteTransport.isPrivateHost(host))
        }
        // The spoofing cases the gate exists for: an attacker who registers these names must not be handed the
        // token over plain ws://. It fails CLOSED - every label must parse, or the host is public.
        for (host in listOf(
            "127.0.0.1.evil.com", "0177.0.0.1", "10.0.0.1.example.com", "10.0.0", "999.1.1.1",
            "10.0.0.1.2", "127.0.0.01", "10.0.0.256", "192.168.1.evil", "a.10.b.0.c.0.d.1.evil.com",
        )) {
            assertFalse("$host must not read as private", AcpRemoteTransport.isPrivateHost(host))
        }
    }

    @Test
    fun config_handshakeTimeoutDefaultAndClamping() {
        val bridge = ScriptedBridge()
        val defaulted = makeTransport(bridge = bridge)
        assertEquals(15.0, defaulted.transport.handshakeTimeout, 0.001)
        defaulted.close()

        val none = makeTransport(settings = mapOf("handshakeTimeoutSeconds" to 0), bridge = bridge)
        assertEquals("0 means no watchdog", 0.0, none.transport.handshakeTimeout, 0.001)
        none.close()

        val absurd = makeTransport(settings = mapOf("handshakeTimeoutSeconds" to 1e18), bridge = bridge)
        assertEquals("a nonsense value must clamp, not overflow", 86_400.0, absurd.transport.handshakeTimeout, 0.001)
        absurd.close()
    }

    // MARK: - Connect

    @Test
    fun connect_newSessionEmitsReadyAndInfo() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(settings = mapOf("session" to "new"), bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }

        assertEquals(
            "the session is announced before anything else can arrive",
            listOf("state:connecting", "ready:sess-1", "info:sess-1:resumed=false", "state:connected"),
            h.collector.log().take(4),
        )
        h.transport.stop()
    }

    @Test
    fun connect_sessionInfoCarriesTheAgentIdentityFromTheBridge() = runBlocking {
        val h = makeTransport(bridge = ScriptedBridge())
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }

        val info = h.collector.events().filterIsInstance<com.abracode.chatview.ChatEvent.SessionInfo>().first().info
        assertEquals("a phone has no other way to learn what agent it is talking to", "scripted-agent", info.agentName)
        assertEquals("9.9", info.agentVersion)
        assertNull("the agent's pid is a fact about the bridge host, not this client", info.agentPid)
        h.transport.stop()
    }

    @Test
    fun connect_tokenTravelsInBandAndAsABearerHeader() = runBlocking {
        val h = makeTransport(bridge = ScriptedBridge())
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }

        val socket = h.factory.socket(0)!!
        assertEquals("Bearer T", socket.upgradeRequest?.header("Authorization"))
        val initialize = socket.frames("initialize").first()["params"]!!.jsonObject
        assertEquals("the bridge validates the in-band copy", "T", initialize.str("bridgeToken"))
        h.transport.stop()
    }

    @Test
    fun connect_handshakeWatchdogClosesTheSocket() = runBlocking {
        // A socket that never answers anything: the watchdog must close it rather than hang.
        val h = makeTransport(
            settings = mapOf("handshakeTimeoutSeconds" to 0.3),
            bridge = ScriptedBridge(),
            configure = { _, socket -> socket.onSend = { _, _ -> } },
        )
        h.transport.start()
        h.collector.waitFor("the watchdog to fire", timeoutMs = 5_000) {
            h.collector.log().any { it.startsWith("error:false:") }
        }
        assertTrue(
            "the watchdog closes the SOCKET; racing the request against a timeout deadlocks",
            h.factory.socket(0)?.isClosed() == true,
        )
        h.transport.stop()
    }

    @Test
    fun connect_healthyConnectionSurvivesPastTheHandshakeTimeout() = runBlocking {
        val h = makeTransport(settings = mapOf("handshakeTimeoutSeconds" to 0.3), bridge = ScriptedBridge())
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }

        // The watchdog's other half: it must be RETIRED on success. Without that it closes every healthy
        // connection once the timeout elapses, which in production looks like the agent dropping the user
        // mid-conversation.
        delay(700)
        assertFalse(
            "a connection that handshook successfully must not be closed by its watchdog",
            h.factory.socket(0)?.isClosed() ?: true,
        )
        assertFalse(h.collector.log().contains("state:reconnecting"))
        h.transport.stop()
    }

    // MARK: - Turn demux

    @Test
    fun turn_promptMapsToEvents() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val socket = h.factory.socket(0)!!

        h.transport.send(ChatCommand.Prompt("hello"))
        h.collector.waitFor("the prompt to reach the wire") { socket.frames("session/prompt").isNotEmpty() }
        val echoKey = socket.frames("session/prompt").first()["params"]!!.jsonObject.str("echoKey")!!

        // Our own user message comes back and must NOT be rendered again.
        bridge.push(
            socket,
            "bridge/user_message",
            buildJsonObject {
                put("turn", 1)
                put("echoKey", echoKey)
                putJsonArray("content") {
                    add(
                        buildJsonObject {
                            put("type", "text")
                            put("text", "hello")
                        },
                    )
                }
            },
        )
        bridge.push(socket, "session/update", agentChunk("Hi "))
        bridge.push(socket, "session/update", agentChunk("there."))
        bridge.push(
            socket,
            "bridge/turn_ended",
            buildJsonObject {
                put("turn", 1)
                put("stopReason", "end_turn")
            },
        )

        h.collector.waitFor("the turn to close") { h.collector.log().any { it.startsWith("end:") } }
        val log = h.collector.log()
        assertFalse(
            "our own echo must be suppressed - the store already appended it",
            log.any { it.startsWith("start:") && it.endsWith(":local") },
        )
        assertTrue("ids derive from seq; saw $log", log.contains("start:acpr-m-2:agent"))
        assertTrue(log.contains("delta:acpr-m-2:Hi "))
        assertTrue("a second chunk extends the same bubble", log.contains("delta:acpr-m-2:there."))
        assertTrue(log.contains("end:acpr-m-2:end_turn"))
        h.transport.stop()
    }

    @Test
    fun turn_anotherDevicesUserMessageIsRendered() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val socket = h.factory.socket(0)!!

        // An echoKey we never minted: somebody else typed this.
        bridge.push(
            socket,
            "bridge/user_message",
            buildJsonObject {
                put("turn", 1)
                put("echoKey", "someone-else")
                putJsonArray("content") {
                    add(
                        buildJsonObject {
                            put("type", "text")
                            put("text", "from the laptop")
                        },
                    )
                }
            },
        )
        h.collector.waitFor("the other device's message") {
            h.collector.log().any { it.startsWith("delta:") && it.endsWith("from the laptop") }
        }
        assertTrue(h.collector.log().contains("start:acpr-m-1:local"))
        h.transport.stop()
    }

    @Test
    fun turn_endWithNoOpenBubbleStillCloses() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val socket = h.factory.socket(0)!!

        bridge.push(
            socket,
            "bridge/turn_ended",
            buildJsonObject {
                put("turn", 1)
                put("stopReason", "cancelled")
            },
        )
        // Without this the store's streaming flag never clears and the composer stays disabled.
        h.collector.waitFor("a terminal messageEnd") { h.collector.log().contains("end:acpr-turn-1:cancelled") }
        h.transport.stop()
    }

    @Test
    fun turn_thoughtsSegmentSeparatelyFromMessages() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val socket = h.factory.socket(0)!!

        bridge.push(
            socket,
            "session/update",
            buildJsonObject {
                putJsonObject("update") {
                    put("sessionUpdate", "agent_thought_chunk")
                    putJsonObject("content") {
                        put("type", "text")
                        put("text", "thinking")
                    }
                }
            },
        )
        bridge.push(socket, "session/update", agentChunk("answer"))

        h.collector.waitFor("both items") { h.collector.log().any { it.startsWith("delta:acpr-m-2") } }
        assertTrue(h.collector.log().contains("thought:acpr-t-1:thinking"))
        h.transport.stop()
    }

    @Test
    fun turn_roleSwitchClosesThePreviousBubble() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val socket = h.factory.socket(0)!!

        bridge.push(socket, "session/update", agentChunk("from the agent"))
        bridge.push(
            socket,
            "session/update",
            buildJsonObject {
                putJsonObject("update") {
                    put("sessionUpdate", "user_message_chunk")
                    putJsonObject("content") {
                        put("type", "text")
                        put("text", "from a person")
                    }
                }
            },
        )

        h.collector.waitFor("both bubbles") { h.collector.log().any { it.startsWith("start:acpr-m-2") } }
        // Without the close, the first bubble stays streaming until the turn ends - and the turn-end only closes
        // the newest id, so it never closes at all.
        assertTrue(
            "a role switch must close the bubble it replaces; saw ${h.collector.log()}",
            h.collector.log().contains("end:acpr-m-1:-"),
        )
        h.transport.stop()
    }

    @Test
    fun turn_duplicateSeqsAreIgnored() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val socket = h.factory.socket(0)!!

        bridge.pushAt(socket, 1, "session/update", agentChunk("once"))
        h.collector.waitFor("the first delivery") { h.collector.log().any { it.endsWith(":once") } }
        // At-least-once delivery plus idempotent processing: re-delivery must be a no-op.
        bridge.pushAt(socket, 1, "session/update", agentChunk("once"))
        delay(100)
        assertEquals(
            "a seq at or below lastSeq must be dropped",
            1,
            h.collector.log().count { it.endsWith(":once") },
        )
        h.transport.stop()
    }

    // MARK: - Reconnect and resume

    @Test
    fun reconnect_attachesFromLastSeq() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val first = h.factory.socket(0)!!

        bridge.push(first, "session/update", agentChunk("before"))
        h.collector.waitFor("the first chunk") { h.collector.log().any { it.endsWith(":before") } }

        bridge.latestSeqAtAttach = 3
        bridge.replayOnAttach = listOf(
            "session/update" to bridge.replayEntry(2, agentChunk("missed")),
            "bridge/turn_ended" to bridge.replayEntry(
                3,
                buildJsonObject {
                    put("turn", 1)
                    put("stopReason", "end_turn")
                },
            ),
        )
        first.dropConnection()

        h.collector.waitFor("reconnect and replay", timeoutMs = 10_000) {
            h.collector.log().any { it.endsWith(":missed") }
        }
        assertEquals("the reattach must resume from lastSeq, not from 0", 1, bridge.attachCursor())
        assertTrue(h.collector.log().contains("state:reconnecting"))
        // The drop itself must NOT have ended the turn - only the replayed turn_ended does.
        h.collector.waitFor("the replayed turn end", timeoutMs = 10_000) {
            h.collector.log().any { it.startsWith("end:") }
        }
        val log = h.collector.log()
        val endIndex = log.indexOfFirst { it.startsWith("end:") }
        val missedIndex = log.indexOfFirst { it.endsWith(":missed") }
        assertTrue("the replayed chunk must have been rendered", missedIndex >= 0)
        assertTrue(
            "the turn must end from the replay, never from the socket dropping",
            missedIndex < endIndex,
        )
        h.transport.stop()
    }

    @Test
    fun reconnect_endedSessionSurfacesANonRecoverableError() = runBlocking {
        val bridge = ScriptedBridge(sessionID = "sess-old")
        bridge.stateAtAttach = "ended"
        val h = makeTransport(settings = mapOf("session" to "sess-old"), bridge = bridge)
        h.transport.start()
        h.collector.waitFor("the ended notice") { h.collector.log().any { it.startsWith("error:false:") } }
        // The transcript still replays; the error only says it cannot be continued.
        assertTrue(h.collector.log().contains("ready:sess-old"))
        assertTrue(h.collector.log().any { it.contains("has ended") })
        h.transport.stop()
    }

    @Test
    fun reconnect_promptWhileDisconnectedErrorsAndDoesNotQueue() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        h.factory.socket(0)!!.dropConnection()

        h.transport.send(ChatCommand.Prompt("into the void"))
        h.collector.waitFor("a recoverable error") { h.collector.log().any { it.startsWith("error:true:") } }
        assertTrue(
            "a queued prompt firing minutes later would surprise the user",
            h.collector.log().any { it.contains("not sent") },
        )
        h.transport.stop()
    }

    @Test
    fun reconnect_nonRecoverableRefusalStopsReconnecting() = runBlocking {
        val h = makeTransport(
            bridge = ScriptedBridge(),
            configure = { _, socket ->
                socket.onSend = { sending, message ->
                    val id = message.element("id")
                    if (id != null) {
                        sending.deliver(
                            buildJsonObject {
                                put("jsonrpc", "2.0")
                                put("id", id)
                                putJsonObject("error") {
                                    put("code", -32000)
                                    put("message", "authentication failed")
                                }
                            },
                        )
                    }
                }
            },
        )
        h.transport.start()
        h.collector.waitFor("the refusal") { h.collector.log().any { it.startsWith("error:false:") } }

        // Retrying a bad token forever helps nobody and hammers the bridge.
        delay(1_500)
        assertFalse(
            "a refusal retrying cannot fix must not start the reconnect loop; saw ${h.collector.log()}",
            h.collector.log().contains("state:reconnecting"),
        )
        assertEquals("no second attempt should have been made", 1, h.factory.sockets().size)
        h.transport.stop()
    }

    private fun refusal(id: JsonElement, code: Int, message: String) = buildJsonObject {
        put("jsonrpc", "2.0")
        put("id", id)
        putJsonObject("error") {
            put("code", code)
            put("message", message)
        }
    }

    /** The bridge refuses a wrong token without the id of the request. */
    @Test
    fun reconnect_aWrongTokenEndsItWithAnError() = runBlocking {
        for (isReconnect in listOf(false, true)) {
            val h = makeTransport(
                settings = mapOf("token" to "s3cret"),
                bridge = ScriptedBridge(),
                configure = { index, socket ->
                    if (index == (if (isReconnect) 1 else 0)) {
                        socket.onSend = { sending, _ ->
                            sending.deliver(refusal(JsonNull, -32000, "authentication failed"))
                            sending.dropConnection()
                        }
                    }
                },
            )
            h.transport.start()
            if (isReconnect) {
                h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
                h.factory.socket(0)!!.dropConnection()
            }
            h.collector.waitFor("the refusal", timeoutMs = 5_000) { h.collector.log().lastOrNull() == "state:offline" }
            assertEquals(
                listOf("error:false:The agent bridge has refused the token"),
                h.collector.log().filter { it.startsWith("error:") },
            )
            val attempts = h.factory.sockets().size
            delay(1_500)
            assertEquals("isReconnect: $isReconnect", attempts, h.factory.sockets().size)
            assertEquals("state:offline", h.collector.log().last())
            h.transport.stop()
        }
    }

    /** A bridge that was started again does not know the session. */
    @Test
    fun reconnect_aRefusedReattachEndsIt() = runBlocking {
        val h = makeTransport(
            bridge = ScriptedBridge(),
            configure = { index, socket ->
                val answer = socket.onSend
                if (index > 0) {
                    socket.onSend = { sending, message ->
                        if (message.str("method") == "bridge/attach") {
                            sending.deliver(refusal(message.element("id")!!, -32001, "unknown session"))
                        } else {
                            answer?.invoke(sending, message)
                        }
                    }
                }
            },
        )
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        h.factory.socket(0)!!.dropConnection()
        h.collector.waitFor("the refusal", timeoutMs = 5_000) { h.collector.log().lastOrNull() == "state:offline" }
        assertTrue(h.collector.log().contains("error:false:unknown session"))
        delay(1_500)
        assertEquals(2, h.factory.sockets().size)
        h.transport.stop()
    }

    @Test
    fun reconnect_cancelWhileDisconnectedLatchesUntilReattach() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val first = h.factory.socket(0)!!

        h.transport.send(ChatCommand.Prompt("long running"))
        h.collector.waitFor("the prompt") { first.frames("session/prompt").isNotEmpty() }

        // The turn is still running bridge-side; the bridge reports it at reattach.
        bridge.activeTurnAtAttach = 1
        bridge.latestSeqAtAttach = 0
        first.dropConnection()
        h.transport.send(ChatCommand.Cancel)

        h.collector.waitFor("the reconnect", timeoutMs = 10_000) { h.factory.sockets().size > 1 }
        val second = h.factory.socket(1)!!
        // Stop must still stop, even when it was pressed with no connection.
        h.collector.waitFor("the latched cancel to reach the wire", timeoutMs = 10_000) {
            second.frames("session/cancel").isNotEmpty()
        }
        h.transport.stop()
    }

    @Test
    fun reconnect_cancelIsNotSentForATurnThatAlreadyEnded() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val first = h.factory.socket(0)!!
        h.transport.send(ChatCommand.Prompt("quick"))
        h.collector.waitFor("the prompt") { first.frames("session/prompt").isNotEmpty() }

        // The bridge says no turn is running when we come back: the latch must NOT fire, or we would cancel
        // whatever turn starts next.
        bridge.activeTurnAtAttach = null
        first.dropConnection()
        h.transport.send(ChatCommand.Cancel)

        h.collector.waitFor("the reconnect", timeoutMs = 10_000) { h.factory.sockets().size > 1 }
        delay(300)
        assertTrue(
            "a latched cancel must target its own turn, not the next one",
            h.factory.socket(1)!!.frames("session/cancel").isEmpty(),
        )
        h.transport.stop()
    }

    // MARK: - Stop before the reply to the prompt

    /**
     * Sends a prompt that the first connection never answers, presses Stop, and says what the bridge has when the client
     * comes back. The Stop is pressed before or after the drop.
     */
    private suspend fun stopBeforeReply(
        scope: CoroutineScope,
        bridge: ScriptedBridge,
        stopFirst: Boolean = false,
        onReturn: (echoKey: String) -> Unit,
    ): Pair<Harness, ScriptedSocket> {
        val h = makeTransport(
            bridge = bridge,
            configure = { index, socket ->
                val answer = socket.onSend
                if (index == 0) {
                    socket.onSend = { sending, message ->
                        if (message.str("method") != "session/prompt") {
                            answer?.invoke(sending, message)
                        }
                    }
                }
            },
        )
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val first = h.factory.socket(0)!!
        scope.launch(Dispatchers.IO) { h.transport.send(ChatCommand.Prompt("long running")) }
        h.collector.waitFor("the prompt") { first.frames("session/prompt").isNotEmpty() }
        onReturn((first.frames("session/prompt").first()["params"] as JsonObject).str("echoKey")!!)
        if (stopFirst) {
            h.transport.send(ChatCommand.Cancel)
            assertTrue("it is not known which turn runs", first.frames("session/cancel").isEmpty())
        }
        first.dropConnection()
        if (!stopFirst) {
            h.transport.send(ChatCommand.Cancel)
        }
        h.collector.waitFor("the reconnect", timeoutMs = 10_000) {
            h.collector.log().count { it == "state:connected" } == 2
        }
        return h to h.factory.socket(1)!!
    }

    private fun userMessage(echoKey: String, turn: Int, seq: Int) = "bridge/user_message" to buildJsonObject {
        put("sessionId", "sess-1")
        put("seq", seq)
        put("turn", turn)
        put("echoKey", echoKey)
        putJsonArray("content") {
            add(
                buildJsonObject {
                    put("type", "text")
                    put("text", "long running")
                },
            )
        }
    }

    private fun ScriptedSocket.deliver(notification: Pair<String, JsonObject>) = deliver(
        buildJsonObject {
            put("jsonrpc", "2.0")
            put("method", notification.first)
            put("params", notification.second)
        },
    )

    private fun turnEnded(turn: Int, seq: Int) = "bridge/turn_ended" to buildJsonObject {
        put("sessionId", "sess-1")
        put("seq", seq)
        put("turn", turn)
        put("stopReason", "end_turn")
    }

    @Test
    fun stopBeforeTheReply_isSentWhenItsTurnStillRuns() = runBlocking {
        for (stopFirst in listOf(false, true)) {
            val bridge = ScriptedBridge()
            val (h, second) = stopBeforeReply(this, bridge, stopFirst) { echoKey ->
                // The end of an earlier turn, which the client has not seen, is not the end of this one.
                bridge.activeTurnAtAttach = 2
                bridge.latestSeqAtAttach = 2
                bridge.replayOnAttach = listOf(turnEnded(1, seq = 1), userMessage(echoKey, turn = 2, seq = 2))
            }
            h.collector.waitFor("the cancel") { second.frames("session/cancel").isNotEmpty() }
            delay(100)
            assertEquals("stopFirst: $stopFirst", 1, second.frames("session/cancel").size)
            h.transport.stop()
        }
    }

    @Test
    fun stopBeforeTheReply_isDroppedWhenItsTurnIsOver() = runBlocking {
        val bridge = ScriptedBridge()
        val (h, second) = stopBeforeReply(this, bridge) { echoKey ->
            bridge.latestSeqAtAttach = 2
            bridge.replayOnAttach = listOf(userMessage(echoKey, turn = 1, seq = 1), turnEnded(1, seq = 2))
        }
        h.collector.waitFor("the end of the turn") { h.collector.log().any { it.startsWith("end:") } }
        h.transport.send(ChatCommand.Prompt("next"))
        delay(100)
        assertEquals(1, second.frames("session/prompt").size)
        assertTrue(second.frames("session/cancel").isEmpty())
        h.transport.stop()
    }

    @Test
    fun stopOfAPromptThatNeverArrived_sparesTheTurnOfAnotherDevice() = runBlocking {
        val bridge = ScriptedBridge()
        val (h, second) = stopBeforeReply(this, bridge) {
            bridge.activeTurnAtAttach = 1
            bridge.latestSeqAtAttach = 1
            bridge.replayOnAttach = listOf(userMessage("another device", turn = 1, seq = 1))
        }
        h.collector.waitFor("the other message") { h.collector.log().any { it.startsWith("start:") } }
        h.transport.send(ChatCommand.Prompt("next"))   // must not wait forever
        assertEquals(1, second.frames("session/prompt").size)
        assertTrue(second.frames("session/cancel").isEmpty())
        h.transport.stop()
    }

    @Test
    fun aPromptAfterTheStop_goesOutAfterTheEndOfTheStoppedTurn() = runBlocking {
        val bridge = ScriptedBridge()
        var echoKey = ""
        val (h, second) = stopBeforeReply(this, bridge) {
            echoKey = it
            bridge.activeTurnAtAttach = 1
            bridge.latestSeqAtAttach = 1
        }
        launch(Dispatchers.IO) { h.transport.send(ChatCommand.Prompt("next")) }
        delay(200)
        assertTrue("the replay has not said what runs", second.frames("session/prompt").isEmpty())

        second.deliver(userMessage(echoKey, turn = 1, seq = 1))
        h.collector.waitFor("the cancel") { second.frames("session/cancel").isNotEmpty() }
        delay(200)
        assertTrue("the bridge refuses it while the turn runs", second.frames("session/prompt").isEmpty())

        second.deliver(turnEnded(1, seq = 2))
        h.collector.waitFor("the next prompt") { second.frames("session/prompt").isNotEmpty() }
        assertEquals(
            listOf("session/cancel", "session/prompt"),
            second.sentObjects().mapNotNull { it.str("method") }.takeLast(2),
        )
        assertFalse(h.collector.log().any { it.startsWith("end:acpr-prompt-") })
        h.transport.stop()
    }

    @Test
    fun aPrompt_doesNotWaitForeverForTheEndOfTheStoppedTurn() = runBlocking {
        val bridge = ScriptedBridge()
        val (h, second) = stopBeforeReply(this, bridge) { echoKey ->
            bridge.activeTurnAtAttach = 1
            bridge.latestSeqAtAttach = 1
            bridge.replayOnAttach = listOf(userMessage(echoKey, turn = 1, seq = 1))
        }
        h.collector.waitFor("the cancel") { second.frames("session/cancel").isNotEmpty() }
        h.transport.longestStopWait = 300
        launch(Dispatchers.IO) { h.transport.send(ChatCommand.Prompt("next")) }
        delay(100)
        assertTrue(second.frames("session/prompt").isEmpty())
        h.collector.waitFor("the next prompt") { second.frames("session/prompt").isNotEmpty() }
        h.transport.stop()
    }

    @Test
    fun aStop_dropsThePromptThatWaitsForTheEndOfTheStoppedTurn() = runBlocking {
        val bridge = ScriptedBridge()
        val (h, second) = stopBeforeReply(this, bridge) { echoKey ->
            bridge.activeTurnAtAttach = 1
            bridge.latestSeqAtAttach = 1
            bridge.replayOnAttach = listOf(userMessage(echoKey, turn = 1, seq = 1))
        }
        h.collector.waitFor("the cancel") { second.frames("session/cancel").isNotEmpty() }
        launch(Dispatchers.IO) { h.transport.send(ChatCommand.Prompt("next")) }
        delay(100)
        h.transport.send(ChatCommand.Cancel)
        h.collector.waitFor("the prompt that is not sent") {   // before the turn ends
            h.collector.log().any { it.startsWith("end:acpr-prompt-") && it.endsWith(":cancelled") }
        }
        assertEquals(1, second.frames("session/cancel").size)
        second.deliver(turnEnded(1, seq = 2))
        delay(100)
        assertTrue(second.frames("session/prompt").isEmpty())

        h.transport.send(ChatCommand.Prompt("another"))
        assertEquals(1, second.frames("session/prompt").size)
        h.transport.stop()
    }

    /**
     * A prompt that was lost with the connection never gets a turn. A Stop of another turn after the reconnect names it
     * all the same, and once that turn has ended no prompt is to wait for it.
     */
    @Test
    fun aPromptLostWithTheConnection_holdsNoPromptAfterTheStoppedTurn() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(
            bridge = bridge,
            configure = { index, socket ->
                val answer = socket.onSend
                if (index == 0) {
                    socket.onSend = { sending, message ->
                        if (message.str("method") != "session/prompt") {
                            answer?.invoke(sending, message)
                        }
                    }
                }
            },
        )
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val first = h.factory.socket(0)!!
        launch(Dispatchers.IO) { h.transport.send(ChatCommand.Prompt("lost")) }
        h.collector.waitFor("the prompt") { first.frames("session/prompt").isNotEmpty() }
        bridge.activeTurnAtAttach = 5   // of another device; the bridge never had the lost prompt
        first.dropConnection()
        h.collector.waitFor("the reconnect", timeoutMs = 10_000) {
            h.collector.log().count { it == "state:connected" } == 2
        }
        val second = h.factory.socket(1)!!
        h.transport.send(ChatCommand.Cancel)
        assertEquals(1, second.frames("session/cancel").size)
        second.deliver(turnEnded(5, seq = 1))
        h.collector.waitFor("the end of the turn") { h.collector.log().any { it.startsWith("end:") } }
        h.transport.longestStopWait = 5_000
        for (count in 1..2) {
            launch(Dispatchers.IO) { h.transport.send(ChatCommand.Prompt("next")) }
            h.collector.waitFor("prompt $count", timeoutMs = 1_000) { second.frames("session/prompt").size == count }
        }
        h.transport.stop()
    }

    @Test
    fun aStopWhileTheNextPromptWaits_keepsThatPromptFromGoingOut() = runBlocking {
        val bridge = ScriptedBridge()
        val (h, second) = stopBeforeReply(this, bridge) {
            bridge.activeTurnAtAttach = 1
            bridge.latestSeqAtAttach = 1
        }
        launch(Dispatchers.IO) { h.transport.send(ChatCommand.Prompt("next")) }
        delay(200)
        assertTrue("the replay has not said what runs", second.frames("session/prompt").isEmpty())

        // The user stops the prompt that waits. It must not begin a turn once the stopped one has ended.
        h.transport.send(ChatCommand.Cancel)
        second.deliver(turnEnded(1, seq = 1))
        h.collector.waitFor("the end of both prompts") {   // the replay did not have the first one
            h.collector.log().count { it.startsWith("end:acpr-prompt-") && it.endsWith(":cancelled") } == 2
        }
        delay(100)
        assertTrue(second.frames("session/cancel").isEmpty())
        assertTrue(second.frames("session/prompt").isEmpty())
        h.transport.stop()
    }

    // MARK: - Stop while other turns can run

    /** A bridge that leaves the answers to the prompts to the test. */
    private suspend fun connectWithoutAnswers(): Pair<Harness, ScriptedSocket> {
        val h = makeTransport(
            bridge = ScriptedBridge(),
            configure = { _, socket ->
                val answer = socket.onSend
                socket.onSend = { sending, message ->
                    if (message.str("method") != "session/prompt") {
                        answer?.invoke(sending, message)
                    }
                }
            },
        )
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        return h to h.factory.socket(0)!!
    }

    /** Returns the echo key. */
    private fun CoroutineScope.sendPrompt(h: Harness, socket: ScriptedSocket): String {
        val count = socket.frames("session/prompt").size + 1
        launch(Dispatchers.IO) { h.transport.send(ChatCommand.Prompt("go")) }
        h.collector.waitFor("the prompt") { socket.frames("session/prompt").size == count }
        return (socket.frames("session/prompt").last()["params"] as JsonObject).str("echoKey")!!
    }

    /** To the last prompt. Without a turn it is a refusal. */
    private fun answerPrompt(socket: ScriptedSocket, turn: Int?) {
        val id = socket.frames("session/prompt").last().element("id")!!
        if (turn == null) {
            socket.deliver(refusal(id, -32003, "a turn is running"))
            return
        }
        socket.deliver(
            buildJsonObject {
                put("jsonrpc", "2.0")
                put("id", id)
                putJsonObject("result") { put("turn", turn) }
            },
        )
    }

    private fun outcome(socket: ScriptedSocket) = socket.results().last()["result"]!!.jsonObject["outcome"]!!.jsonObject

    @Test
    fun stop_waitsForTheTurnOfItsPrompt() = runBlocking {
        for (isAnswer in listOf(true, false)) {
            val (h, socket) = connectWithoutAnswers()
            socket.deliver(userMessage("another device", turn = 4, seq = 1))
            val echoKey = sendPrompt(h, socket)
            h.transport.send(ChatCommand.Cancel)
            socket.deliver(turnEnded(4, seq = 2))
            delay(100)
            assertTrue("the end of another turn says nothing", socket.frames("session/cancel").isEmpty())

            if (isAnswer) answerPrompt(socket, turn = 5) else socket.deliver(userMessage(echoKey, turn = 5, seq = 3))
            h.collector.waitFor("the cancel") { socket.frames("session/cancel").isNotEmpty() }
            if (isAnswer) socket.deliver(userMessage(echoKey, turn = 5, seq = 3)) else answerPrompt(socket, turn = 5)
            h.transport.send(ChatCommand.Cancel)   // the user is impatient
            delay(100)
            assertEquals("a second one can end the next turn", 1, socket.frames("session/cancel").size)
            h.transport.stop()
        }
    }

    @Test
    fun stop_ofARefusedPromptIsDropped() = runBlocking {
        val (h, socket) = connectWithoutAnswers()
        sendPrompt(h, socket)
        h.transport.send(ChatCommand.Cancel)
        answerPrompt(socket, turn = null)
        h.collector.waitFor("the error") { h.collector.log().contains("error:true:a turn is running") }
        sendPrompt(h, socket)
        answerPrompt(socket, turn = 1)
        delay(100)
        assertTrue(socket.frames("session/cancel").isEmpty())
        h.transport.stop()
    }

    @Test
    fun stop_ofARefusedPromptLeavesTheQuestionOfAnotherTurn() = runBlocking {
        val (h, socket) = connectWithoutAnswers()
        socket.deliver(userMessage("another device", turn = 3, seq = 1))
        socket.deliver(permissionRequestFrame(900))
        h.collector.waitFor("the question") { h.collector.log().contains("perm:perm-1") }
        sendPrompt(h, socket)
        h.transport.send(ChatCommand.Cancel)
        h.transport.send(ChatCommand.PermissionResponse("perm-1", "allow"))
        delay(100)
        assertTrue("the turn may be the stopped one", socket.results().isEmpty())

        answerPrompt(socket, turn = null)
        h.collector.waitFor("the question again") { h.collector.log().count { it == "perm:perm-1" } == 2 }
        assertTrue(socket.frames("session/cancel").isEmpty())
        h.transport.send(ChatCommand.PermissionResponse("perm-1", "allow"))
        h.collector.waitFor("the answer") { socket.results().isNotEmpty() }
        assertEquals("allow", outcome(socket).str("optionId"))
        h.transport.stop()
    }

    @Test
    fun stop_aQuestionOfAStoppedTurnIsNotShown() = runBlocking {
        val (h, socket) = connectWithoutAnswers()
        sendPrompt(h, socket)
        h.transport.send(ChatCommand.Cancel)
        socket.deliver(permissionRequestFrame(900))
        delay(100)
        assertTrue(socket.results().isEmpty())
        answerPrompt(socket, turn = 1)
        h.collector.waitFor("the answer") { socket.results().isNotEmpty() }
        assertEquals("the cancel goes first", "session/cancel", socket.sentObjects().takeLast(2).first().str("method"))
        assertEquals("cancelled", outcome(socket).str("outcome"))
        assertFalse(h.collector.log().contains("perm:perm-1"))
        h.transport.stop()
    }

    /**
     * The Stop of the turn that runs is followed by one for a prompt, which the bridge then refuses. The bridge has heard
     * the first cancel.
     */
    @Test
    fun stop_theOneBeforeCountsAgain() = runBlocking {
        val (h, socket) = connectWithoutAnswers()
        h.transport.longestStopWait = 100
        socket.deliver(userMessage("another device", turn = 3, seq = 1))
        h.transport.send(ChatCommand.Cancel)
        assertEquals(1, socket.frames("session/cancel").size)
        sendPrompt(h, socket)
        h.transport.send(ChatCommand.Cancel)
        delay(100)
        assertEquals(1, socket.frames("session/cancel").size)
        socket.deliver(permissionRequestFrame(900))
        delay(100)
        assertTrue(socket.results().isEmpty())
        answerPrompt(socket, turn = null)
        h.collector.waitFor("the answer") { socket.results().isNotEmpty() }
        assertEquals("turn 3 is still stopped", "cancelled", outcome(socket).str("outcome"))
        assertFalse(h.collector.log().contains("perm:perm-1"))
        sendPrompt(h, socket)   // waits, and not without a limit
        assertEquals("a second one can end the next turn", 1, socket.frames("session/cancel").size)
        h.transport.stop()
    }

    /** Both Stops are lost with the connection, and the second prompt too. */
    @Test
    fun stop_theOneBeforeIsSentAgainOnANewConnection() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(
            bridge = bridge,
            configure = { _, socket ->
                val answer = socket.onSend
                socket.onSend = { sending, message ->
                    if (message.str("method") != "session/prompt") {
                        answer?.invoke(sending, message)
                    }
                }
            },
        )
        h.transport.longestStopWait = 100
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val first = h.factory.socket(0)!!
        first.deliver(userMessage("another device", turn = 3, seq = 1))
        h.transport.send(ChatCommand.Cancel)
        sendPrompt(h, first)
        h.transport.send(ChatCommand.Cancel)
        bridge.activeTurnAtAttach = 3
        bridge.latestSeqAtAttach = 1
        first.dropConnection()
        h.collector.waitFor("the cancel", timeoutMs = 5_000) { h.factory.socket(1)?.frames("session/cancel")?.size == 1 }
        delay(100)
        assertEquals(1, h.factory.socket(1)!!.frames("session/cancel").size)
        h.transport.stop()
    }

    @Test
    fun stop_promptsThatWaitGoOutInOrderOrNotAtAll() = runBlocking {
        for (isStopped in listOf(false, true)) {
            val (h, socket) = connectWithoutAnswers()
            socket.deliver(userMessage("another device", turn = 1, seq = 1))
            h.transport.send(ChatCommand.Cancel)
            val texts = (1..20).map { "prompt $it" }
            for (text in texts) {
                launch(Dispatchers.IO) { h.transport.send(ChatCommand.Prompt(text)) }
                delay(20)   // so that they are written in this order
            }
            assertTrue(socket.frames("session/prompt").isEmpty())
            if (isStopped) {
                h.transport.send(ChatCommand.Cancel)
            }
            socket.deliver(turnEnded(1, seq = 2))
            delay(200)
            val sent = socket.frames("session/prompt").map { frame ->
                frame["params"]!!.jsonObject["prompt"]!!.jsonArray.first().jsonObject.str("text")
            }
            assertEquals(if (isStopped) emptyList() else texts, sent)
            assertEquals(if (isStopped) texts.size else 0, h.collector.log().count { it.startsWith("end:acpr-prompt-") })
            assertEquals(1, socket.frames("session/cancel").size)
            h.transport.stop()
        }
    }

    /** The cancel can be lost with the connection. */
    @Test
    fun stop_aSentOneIsSentAgainAfterAReconnect() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val first = h.factory.socket(0)!!
        h.transport.send(ChatCommand.Prompt("go"))
        h.transport.send(ChatCommand.Cancel)
        assertEquals(1, first.frames("session/cancel").size)
        bridge.activeTurnAtAttach = 1
        first.dropConnection()
        h.collector.waitFor("the cancel", timeoutMs = 5_000) { h.factory.socket(1)?.frames("session/cancel")?.size == 1 }
        h.transport.stop()
    }

    // MARK: - Permissions

    @Test
    fun permission_roundTrip() = runBlocking {
        val h = makeTransport(bridge = ScriptedBridge())
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val socket = h.factory.socket(0)!!

        socket.deliver(permissionRequestFrame(900))
        // The id IS the requestKey, so the gate survives a reconnect and matches other devices.
        h.collector.waitFor("the gate") { h.collector.log().contains("perm:perm-1") }

        h.transport.send(ChatCommand.PermissionResponse("perm-1", "allow"))
        h.collector.waitFor("the answer on the wire") { socket.results().isNotEmpty() }
        val outcome = socket.results().first()["result"]!!.jsonObject["outcome"]!!.jsonObject
        assertEquals("selected", outcome.str("outcome"))
        assertEquals("allow", outcome.str("optionId"))
        h.transport.stop()
    }

    @Test
    fun permission_whatTheRequestSaysAboutItsCallComesFirst() = runBlocking {
        val h = makeTransport(bridge = ScriptedBridge())
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val socket = h.factory.socket(0)!!
        val bare = permissionRequestFrame(900)
        val params = bare["params"]!!.jsonObject
        val call = JsonObject(params["toolCall"]!!.jsonObject + ("rawInput" to buildJsonObject { put("path", "/tmp/main.kt") }))
        socket.deliver(JsonObject(bare + ("params" to JsonObject(params + ("toolCall" to call)))))
        h.collector.waitFor("the gate") { h.collector.log().contains("perm:perm-1") }

        assertEquals(listOf("toolupdate:call-1", "perm:perm-1"), h.collector.log().takeLast(2))
        val update = h.collector.events().filterIsInstance<ChatEvent.ToolCallUpdateEvent>().single().update
        assertEquals("{\n  \"path\" : \"/tmp/main.kt\"\n}", update.rawInput)
        assertNull(update.title)
        h.transport.stop()
    }

    @Test
    fun permission_resolvedElsewhereClearsTheGate() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val socket = h.factory.socket(0)!!

        socket.deliver(permissionRequestFrame(900))
        h.collector.waitFor("the gate") { h.collector.log().contains("perm:perm-1") }

        // Another device answered it. We must clear our gate without answering ourselves.
        bridge.push(
            socket,
            "bridge/permission_resolved",
            buildJsonObject {
                put("requestKey", "perm-1")
                put("outcome", "selected")
                put("optionId", "allow")
            },
        )
        h.collector.waitFor("the resolution") { h.collector.log().contains("permresolved:perm-1") }
        assertFalse(
            "a resolution elsewhere is not a timeout, so no notice belongs in the transcript",
            h.collector.log().any { it.startsWith("system:") },
        )
        h.transport.stop()
    }

    @Test
    fun permission_timeoutAlsoEmitsASystemNotice() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val socket = h.factory.socket(0)!!

        socket.deliver(permissionRequestFrame(900))
        h.collector.waitFor("the gate") { h.collector.log().contains("perm:perm-1") }

        bridge.push(
            socket,
            "bridge/permission_resolved",
            buildJsonObject {
                put("requestKey", "perm-1")
                put("outcome", "timeout")
                put("optionId", "deny")
            },
        )
        // What a returning user sees instead of a stale prompt.
        h.collector.waitFor("the timeout notice") {
            h.collector.log().any { it.startsWith("system:") && it.contains("timed out") }
        }
        assertTrue(h.collector.log().contains("permresolved:perm-1"))
        h.transport.stop()
    }

    @Test
    fun permission_answeredWhileDisconnectedSurvivesTheReattach() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val first = h.factory.socket(0)!!

        first.deliver(permissionRequestFrame(900))
        h.collector.waitFor("the gate") { h.collector.log().contains("perm:perm-1") }

        // The socket dies, THEN the user taps Allow. The answer must not evaporate.
        first.dropConnection()
        h.transport.send(ChatCommand.PermissionResponse("perm-1", "allow"))

        h.collector.waitFor("the reconnect", timeoutMs = 10_000) { h.factory.sockets().size > 1 }
        val second = h.factory.socket(1)!!
        second.deliver(permissionRequestFrame(901))

        h.collector.waitFor("the held answer to be applied", timeoutMs = 10_000) { second.results().isNotEmpty() }
        val outcome = second.results().first()["result"]!!.jsonObject["outcome"]!!.jsonObject
        assertEquals("the user answered once; they must not be asked again", "allow", outcome.str("optionId"))
        assertEquals(
            "and the gate must not be shown a second time",
            1,
            h.collector.log().count { it == "perm:perm-1" },
        )
        h.transport.stop()
    }

    /** The chat has dropped its card by then and answers nothing. */
    @Test
    fun permission_aCancelEndsTheOpenRequests() = runBlocking {
        val h = makeTransport(bridge = ScriptedBridge())
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val socket = h.factory.socket(0)!!
        h.transport.send(ChatCommand.Prompt("go"))
        for ((id, key) in listOf(900 to "perm-1", 901 to "perm-2")) {
            socket.deliver(permissionRequestFrame(id, key))
            h.collector.waitFor("the gate") { h.collector.log().contains("perm:$key") }
        }

        h.transport.send(ChatCommand.Cancel)
        h.collector.waitFor("both answers") { socket.results().size == 2 }
        for (frame in socket.results()) {
            assertEquals("cancelled", frame["result"]!!.jsonObject["outcome"]!!.jsonObject.str("outcome"))
        }
        assertEquals("the cancel goes first", "session/cancel", socket.sentObjects().takeLast(3).first().str("method"))
        assertEquals(1, socket.frames("session/cancel").size)
        h.transport.stop()
    }

    /** The bridge asks again as soon as the client is back, which is before it hears of the cancel. */
    @Test
    fun permission_anAnswerHeldWhileDisconnectedDoesNotSurviveACancel() = runBlocking {
        val h = makeTransport(bridge = ScriptedBridge())
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val first = h.factory.socket(0)!!
        first.deliver(permissionRequestFrame(900))
        h.collector.waitFor("the gate") { h.collector.log().contains("perm:perm-1") }
        first.dropConnection()
        h.transport.send(ChatCommand.PermissionResponse("perm-1", "allow"))
        h.transport.send(ChatCommand.Cancel)

        h.collector.waitFor("the reconnect", timeoutMs = 10_000) { h.factory.sockets().size > 1 }
        val second = h.factory.socket(1)!!
        second.deliver(permissionRequestFrame(901))
        h.collector.waitFor("the answer", timeoutMs = 10_000) { second.results().isNotEmpty() }
        assertEquals("cancelled", second.results().first()["result"]!!.jsonObject["outcome"]!!.jsonObject.str("outcome"))
        h.transport.stop()
    }

    /**
     * A card whose request reached the chat only after the Stop: the transport has ended that request already, so the
     * card goes, and an answer from it does not undo the cancel.
     */
    @Test
    fun permission_anAnswerAfterACancelDoesNotReplaceIt() = runBlocking {
        val h = makeTransport(bridge = ScriptedBridge())
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val first = h.factory.socket(0)!!
        first.deliver(permissionRequestFrame(900))
        h.collector.waitFor("the gate") { h.collector.log().contains("perm:perm-1") }
        first.dropConnection()
        h.transport.send(ChatCommand.Cancel)
        h.collector.waitFor("the card to go") { h.collector.log().contains("permresolved:perm-1") }
        h.transport.send(ChatCommand.PermissionResponse("perm-1", "allow"))

        h.collector.waitFor("the reconnect", timeoutMs = 10_000) { h.factory.sockets().size > 1 }
        val second = h.factory.socket(1)!!
        second.deliver(permissionRequestFrame(901))
        h.collector.waitFor("the answer", timeoutMs = 10_000) { second.results().isNotEmpty() }
        assertEquals("cancelled", second.results().first()["result"]!!.jsonObject["outcome"]!!.jsonObject.str("outcome"))
        h.transport.stop()
    }

    @Test
    fun permission_reissuedDoesNotStackASecondGate() = runBlocking {
        val h = makeTransport(bridge = ScriptedBridge())
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val socket = h.factory.socket(0)!!

        socket.deliver(permissionRequestFrame(900))
        h.collector.waitFor("the gate") { h.collector.log().contains("perm:perm-1") }
        // A second re-issue of the SAME key, which the bridge does for every attaching client.
        socket.deliver(permissionRequestFrame(901))
        delay(200)

        assertEquals(
            "a re-issue must not emit again: the card would begin anew under the user's hand",
            1,
            h.collector.log().count { it == "perm:perm-1" },
        )

        // Both parked requests must be answered - neither may be left waiting forever.
        h.transport.send(ChatCommand.PermissionResponse("perm-1", "allow"))
        h.collector.waitFor("both requests answered") { socket.results().size == 2 }
        h.transport.stop()
    }

    // MARK: - Ids

    /** The ids that a message, a thought, and the end of a turn without a message get. */
    private suspend fun ids(after: List<String>, session: String = "new", later: List<String> = emptyList()): List<String> {
        val bridge = ScriptedBridge()
        val h = makeTransport(settings = mapOf("session" to session), bridge = bridge)
        h.transport.reserveIDs(after)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        h.transport.reserveIDs(later)
        val socket = h.factory.socket(0)!!
        for (kind in listOf("agent_message_chunk", "agent_thought_chunk")) {
            bridge.push(
                socket,
                "session/update",
                buildJsonObject {
                    putJsonObject("update") {
                        put("sessionUpdate", kind)
                        putJsonObject("content") {
                            put("type", "text")
                            put("text", "a")
                        }
                    }
                },
            )
        }
        bridge.push(
            socket,
            "bridge/turn_ended",
            buildJsonObject {
                put("turn", 1)
                put("stopReason", "end_turn")
            },
        )
        h.collector.waitFor("the end") { h.collector.log().any { it.endsWith(":end_turn") } }
        h.transport.stop()
        return h.collector.events().mapNotNull { event ->
            when (event) {
                is ChatEvent.MessageStart -> event.itemID
                is ChatEvent.ThoughtDelta -> event.itemID
                is ChatEvent.MessageEnd -> event.itemID.takeIf { event.stopReason != null }
                else -> null
            }
        }
    }

    @Test
    fun idsOfANewSession_areNotThoseOfTheTranscript() = runBlocking {
        assertEquals(
            "nothing in the transcript is from another session",
            listOf("acpr-m-1", "acpr-t-2", "acpr-turn-3"),
            ids(after = listOf("user-1", "acpr-m-x", "acpr-turn-3")),
        )
        assertEquals(
            listOf("acpr-m-1-sess-1", "acpr-t-2-sess-1", "acpr-turn-3-sess-1"),
            ids(after = listOf("acpr-m-1", "acpr-t-2")),
        )
        assertEquals(
            "the host gave the transcript after the start",
            listOf("acpr-m-1-sess-1", "acpr-t-2", "acpr-turn-3"),
            ids(after = emptyList(), later = listOf("acpr-m-1")),
        )
    }

    @Test
    fun idsOfAKnownSession_goOnAsInTheTranscript() = runBlocking {
        for ((seen, mark) in listOf(
            listOf("acpr-m-7") to "",
            emptyList<String>() to "",
            listOf("acpr-m-7", "acpr-m-1-sess-1", "acpr-m-1-sess-2") to "-sess-1",
            listOf("acpr-m-7", "acpr-m-1-sess-1", "acpr-t-3-sess-1-r1") to "-sess-1-r1",
            listOf("acpr-m-7", "acpr-m-1-sess-10") to "",
            listOf("acpr-m-7", "acpr-m-2-r1", "acpr-m-1-sess-2") to "-r1",
            listOf("acpr-m-2-r1", "acpr-m-2-r2", "acpr-m-2-r1") to "-r1",   // the same id again, now in a later place
        )) {
            val expected = listOf("acpr-m-1$mark", "acpr-t-2$mark", "acpr-turn-3$mark")
            assertEquals("after $seen", expected, ids(after = seen, session = "sess-1"))
        }
    }

    // MARK: - Cold-launch checkpoint

    @Test
    fun checkpoint_emittedAtTurnBoundaryOnly() = runBlocking {
        val bridge = ScriptedBridge()
        val h = makeTransport(bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        val socket = h.factory.socket(0)!!

        bridge.push(socket, "session/update", agentChunk("streaming"))
        delay(80)
        assertFalse(
            "a mid-stream checkpoint would pair a cursor with a half-rendered bubble",
            h.collector.log().any { it.startsWith("checkpoint:") },
        )

        bridge.push(
            socket,
            "bridge/turn_ended",
            buildJsonObject {
                put("turn", 1)
                put("stopReason", "end_turn")
            },
        )
        h.collector.waitFor("the checkpoint") { h.collector.log().any { it.startsWith("checkpoint:") } }
        assertEquals(
            "exactly one checkpoint, carrying the turn_ended seq",
            listOf("checkpoint:sess-1:2"),
            h.collector.log().filter { it.startsWith("checkpoint:") },
        )
        h.transport.stop()
    }

    @Test
    fun checkpoint_afterAQuietAttach() = runBlocking {
        val bridge = ScriptedBridge()
        bridge.latestSeqAtAttach = 5
        val h = makeTransport(settings = mapOf("session" to "sess-1", "resumeAfterSeq" to 5), bridge = bridge)
        h.transport.start()
        h.collector.waitFor("the checkpoint") { h.collector.log().any { it.startsWith("checkpoint:") } }
        assertTrue(
            "a settled attach with no live turn is a checkpoint moment",
            h.collector.log().contains("checkpoint:sess-1:5"),
        )
        h.transport.stop()
    }

    @Test
    fun checkpoint_quietAttachWaitsForTheReplayToLand() = runBlocking {
        // The attach RESULT arrives before the notifications it announces, so a checkpoint fired on the result
        // would hand the host a cursor describing the state before the catch-up it is about to render. The
        // transport arms a target instead and fires when lastSeq reaches the tail the bridge named.
        val bridge = ScriptedBridge()
        bridge.latestSeqAtAttach = 7
        bridge.replayOnAttach = listOf("session/update" to bridge.replayEntry(7, agentChunk("caught up")))
        val h = makeTransport(settings = mapOf("session" to "sess-1", "resumeAfterSeq" to 5), bridge = bridge)
        h.transport.start()

        h.collector.waitFor("the checkpoint") { h.collector.log().any { it.startsWith("checkpoint:") } }
        val log = h.collector.log()
        assertEquals(
            "the cursor must describe the replayed tail, not the cursor we attached with",
            listOf("checkpoint:sess-1:7"),
            log.filter { it.startsWith("checkpoint:") },
        )
        val replayedIndex = log.indexOfFirst { it.endsWith(":caught up") }
        assertTrue("the replayed entry must have been rendered", replayedIndex >= 0)
        assertTrue(
            "and the checkpoint must land after it, not before",
            replayedIndex < log.indexOfFirst { it.startsWith("checkpoint:") },
        )
        h.transport.stop()
    }

    @Test
    fun checkpoint_resumeAfterSeqIsSentOnTheFirstAttach() = runBlocking {
        val bridge = ScriptedBridge()
        bridge.latestSeqAtAttach = 412
        val h = makeTransport(settings = mapOf("session" to "sess-1", "resumeAfterSeq" to 412), bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        assertEquals(
            "the whole point of the checkpoint: ask only for what came after it",
            412,
            bridge.attachCursor(),
        )
        h.transport.stop()
    }

    @Test
    fun checkpoint_resumeAfterSeqIgnoredForNewOrLatestSession() {
        val h = makeTransport(
            settings = mapOf("session" to "new", "resumeAfterSeq" to 99),
            bridge = ScriptedBridge(),
        )
        h.close()
        assertTrue(
            "a cursor is only meaningful against the session id it was minted for",
            h.logger.contains("ignoring resumeAfterSeq"),
        )
    }

    @Test
    fun checkpoint_resumeAfterSeqIgnoredOnSessionMismatch() = runBlocking {
        val bridge = ScriptedBridge(sessionID = "sess-1")
        bridge.attachSessionIDOverride = "sess-DIFFERENT"
        bridge.latestSeqAtAttach = 50
        val h = makeTransport(settings = mapOf("session" to "sess-1", "resumeAfterSeq" to 40), bridge = bridge)
        h.transport.start()
        h.collector.waitFor("connected") { h.collector.log().contains("state:connected") }
        assertTrue(
            "a cursor from another session would silently skip this session's history",
            h.logger.contains("replaying from the beginning"),
        )
        assertEquals("and the second attach must ask for everything", 0, bridge.attachCursor())
        h.transport.stop()
    }

    // MARK: - Registration

    @Test
    fun registration_registersTheProtocolName() {
        ChatViewAcpRemote.register()
        assertTrue(
            "a host links the module and calls register(); the document then names the protocol",
            com.abracode.chatview.ChatTransportRegistry.shared.isRegistered("acp-remote"),
        )
        assertNotNull(
            "and a complete config must build a transport",
            com.abracode.chatview.ChatTransportRegistry.shared.makeIfViable(
                "acp-remote",
                buildJsonObject { put("url", "wss://mac.example:8737/acp") },
                RecordingLogger(),
            ),
        )
        assertNull(
            "while an incomplete one leaves the element deferred rather than degrading it to local",
            com.abracode.chatview.ChatTransportRegistry.shared.makeIfViable(
                "acp-remote",
                JsonObject(emptyMap()),
                RecordingLogger(),
            ),
        )
    }
}
