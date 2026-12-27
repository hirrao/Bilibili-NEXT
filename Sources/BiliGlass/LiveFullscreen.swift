#if os(macOS)
import AVKit
import AppKit
import SwiftUI

/// The room sheet and the main window share one player across both fullscreen modes.
@MainActor @Observable final class LiveFullscreenController {
  let presentation = FullscreenPlayerController()
  var isPresented: Bool { presentation.isPresented }
  private(set) var model: LiveRoomModel?
  private(set) var returnedModel: LiveRoomModel?

  @discardableResult
  func open(model: LiveRoomModel, window: NSWindow?, mode: PlayerFullscreenMode = .system) -> Bool {
    guard !isPresented, let source = window ?? NSApp?.keyWindow else { return false }
    returnedModel?.stop()
    returnedModel = nil
    model.handedToFullscreen = true
    self.model = model
    presentation.present(in: source.sheetParent ?? source, mode: mode) { [weak self] windowClosing in
      model.handedToFullscreen = false
      if windowClosing { model.stop() } else { self?.returnedModel = model }
      self?.model = nil
    }
    return true
  }

  func close() { presentation.close() }

  /// The catalog page consumes this once and re-presents the sheet.
  func takeReturnedModel() -> LiveRoomModel? {
    defer { returnedModel = nil }
    return returnedModel
  }
}

/// Reports the sheet window so fullscreen can resolve its parent before dismissal.
struct LiveWindowReader: NSViewRepresentable {
  var onWindow: (NSWindow?) -> Void
  func makeNSView(context: Context) -> Report { Report() }
  func updateNSView(_ view: Report, context: Context) {
    view.onWindow = onWindow
    let window = view.window
    DispatchQueue.main.async { onWindow(window) }
  }
  static func dismantleNSView(_ view: Report, coordinator: ()) { view.onWindow = nil }
  final class Report: NSView {
    var onWindow: ((NSWindow?) -> Void)?
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      onWindow?(window)
    }
  }
}

struct LiveVideoSurface: NSViewRepresentable {
  let player: AVPlayer
  func makeNSView(context: Context) -> LiveVideoView { LiveVideoView(player: player) }
  func updateNSView(_ view: LiveVideoView, context: Context) { view.player = player }
}

final class LiveVideoView: NSView {
  private let videoLayer = AVPlayerLayer()
  var player: AVPlayer? {
    get { videoLayer.player }
    set { videoLayer.player = newValue }
  }
  init(player: AVPlayer) {
    super.init(frame: .zero)
    wantsLayer = true
    videoLayer.videoGravity = .resizeAspect
    videoLayer.player = player
    layer?.addSublayer(videoLayer)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    videoLayer.frame = bounds
    CATransaction.commit()
  }
}

struct LiveFullscreenContent: View {
  @Bindable var model: LiveRoomModel
  let canSend: Bool
  let presentation: FullscreenPlayerController
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var keys = LiveRoomKeys()
  private var visible: Bool {
    get { presentation.controlsVisible }
    nonmutating set { presentation.controlsVisible = newValue }
  }
  @State private var hoveringControls = false
  @State private var adjustingVolume = false
  @State private var lastInteraction = Date()
  @State private var cursor = FullscreenCursor()
  @FocusState private var composerFocused: Bool
  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      LiveVideoSurface(player: model.player)
        .ignoresSafeArea()
      if model.danmakuEnabled {
        LiveDanmakuOverlay(messages: model.messages).allowsHitTesting(false).ignoresSafeArea()
      }
      LiveClickRegion(onInteraction: wake, onSingleClick: { model.togglePlayback() },
        onDoubleClick: { presentation.toggle(.system) })
        .ignoresSafeArea()
      if model.loading {
        ProgressView("正在加载直播").padding(16).background(.regularMaterial, in: .rect(cornerRadius: 12))
      }
      if let error = model.error {
        VStack(spacing: 12) {
          Text(error).multilineTextAlignment(.center)
          Button("重试") { Task { await model.loadPlayback(model.quality) } }
        }.padding(20).background(.regularMaterial, in: .rect(cornerRadius: 12)).padding(20)
      }
      VStack(spacing: 0) {
        HStack(spacing: 12) {
          Text(model.info.title).font(.headline).lineLimit(1)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .appGlassEffect(.regular, in: .rect(cornerRadius: 16))
            .allowsHitTesting(false)
          Spacer(minLength: 0)
          HStack(spacing: 8) {
            if presentation.mode == .windowed {
              WindowedFullscreenButton(active: true) { presentation.close() }
                .accessibilityIdentifier("live-exit-windowed-fullscreen")
            }
            Button { presentation.toggle(.system) } label: {
              Image(systemName: presentation.mode == .system ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .help(presentation.mode == .system ? "退出全屏 (F)" : "系统全屏 (F)")
            .accessibilityLabel(presentation.mode == .system ? "退出直播全屏" : "直播全屏")
            .accessibilityIdentifier(presentation.mode == .system ? "live-exit-fullscreen" : "live-enter-fullscreen")
          }.buttonStyle(.pointerGlass).padding(10).appGlassEffect(.regular, in: .rect(cornerRadius: 16))
        }
        Spacer().allowsHitTesting(false)
        HStack(spacing: 10) { playbackButton; quality; danmakuToggle; composer; Spacer(); volume }
          .buttonStyle(.appGlassButton)
          .padding(12).appGlassEffect(.regular, in: .rect(cornerRadius: 16))
          .onHover { hoveringControls = $0; if $0 { wake() } }
      }.padding(.top, presentation.mode == .windowed ? AppLayout.mainHeaderHeight : 24)
        .padding([.horizontal, .bottom], 24).opacity(visible ? 1 : 0).allowsHitTesting(visible)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: visible)
    }.environment(\.colorScheme, .dark).tint(biliPink)
      .onContinuousHover { phase in if case .active = phase { wake() } else { cursor.reveal() } }
      .background(LiveWindowReader { keys.window = $0 })
      .onAppear {
        keys.onEscape = presentation.close
        keys.onFullscreen = { presentation.toggle(.system) }
        keys.onWindowedFullscreen = { presentation.toggle(.windowed) }
        keys.onTogglePlayback = { model.togglePlayback() }
        keys.onVolume = { model.adjustVolume(by: $0) }
        keys.onWake = wake
        keys.install()
      }
      .onDisappear { keys.stop(); cursor.reveal() }
      .task {
        while !Task.isCancelled {
          try? await Task.sleep(for: .seconds(0.5))
          guard !Task.isCancelled else { return }
          if !model.isPlaying {
            if !visible { visible = true }
          } else if visible && !hoveringControls && !adjustingVolume && !composerFocused,
            Date().timeIntervalSince(lastInteraction) > 3 {
            visible = false
          }
          let window = NSApp.keyWindow
          cursor.update(controlsVisible: visible, playing: model.isPlaying,
            activeWindow: NSApp.isActive && window?.isKeyWindow == true,
            pointerInside: window?.frame.contains(NSEvent.mouseLocation) == true, window: window)
        }
      }
  }
  private var playbackButton: some View {
    Button { wake(); model.togglePlayback() } label: {
      Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 20, height: 20)
    }
      .accessibilityLabel("播放或暂停直播").accessibilityValue(model.isPlaying ? "正在播放" : "已暂停")
  }
  private var quality: some View {
    Menu {
      ForEach(model.qualities) { choice in
        Button { wake(); model.selectQuality(choice.id) } label: {
          if model.quality == choice.id { Label(choice.title, systemImage: "checkmark") } else { Text(choice.title) }
        }
      }
    } label: { Label(model.qualityTitle, systemImage: "slider.horizontal.3") }
      .disabled(model.qualities.isEmpty).fixedSize(horizontal: true, vertical: false)
  }
  private var danmakuToggle: some View {
    Button { wake(); model.danmakuEnabled.toggle() } label: {
      Image(systemName: model.danmakuEnabled ? "text.bubble.fill" : "text.bubble")
    }.help(model.danmakuEnabled ? "关闭画面弹幕" : "开启画面弹幕")
      .accessibilityLabel(model.danmakuEnabled ? "关闭画面弹幕" : "开启画面弹幕")
  }
  private var composer: some View {
    HStack(spacing: 8) {
      TextField(canSend ? "发送弹幕" : "登录后发送弹幕", text: $model.draft)
        .textFieldStyle(.roundedBorder).frame(width: 240)
        .focused($composerFocused)
        .onSubmit { wake(); Task { await model.send() } }.disabled(!canSend)
      Button("发送") { wake(); Task { await model.send() } }.buttonStyle(.appGlassProminent)
        .disabled(!canSend || model.sending || model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.draft.count > 100)
      if let message = model.actionMessage {
        Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(1)
      }
    }
  }
  private var volume: some View {
    HStack(spacing: 8) {
      Image(systemName: model.volume == 0 ? "speaker.slash" : "speaker.wave.2")
      // A fixed width: an unconstrained slider collapses inside `fixedSize`.
      Slider(value: $model.volume, in: 0...1) { editing in
        adjustingVolume = editing; if editing { wake() }
      }
        .frame(width: 160).accessibilityLabel("直播音量")
    }.fixedSize()
  }
  private func wake() { cursor.reveal(); lastInteraction = Date(); visible = true }
}

/// A single click waits out the double-click interval, so a double click never
/// toggles playback on its way to the fullscreen change.
struct LiveClickRegion: NSViewRepresentable {
  var onInteraction: (() -> Void)?
  var onSingleClick: (() -> Void)?
  var onDoubleClick: () -> Void
  func makeNSView(context: Context) -> ClickView { ClickView(frame: .zero) }
  func updateNSView(_ view: ClickView, context: Context) {
    view.onInteraction = onInteraction
    view.onSingleClick = onSingleClick
    view.onDoubleClick = onDoubleClick
  }
  static func dismantleNSView(_ view: ClickView, coordinator: ()) { view.cancelPendingClick() }
  final class ClickView: NSView {
    var onInteraction: (() -> Void)?
    var onSingleClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    private var tracksPrimaryClick = false
    private var pendingClick: Task<Void, Never>?
    func cancelPendingClick() { pendingClick?.cancel(); pendingClick = nil }
    override func mouseDown(with event: NSEvent) {
      tracksPrimaryClick = !event.modifierFlags.contains(.control)
      onInteraction?()
    }
    override func mouseDragged(with event: NSEvent) { tracksPrimaryClick = false }
    override func mouseUp(with event: NSEvent) {
      defer { tracksPrimaryClick = false }
      guard tracksPrimaryClick, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      switch event.clickCount {
      case 1:
        guard onSingleClick != nil else { return }
        cancelPendingClick()
        pendingClick = Task { @MainActor [weak self] in
          do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
          self?.pendingClick = nil
          self?.onSingleClick?()
        }
      case 2:
        cancelPendingClick()
        onDoubleClick?()
      default: break
      }
    }
  }
}

/// Live room shortcuts for the sheet and the fullscreen layer. An event monitor
/// runs before the window's key handling, so fullscreen Escape never reaches the
/// sheet's close action. Escape passes through when `onEscape` is nil.
@MainActor @Observable final class LiveRoomKeys {
  var window: NSWindow?
  var onEscape: (() -> Void)?
  var onFullscreen: (() -> Void)?
  var onWindowedFullscreen: (() -> Void)?
  var onTogglePlayback: (() -> Void)?
  var onVolume: ((Double) -> Void)?
  var onWake: (() -> Void)?
  @ObservationIgnored private var monitor: Any?
  func install() {
    guard monitor == nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      let handled = MainActor.assumeIsolated { self?.handle(event) == true }
      return handled ? nil : event
    }
  }
  func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
  }
  func handle(_ event: NSEvent) -> Bool {
    guard let window, event.window === window, window.isKeyWindow,
      event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
    if event.keyCode == 53 { // Escape
      guard let onEscape else { return false }
      onWake?()
      if !event.isARepeat { onEscape() }
      return true
    }
    if editingText(in: window) { return false }
    switch event.keyCode {
    case 49: // Space
      if window.firstResponder is NSControl { return false }
      onWake?()
      if !event.isARepeat { onTogglePlayback?() }
      return true
    case 126, 125: // Up / down arrow
      onWake?()
      onVolume?(event.keyCode == 126 ? 0.05 : -0.05)
      return true
    default:
      let action: (() -> Void)?
      switch event.charactersIgnoringModifiers?.lowercased() {
      case "f": action = onFullscreen
      case "w": action = onWindowedFullscreen
      default: return false
      }
      guard let action else { return false }
      onWake?()
      if !event.isARepeat { action() }
      return true
    }
  }
  private func editingText(in window: NSWindow) -> Bool {
    window.firstResponder is NSTextView || window.firstResponder is NSTextField
  }
  isolated deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}
#endif
