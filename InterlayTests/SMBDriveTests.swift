import Foundation
import Testing
@testable import Interlay

struct SMBDriveTests {
    @Test func scopesMountToThePeerAndOneShare() throws {
        let share = try #require(SMBShare(name: "旅行 photos", port: "1445", user: "phone", readOnly: true))
        let url = try #require(share.endpoint(host: "192.168.1.3"))
        #expect(url.host == "192.168.1.3")
        #expect(url.port == 1445)
        #expect(url.path == "/旅行 photos")
        #expect(url.user == nil && url.password == nil)
        for host in ["127.0.0.1", "0.0.0.0", "phone@other", "10.1.1.1/path", "224.0.0.1"] {
            #expect(share.endpoint(host: host) == nil)
        }
        let usb = try #require(share.endpoint(host: "usb", forwarded: 50000))
        #expect(usb.host == "127.0.0.1" && usb.port == 50000)
    }

    @Test func rejectsInvalidInput() {
        for name in ["", "  ", " . ", "..", "a/b", "a%2fb", "a\\b", "a?b", "a#b"] {
            #expect(SMBShare(name: name, port: "445", user: "phone", readOnly: true) == nil)
        }
        for account in ["", " Guest ", "domain\\Guest", "ANONYMOUS"] {
            #expect(SMBShare(name: "photos", port: "445", user: account, readOnly: false) == nil)
        }
        for port in ["0", "22", "65536", "abc"] {
            #expect(SMBShare(name: "photos", port: port, user: "phone", readOnly: false) == nil)
        }
    }

    @Test func checksNegotiatedVersion() {
        #expect(SMBShare.modernDialect("  SMB_VERSION     SMB_3.1.1\n"))
        #expect(SMBShare.modernDialect("  SMB_VERSION     SMB_2.1"))
        #expect(!SMBShare.modernDialect("SMB_VERSION SMB_1\nSMB_NEGOTIATE SMB_3.1.1"))
        #expect(!SMBShare.modernDialect(""))
    }
}
