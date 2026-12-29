import AVFoundation
import AVKit
import Flutter
import JavaScriptCore
import MediaPlayer
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var castController: CupoIosCastController?
  private var nativeEdrController: CupoNativeEdrController?
  private var playerControlsController: CupoPlayerControlsController?
  private var jsRuntimeController: CupoJsRuntimeController?
  private var updaterChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "CupoIosCastPlugin") {
      castController = CupoIosCastController(messenger: registrar.messenger())
    }

    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "CupoNativeEdrPlugin") {
      let controller = CupoNativeEdrController(messenger: registrar.messenger())
      self.nativeEdrController = controller
      registrar.register(
        CupoNativeEdrViewFactory(controller: controller),
        withId: "com.cupox.player/native_edr_view"
      )
    }

    if let controlsRegistrar = engineBridge.pluginRegistry.registrar(forPlugin: "CupoPlayerControlsPlugin") {
      self.playerControlsController = CupoPlayerControlsController(
        messenger: controlsRegistrar.messenger()
      )
    }

    if let jsRegistrar = engineBridge.pluginRegistry.registrar(forPlugin: "CupoJsRuntimePlugin") {
      self.jsRuntimeController = CupoJsRuntimeController(
        messenger: jsRegistrar.messenger()
      )
    }

    if let updaterRegistrar = engineBridge.pluginRegistry.registrar(forPlugin: "CupoUpdaterPlugin") {
      let channel = FlutterMethodChannel(
        name: "com.cupo.x/updater",
        binaryMessenger: updaterRegistrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        if call.method == "openUrl",
           let args = call.arguments as? [String: Any],
           let raw = args["url"] as? String,
           let url = URL(string: raw) {
          DispatchQueue.main.async {
            UIApplication.shared.open(url, options: [:]) { ok in
              result(ok)
            }
          }
        } else {
          result(FlutterMethodNotImplemented)
        }
      }
      self.updaterChannel = channel
    }
  }
}

private final class CupoNativeEdrPlayerView: UIView {
  let playerLayer = AVPlayerLayer()

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .black
    playerLayer.videoGravity = .resizeAspect
    if #available(iOS 17.0, *) {
      playerLayer.wantsExtendedDynamicRangeContent = true
    }
    layer.addSublayer(playerLayer)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    playerLayer.frame = bounds
    CATransaction.commit()
  }
}

private final class CupoNativeEdrPlatformView: NSObject, FlutterPlatformView {
  private let containerView: CupoNativeEdrPlayerView

  init(frame: CGRect, controller: CupoNativeEdrController) {
    self.containerView = CupoNativeEdrPlayerView(frame: frame)
    super.init()
    controller.attach(layer: containerView.playerLayer)
  }

  func view() -> UIView {
    return containerView
  }
}

private final class CupoNativeEdrViewFactory: NSObject, FlutterPlatformViewFactory {
  private weak var controller: CupoNativeEdrController?

  init(controller: CupoNativeEdrController) {
    self.controller = controller
    super.init()
  }

  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    return CupoNativeEdrPlatformView(frame: frame, controller: controller!)
  }
}

private final class CupoNativeEdrController: NSObject {
  private let channel: FlutterMethodChannel
  private let player = AVPlayer()
  private weak var attachedLayer: AVPlayerLayer?

  private var timeObserver: Any?
  private var statusObs: NSKeyValueObservation?
  private var bufferEmptyObs: NSKeyValueObservation?
  private var keepUpObs: NSKeyValueObservation?
  private var durationObs: NSKeyValueObservation?
  private var endObserver: NSObjectProtocol?
  private var failedObserver: NSObjectProtocol?

  private var targetSpeed: Float = 1.0
  private var isCompleted = false
  private var didEmitFailure = false
  private var currentGravity: AVLayerVideoGravity = .resizeAspect

  init(messenger: FlutterBinaryMessenger) {
    self.channel = FlutterMethodChannel(
      name: "com.cupox.player/native_edr_channel",
      binaryMessenger: messenger
    )
    super.init()
    player.allowsExternalPlayback = false
    player.automaticallyWaitsToMinimizeStalling = true
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
  }

  func attach(layer: AVPlayerLayer) {
    attachedLayer = layer
    layer.videoGravity = currentGravity
    layer.player = player
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "open":
      guard let urlStr = args?["url"] as? String, let url = URL(string: urlStr) else {
        result(FlutterError(code: "INVALID_URL", message: "Invalid stream URL", details: nil))
        return
      }
      let headers = (args?["headers"] as? [String: String]) ?? [:]
      let positionMs = (args?["positionMs"] as? NSNumber)?.int64Value ?? 0
      let speed = (args?["speed"] as? NSNumber)?.floatValue ?? 1.0
      let volume = (args?["volume"] as? NSNumber)?.floatValue ?? 100.0
      let autoplay = (args?["autoplay"] as? Bool) ?? true
      open(
        url: url,
        headers: headers,
        positionMs: positionMs,
        speed: speed,
        volume: volume,
        autoplay: autoplay
      )
      result(nil)
    case "play":
      isCompleted = false
      player.rate = max(0.25, targetSpeed)
      emitState()
      result(nil)
    case "pause":
      player.pause()
      emitState()
      result(nil)
    case "seekTo":
      let ms = (args?["positionMs"] as? NSNumber)?.int64Value ?? 0
      let target = CMTime(value: max(0, ms), timescale: 1000)
      player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
        self?.emitState()
      }
      result(nil)
    case "setSpeed":
      let speed = (args?["speed"] as? NSNumber)?.floatValue ?? 1.0
      targetSpeed = max(0.25, min(4.0, speed))
      if player.timeControlStatus == .playing || player.rate > 0 {
        player.rate = targetSpeed
      }
      result(nil)
    case "setVolume":
      let vol = (args?["volume"] as? NSNumber)?.floatValue ?? 100.0
      player.volume = max(0.0, min(1.0, vol / 100.0))
      result(nil)
    case "setVideoGravity":
      let mode = (args?["mode"] as? String) ?? "fit"
      switch mode {
      case "cover":
        currentGravity = .resizeAspectFill
      case "fill":
        currentGravity = .resize
      default:
        currentGravity = .resizeAspect
      }
      attachedLayer?.videoGravity = currentGravity
      result(nil)
    case "dispose":
      teardownCurrentItem()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func open(
    url: URL,
    headers: [String: String],
    positionMs: Int64,
    speed: Float,
    volume: Float,
    autoplay: Bool
  ) {
    teardownCurrentItem()

    do {
      try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
      try AVAudioSession.sharedInstance().setActive(true)
    } catch {
      // Non-fatal audio session warning.
    }

    targetSpeed = max(0.25, min(4.0, speed))
    player.volume = max(0.0, min(1.0, volume / 100.0))
    isCompleted = false
    didEmitFailure = false

    let options: [String: Any]? = headers.isEmpty
      ? nil
      : ["AVURLAssetHTTPHeaderFieldsKey": headers]
    let asset = AVURLAsset(url: url, options: options)
    let item = AVPlayerItem(asset: asset)
    if #available(iOS 14.0, *) {
      item.appliesPerFrameHDRDisplayMetadata = true
    }

    attachedLayer?.player = player
    player.replaceCurrentItem(with: item)

    statusObs = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
      guard let self else { return }
      if observed.status == .readyToPlay {
        if positionMs > 0 {
          let target = CMTime(value: positionMs, timescale: 1000)
          self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            if autoplay {
              self.player.rate = self.targetSpeed
            }
            self.emitState()
          }
        } else if autoplay {
          self.player.rate = self.targetSpeed
        }
      } else if observed.status == .failed {
        self.didEmitFailure = true
      }
      self.emitState()
    }

    bufferEmptyObs = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] _, _ in
      self?.emitState()
    }
    keepUpObs = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] _, _ in
      self?.emitState()
    }
    durationObs = item.observe(\.duration, options: [.new]) { [weak self] _, _ in
      self?.emitState()
    }

    endObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] _ in
      self?.isCompleted = true
      self?.emitState()
    }

    failedObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemFailedToPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] _ in
      self?.didEmitFailure = true
      self?.emitState()
    }

    let interval = CMTime(seconds: 0.25, preferredTimescale: 1000)
    timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
      self?.emitState()
    }

    if autoplay {
      player.play()
    }
    emitState()
  }

  private func teardownCurrentItem() {
    if let obs = timeObserver {
      player.removeTimeObserver(obs)
      timeObserver = nil
    }
    statusObs?.invalidate()
    statusObs = nil
    bufferEmptyObs?.invalidate()
    bufferEmptyObs = nil
    keepUpObs?.invalidate()
    keepUpObs = nil
    durationObs?.invalidate()
    durationObs = nil
    if let endObs = endObserver {
      NotificationCenter.default.removeObserver(endObs)
      endObserver = nil
    }
    if let failObs = failedObserver {
      NotificationCenter.default.removeObserver(failObs)
      failedObserver = nil
    }
    player.pause()
    player.replaceCurrentItem(with: nil)
    isCompleted = false
    didEmitFailure = false
  }

  private func emitState() {
    let item = player.currentItem
    let currentSec = player.currentTime().seconds
    let posMs = (currentSec.isFinite && currentSec > 0) ? Int64(currentSec * 1000.0) : 0
    let durSec = item?.duration.seconds ?? 0
    let durMs = (durSec.isFinite && durSec > 0) ? Int64(durSec * 1000.0) : 0
    let isPlaying = (player.timeControlStatus == .playing) || (player.rate > 0 && !isCompleted)
    let isBuffering = (player.timeControlStatus == .waitingToPlayAtSpecifiedRate) ||
      (item?.isPlaybackBufferEmpty ?? false && !(item?.isPlaybackLikelyToKeepUp ?? false))
    let failed = didEmitFailure || (item?.status == .failed)
    let errorMsg = item?.error?.localizedDescription ?? ""

    channel.invokeMethod("onState", arguments: [
      "isPlaying": isPlaying,
      "isBuffering": isBuffering,
      "positionMs": posMs,
      "durationMs": durMs,
      "failed": failed,
      "error": errorMsg,
      "completed": isCompleted,
    ])
  }

  deinit {
    teardownCurrentItem()
  }
}

private final class CupoPlayerControlsController: NSObject {
  private let channel: FlutterMethodChannel
  private var hiddenVolumeView: MPVolumeView?
  private var sessionActive = false
  private var savedSystemBrightness: CGFloat?
  private var sessionCustomBrightness: CGFloat?
  private var suspendedForInactive = false
  private var willResignObserver: NSObjectProtocol?
  private var didBecomeActiveObserver: NSObjectProtocol?

  init(messenger: FlutterBinaryMessenger) {
    self.channel = FlutterMethodChannel(
      name: "com.cupo.x/player_controls",
      binaryMessenger: messenger
    )
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
  }

  private func activeWindowScene() -> UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    if let active = scenes.first(where: { $0.activationState == .foregroundActive }) {
      return active
    }
    return scenes.first
  }

  private func activeScreen() -> UIScreen? {
    return activeWindowScene()?.screen
  }

  private func activeWindow() -> UIWindow? {
    guard let scene = activeWindowScene() else { return nil }
    return scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first
  }

  private func installLifecycleObservers() {
    if willResignObserver == nil {
      willResignObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.willResignActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        self?.handleWillResignActive()
      }
    }
    if didBecomeActiveObserver == nil {
      didBecomeActiveObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.didBecomeActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        self?.handleDidBecomeActive()
      }
    }
  }

  private func removeLifecycleObservers() {
    if let obs = willResignObserver {
      NotificationCenter.default.removeObserver(obs)
      willResignObserver = nil
    }
    if let obs = didBecomeActiveObserver {
      NotificationCenter.default.removeObserver(obs)
      didBecomeActiveObserver = nil
    }
  }

  private func handleWillResignActive() {
    guard sessionActive, sessionCustomBrightness != nil, !suspendedForInactive else {
      return
    }
    suspendedForInactive = true
    if let baseline = savedSystemBrightness {
      activeScreen()?.brightness = baseline
    }
  }

  private func handleDidBecomeActive() {
    guard sessionActive else { return }
    if suspendedForInactive || sessionCustomBrightness == nil {
      // Capture fresh system brightness adjusted via Control Center while
      // backgrounded (both when suspended and before the first custom swipe);
      // Dart's resumed handler reads this updated value before optionally
      // re-applying the player's custom brightness.
      if let current = activeScreen()?.brightness {
        savedSystemBrightness = current
      }
      suspendedForInactive = false
    }
  }

  private func ensureHiddenVolumeView() -> MPVolumeView? {
    if let existing = hiddenVolumeView, existing.superview != nil {
      return existing
    }
    guard let window = activeWindow() else { return hiddenVolumeView }
    let volumeView = hiddenVolumeView ?? MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
    volumeView.alpha = 0.01
    volumeView.isHidden = false
    volumeView.isUserInteractionEnabled = false
    volumeView.clipsToBounds = true
    window.addSubview(volumeView)
    hiddenVolumeView = volumeView
    return volumeView
  }

  private func detachHiddenVolumeView() {
    hiddenVolumeView?.removeFromSuperview()
    hiddenVolumeView = nil
  }

  private func findVolumeSlider(in view: UIView) -> UISlider? {
    for subview in view.subviews {
      if let slider = subview as? UISlider {
        return slider
      }
      if let nested = findVolumeSlider(in: subview) {
        return nested
      }
    }
    return nil
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "beginSession":
      DispatchQueue.main.async { [weak self] in
        guard let self else {
          result(nil)
          return
        }
        self.sessionActive = true
        self.suspendedForInactive = false
        self.savedSystemBrightness = self.activeScreen()?.brightness
        self.sessionCustomBrightness = nil
        self.installLifecycleObservers()
        _ = self.ensureHiddenVolumeView()
        result(nil)
      }
    case "setKeepScreenOn":
      let enabled = args?["enabled"] as? Bool ?? false
      DispatchQueue.main.async {
        UIApplication.shared.isIdleTimerDisabled = enabled
        result(nil)
      }
    case "endSession":
      DispatchQueue.main.async { [weak self] in
        UIApplication.shared.isIdleTimerDisabled = false
        guard let self else {
          result(nil)
          return
        }
        self.sessionActive = false
        self.suspendedForInactive = false
        self.savedSystemBrightness = nil
        self.sessionCustomBrightness = nil
        self.removeLifecycleObservers()
        self.detachHiddenVolumeView()
        result(nil)
      }
    case "getBrightness":
      DispatchQueue.main.async { [weak self] in
        guard let brightness = self?.activeScreen()?.brightness else {
          result(nil)
          return
        }
        result(max(0.0, min(1.0, Double(brightness))))
      }
    case "setBrightness":
      let raw = (args?["brightness"] as? NSNumber)?.doubleValue ?? 0.5
      let clamped = max(0.0, min(1.0, raw))
      DispatchQueue.main.async { [weak self] in
        guard let self else {
          result(nil)
          return
        }
        if self.sessionCustomBrightness == nil {
          self.savedSystemBrightness = self.activeScreen()?.brightness
        }
        self.suspendedForInactive = false
        self.sessionCustomBrightness = CGFloat(clamped)
        self.activeScreen()?.brightness = CGFloat(clamped)
        result(nil)
      }
    case "resetBrightness":
      let restore = (args?["brightness"] as? NSNumber)?.doubleValue
      DispatchQueue.main.async { [weak self] in
        guard let self else {
          result(nil)
          return
        }
        if !self.suspendedForInactive {
          if let value = restore {
            self.activeScreen()?.brightness = CGFloat(max(0.0, min(1.0, value)))
          } else if let saved = self.savedSystemBrightness {
            self.activeScreen()?.brightness = saved
          }
        }
        result(nil)
      }
    case "getVolume":
      DispatchQueue.main.async {
        let session = AVAudioSession.sharedInstance()
        do {
          try session.setActive(true)
        } catch {
          // Non-fatal on simulator or restricted audio contexts.
        }
        let vol = Double(session.outputVolume)
        result(max(0.0, min(1.0, vol)))
      }
    case "setVolume":
      let raw = (args?["volume"] as? NSNumber)?.doubleValue ?? 0.5
      let clamped = Float(max(0.0, min(1.0, raw)))
      DispatchQueue.main.async { [weak self] in
        guard let self, let volumeView = self.ensureHiddenVolumeView() else {
          result(nil)
          return
        }
        if let slider = self.findVolumeSlider(in: volumeView) {
          slider.setValue(clamped, animated: false)
          slider.sendActions(for: .valueChanged)
        }
        result(nil)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  deinit {
    let resignObs = willResignObserver
    let activeObs = didBecomeActiveObserver
    let view = hiddenVolumeView
    if let resignObs {
      NotificationCenter.default.removeObserver(resignObs)
    }
    if let activeObs {
      NotificationCenter.default.removeObserver(activeObs)
    }
    if Thread.isMainThread {
      view?.removeFromSuperview()
    } else if let view {
      DispatchQueue.main.async {
        view.removeFromSuperview()
      }
    }
  }
}

private final class CupoJsRuntimeController: NSObject {
  private let channel: FlutterMethodChannel
  private let queue = DispatchQueue(label: "com.cupo.x.js_runtime")
  private var contexts: [String: JSContext] = [:]
  private var pendingCalls: [String: FlutterResult] = [:]
  private var timers: [Int32: DispatchWorkItem] = [:]
  private var timerSeq: Int32 = 1
  private var callSeq: Int64 = 1

  init(messenger: FlutterBinaryMessenger) {
    self.channel = FlutterMethodChannel(
      name: "com.cupo.x/js_runtime",
      binaryMessenger: messenger
    )
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "isAvailable":
      result(true)

    case "createContext":
      let contextId = (args?["contextId"] as? String) ?? ""
      let prelude = (args?["prelude"] as? String) ?? ""
      let initialLocalJson = (args?["initialLocalJson"] as? String) ?? "{}"
      if contextId.isEmpty {
        result(FlutterError(code: "INVALID_ARGS", message: "contextId required", details: nil))
        return
      }
      queue.async { [weak self] in
        guard let self else { return }
        guard let ctx = JSContext() else {
          DispatchQueue.main.async {
            result(FlutterError(code: "JSC_INIT_FAILED", message: "Failed to create JSContext", details: nil))
          }
          return
        }
        ctx.exceptionHandler = { _, _ in }

        // setTimeout & clearTimeout polyfill for JSC
        let setTimeoutBlock: @convention(block) (JSValue, Double) -> Int32 = { [weak self] fn, delayMs in
          guard let self else { return 0 }
          let tid = self.timerSeq
          self.timerSeq = (self.timerSeq == Int32.max) ? 1 : (self.timerSeq + 1)
          let delay = max(0.0, delayMs.isFinite ? delayMs : 0.0) / 1000.0
          let item = DispatchWorkItem { [weak self] in
            self?.timers.removeValue(forKey: tid)
            fn.call(withArguments: [])
          }
          self.timers[tid] = item
          self.queue.asyncAfter(deadline: .now() + delay, execute: item)
          return tid
        }
        ctx.setObject(setTimeoutBlock, forKeyedSubscript: "setTimeout" as NSString)

        let clearTimeoutBlock: @convention(block) (Int32) -> Void = { [weak self] tid in
          guard let self else { return }
          self.timers.removeValue(forKey: tid)?.cancel()
        }
        ctx.setObject(clearTimeoutBlock, forKeyedSubscript: "clearTimeout" as NSString)

        let nativeReqBlock: @convention(block) (String, String, String) -> Void = { [weak self, weak ctx] reqId, url, optsJson in
          guard let self else { return }
          DispatchQueue.main.async { [self] in
            self.channel.invokeMethod("hostReq", arguments: [
              "url": url,
              "optionsJson": optsJson,
            ]) { [weak self, weak ctx] resp in
              let respStr = (resp as? String) ?? "{\"code\":0,\"content\":\"\",\"headers\":{}}"
              self?.queue.async {
                ctx?.objectForKeyedSubscript("__cupoResolveReq")?.call(withArguments: [reqId, respStr])
              }
            }
          }
        }
        ctx.setObject(nativeReqBlock, forKeyedSubscript: "__cupoNativeReq" as NSString)

        let finishBlock: @convention(block) (String, String) -> Void = { [weak self] callId, payload in
          guard let self else { return }
          if let cb = self.pendingCalls.removeValue(forKey: callId) {
            DispatchQueue.main.async {
              cb(payload)
            }
          }
        }
        ctx.setObject(finishBlock, forKeyedSubscript: "__cupoFinish" as NSString)

        ctx.setObject(initialLocalJson, forKeyedSubscript: "__cupoInitLocalJson" as NSString)
        ctx.evaluateScript("try { globalThis.__cupoLocal = JSON.parse(__cupoInitLocalJson || '{}'); } catch (_) { globalThis.__cupoLocal = {}; }")
        ctx.evaluateScript(prelude)
        self.contexts[contextId] = ctx
        DispatchQueue.main.async {
          result(true)
        }
      }

    case "evalAsync":
      let contextId = (args?["contextId"] as? String) ?? ""
      let script = (args?["script"] as? String) ?? ""
      let timeoutMs = (args?["timeoutMs"] as? NSNumber)?.intValue ?? 25000
      queue.async { [weak self] in
        guard let self else { return }
        guard let ctx = self.contexts[contextId] else {
          DispatchQueue.main.async {
            result(FlutterError(code: "NO_CONTEXT", message: "JSContext not found: \(contextId)", details: nil))
          }
          return
        }
        let callId = "c_\(self.callSeq)"
        self.callSeq += 1
        self.pendingCalls[callId] = result

        self.queue.asyncAfter(deadline: .now() + .milliseconds(max(1000, timeoutMs))) { [weak self] in
          guard let self else { return }
          if let cb = self.pendingCalls.removeValue(forKey: callId) {
            let errPayload = "{\"ok\":false,\"error\":\"JS execution timed out\"}"
            DispatchQueue.main.async { cb(errPayload) }
          }
        }

        ctx.setObject(script, forKeyedSubscript: "__cupoPendingScript" as NSString)
        ctx.setObject(callId, forKeyedSubscript: "__cupoPendingCallId" as NSString)
        let runner = """
        (function() {
          var __cid = __cupoPendingCallId;
          var __src = __cupoPendingScript;
          try {
            var __fn = new Function(__src);
            globalThis.__cupoRunAsync(__cid, async function() {
              return await __fn();
            });
          } catch (e) {
            globalThis.__cupoFinish(__cid, JSON.stringify({
              ok: false,
              error: e && e.stack ? String(e.stack) : String(e)
            }));
          }
        })();
        """
        ctx.evaluateScript(runner)
      }

    case "disposeContext":
      let contextId = (args?["contextId"] as? String) ?? ""
      queue.async { [weak self] in
        self?.contexts.removeValue(forKey: contextId)
        DispatchQueue.main.async { result(nil) }
      }

    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

private final class CupoIosCastController: NSObject, NetServiceBrowserDelegate,
  NetServiceDelegate, AVRoutePickerViewDelegate {
  private let channel: FlutterMethodChannel
  private var browsers: [NetServiceBrowser] = []
  private var resolving: [NetService] = []
  private var hosts = Set<String>()
  private let player = AVPlayer()
  private let videoLayer = AVPlayerLayer()
  private var picker: AVRoutePickerView?
  private var observations: [NSKeyValueObservation] = []
  private var timeObserver: Any?
  private var resumeMs: Int64 = 0
  private var started = false

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "com.cupox.cast/ios_native", binaryMessenger: messenger)
    super.init()
    player.allowsExternalPlayback = true
    player.usesExternalPlaybackWhileExternalScreenIsActive = true
    player.automaticallyWaitsToMinimizeStalling = true
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: FlutterResult) {
    let args = call.arguments as? [String: Any]
    let ms = (args?["positionMs"] as? NSNumber)?.int64Value ?? 0
    switch call.method {
    case "startBonjourDiscovery":
      stopBonjourDiscovery()
      for type in ["_airplay._tcp.", "_lelink._tcp.", "_lebocast._tcp."] {
        let browser = NetServiceBrowser()
        browsers.append(browser)
        browser.delegate = self
        browser.searchForServices(ofType: type, inDomain: "local.")
      }
    case "stopBonjourDiscovery":
      stopBonjourDiscovery()
    case "startAirPlay":
      guard let raw = args?["url"] as? String, let url = URL(string: raw) else {
        return result(FlutterError(code: "INVALID_URL", message: "无效的视频地址", details: nil))
      }
      guard let window = keyWindow else {
        return result(FlutterError(code: "NO_PICKER", message: "无法打开 AirPlay 面板", details: nil))
      }
      let replacing = player.isExternalPlaybackActive && player.currentItem != nil
      teardownAirPlay(replacing: replacing)
      do {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .moviePlayback)
        try session.setActive(true)
      } catch {
        teardownAirPlay()
        return result(FlutterError(code: "AUDIO_SESSION", message: "无法启用音频播放", details: nil))
      }
      if !replacing {
        videoLayer.frame = .zero
        videoLayer.isHidden = true
        videoLayer.player = player
        window.layer.addSublayer(videoLayer)
      }
      startAirPlay(url, headers: args?["headers"] as? [String: String] ?? [:], positionMs: ms)
      if !replacing && !showPicker(in: window) {
        teardownAirPlay()
        return result(FlutterError(code: "NO_PICKER", message: "无法打开 AirPlay 面板", details: nil))
      }
    case "airPlayShowPicker":
      guard let window = keyWindow, showPicker(in: window) else {
        return result(FlutterError(code: "NO_PICKER", message: "无法打开 AirPlay 面板", details: nil))
      }
    case "airPlayPlay":
      if player.isExternalPlaybackActive { player.play() }
    case "airPlayPause":
      player.pause()
    case "airPlaySeek":
      player.seek(to: CMTime(value: ms, timescale: 1000))
    case "airPlayStop":
      teardownAirPlay()
    default:
      return result(FlutterMethodNotImplemented)
    }
    result(nil)
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
    resolving.append(service)
    service.delegate = self
    service.resolve(withTimeout: 3)
  }

  private func finish(_ service: NetService) {
    service.delegate = nil
    service.stop()
    resolving.removeAll { $0 === service }
  }

  func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
    finish(sender)
  }

  func netServiceDidResolveAddress(_ sender: NetService) {
    defer { finish(sender) }
    for data in sender.addresses ?? [] where data.count >= MemoryLayout<sockaddr_in>.size {
      let address = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
      guard address.sin_family == AF_INET else { continue }
      let host = String(cString: inet_ntoa(address.sin_addr))
      guard !["0.", "127.", "169.254.", "198.18.", "198.19."].contains(where: host.hasPrefix)
      else { continue }
      if hosts.insert(host).inserted {
        channel.invokeMethod("onBonjourHost", arguments: [
          "host": host, "name": sender.name, "type": sender.type
        ])
      }
    }
  }

  private func stopBonjourDiscovery() {
    for browser in browsers {
      browser.delegate = nil
      browser.stop()
    }
    browsers.removeAll()
    for service in resolving {
      service.delegate = nil
      service.stop()
    }
    resolving.removeAll()
    hosts.removeAll()
  }

  private var keyWindow: UIWindow? {
    UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .first(where: { $0.activationState == .foregroundActive })?
      .windows.first(where: { $0.isKeyWindow })
  }

  private func showPicker(in window: UIWindow) -> Bool {
    let view = picker ?? AVRoutePickerView(frame: .zero)
    picker = view
    view.delegate = self
    view.prioritizesVideoDevices = true
    view.alpha = 0
    window.addSubview(view)
    view.layoutIfNeeded()
    guard let button = view.subviews.compactMap({ $0 as? UIButton }).first else { return false }
    button.sendActions(for: .touchUpInside)
    return true
  }

  private var route: AVAudioSessionPortDescription? {
    AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }
  }

  func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
    guard picker === routePickerView, !started else { return }
    allowRouteToSettle()
  }

  private func allowRouteToSettle() {
    // An AirPlay audio output alone does not confirm a video handoff.
    DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak item = player.currentItem] in
      guard let self, let item, self.player.currentItem === item,
            !self.started, !self.player.isExternalPlaybackActive else { return }
      self.teardownAirPlay()
      self.channel.invokeMethod("onAirPlayCancelled", arguments: nil)
    }
  }

  private func startAirPlay(_ url: URL, headers: [String: String], positionMs: Int64) {
    let options = headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers]
    let item = AVPlayerItem(asset: AVURLAsset(url: url, options: options))
    resumeMs = positionMs
    player.isMuted = true
    player.replaceCurrentItem(with: item)
    let update = { [weak self, weak item] (becameReady: Bool) in
      DispatchQueue.main.async {
        guard let self, let item, self.player.currentItem === item else { return }
        if becameReady && !self.started && !self.player.isExternalPlaybackActive {
          // Start muted to initiate routing. Replacements have no picker dismissal.
          self.player.play()
          if self.picker == nil { self.allowRouteToSettle() }
        }
        self.publishState(item)
      }
    }
    observations = [
      player.observe(\.isExternalPlaybackActive) { _, _ in update(false) },
      player.observe(\.timeControlStatus) { _, _ in update(false) },
      item.observe(\.status, options: [.initial, .new]) { item, _ in
        update(item.status == .readyToPlay)
      },
      item.observe(\.duration) { _, _ in update(false) }
    ]
    timeObserver = player.addPeriodicTimeObserver(
      forInterval: CMTime(value: 1, timescale: 2), queue: .main
    ) { [weak self, weak item] _ in
      guard let self, let item, self.player.currentItem === item else { return }
      self.publishState(item)
    }
  }

  private func publishState(_ item: AVPlayerItem) {
    // During replacement the route can still belong to the previous item.
    let active = item.status == .readyToPlay && player.isExternalPlaybackActive
    if active && !started {
      started = true
      if resumeMs > 0 { player.seek(to: CMTime(value: resumeMs, timescale: 1000)) }
      player.play()
    }
    player.isMuted = !active
    func milliseconds(_ time: CMTime) -> Int64 {
      time.isNumeric ? max(0, CMTimeConvertScale(time, timescale: 1000, method: .default).value) : 0
    }
    channel.invokeMethod("onAirPlayState", arguments: [
      "active": active, "playing": player.timeControlStatus == .playing,
      "positionMs": started ? milliseconds(player.currentTime()) : resumeMs,
      "durationMs": milliseconds(item.duration), "routeName": route?.portName ?? "AirPlay 电视",
      "failed": item.status == .failed, "error": item.error?.localizedDescription ?? ""
    ])
  }

  private func teardownAirPlay(replacing: Bool = false) {
    observations.forEach { $0.invalidate() }
    observations.removeAll()
    if let observer = timeObserver { player.removeTimeObserver(observer) }
    timeObserver = nil
    player.pause()
    // Swap items directly to preserve the selected external route across episodes.
    if !replacing {
      player.replaceCurrentItem(with: nil)
      videoLayer.player = nil
      videoLayer.removeFromSuperlayer()
    }
    started = false
    picker?.delegate = nil
    picker?.removeFromSuperview()
    picker = nil
  }

  deinit {
    stopBonjourDiscovery()
    teardownAirPlay()
  }
}
