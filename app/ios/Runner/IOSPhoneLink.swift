import Foundation
import Flutter
import UIKit
import UniformTypeIdentifiers
import Darwin

/// Setup-only channel. It is never registered as a model tool, and never returns
/// pairing bytes, a Keychain value, an import URL, or a native launch credential.
@MainActor
final class IOSPhoneLink: NSObject, FlutterStreamHandler, @preconcurrency UIDocumentPickerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  static let shared = IOSPhoneLink()
  private let pairing = IOSPhonePairingStore.shared
  private let core = IOSPhoneCoreDevice.shared
  private let cache = IOSPhoneDDICache.shared
  private let pairingReader = IOSPhonePairingFileReader()
  private let defaults = UserDefaults.standard
  private var methods: FlutterMethodChannel?
  private var events: FlutterEventChannel?
  private var sink: FlutterEventSink?
  private var presenter: () -> UIViewController? = { nil }
  private var operationID: UUID?
  private var operation: Task<Void, Never>?
  private var result: FlutterResult?
  private var modal: UIViewController?
  private var choice: CheckedContinuation<String?, Never>?
  private var pickedFile: CheckedContinuation<URL?, Never>?
  private var progress: [String: Any] = [:]
  private var lastCheck: [String: Any] = [:]
  private var neededDDIVariant: IOSPhoneDDICache.Variant?
  private var observing = false
  private(set) var generation = UUID()

  var enabled: Bool { defaults.bool(forKey: "dsh.ios.phone.link.enabled") }
  var isPreparing: Bool { operationID != nil }
  var xctestEnabled: Bool { defaults.bool(forKey: "dsh.ios.phone.xctest.enabled") }
  var appRoutes: [String: String] { defaults.dictionary(forKey: "dsh.ios.phone.app-routes") as? [String: String] ?? [:] }
  private var foreground: Bool {
    UIApplication.shared.applicationState == .active && UIApplication.shared.isProtectedDataAvailable
  }
  private var legacy: URL? {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("pairingFile.plist")
  }
  private var legacyPresent: Bool { legacy.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

  func register(messenger: FlutterBinaryMessenger, presenter: @escaping () -> UIViewController?) {
    methods?.setMethodCallHandler(nil)
    events?.setStreamHandler(nil)
    sink = nil
    cancelOperation()
    self.presenter = presenter
    let next = FlutterMethodChannel(name: "dsh/phone_link", binaryMessenger: messenger)
    methods = next
    events = FlutterEventChannel(name: "dsh/phone_link/events", binaryMessenger: messenger)
    next.setMethodCallHandler { [weak self, weak next] call, reply in
      guard let self, let next, self.methods === next else { reply(FlutterMethodNotImplemented); return }
      self.handle(call, reply: reply)
    }
    events?.setStreamHandler(self)
    pairing.willChange = { [weak self] in self?.invalidate() }
    core.onStateChanged = { [weak self] in self?.emit() }
    IOSPhoneClipboard.shared.onStateChanged = { [weak self] in self?.emit() }
    if !observing {
      observing = true
      NotificationCenter.default.addObserver(self, selector: #selector(enteredBackground),
        name: UIApplication.didEnterBackgroundNotification, object: nil)
      NotificationCenter.default.addObserver(self, selector: #selector(protectedDataUnavailable),
        name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    }
  }

  func status() -> [String: Any] {
    let available: Bool
    if #available(iOS 17.0, *) { available = core.isAvailable } else { available = false }
    return [
      "schema": 1, "enabled": enabled, "buildAvailable": available,
      "defaultBackend": "coredevice", "xctestEnabled": xctestEnabled, "appRoutes": appRoutes,
      "pairing": pairing.status(), "legacyPairingNeedsMigration": legacyPresent,
      "connection": core.state, "connected": core.isReady, "lastCheck": lastCheck,
      "ddiCache": cache.status(preferredVariant: neededDDIVariant), "operationPending": operationID != nil, "progress": progress,
      "clipboard": IOSPhoneClipboard.shared.status(),
      "consent": ["foregroundGrantMinutes": 30, "perCallRequired": false, "notificationTapApproves": false],
    ]
  }

  private func handle(_ call: FlutterMethodCall, reply: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "status": reply(status())
    case "cancelPreparation":
      cancelOperation(); reply(answer(true))
    case "restoreClipboard", "discardSavedClipboard":
      let discard = call.method == "discardSavedClipboard"
      let overwrite = args["overwriteChanged"] as? Bool == true
      begin(reply) { [weak self] id in
        guard let self, let saved = IOSPhoneClipboard.shared.restorationID else {
          return ["ok": false, "code": "ERR_PHONE_CLIPBOARD_STALE"]
        }
        let prompt: String
        if discard { prompt = "丢弃后无法找回，现在的剪贴板不变。" }
        else if overwrite { prompt = "先确认目标应用已粘贴完。现在剪贴板里的内容会被覆盖。" }
        else { prompt = "先确认目标应用已粘贴完。你之后复制过新内容的话，不会被覆盖。" }
        let selected = try await self.ask(title: discard ? "丢弃保存的剪贴板？" : "恢复原剪贴板？",
          message: prompt, choices: [("confirm", discard ? "丢弃" : "恢复"), ("cancel", "取消")])
        guard selected == "confirm", self.current(id), self.foreground,
          IOSPhoneClipboard.shared.restorationID == saved else { return self.answer(false, code: "ERR_PHONE_CANCELLED") }
        do {
          if discard { try IOSPhoneClipboard.shared.discardSaved(id: saved) }
          else {
            try await IOSPhoneClipboard.shared.restore(id: saved, overwriteChanged: overwrite,
              current: { [weak self] in self?.current(id) == true })
          }
          return self.answer(true)
        } catch { return self.answer(false, code: self.safeCode(error)) }
      }
    case "clearPairing":
      guard foreground else { reply(answer(false, code: "ERR_PHONE_FOREGROUND_REQUIRED")); return }
      cancelOperation()
      defaults.set(false, forKey: "dsh.ios.phone.link.enabled")
      defaults.set(false, forKey: "dsh.ios.phone.xctest.enabled")
      do {
        try pairing.revoke()
        try removeLegacy()
        reply(answer(true))
      } catch { reply(answer(false, code: safeCode(error))) }
      emit()
    case "setEnabled":
      guard let value = args["enabled"] as? Bool else { reply(answer(false, code: "ERR_PHONE_ARGUMENTS")); return }
      if !value {
        defaults.set(false, forKey: "dsh.ios.phone.link.enabled")
        cancelOperation(); invalidate(); reply(answer(true)); emit(); return
      }
      begin(reply) { [weak self] id in
        guard let self else { return ["ok": false, "code": "ERR_PHONE_CANCELLED"] }
        let allowed = try await self.ask(title: "启用这台手机的开发者连接？",
          message: "DSH 将能读取屏幕、点击和输入。每个任务先问你一次，授权最多 30 分钟。",
          choices: [("enable", "启用"), ("cancel", "取消")])
        guard allowed == "enable", self.current(id), self.foreground else { return self.answer(false, code: "ERR_PHONE_CANCELLED") }
        guard self.pairing.hasRecord, !self.legacyPresent else { return self.answer(false, code: "ERR_PHONE_PAIRING_REQUIRED") }
        self.invalidate(); self.defaults.set(true, forKey: "dsh.ios.phone.link.enabled")
        return self.answer(true)
      }
    case "setXCTestEnabled":
      guard let value = args["enabled"] as? Bool else { reply(answer(false, code: "ERR_PHONE_ARGUMENTS")); return }
      if !value {
        defaults.set(false, forKey: "dsh.ios.phone.xctest.enabled")
        cancelOperation(); invalidate(); reply(answer(true)); emit(); return
      }
      begin(reply) { [weak self] id in
        guard let self else { return ["ok": false, "code": "ERR_PHONE_CANCELLED"] }
        let allowed = try await self.ask(title: "启用 XCTest 增强？",
          message: "能更准确地识别界面，需要先安装并签名 PhoneRunner。部分应用可能要求重新登录或拒绝使用。",
          choices: [("enable", "启用"), ("cancel", "取消")])
        guard allowed == "enable", self.current(id), self.foreground else { return self.answer(false, code: "ERR_PHONE_CANCELLED") }
        self.invalidate(); self.defaults.set(true, forKey: "dsh.ios.phone.xctest.enabled")
        return self.answer(true)
      }
    case "setAppBackend":
      guard foreground, let bundle = args["app"] as? String, Self.bundleID(bundle),
        let backend = args["backend"] as? String, ["automatic", "coredevice", "xctest"].contains(backend),
        backend != "xctest" || xctestEnabled else { reply(answer(false, code: "ERR_PHONE_ARGUMENTS")); return }
      var routes = appRoutes
      if backend == "automatic" { routes.removeValue(forKey: bundle) } else { routes[bundle] = backend }
      guard routes.count <= 512 else { reply(answer(false, code: "ERR_PHONE_ARGUMENTS")); return }
      invalidate(); defaults.set(routes, forKey: "dsh.ios.phone.app-routes")
      reply(answer(true)); emit()
    case "importPairing", "migrateLegacyPairing":
      guard !pairingReader.isBusy else { reply(answer(false, code: "ERR_PHONE_BUSY")); return }
      let migrate = call.method == "migrateLegacyPairing"
      begin(reply) { [weak self] id in
        guard let self else { return ["ok": false, "code": "ERR_PHONE_CANCELLED"] }
        let selected = try await self.ask(title: "怎样保存配对凭据？",
          message: "记住时存进本机钥匙串，需要已设锁屏密码；只用一次时退出 App 即清除。" + (migrate ? "迁移后会删除旧的配对文件。" : ""),
          choices: [("device", "记住（推荐）"), ("session", "只用这一次"), ("cancel", "取消")])
        guard let selected, let storage = IOSPhonePairingStore.Storage(rawValue: selected), self.current(id), self.foreground else {
          return self.answer(false, code: "ERR_PHONE_CANCELLED")
        }
        let url: URL?
        if migrate { url = self.legacyPresent ? self.legacy : nil } else { url = try await self.pickPairing() }
        guard let url, self.current(id), self.foreground else { return self.answer(false, code: "ERR_PHONE_CANCELLED") }
        do {
          let record = try await self.pairingReader.read(url, scoped: !migrate, ownerID: id)
          guard self.current(id), self.foreground else { return self.answer(false, code: "ERR_PHONE_CANCELLED") }
          try self.pairing.replace(record, storage: storage)
          if migrate { try self.removeLegacy() }
          return self.answer(true)
        } catch { return self.answer(false, code: self.safeCode(error)) }
      }
    case "downloadDDI":
      begin(reply) { [weak self] id in
        guard let self else { return ["ok": false, "code": "ERR_PHONE_CANCELLED"] }
        guard self.enabled, self.pairing.hasRecord, !self.legacyPresent else { return self.answer(false, code: "ERR_PHONE_LINK_DISABLED") }
        guard !IOSPhoneControl.shared.hasActivePhoneTask else { return self.answer(false, code: "ERR_PHONE_BUSY") }
        let allowed = try await self.ask(title: "下载开发者镜像？",
          message: "从第三方仓库 DeveloperDiskImage 下载约 17 MB，需要能访问 GitHub。",
          choices: [("download", "下载"), ("cancel", "取消")])
        guard allowed == "download", self.current(id), self.foreground else { return self.answer(false, code: "ERR_PHONE_CANCELLED") }
        let variant = self.neededDDIVariant ?? IOSPhoneDDICache.defaultVariant()
        do {
          try await self.cache.prepare(variant) { [weak self] done, total in
            guard let self, self.current(id) else { return }
            self.progress = ["stage": "downloading", "completedBytes": done, "totalBytes": total]
            self.emit()
          }
          self.progress = [:]
          guard self.current(id) else { return self.answer(false, code: "ERR_PHONE_CANCELLED") }
          return self.answer(true)
        } catch { return self.answer(false, code: self.safeCode(error)) }
      }
    case "checkConnection", "mountDDI":
      let mount = call.method == "mountDDI"
      begin(reply) { [weak self] id in
        guard let self else { return ["ok": false, "code": "ERR_PHONE_CANCELLED"] }
        let coreOwner = "settings:" + id.uuidString
        guard self.enabled, self.pairing.hasRecord, !self.legacyPresent else { return self.answer(false, code: "ERR_PHONE_LINK_DISABLED") }
        guard !IOSPhoneControl.shared.hasActivePhoneTask else { return self.answer(false, code: "ERR_PHONE_BUSY") }
        let targetVariant = self.neededDDIVariant ?? IOSPhoneDDICache.defaultVariant()
        var allowInlineDownload = false
        if mount {
          let cached = self.cache.hasCachedFiles(targetVariant)
          allowInlineDownload = !cached
          let allowed = try await self.ask(
            title: cached ? "挂载开发者镜像？" : "下载并挂载开发者镜像？",
            message: cached
              ? "会向 Apple 请求这台手机的签名，再挂载已下载的镜像。"
              : "从第三方仓库 DeveloperDiskImage 下载约 17 MB，再向 Apple 请求这台手机的签名后挂载。",
            choices: [("mount", cached ? "挂载" : "下载并挂载"), ("cancel", "取消")])
          guard allowed == "mount", self.current(id), self.foreground else { return self.answer(false, code: "ERR_PHONE_CANCELLED") }
        }
        let live = { [weak self] in self?.current(id) == true && self?.enabled == true }
        var checked = await self.core.prepare(ownerID: coreOwner, allowDDIMount: mount, current: live)
        if case .failure(let failure) = checked,
          (failure.code == "ERR_PHONE_DDI_REQUIRED" || failure.code == "ERR_PHONE_DDI_CACHE_REQUIRED"),
          let name = failure.variant, let variant = IOSPhoneDDICache.Variant(rawValue: name) {
          self.neededDDIVariant = variant
          // Only fetch over the network when the user explicitly confirmed the
          // download-and-mount disclosure, never after a cache-only confirmation.
          if mount, allowInlineDownload, failure.code == "ERR_PHONE_DDI_CACHE_REQUIRED", live() {
            do {
              try await self.cache.prepare(variant) { [weak self] done, total in
                guard let self, self.current(id) else { return }
                self.progress = ["stage": "downloading", "completedBytes": done, "totalBytes": total]
                self.emit()
              }
              self.progress = [:]
              self.emit()
              guard live() else { return self.answer(false, code: "ERR_PHONE_CANCELLED") }
              checked = await self.core.prepare(ownerID: coreOwner, allowDDIMount: true, current: live)
            } catch { self.core.stop(ownerID: coreOwner); return self.answer(false, code: self.safeCode(error)) }
          }
        }
        guard live() else { self.core.stop(ownerID: coreOwner); return self.answer(false, code: "ERR_PHONE_CANCELLED") }
        if mount, case .failure(let failure) = checked, failure.code == "ERR_PHONE_DDI_INTEGRITY",
           let name = failure.variant, let variant = IOSPhoneDDICache.Variant(rawValue: name) {
          self.neededDDIVariant = variant
          self.cache.discardCached(variant)
        }
        if case .success = checked { self.neededDDIVariant = nil }
        let snapshot = self.core.state
        self.lastCheck = ["time": Date().timeIntervalSince1970, "connection": snapshot]
        self.core.stop(ownerID: coreOwner)
        switch checked {
        case .success: return self.answer(true)
        case .failure(let failure):
          // cancelOperation removes the caller before stopping CoreDevice.
          // A stopped response with a live caller is an interrupted setup.
          let code = failure.code == "ERR_PHONE_CANCELLED" ? "ERR_PHONE_PREPARATION_INTERRUPTED" : failure.code
          return self.answer(false, code: code)
        }
      }
    default: reply(FlutterMethodNotImplemented)
    }
  }

  private func begin(_ reply: @escaping FlutterResult, work: @escaping @MainActor (UUID) async throws -> [String: Any]) {
    guard foreground else { reply(answer(false, code: "ERR_PHONE_FOREGROUND_REQUIRED")); return }
    guard operationID == nil else { reply(answer(false, code: "ERR_PHONE_BUSY")); return }
    let id = UUID(); operationID = id; result = reply; progress = [:]
    operation = Task { [weak self] in
      guard let self, self.current(id) else { return }
      let value: [String: Any]
      do { value = try await work(id) }
      catch { value = self.answer(false, code: self.safeCode(error)) }
      guard self.operationID == id else { return }
      let callback = self.result
      self.result = nil; self.operationID = nil; self.operation = nil; self.progress = [:]
      var completed = value; completed["status"] = self.status()
      self.emit(); callback?(completed)
    }
    emit()
  }

  private func current(_ id: UUID) -> Bool { operationID == id && !Task.isCancelled }
  private func cancelOperation() {
    let retired = operationID
    let callback = result; result = nil; operationID = nil
    let oldTask = operation; operation = nil
    let selected = choice; choice = nil
    let picked = pickedFile; pickedFile = nil
    let oldModal = modal; modal = nil; progress = [:]
    // Snapshot and detach every old resource before native/status callbacks can
    // reenter and begin another setup operation.
    if let retired { pairingReader.cancel(ownerID: retired) }
    oldTask?.cancel()
    if let retired { core.stop(ownerID: "settings:" + retired.uuidString) }
    selected?.resume(returning: nil); picked?.resume(returning: nil)
    oldModal?.dismiss(animated: false)
    callback?(answer(false, code: "ERR_PHONE_CANCELLED"))
  }

  private func invalidate() {
    generation = UUID(); lastCheck = [:]; neededDDIVariant = nil
    core.stop(); IOSPhoneSelfRunner.shared.stop()
    IOSPhoneControl.shared.revokePhoneTask()
  }

  private struct PromptUnavailable: Error {}

  private func setupPresenter() throws -> UIViewController {
    guard let host = presenter(), host.viewIfLoaded?.window != nil, host.presentedViewController == nil else {
      throw PromptUnavailable()
    }
    return host
  }

  private func ask(title: String, message: String, choices: [(String, String)]) async throws -> String? {
    guard foreground else { return nil }
    let host = try setupPresenter()
    return await withCheckedContinuation { continuation in
      let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
      for (id, label) in choices {
        alert.addAction(UIAlertAction(title: label, style: id == "cancel" ? .cancel : .default) { [weak self, weak alert] _ in
          guard let self, let currentAlert = alert, self.modal === currentAlert else { return }
          let callback = self.choice; self.choice = nil; self.modal = nil
          // The following step may present Files. Wait until this alert is
          // actually gone instead of presenting from a dismissing controller.
          if currentAlert.presentingViewController != nil {
            currentAlert.dismiss(animated: true) { callback?.resume(returning: id) }
          } else {
            callback?.resume(returning: id)
          }
        })
      }
      choice = continuation; modal = alert
      host.present(alert, animated: true)
    }
  }

  private func pickPairing() async throws -> URL? {
    guard foreground else { return nil }
    let host = try setupPresenter()
    return await withCheckedContinuation { continuation in
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.propertyList, .data], asCopy: false)
      picker.allowsMultipleSelection = false; picker.delegate = self
      picker.presentationController?.delegate = self
      pickedFile = continuation; modal = picker
      host.present(picker, animated: true)
    }
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard modal === controller else { return }
    let callback = pickedFile; pickedFile = nil; modal = nil
    callback?.resume(returning: urls.count == 1 ? urls[0] : nil)
  }
  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    guard modal === controller else { return }
    let callback = pickedFile; pickedFile = nil; modal = nil
    callback?.resume(returning: nil)
  }
  // Some Files sheets dismiss on a swipe without calling the picker delegate.
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    guard let picker = presentationController.presentedViewController as? UIDocumentPickerViewController else { return }
    documentPickerWasCancelled(picker)
  }

  private func removeLegacy() throws {
    guard let legacy, FileManager.default.fileExists(atPath: legacy.path) else { return }
    // Remove only the app's historical import location; never delete the file
    // selected from Files. A symlink itself is removed, not its target.
    guard unlink(legacy.path) == 0 else { throw IOSPhonePairingError.storage }
  }
  @objc private func enteredBackground() {
    if choice != nil || pickedFile != nil { cancelOperation(); emit() }
  }
  @objc private func protectedDataUnavailable() {
    cancelOperation(); invalidate(); emit()
  }
  private static func bundleID(_ value: String) -> Bool {
    value.utf8.count <= 255 && value.range(of: #"^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil
  }
  private func safeCode(_ error: Error) -> String {
    if error is PromptUnavailable { return "ERR_PHONE_PROMPT_UNAVAILABLE" }
    return (error as? IOSPhonePairingError)?.code ?? (error as? IOSPhoneDDIError)?.rawValue
      ?? (error as? IOSPhoneClipboardError)?.rawValue
      ?? (error as? IOSPhonePairingReadError)?.rawValue ?? "ERR_PHONE_CONFIGURATION"
  }
  private func answer(_ ok: Bool, code: String = "OK") -> [String: Any] { ["ok": ok, "code": code, "status": status()] }
  private func emit() { sink?(status()) }
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events; emit(); return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; return nil }
}

private enum IOSPhonePairingReadError: String, Error {
  case busy = "ERR_PHONE_BUSY"
  case cancelled = "ERR_PHONE_CANCELLED"
}

/// One physical file-provider read at a time. Cancellation releases only the
/// awaiting UI operation; the slot remains occupied until the synchronous
/// coordinator and its scoped read actually return. No credentials are written
/// here, and a cancelled job's late Data never resumes a new operation.
@MainActor
private final class IOSPhonePairingFileReader {
  @MainActor
  private final class Read {
    let ownerID: UUID
    var continuation: CheckedContinuation<Data, Error>?
    var cancelled = false
    init(ownerID: UUID) { self.ownerID = ownerID }
  }

  private let queue = DispatchQueue(label: "io.github.ccch1mneyyy.dshgo.pairing-read", qos: .userInitiated)
  private var active: Read?
  var isBusy: Bool { active != nil }

  func read(_ url: URL, scoped: Bool, ownerID: UUID) async throws -> Data {
    guard !Task.isCancelled else { throw IOSPhonePairingReadError.cancelled }
    guard active == nil else { throw IOSPhonePairingReadError.busy }
    let pending = Read(ownerID: ownerID)
    active = pending
    let data = try await withTaskCancellationHandler(operation: {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
        guard !Task.isCancelled, !pending.cancelled else {
          if active === pending { active = nil }
          continuation.resume(throwing: IOSPhonePairingReadError.cancelled)
          return
        }
        pending.continuation = continuation
        queue.async { [self, pending] in
          let result = Result { try Self.readOnWorker(url, scoped: scoped) }
          Task { @MainActor in self.finished(pending, result: result) }
        }
      }
    }, onCancel: { [weak self, weak pending] in
      Task { @MainActor in
        guard let self, let pending else { return }
        self.cancel(pending)
      }
    })
    // The task flag is checked as well as the per-job latch: a worker return
    // and the queued cancellation callback may race on the main actor.
    guard !Task.isCancelled, !pending.cancelled else { throw IOSPhonePairingReadError.cancelled }
    return data
  }

  func cancel(ownerID: UUID) {
    guard let pending = active, pending.ownerID == ownerID else { return }
    cancel(pending)
  }

  private func cancel(_ pending: Read) {
    guard active === pending else { return }
    pending.cancelled = true
    let continuation = pending.continuation
    pending.continuation = nil
    continuation?.resume(throwing: IOSPhonePairingReadError.cancelled)
    // Keep `active`: cancelling this waiter does not stop NSFileCoordinator.
  }

  private func finished(_ pending: Read, result: Result<Data, Error>) {
    guard active === pending else { return }
    active = nil
    let continuation = pending.continuation
    pending.continuation = nil
    guard !pending.cancelled else { return }
    continuation?.resume(with: result)
  }

  nonisolated private static func readOnWorker(_ url: URL, scoped: Bool) throws -> Data {
    let accessed = scoped && url.startAccessingSecurityScopedResource()
    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
    var coordinationError: NSError?
    var result: Result<Data, Error> = .failure(IOSPhonePairingError.invalid)
    // A new coordinator is created and used only on this worker invocation.
    // It may wait on a provider/download; no main-thread work waits synchronously
    // for it, and no second physical read starts while it remains in flight.
    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { selected in
      do {
        let descriptor = open(selected.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw IOSPhonePairingError.invalid }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_size > 0, info.st_size <= IOSPhonePairingRecord.maximumBytes else { throw IOSPhonePairingError.tooLarge }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard let data = try handle.read(upToCount: IOSPhonePairingRecord.maximumBytes + 1),
          !data.isEmpty, data.count <= IOSPhonePairingRecord.maximumBytes else { throw IOSPhonePairingError.tooLarge }
        result = .success(try IOSPhonePairingRecord.normalized(data))
      } catch { result = .failure(error) }
    }
    guard coordinationError == nil else { throw IOSPhonePairingError.invalid }
    return try result.get()
  }
}
