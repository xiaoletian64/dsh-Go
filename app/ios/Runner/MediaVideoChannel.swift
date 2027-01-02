import AVFoundation
import Flutter
import UIKit

/// The host has already materialized this file. Never open URLs or follow
/// references to other media inside a playlist or reference movie.
enum IOSAttachmentMedia {
  static func file(_ path: String?) -> URL? {
    guard let path, path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
    let url = URL(fileURLWithPath: path)
    guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
    return url
  }

  static func milliseconds(_ seconds: Double) -> Int64 {
    max(0, Int64(exactly: (seconds * 1000).rounded()) ?? 0)
  }

  static func speed(_ value: Double) -> Float {
    value.isFinite ? Float(min(max(value, 0.25), 4)) : 1
  }

  static func asset(_ url: URL) -> AVURLAsset {
    AVURLAsset(url: url, options: [
      AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
    ])
  }

  static func poster(_ url: URL) -> Data? {
    let generator = AVAssetImageGenerator(asset: asset(url))
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 512, height: 512)
    guard let image = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
    return UIImage(cgImage: image).jpegData(compressionQuality: 0.85)
  }
}

/// One local player for the app's video viewer and audio preview. Flutter
/// polls state and closes the exact texture when its page is dismissed.
final class MediaVideoChannel: NSObject {
  private let channel: FlutterMethodChannel
  private let textures: any FlutterTextureRegistry
  private let posters = DispatchQueue(label: "dsh.media.poster", qos: .userInitiated)
  private var current: (id: Int64, clip: IOSAttachmentClip)?

  init(messenger: any FlutterBinaryMessenger, textures: any FlutterTextureRegistry) {
    self.textures = textures
    channel = FlutterMethodChannel(name: "dsh/media_video", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(FlutterMethodNotImplemented) }
      self.handle(call, result)
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(suspend), name: UIApplication.willResignActiveNotification, object: nil)
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
    if let current {
      IOSAudioMainThreadCleanup { [textures] in
        current.clip.close()
        textures.unregisterTexture(current.id)
      }.perform()
    }
  }

  @objc private func suspend() {
    current?.clip.pause()
  }

  private func close() {
    guard let old = current else { return }
    current = nil
    old.clip.close()
    textures.unregisterTexture(old.id)
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = arguments(call)
    func failure(_ code: String) { result(FlutterError(code: code, message: nil, details: nil)) }
    if call.method == "poster" {
      let path = args["path"] as? String
      posters.async {
        let data = autoreleasepool { IOSAttachmentMedia.file(path).flatMap(IOSAttachmentMedia.poster) }
        onMain { result(data.map { FlutterStandardTypedData(bytes: $0) }) }
      }
      return
    }
    if call.method == "open" {
      guard let url = IOSAttachmentMedia.file(args["path"] as? String) else { return failure("invalid") }
      close()
      // A newly requested foreground viewer may recover after media services
      // reset. Poster extraction and completion of an old open must not.
      if UIApplication.shared.applicationState == .active,
         IOSAudioSessionCoordinator.shared.blocker(for: .nativeMedia) == .userActionRequired {
        IOSAudioSessionCoordinator.shared.retry(userInitiated: true)
      }
      let clip = IOSAttachmentClip(url: url, audioOnly: args["audio"] as? Bool == true)
      let id = textures.register(clip)
      current = (id, clip)
      clip.onFrame = { [weak self] in self?.textures.textureFrameAvailable(id) }
      clip.prepare { [weak self] info in
        guard self?.current?.id == id else { return failure("closed") }
        guard var info else {
          self?.close()
          return failure("unsupported")
        }
        info["texture"] = id
        result(info)
      }
      return
    }
    let id = (args["texture"] as? NSNumber)?.int64Value
    if call.method == "close" {
      if current?.id == id { close() }
      return result(nil)
    }
    guard let current, current.id == id else { return failure("closed") }
    let clip = current.clip
    if clip.failed { return failure("playback") }
    switch call.method {
    case "play":
      guard UIApplication.shared.applicationState == .active else { return failure("background") }
      do { try clip.play() } catch { return failure("audio") }
    case "pause": clip.pause()
    case "seek":
      let position = (args["positionMs"] as? NSNumber)?.int64Value ?? 0
      return clip.seek(to: position) { result(nil) }
    case "speed": clip.speed = IOSAttachmentMedia.speed((args["speed"] as? NSNumber)?.doubleValue ?? 1)
    case "state": return result(clip.state)
    default: return result(FlutterMethodNotImplemented)
    }
    result(nil)
  }
}

final class IOSAttachmentClip: NSObject, FlutterTexture {
  private let asset: AVURLAsset
  private let audioOnly: Bool
  private let audio: IOSAudioSessionLease
  private let player = AVPlayer()
  private var output: AVPlayerItemVideoOutput?
  private var observation: NSKeyValueObservation?
  private var link: CADisplayLink?
  private var pending: (([String: Int64]?) -> Void)?
  private var duration: Int64 = 0
  private var hasAudio = false
  private var closed = false
  private var ended = false
  private(set) var failed = false
  // The raster thread reads only this buffer. AVPlayer stays on main.
  private let lock = NSLock()
  private var frame: CVPixelBuffer?
  var onFrame: (() -> Void)?
  var speed: Float = 1 {
    didSet { if player.rate != 0 { player.rate = speed } }
  }

  init(url: URL, audioOnly: Bool, coordinator: IOSAudioSessionCoordinator = .shared) {
    asset = IOSAttachmentMedia.asset(url)
    self.audioOnly = audioOnly
    audio = IOSAudioSessionLease(role: .nativeMedia, coordinator: coordinator)
    super.init()
    audio.onRevoked = { [weak self] _ in self?.pause() }
  }

  func prepare(_ reply: @escaping ([String: Int64]?) -> Void) {
    pending = reply
    let item = AVPlayerItem(asset: asset, automaticallyLoadedAssetKeys: ["tracks", "duration", "playable"])
    if !audioOnly {
      let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
      ])
      item.add(output)
      self.output = output
    }
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(didEnd), name: .AVPlayerItemDidPlayToEndTime, object: item)
    center.addObserver(self, selector: #selector(didFail), name: .AVPlayerItemFailedToPlayToEndTime, object: item)
    player.actionAtItemEnd = .pause
    observation = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
      onMain { self?.statusChanged() }
    }
    player.replaceCurrentItem(with: item)
  }

  private func statusChanged() {
    guard let item = player.currentItem, !closed else { return }
    if item.status == .failed { return fail() }
    guard item.status == .readyToPlay, let reply = pending else { return }
    pending = nil
    duration = IOSAttachmentMedia.milliseconds(asset.duration.seconds)
    hasAudio = !asset.tracks(withMediaType: .audio).isEmpty
    var info = ["width": Int64(0), "height": Int64(0), "durationMs": duration]
    if audioOnly {
      guard hasAudio else { return reply(nil) }
    } else {
      guard let track = asset.tracks(withMediaType: .video).first else { return reply(nil) }
      // Render the same upright frame as the poster, including mirrored tracks.
      let size = track.naturalSize.applying(track.preferredTransform)
      guard let width = Int64(exactly: abs(size.width).rounded()), width > 0,
            let height = Int64(exactly: abs(size.height).rounded()), height > 0 else { return reply(nil) }
      info["width"] = width
      info["height"] = height
      if !track.preferredTransform.isIdentity { item.videoComposition = AVVideoComposition(propertiesOf: asset) }
    }
    reply(info)
  }

  var state: [String: Any] {
    ["positionMs": IOSAttachmentMedia.milliseconds(player.currentTime().seconds),
     "durationMs": duration, "playing": player.rate != 0]
  }

  func play() throws {
    if hasAudio {
      if !audio.isHeld { audio.setOutputStop { [player] in player.pause() } }
      try audio.acquire()
      guard audio.isValid else { throw IOSAudioSessionFailure.replaced }
    }
    if ended {
      ended = false
      player.seek(to: .zero)
    }
    if output != nil && link == nil {
      let display = CADisplayLink(target: self, selector: #selector(tick))
      display.add(to: .main, forMode: .common)
      link = display
    }
    link?.isPaused = false
    player.rate = speed
  }

  func pause() {
    player.pause()
    link?.isPaused = true
    audio.release()
  }

  func seek(to position: Int64, completion: @escaping () -> Void) {
    ended = false
    let time = CMTime(value: min(max(0, position), duration), timescale: 1000)
    player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
      onMain {
        if finished { self?.tick() }
        completion()
      }
    }
  }

  @objc private func tick() {
    guard let output else { return }
    let time = player.currentTime()
    guard output.hasNewPixelBuffer(forItemTime: time),
          let next = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return }
    lock.lock()
    frame = next
    lock.unlock()
    onFrame?()
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    return frame.map { Unmanaged.passRetained($0) }
  }

  @objc private func didEnd() {
    onMain { [weak self] in
      self?.ended = true
      self?.pause()
    }
  }

  @objc private func didFail() {
    onMain { [weak self] in self?.fail() }
  }

  private func fail() {
    failed = true
    pause()
    let reply = pending
    pending = nil
    reply?(nil)
  }

  func close() {
    closed = true
    NotificationCenter.default.removeObserver(self)
    observation?.invalidate()
    observation = nil
    link?.invalidate()
    link = nil
    pause()
    player.currentItem?.cancelPendingSeeks()
    player.replaceCurrentItem(with: nil)
    output = nil
    lock.lock()
    frame = nil
    lock.unlock()
    let reply = pending
    pending = nil
    reply?(nil)
  }
}
