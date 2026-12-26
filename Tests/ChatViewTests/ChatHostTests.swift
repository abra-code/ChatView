// Tests/ChatViewTests/ChatHostTests.swift

import XCTest
@_spi(ChatViewHost) @testable import ChatView

final class ChatHostTests: XCTestCase {
    func testClassification() {
        for host in ["127.0.0.1", "localhost", "mac.local", "10.0.0.5", "192.168.1.2",
                     "172.16.0.1", "172.31.255.255", "169.254.1.1", "100.64.0.1"] {
            XCTAssertTrue(ChatHost.isPrivate(host), "\(host) should be private")
        }
        for host in ["example.com", "8.8.8.8", "172.32.0.1", "100.128.0.1", ""] {
            XCTAssertFalse(ChatHost.isPrivate(host), "\(host) should NOT be private")
        }
    }

    func testRejectsSpoofedAndMalformedNames() {
        // The gate that decides whether an RCE token may travel in cleartext must fail closed.
        // Splitting on "." and keeping only the numeric labels made every one of these look
        // private, which handed the token to whoever registered the name.
        for host in ["127.0.0.1.evil.com", "10.0.0.1.attacker.example", "100.64.0.1.evil.net",
                     "a.10.b.0.c.0.d.1.evil.com", "0177.0.0.1", "10.0.0",
                     "10.0.0.1.2", "127.0.0.01", "10.0.0.256", "192.168.1.evil"] {
            XCTAssertFalse(ChatHost.isPrivate(host), "\(host) must NOT count as private")
        }
        // A trailing root dot is the fully-qualified spelling of the same name, not a trick.
        for host in ["127.0.0.1", "10.0.0.5", "mac.local.", "localhost.", "a.localhost.",
                     "::1", "fd00::1", "fe80::1%en0"] {
            XCTAssertTrue(ChatHost.isPrivate(host), "\(host) should be private")
        }
    }

    func testAnAddressHasNoRootDot() {
        // The system looks these up as names, so whoever answers for the name chooses where they lead.
        for host in ["127.0.0.1.", "10.0.0.1.", "192.168.1.2.", "100.64.0.1.", "::1.", "fd00::1.", "[::1].", "127.0.0.1..",
                     "localhost..", "mac.local..", "."] {
            XCTAssertFalse(ChatHost.isPrivate(host), "\(host) must NOT count as private")
        }
    }

    func testIPv6() {
        for host in ["::1", "fc00::1", "fdff::1", "fe80::1", "febf::1", "FE80::1%en0", "[::1]", "[fd00::1]", "[fe80::1%25en0]"] {
            XCTAssertTrue(ChatHost.isPrivate(host), "\(host) should be private")
        }
        for host in ["::", "2001:db8::1", "fec0::1", "fe00::1", "[2001:db8::1]", "[::1", "::1]", "[]", "[127.0.0.1]",
                     "[localhost]", "[[::1]]", "::1.evil.com", "[::1].evil.com"] {
            XCTAssertFalse(ChatHost.isPrivate(host), "\(host) must NOT count as private")
        }
    }

    func testOtherSpellingsCountAsPublic() {
        // Apple's URL takes all of these as a host. The ones that name a private address in some reading are public
        // here, since the gate fails closed.
        for host in ["127.1", "2130706433", "0x7f.0.0.1", "017700000001", "10.example.com", "localhost.example.com",
                     "::ffff:127.0.0.1", "::ffff:7f00:1", "%fe80::1", "[%fe80::1]", "%%fd00::1", "0fe80::1", "000fc00::1",
                     "fe80:::1", "fe80::1::2", ":fe80::1", "fd00:", "fd00::1:2:3:4:5:6:7", "fd00:1:2:3:4:5:6"] {
            XCTAssertFalse(ChatHost.isPrivate(host), "\(host) must NOT count as private")
        }
        for host in ["LOCALHOST", "Mac.Local", "FE80::1", "fe80:0:0:0:0:0:0:1", "fd00:1:2:3:4:5:6::", "fd00::1:2:3:4:5:6"] {
            XCTAssertTrue(ChatHost.isPrivate(host), "\(host) should be private")
        }
    }
}
