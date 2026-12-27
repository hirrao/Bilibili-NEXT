import AVKit
import SwiftUI

enum PlayerFullscreenMode { case windowed, system }

/// Both players fill the existing window. Only system mode may change its Space.
@MainActor @Observable final class FullscreenPlayerController {
  private(set) var mode: PlayerFullscreenMode?
  var isPresented: Bool { mode != nil }
  var controlsVisible = true
  @ObservationIgnored private weak var window: NSWindow?
  @ObservationIgnored private var previousBackground: NSColor?
  @ObservationIgnored private var observers: [NSObjectProtocol] = []
  @ObservationIgnored private var onDismiss: ((_ windowClosing: Bool) -> Void)?
  @ObservationIgnored private var entryTask: Task<Void, Never>?
  private enum Phase { case closed, waitingForSheet, entering, open, exiting }
  private var phase = Phase.closed
  private var ownsFullscreen = false
  private var returnToWindowed = false
  private var exitRequested = false

  func toggle(store: Store, mode: PlayerFullscreenMode = .system) {
    if isPresented { toggle(mode) } else { open(store: store, mode: mode) }
  }

  func open(store: Store, mode: PlayerFullscreenMode = .system) {
    let playback = store.playback
    guard !isPresented, let window = playback.nativeView?.window ?? NSApp?.keyWindow,
      window.attachedSheet == nil else { return }
    playback.isFullscreen = true
    present(in: window, mode: mode) { [weak playback] _ in playback?.isFullscreen = false }
  }

  func present(in window: NSWindow, mode: PlayerFullscreenMode,
               onDismiss: @escaping (_ windowClosing: Bool) -> Void) {
    guard phase == .closed else { return }
    self.window = window
    self.onDismiss = onDismiss
    previousBackground = window.backgroundColor
    window.backgroundColor = .black
    controlsVisible = true
    self.mode = mode
    observe(NSWindow.willCloseNotification, window: window) { $0.restore(windowClosing: true) }
    observe(NSWindow.didEnterFullScreenNotification, window: window) { $0.didEnterSystem() }
    observe(NSWindow.willExitFullScreenNotification, window: window) {
      if $0.mode == .system { $0.phase = .exiting }
    }
    observe(NSWindow.didExitFullScreenNotification, window: window) {
      if $0.mode == .system { $0.didExitSystem() }
    }

    // A live room must finish dismissing its sheet before we can return the
    // player to it, even when we don't need an AppKit fullscreen transition.
    guard window.attachedSheet != nil else { finishPresentation(); return }
    phase = .waitingForSheet
    entryTask = Task { [weak self, weak window] in
      let deadline = ContinuousClock.now.advanced(by: .seconds(3))
      while window?.attachedSheet != nil {
        if ContinuousClock.now >= deadline { self?.restore(); return }
        do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
      }
      guard !Task.isCancelled else { return }
      self?.finishPresentation()
    }
  }

  private func finishPresentation() {
    phase = .open
    if exitRequested { restore() }
    else if mode == .system { enterSystem() }
  }

  func toggle(_ target: PlayerFullscreenMode) {
    guard let mode else { return }
    if target == mode { close(); return }
    guard phase == .open else { return }
    returnToWindowed = true
    if target == .system { enterSystem() } else { close() }
  }

  private func enterSystem() {
    mode = .system
    guard let window, !window.styleMask.contains(.fullScreen) else { return }
    ownsFullscreen = true
    phase = .entering
    entryTask = Task { [weak self, weak window] in
      guard !Task.isCancelled else { return }
      window?.toggleFullScreen(nil)
      do { try await Task.sleep(for: .seconds(3)) } catch { return }
      guard let self, self.phase == .entering else { return }
      if window?.styleMask.contains(.fullScreen) == true { self.didEnterSystem() }
      else { self.didExitSystem() }
    }
  }

  private func didEnterSystem() {
    guard phase == .entering else { return }
    entryTask?.cancel()
    phase = .open
    if exitRequested { close() }
  }

  func close() {
    switch phase {
    case .closed, .exiting: return
    case .waitingForSheet, .entering: exitRequested = true
    case .open:
      if ownsFullscreen, let window, window.styleMask.contains(.fullScreen) {
        phase = .exiting
        window.toggleFullScreen(nil)
      } else { didExitSystem() }
    }
  }

  private func didExitSystem() {
    guard returnToWindowed else { restore(); return }
    mode = .windowed
    phase = .open
    ownsFullscreen = false
    exitRequested = false
    returnToWindowed = false
  }

  private func observe(_ name: Notification.Name, window: NSWindow,
                       action: @escaping @MainActor (FullscreenPlayerController) -> Void) {
    observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { if let self { action(self) } }
    })
  }
  private func restore(windowClosing: Bool = false) {
    entryTask?.cancel(); entryTask = nil
    observers.forEach(NotificationCenter.default.removeObserver); observers.removeAll()
    if let previousBackground { window?.backgroundColor = previousBackground }
    previousBackground = nil
    window = nil
    mode = nil
    phase = .closed
    ownsFullscreen = false
    returnToWindowed = false
    exitRequested = false
    let dismiss = onDismiss
    onDismiss = nil
    dismiss?(windowClosing)
  }
  isolated deinit {
    entryTask?.cancel()
    observers.forEach(NotificationCenter.default.removeObserver)
  }
}

struct FullscreenPlayerContent: View {
  @Bindable var store: Store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var visible: Bool {
    get { store.fullscreen.controlsVisible }
    nonmutating set { store.fullscreen.controlsVisible = newValue }
  }
  @State private var hoveringControls = false
  @State private var adjustingPlayback = false
  @State private var danmakuSettingsPresented = false
  @State private var lastInteraction = Date()
  @State private var cursor = FullscreenCursor()
  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      NativePlayer(playback: store.playback, items: store.danmaku.items, enabled: store.danmaku.enabled,
        fullscreen: true, toggleFullscreen: store.fullscreen.toggle,
        toggleDanmaku: { store.danmaku.enabled.toggle() }, keyboardInteraction: wake)
        .ignoresSafeArea()
      VideoSurfaceClickTarget(playback: store.playback, toggleFullscreen: { store.fullscreen.toggle(.system) }, onInteraction: wake)
        .ignoresSafeArea()
      PlaybackStatusOverlay(playback: store.playback)
      PlaybackFeedbackOverlay(feedback: store.playback.feedback)
      SubtitleOverlay(extras: store.extras, playback: store.playback, fullscreen: true)
      if store.playback.isBoosting {
        Text(store.playback.boostLabel).padding(12).appGlassEffect(.regular, in: .capsule).frame(maxHeight: .infinity, alignment: .top).padding(.top, 24).allowsHitTesting(false)
      }
      VStack(spacing:0) {
        HStack {
          Text(store.playback.detail?.video.title ?? "播放").font(.headline).lineLimit(2)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(.black.opacity(0.68), in: .rect(cornerRadius: AppLayout.itemRadius))
          Spacer(minLength: 0)
        }.allowsHitTesting(false)
        Spacer().allowsHitTesting(false)
        PlayerControls(playback: store.playback, fullscreenMode: store.fullscreen.mode,
          toggleFullscreen: store.fullscreen.toggle, extras: store.extras,
          onEditingChanged: { adjustingPlayback = $0 },
          nextAction: store.hasNextVideo ? { store.playNext() } : nil) {
          HStack(spacing: 6) {
            Toggle("弹幕", isOn: $store.danmaku.enabled).toggleStyle(.switch).fixedSize()
            DanmakuSettingsButton(onPresentationChange: { danmakuSettingsPresented = $0 })
            Menu("字幕") {
              Button("关闭字幕") { Task { await store.extras.selectSubtitle("", api: store.api) } }
              ForEach(store.extras.subtitles) { track in
                Button(track.title) { Task { await store.extras.selectSubtitle(track.id, api: store.api) } }
              }
            }
            PlaybackQualityMenu(store: store)
            PlaybackSpeedMenu(playback: store.playback)
            PlaybackSleepMenu(playback: store.playback).labelStyle(.iconOnly)
          }
        }
          .frame(maxWidth: 1400)
          .onHover { hoveringControls = $0; if $0 { wake() } }
      }.padding(.top, store.fullscreen.mode == .windowed ? AppLayout.mainHeaderHeight : 24)
        .padding([.horizontal, .bottom], 24).opacity(visible ? 1 : 0).allowsHitTesting(visible)
        .animation(reduceMotion ? nil : .easeInOut(duration:0.18),value:visible)
      PlaybackDetailsOverlay(playback: store.playback, topInset: 24, bottomInset: 100)
      Button("") { store.fullscreen.close() }.keyboardShortcut(.cancelAction).hidden()
    }.environment(\.colorScheme, .dark).tint(biliPink)
      .onContinuousHover { phase in if case .active = phase { wake() } else { cursor.reveal() } }
      .onDisappear { cursor.reveal() }
      .task {
        while !Task.isCancelled {
          try? await Task.sleep(for:.seconds(0.5))
          guard !Task.isCancelled else { return }
          if store.playback.player.rate == 0 { if !visible { visible = true } }
          else if visible && !hoveringControls && !adjustingPlayback && !danmakuSettingsPresented && !store.playback.showsDetails
            && Date().timeIntervalSince(lastInteraction) > 3 { visible = false }
          let window = store.playback.nativeView?.window
          cursor.update(controlsVisible: visible, playing: store.playback.isPlaying,
            activeWindow: NSApp.isActive && window?.isKeyWindow == true,
            pointerInside: window?.frame.contains(NSEvent.mouseLocation) == true, window: window)
        }
      }
  }
  private func wake() { cursor.reveal(); lastInteraction = Date(); visible = true }
}
