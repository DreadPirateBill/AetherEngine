import Foundation
import XCTest
@testable import AetherEngine

/// Sprocket fork: `LoadOptions.ingestsRemoteHLSVOD` and the reader behaviour it brings — the carriage probe at the
/// start position and the on-demand origin's retry rules. Kept apart from upstream's `Issue268HLSVODIngestTests` so a
/// rebase never has to merge into that file. Shares its `Issue268URLProtocol`, on URLs of its own.
final class SprocketForkHLSVODIngestTests: XCTestCase {
    // MARK: - The probe reads the segment the load starts in

    func testProbeSegmentIsTheOneHoldingTheStart() {
        let starts: [Double] = [0, 8, 16, 24, 32]
        XCTAssertEqual(HLSVODIngestReader.probeSegmentIndex(starts: starts, atSeconds: nil), 0)
        XCTAssertEqual(HLSVODIngestReader.probeSegmentIndex(starts: starts, atSeconds: 0), 0)
        XCTAssertEqual(HLSVODIngestReader.probeSegmentIndex(starts: starts, atSeconds: 7.9), 0)
        XCTAssertEqual(HLSVODIngestReader.probeSegmentIndex(starts: starts, atSeconds: 8), 1)
        XCTAssertEqual(HLSVODIngestReader.probeSegmentIndex(starts: starts, atSeconds: 180.88), 4, "past the end lands on the last segment")
        XCTAssertEqual(HLSVODIngestReader.probeSegmentIndex(starts: [], atSeconds: 10), 0)
    }

    /// A transcoder started at an offset answers the segments before it with a placeholder packet (Plex, 2026-11-06):
    /// probed there the playlist is inconclusive and declined; probed at the start position it is taken.
    func testPlaceholderBeforeTheOffsetDoesNotDeclineThePlaylist() async throws {
        let root = "https://sprocket-fork.test/offset.m3u8"
        Issue268URLProtocol.bodyByURL[root] = mediaPlaylist(["offset-0.ts", "offset-1.ts"])
        Issue268URLProtocol.bodyByURL["https://sprocket-fork.test/offset-0.ts"] = placeholderPacket()
        Issue268URLProtocol.bodyByURL["https://sprocket-fork.test/offset-1.ts"] = transportStream(streamType: 0x1B)
        let session = makeSession()
        defer { session.invalidateAndCancel() }

        let atZero = try await HLSVODIngestReader.makeIfMPEGTS(
            playlistURL: try XCTUnwrap(URL(string: root)), httpHeaders: [:], session: session, accepting: .anyMPEGTS)
        XCTAssertNil(atZero, "segment 0 is the placeholder: no PMT, no verdict")
        atZero?.close()

        let atOffset = try await HLSVODIngestReader.makeIfMPEGTS(
            playlistURL: try XCTUnwrap(URL(string: root)), httpHeaders: [:], session: session, accepting: .anyMPEGTS,
            probeAtSeconds: 6)
        XCTAssertNotNil(atOffset, "the segment the load starts in carries the PMT")
        atOffset?.close()
    }

    /// The host's ask takes H.264 in MPEG-TS on the native route; without it upstream keeps it on AVPlayer's HLS stack.
    func testH264PlaylistNeedsAnyMPEGTSAcceptance() async throws {
        let root = "https://sprocket-fork.test/h264.m3u8"
        Issue268URLProtocol.bodyByURL[root] = mediaPlaylist(["h264.ts"])
        Issue268URLProtocol.bodyByURL["https://sprocket-fork.test/h264.ts"] = transportStream(streamType: 0x1B)
        let session = makeSession()
        defer { session.invalidateAndCancel() }

        let hevcOnly = try await HLSVODIngestReader.makeIfMPEGTS(
            playlistURL: try XCTUnwrap(URL(string: root)), httpHeaders: [:], session: session, accepting: .hevcInMPEGTS)
        XCTAssertNil(hevcOnly)
        hevcOnly?.close()
        let asked = try await HLSVODIngestReader.makeIfMPEGTS(
            playlistURL: try XCTUnwrap(URL(string: root)), httpHeaders: [:], session: session, accepting: .anyMPEGTS,
            allowsGrowth: false, onDemandOrigin: true)
        XCTAssertNotNil(asked)
        asked?.close()
    }

    func testOptionDefaultsOffAndIsAKnownField() {
        XCTAssertFalse(LoadOptions().ingestsRemoteHLSVOD)
        XCTAssertTrue(SessionOptionCorrection.knownFields.contains("ingestsRemoteHLSVOD"))
    }

    // MARK: - An on-demand origin is asked again

    func testOnDemandRetryRules() {
        let timedOut = URLError(.timedOut)
        let lost = URLError(.networkConnectionLost)
        func status(_ code: Int) -> Error { HLSIngestError.playlistUnreachable(status: code) }

        XCTAssertEqual(HLSVODIngestReader.onDemandRetryPause(after: timedOut, attempt: 1), 0, "the idle timeout was already paid")
        XCTAssertEqual(HLSVODIngestReader.onDemandRetryPause(after: lost, attempt: 3), 0)
        XCTAssertEqual(HLSVODIngestReader.onDemandRetryPause(after: status(404), attempt: 1), 1, "a transcoder not there yet")
        XCTAssertEqual(HLSVODIngestReader.onDemandRetryPause(after: status(500), attempt: 1), 1)
        XCTAssertEqual(HLSVODIngestReader.onDemandRetryPause(after: status(502), attempt: 7), 1)
        XCTAssertNil(HLSVODIngestReader.onDemandRetryPause(after: timedOut, attempt: HLSVODIngestReader.onDemandSegmentAttempts),
                     "eight attempts, then the ingest ends")
        XCTAssertNil(HLSVODIngestReader.onDemandRetryPause(after: status(403), attempt: 1), "a refusal is the origin's answer")
        XCTAssertNil(HLSVODIngestReader.onDemandRetryPause(after: status(401), attempt: 1))
        for metering in HLSVODIngestReader.refusalStatuses {
            XCTAssertNil(HLSVODIngestReader.onDemandRetryPause(after: status(metering), attempt: 1), "AE#1084 stays: \(metering)")
        }
        XCTAssertNil(HLSVODIngestReader.onDemandRetryPause(after: CancellationError(), attempt: 1))
        XCTAssertNil(HLSVODIngestReader.onDemandRetryPause(after: URLError(.cancelled), attempt: 1))
        // An ordinary origin keeps upstream's rule: a 404 is final there.
        XCTAssertFalse(HLSVODIngestReader.isTransientSegmentFailure(status(404)))
    }

    // MARK: - Fixtures

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Issue268URLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func mediaPlaylist(_ segments: [String]) -> Data {
        var text = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n"
        for segment in segments {
            text += "#EXTINF:6,\n\(segment)\n"
        }
        return Data((text + "#EXT-X-ENDLIST").utf8)
    }

    /// One null packet (PID 0x1FFF), what Plex answers for a segment before a transcode's offset.
    private func placeholderPacket() -> Data {
        var bytes = [UInt8](repeating: 0xFF, count: 188)
        bytes[0] = 0x47
        bytes[1] = 0x1F
        bytes[2] = 0xFF
        bytes[3] = 0x10
        return Data(bytes)
    }

    /// PAT then a PMT naming one elementary stream of `streamType`, as upstream's Issue268 fixture builds it.
    private func transportStream(streamType: UInt8) -> Data {
        var bytes = [UInt8](repeating: 0xFF, count: 188 * 3)
        for packet in 0..<3 {
            bytes[packet * 188] = 0x47
            bytes[packet * 188 + 3] = 0x10
        }
        bytes[1] = 0x40
        bytes[2] = 0x64
        bytes[4] = 0
        bytes[5] = 0x02
        bytes[6] = 0xB0
        bytes[7] = 18
        bytes[8] = 0
        bytes[9] = 1
        bytes[10] = 0xC1
        bytes[11] = 0
        bytes[12] = 0
        bytes[13] = 0xE1
        bytes[14] = 0
        bytes[15] = 0xF0
        bytes[16] = 0
        bytes[17] = streamType
        bytes[18] = 0xE1
        bytes[19] = 1
        bytes[20] = 0xF0
        bytes[21] = 0
        return Data(bytes)
    }
}
