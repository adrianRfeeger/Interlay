import Foundation
import Testing
@testable import Interlay

@MainActor
struct HandsFreeAudioTests {
    private final class FakeLink: HandsFreeLink {
        var connected = false
        var voiceOpen = false
        var delayedReturn = false
        var call = HandsFreeCall(active: 1, setup: 0, held: 0)
        var actions: [String] = []
        var onConnect: (() -> Void)?
        func connect(name: String, address: String?) async throws {
            actions.append("connect")
            connected = true
            onConnect?()
        }
        func useMac() { actions.append("mac"); voiceOpen = true }
        func usePhone() {
            actions.append("phone")
            if !delayedReturn { voiceOpen = false }
        }
        func close() { actions.append("close"); connected = false }
    }

    private func wait(_ controller: HandsFreeAudio, for state: HandsFreeAudio.State) async throws {
        let timeout = ContinuousClock.now + .seconds(3)
        while controller.state != state && ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(controller.state == state)
    }

    @Test func addressOverridesNameAndAmbiguityFailsClosed() {
        let peers = [HandsFreePeer(name: "Phone", address: "ab-cd"),
                     HandsFreePeer(name: "Phone", address: "AB:CD")]
        #expect(HandsFreePeer.resolve(peers, name: "phone", address: nil) == "AB:CD")
        #expect(HandsFreePeer.resolve(peers, name: "Pho", address: nil) == nil)
        #expect(HandsFreePeer.resolve(peers, name: "Phone", address: "EF:01") == nil)
        let duplicate = peers + [HandsFreePeer(name: "Phone", address: "EF:01")]
        #expect(HandsFreePeer.resolve(duplicate, name: "Phone", address: nil) == nil)
        #expect(HandsFreePeer.resolve(duplicate, name: "Renamed", address: "ef-01") == "EF:01")
    }

    @Test func refusesIdleRingingHeldAndExistingVoice() async throws {
        for (active, setup, held, voice): (Int32, Int32, Int32, Bool) in [
            (0, 0, 0, false), (1, 1, 0, false), (1, 0, 1, false), (1, 0, 0, true)
        ] {
            let audio = HandsFreeAudio()
            let link = FakeLink()
            link.call = HandsFreeCall(active: active, setup: setup, held: held)
            link.voiceOpen = voice
            audio.start(id: "a", name: "Phone", address: nil, link: link,
                        authorize: { true }, valid: { true }, builtIn: { true })
            try await wait(audio, for: .failed(.call))
            #expect(link.actions == ["connect", "close"])
        }
    }

    @Test func onlyTheSelectedSessionCanTransferAndStopReturnsExactlyOnce() async throws {
        let audio = HandsFreeAudio()
        let link = FakeLink()
        audio.start(id: "a", name: "Phone", address: nil, link: link,
                    authorize: { true }, valid: { true }, builtIn: { true })
        try await wait(audio, for: .open)
        let other = FakeLink()
        audio.start(id: "b", name: "Phone", address: nil, link: other,
                    authorize: { true }, valid: { true }, builtIn: { true })
        #expect(audio.owner == "a")
        audio.stop()
        audio.stop()
        #expect(other.actions.isEmpty)
        #expect(link.actions == ["connect", "mac", "phone", "close"])
        #expect(audio.owner == nil)
    }

    @Test func connectionReplacementDuringSetupPreventsTransfer() async throws {
        let audio = HandsFreeAudio()
        let link = FakeLink()
        link.onConnect = { link.onConnect = nil }
        audio.start(id: "a", name: "Phone", address: nil, link: link,
                    authorize: { true }, valid: { link.onConnect != nil }, builtIn: { true })
        try await wait(audio, for: .failed(.connection))
        #expect(link.actions == ["connect", "close"])
    }

    @Test func droppedVoiceLinkDoesNotRetry() async throws {
        let audio = HandsFreeAudio()
        let link = FakeLink()
        audio.start(id: "a", name: "Phone", address: nil, link: link,
                    authorize: { true }, valid: { true }, builtIn: { true })
        try await wait(audio, for: .open)
        link.voiceOpen = false
        try await wait(audio, for: .failed(.voice))
        #expect(link.actions == ["connect", "mac", "phone", "close"])
    }

    @Test func cancelledSetupCannotResumeAfterPermissionDialog() async throws {
        let audio = HandsFreeAudio()
        let link = FakeLink()
        audio.start(id: "a", name: "Phone", address: nil, link: link,
                    authorize: { audio.stop(); return true }, valid: { true }, builtIn: { true })
        try await wait(audio, for: .idle)
        #expect(link.actions == ["close"])
    }

    @Test func delayedReturnKeepsTheControlChannelUntilVoiceCloses() async throws {
        let audio = HandsFreeAudio()
        let link = FakeLink()
        link.delayedReturn = true
        audio.start(id: "a", name: "Phone", address: nil, link: link,
                    authorize: { true }, valid: { true }, builtIn: { true })
        try await wait(audio, for: .open)
        audio.stop()
        #expect(audio.isReturning)
        #expect(link.actions == ["connect", "mac", "phone"])
        let second = FakeLink()
        audio.start(id: "b", name: "Other", address: nil, link: second,
                    authorize: { true }, valid: { true }, builtIn: { true })
        link.voiceOpen = false
        let timeout = ContinuousClock.now + .seconds(2)
        while audio.isReturning && ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!audio.isReturning)
        #expect(link.actions.last == "close")
        #expect(second.actions.isEmpty)
    }
}
