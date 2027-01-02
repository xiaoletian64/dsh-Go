import AVFoundation
import Flutter
import UIKit
import XCTest
@testable import Runner

private final class AttachmentTextures: NSObject, FlutterTextureRegistry {
  private var next: Int64 = 0
  var registered: [Int64: FlutterTexture] = [:]
  func register(_ texture: FlutterTexture) -> Int64 {
    next += 1
    registered[next] = texture
    return next
  }
  func textureFrameAvailable(_ textureId: Int64) { XCTAssertNotNil(registered[textureId]) }
  func unregisterTexture(_ textureId: Int64) { XCTAssertNotNil(registered.removeValue(forKey: textureId)) }
}

private final class AttachmentAudio: IOSAudioSessionBackend {
  var configuration = IOSAudioSessionConfiguration(category: .soloAmbient, mode: .default, options: [])
  var active = false
  func configure(_ value: IOSAudioSessionConfiguration) throws { configuration = value }
  func activate(_ value: Bool) throws { active = value }
}

@MainActor
final class IOSAttachmentMediaTests: XCTestCase {
  private func temporary(_ ext: String) -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  private func silentFile() throws -> URL {
    let url = temporary("caf")
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_000))
    buffer.frameLength = buffer.frameCapacity
    try XCTUnwrap(buffer.floatChannelData)[0].initialize(repeating: 0, count: Int(buffer.frameLength))
    try file.write(from: buffer)
    return url
  }

  // Encode just two black frames with the same orientation metadata as a
  // phone recording. No fixture file or external codec is needed.
  private func portraitFile() throws -> URL {
    let url = temporary("mov")
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 32,
    ])
    input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 32, ty: 0)
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 32,
    ])
    writer.add(input)
    XCTAssertTrue(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    let pool = try XCTUnwrap(adaptor.pixelBufferPool)
    for second in 0..<2 {
      var value: CVPixelBuffer?
      XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &value), kCVReturnSuccess)
      let buffer = try XCTUnwrap(value)
      CVPixelBufferLockBaseAddress(buffer, [])
      let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
      memset(pixels, 0, CVPixelBufferGetDataSize(buffer))
      CVPixelBufferUnlockBaseAddress(buffer, [])
      XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(second), timescale: 1)))
    }
    input.markAsFinished()
    let finished = expectation(description: "video written")
    writer.finishWriting { finished.fulfill() }
    wait(for: [finished], timeout: 5)
    XCTAssertEqual(writer.status, .completed)
    return url
  }

  func testPortraitFrameMatchesPosterAndSilentVideoDoesNotActivateAudio() throws {
    let url = try portraitFile()
    let jpeg = try XCTUnwrap(IOSAttachmentMedia.poster(url))
    let poster = try XCTUnwrap(UIImage(data: jpeg))
    XCTAssertEqual(poster.size.height, 2 * poster.size.width)
    let session = AttachmentAudio()
    let coordinator = IOSAudioSessionCoordinator(session: session)
    let clip = IOSAttachmentClip(url: url, audioOnly: false, coordinator: coordinator)
    let ready = expectation(description: "portrait video ready")
    clip.prepare { info in
      XCTAssertEqual(info?["width"], 32)
      XCTAssertEqual(info?["height"], 64)
      ready.fulfill()
    }
    wait(for: [ready], timeout: 5)
    let frame = expectation(description: "decoded video frame")
    clip.onFrame = { [weak clip] in
      clip?.onFrame = nil
      frame.fulfill()
    }
    try clip.play()
    wait(for: [frame], timeout: 5)
    clip.pause()
    let buffer = try XCTUnwrap(clip.copyPixelBuffer()?.takeRetainedValue())
    XCTAssertEqual(CVPixelBufferGetHeight(buffer), 2 * CVPixelBufferGetWidth(buffer))
    XCTAssertFalse(session.active)
    let seek = expectation(description: "seek while paused")
    clip.seek(to: 500) { seek.fulfill() }
    wait(for: [seek], timeout: 5)
    XCTAssertEqual(clip.state["positionMs"] as? Int64, 500)
    XCTAssertEqual(clip.state["playing"] as? Bool, false)
    clip.close()
    XCTAssertNil(clip.copyPixelBuffer())
  }

  func testOnlyFilesAreAcceptedAndInvalidTimesDoNotTrap() throws {
    let url = temporary("mov")
    XCTAssertNil(IOSAttachmentMedia.file(url.path))
    XCTAssertNil(IOSAttachmentMedia.file(url.deletingLastPathComponent().path))
    XCTAssertNil(IOSAttachmentMedia.file("https://invalid.example/video.mov"))
    XCTAssertNil(IOSAttachmentMedia.file("relative.mov"))
    try Data([1]).write(to: url)
    XCTAssertEqual(IOSAttachmentMedia.file(url.path)?.path, url.path)
    XCTAssertEqual(IOSAttachmentMedia.milliseconds(.nan), 0)
    XCTAssertEqual(IOSAttachmentMedia.milliseconds(.infinity), 0)
    XCTAssertEqual(IOSAttachmentMedia.milliseconds(-2), 0)
    XCTAssertEqual(IOSAttachmentMedia.milliseconds(0.625), 625)
    XCTAssertEqual(IOSAttachmentMedia.speed(.nan), 1)
    XCTAssertEqual(IOSAttachmentMedia.speed(-1), 0.25)
    XCTAssertEqual(IOSAttachmentMedia.speed(10), 4)
  }

  func testBrokenFileAndSupersededOpenReleaseOnlyTheirOwnTexture() throws {
    let messenger = AudioTestMessenger()
    let textures = AttachmentTextures()
    let channel = MediaVideoChannel(messenger: messenger, textures: textures)
    defer { withExtendedLifetime(channel) {} }
    func send(_ method: String, _ args: [String: Any], _ reply: @escaping (Any?) -> Void) {
      messenger.invoke(method, arguments: args, channel: "dsh/media_video", reply: reply)
    }
    let url = temporary("mov")
    try Data([1, 2, 3]).write(to: url)
    let unsupported = expectation(description: "decode rejected")
    send("open", ["path": url.path]) { value in
      XCTAssertEqual((value as? FlutterError)?.code, "unsupported")
      unsupported.fulfill()
    }
    wait(for: [unsupported], timeout: 5)
    XCTAssertTrue(textures.registered.isEmpty)
    let audio = try silentFile()
    let replaced = expectation(description: "old open cancelled")
    let ready = expectation(description: "retry ready")
    let args: [String: Any] = ["path": audio.path, "audio": true]
    send("open", args) { value in
      XCTAssertEqual((value as? FlutterError)?.code, "closed")
      replaced.fulfill()
    }
    let old = try XCTUnwrap(textures.registered.keys.first)
    send("open", args) { value in
      let info = value as? [String: NSNumber]
      XCTAssertEqual(info?["durationMs"]?.intValue, 2000)
      XCTAssertEqual(info?["width"]?.intValue, 0)
      ready.fulfill()
    }
    wait(for: [replaced, ready], timeout: 5)
    let current = try XCTUnwrap(textures.registered.keys.first)
    XCTAssertNotEqual(old, current)
    send("close", ["texture": old]) { XCTAssertNil($0) }
    XCTAssertNotNil(textures.registered[current])
    send("close", ["texture": current]) { XCTAssertNil($0) }
    XCTAssertTrue(textures.registered.isEmpty)
    XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
  }

  func testPlaybackYieldsToRecordingAndPausingReleasesTheLease() throws {
    let session = AttachmentAudio()
    let coordinator = IOSAudioSessionCoordinator(session: session)
    let recording = IOSAudioSessionLease(role: .recording, coordinator: coordinator)
    let clip = IOSAttachmentClip(url: try silentFile(), audioOnly: true, coordinator: coordinator)
    defer { clip.close(); recording.release() }
    let ready = expectation(description: "audio ready")
    clip.prepare { info in XCTAssertNotNil(info); ready.fulfill() }
    wait(for: [ready], timeout: 5)
    XCTAssertFalse(session.active)
    try recording.acquire()
    XCTAssertThrowsError(try clip.play())
    XCTAssertTrue(recording.isValid)
    recording.release()
    try clip.play()
    XCTAssertTrue(session.active)
    try recording.acquire()
    XCTAssertEqual(clip.state["playing"] as? Bool, false)
    XCTAssertTrue(recording.isValid)
    recording.release()
    try clip.play()
    clip.pause()
    XCTAssertFalse(session.active)
  }
}
