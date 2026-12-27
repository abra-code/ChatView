package com.abracode.chatview

// Port of Tests/ChatViewTests/ChatHostTests.swift.

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatHostTest {

    private fun assertPrivate(vararg hosts: String) {
        for (host in hosts) {
            assertTrue("$host should be private", ChatHost.isPrivate(host))
        }
    }

    private fun assertPublic(vararg hosts: String) {
        for (host in hosts) {
            assertFalse("$host must NOT count as private", ChatHost.isPrivate(host))
        }
    }

    @Test
    fun classification() {
        assertPrivate(
            "127.0.0.1", "localhost", "mac.local", "10.0.0.5", "192.168.1.2", "172.16.0.1", "172.31.255.255", "169.254.1.1",
            "100.64.0.1", "mac.local.", "localhost.", "a.localhost.",
        )
        assertPublic("example.com", "8.8.8.8", "172.32.0.1", "100.128.0.1", "")
    }

    @Test
    fun spoofedAndMalformedNamesArePublic() {
        // Splitting on "." and keeping only the numeric labels would make every one of these look private, and hand the
        // token to whoever registers the name.
        assertPublic(
            "127.0.0.1.evil.com", "10.0.0.1.attacker.example", "100.64.0.1.evil.net", "a.10.b.0.c.0.d.1.evil.com",
            "0177.0.0.1", "10.0.0", "10.0.0.1.2", "127.0.0.01", "10.0.0.256", "192.168.1.evil",
        )
    }

    @Test
    fun anAddressHasNoRootDot() {
        // The system looks these up as names, so whoever answers for the name chooses where they lead.
        assertPublic(
            "127.0.0.1.", "10.0.0.1.", "192.168.1.2.", "100.64.0.1.", "::1.", "fd00::1.", "[::1].", "127.0.0.1..",
            "localhost..", "mac.local..", ".",
        )
    }

    @Test
    fun ipv6() {
        assertPrivate(
            "::1", "fc00::1", "fd00::1", "fdff::1", "fe80::1", "febf::1", "FE80::1%en0", "fe80::1%en0", "[::1]", "[fd00::1]",
            "[fe80::1%25en0]",
        )
        assertPublic(
            "::", "2001:db8::1", "fec0::1", "fe00::1", "[2001:db8::1]", "[::1", "::1]", "[", "[]", "[127.0.0.1]",
            "[localhost]", "[[::1]]", "::1.evil.com", "[::1].evil.com",
        )
    }

    @Test
    fun otherSpellingsCountAsPublic() {
        // The ones that name a private address in some reading are public here, since the gate fails closed.
        assertPublic(
            "127.1", "2130706433", "0x7f.0.0.1", "017700000001", "10.example.com", "localhost.example.com",
            "::ffff:127.0.0.1", "::ffff:7f00:1", "%fe80::1", "[%fe80::1]", "%%fd00::1", "0fe80::1", "000fc00::1",
            "fe80:::1", "fe80::1::2", ":fe80::1", "fd00:", "fd00::1:2:3:4:5:6:7", "fd00:1:2:3:4:5:6",
        )
        assertPrivate(
            "LOCALHOST", "Mac.Local", "FE80::1", "fe80:0:0:0:0:0:0:1", "fd00:1:2:3:4:5:6::", "fd00::1:2:3:4:5:6",
        )
    }
}
