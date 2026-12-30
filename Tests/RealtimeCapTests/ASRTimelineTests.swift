import XCTest
import AVFoundation
@testable import RTASR

/// P0-1 回归：Swift 侧待写缓冲溢出必须通过 framed gap 帧显式通知桥端，并保持采集时钟连续。
final class ASRTimelineTests: XCTestCase {
    func testFramedWriterEmitsGapFrameBeforeNextAudio() {
        var w = FramedAudioWriter()
        w.recordDropped(samples: 3200)
        let pcm = Data(repeating: 0, count: 3200 * 4)
        let frames = w.nextFrames(pcm: pcm)
        XCTAssertEqual(frames.count, 2, "先 gap 帧再 audio 帧")
        let gap = FramedAudioWriter.decodeHeader(frames[0])!
        XCTAssertEqual(gap.kind, FramedAudioWriter.kindGap)
        XCTAssertEqual(gap.seq, 0)
        XCTAssertEqual(gap.startSample, 0)
        XCTAssertEqual(gap.nSamples, 3200)
        XCTAssertTrue(gap.payload.isEmpty)
        let audio = FramedAudioWriter.decodeHeader(frames[1])!
        XCTAssertEqual(audio.kind, FramedAudioWriter.kindAudio)
        XCTAssertEqual(audio.seq, 1)
        XCTAssertEqual(audio.startSample, 3200, "gap 样本计入绝对采集时钟")
        XCTAssertEqual(audio.nSamples, 3200)
        XCTAssertEqual(audio.payload.count, 3200 * 4)
        XCTAssertEqual(w.sentSamples, 6400)
        XCTAssertEqual(w.pendingGapSamples, 0)
    }

    func testFramedWriterHeaderLayoutMatchesPythonStruct() {
        let f = FramedAudioWriter.encodeFrame(kind: FramedAudioWriter.kindAudio, seq: 0x01020304,
                                              startSample: 0x0102030405060708, nSamples: 1,
                                              payload: Data(repeating: 1, count: 4))
        XCTAssertEqual(Array(f.prefix(4)), [0x52, 0x43, 0x41, 0x31]) // RCA1
        XCTAssertEqual(f.count, 21 + 4)
        XCTAssertEqual(Array(f[4..<9]), [0, 0x04, 0x03, 0x02, 0x01]) // kind + LE seq
        XCTAssertEqual(Array(f[9..<17]), [0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01])
        XCTAssertEqual(Array(f[17..<21]), [1, 0, 0, 0])
    }

    func testBridgeArgumentsEnableFramedStdin() {
        let args = LocalASRBackend.bridgeArguments(kind: .transformer(.qwen3_0_6b),
                                                   modelDir: "/tmp/model", bridgePath: "/tmp/bridge.py",
                                                   locale: "en-US", vadPath: nil, context: "",
                                                   debugLevels: false, autoLanguage: false)
        XCTAssertTrue(args.contains("--framed-stdin"))
    }

    func testOutputSampleEstimateConverts48kTo16k() {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                channels: 1, interleaved: false)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4800)!
        buf.frameLength = 4800
        XCTAssertEqual(LocalASRBackend.outputSampleEstimate(for: buf), 1600)
    }
}
