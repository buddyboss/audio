import AVFoundation
import Foundation
import MediaPlayer

/**
 * The one AVPlayer for audio blocks, for the whole app: every
 * HybridAudioPlayer (one per JS instance) drives it.
 *
 * With background playback (the Play Music setting, which also adds the
 * `audio` UIBackgroundModes at build time) it fills Now Playing and answers
 * the lock-screen / Control Center commands, so audio goes on in the
 * background. Without it, iOS suspends the app and audio stops in the
 * background, as before.
 *
 * AVPlayer is driven on the main thread. Commands from JS are posted there;
 * JS reads the position, duration and state synchronously from a snapshot
 * the main thread keeps up to date.
 */
final class AudioEngine {
  static let shared = AudioEngine()
  static let seekStep = 10.0

  struct Snapshot {
    var position = 0.0
    var duration = 0.0
    var buffered = 0.0
    // Playback is wanted (play pressed), even while buffering
    var playWhenReady = false
    var buffering = false
    var source: Track?
    var queue: [Track] = []
    var currentIndex = 0
  }

  private let lock = NSLock()
  private var _snapshot = Snapshot()
  var snapshot: Snapshot {
    lock.lock()
    defer { lock.unlock() }
    return _snapshot
  }

  private func update(_ change: (inout Snapshot) -> Void) {
    lock.lock()
    change(&_snapshot)
    lock.unlock()
  }

  private let player = AVPlayer()
  private var backgroundPlayback = false
  private var rate: Float = 1
  private var loop = false
  private var timeObserver: Any?
  private var observations: [NSKeyValueObservation] = []
  private var itemObservations: [NSKeyValueObservation] = []
  private var itemObservers: [NSObjectProtocol] = []
  private var remoteCommandsSet = false
  private var artwork: MPMediaItemArtwork?
  // Seeks not finished yet: the time observer must not report the old
  // position meanwhile (the slider would jump back)
  private var pendingSeeks = 0
  // Playing when an interruption (a call, Siri) began: resume when it ends
  private var resumeAfterInterruption = false

  private var listeners: [Int: (PlaybackEvent) -> Void] = [:]
  private var nextListenerId = 1

  private init() {
    player.automaticallyWaitsToMinimizeStalling = true
    timeObserver = player.addPeriodicTimeObserver(
      forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
      queue: .main
    ) { [weak self] _ in
      self?.refreshSnapshot()
    }
    observations.append(
      player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
        DispatchQueue.main.async { self?.timeControlStatusChanged(player.timeControlStatus) }
      }
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(audioSessionInterrupted(_:)),
      name: AVAudioSession.interruptionNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(audioRouteChanged(_:)),
      name: AVAudioSession.routeChangeNotification,
      object: nil
    )
  }

  // MARK: - Commands (any thread)

  private func onMain(_ block: @escaping () -> Void) {
    if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
  }

  // Playback commands applied so far, sent with every event (see
  // PlaybackEvent.commandsApplied)
  private var appliedCommands = 0

  // A playback command. `counted`: sent by JS, which counts it too (once,
  // also when it changes nothing); remote controls' commands are not. Queue
  // edits, repeat mode, rate and volume use onMain.
  private func onCommand(_ counted: Bool, _ block: @escaping () -> Void) {
    onMain {
      block()
      if counted { self.appliedCommands += 1 }
    }
  }

  // The app build declares background audio (the Play Music setting adds
  // "audio" to UIBackgroundModes); without it iOS suspends playback
  private static var backgroundPlaybackSupported: Bool {
    let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
    return modes?.contains("audio") == true
  }

  /// `requested` nil: follow the build; false: off; true: on if supported.
  /// Remote controls (headset, Bluetooth, car, Control Center) always work
  /// while audio plays; background playback adds Now Playing on the lock
  /// screen, where the app keeps playing.
  func configure(backgroundPlayback requested: Bool?) {
    let backgroundPlayback = requested != false && AudioEngine.backgroundPlaybackSupported
    onMain {
      self.backgroundPlayback = backgroundPlayback
      self.setUpRemoteCommands()
      if !backgroundPlayback {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
      }
    }
  }

  func load(source: Track, startPosition: Double, playWhenReady: Bool) {
    setQueue(sources: [source], startIndex: 0, startPosition: startPosition, playWhenReady: playWhenReady)
  }

  /// Plays `sources` in order from `startIndex`; each track plays on into
  /// the next (a track with `loop` repeats itself).
  func setQueue(
    sources: [Track], startIndex: Int, startPosition: Double, playWhenReady: Bool, counted: Bool = true
  ) {
    guard !sources.isEmpty else {
      onCommand(counted) {}
      return
    }
    let index = min(max(startIndex, 0), sources.count - 1)
    update {
      $0 = Snapshot(
        position: startPosition,
        playWhenReady: playWhenReady,
        source: sources[index],
        queue: sources,
        currentIndex: index
      )
    }
    onCommand(counted) {
      self.loadItem(at: index, startPosition: startPosition, playWhenReady: playWhenReady)
      self.emit(.playbackQueueChanged)
    }
  }

  func skipToNext(counted: Bool = true) {
    onCommand(counted) {
      let state = self.snapshot
      guard state.currentIndex + 1 < state.queue.count else { return }
      self.moveTo(index: state.currentIndex + 1)
    }
  }

  /// The previous track, or the start of this one after its first seconds.
  func skipToPrevious(counted: Bool = true) {
    onCommand(counted) {
      let state = self.snapshot
      if state.currentIndex > 0 && CMTimeGetSeconds(self.player.currentTime()) < 3 {
        self.moveTo(index: state.currentIndex - 1)
      } else {
        self.player.seek(to: .zero)
        self.emit(.playbackState)
      }
    }
  }

  /// Makes queue[index] current, starting at `initialPosition` seconds.
  func skip(index: Int, initialPosition: Double) {
    onCommand(true) {
      guard self.snapshot.queue.indices.contains(index) else { return }
      self.moveTo(index: index, startPosition: initialPosition)
    }
  }

  /// Inserts `sources` before `insertBeforeIndex` (-1: at the end), without
  /// interrupting the current track.
  func add(sources: [Track], insertBeforeIndex: Int) {
    guard !sources.isEmpty else { return }
    if snapshot.queue.isEmpty {
      // Nothing queued yet: the queue starts with them, paused
      setQueue(sources: sources, startIndex: 0, startPosition: 0, playWhenReady: false, counted: false)
      return
    }
    onMain {
      self.update {
        let at = (0...$0.queue.count).contains(insertBeforeIndex) ? insertBeforeIndex : $0.queue.count
        $0.queue.insert(contentsOf: sources, at: at)
        if at <= $0.currentIndex { $0.currentIndex += sources.count }
      }
      self.emit(.playbackQueueChanged)
    }
  }

  /// Removes the tracks at `indexes`; a removed current track moves on.
  func remove(indexes: [Int]) {
    onMain {
      let state = self.snapshot
      let valid = Array(Set(indexes.filter { state.queue.indices.contains($0) })).sorted(by: >)
      guard !valid.isEmpty else { return }
      if valid.count == state.queue.count {
        self.update { $0 = Snapshot() }
        self.stopNow()
        return
      }
      let removesCurrent = valid.contains(state.currentIndex)
      var queue = state.queue
      valid.forEach { queue.remove(at: $0) }
      let shift = valid.filter { $0 < state.currentIndex }.count
      let index = min(state.currentIndex - shift, queue.count - 1)
      self.update {
        $0.queue = queue
        $0.currentIndex = index
      }
      if removesCurrent {
        self.moveTo(index: index)
      }
      self.emit(.playbackQueueChanged)
    }
  }

  func move(fromIndex: Int, toIndex: Int) {
    onMain {
      let state = self.snapshot
      guard state.queue.indices.contains(fromIndex), state.queue.indices.contains(toIndex),
        fromIndex != toIndex
      else { return }
      var queue = state.queue
      queue.insert(queue.remove(at: fromIndex), at: toIndex)
      // Where the current track ends up (by position, so duplicate ids work)
      let current = state.currentIndex
      let index: Int
      if fromIndex == current {
        index = toIndex
      } else if fromIndex < current && current <= toIndex {
        index = current - 1
      } else if toIndex <= current && current < fromIndex {
        index = current + 1
      } else {
        index = current
      }
      self.update {
        $0.queue = queue
        $0.currentIndex = index
      }
      self.emit(.playbackQueueChanged)
    }
  }

  // 0: off, 1: the current track, 2: the queue; -1 (default): per track loop
  private var repeatMode = -1

  func setRepeatMode(_ mode: Int) {
    onMain { self.repeatMode = mode }
  }

  // Whether the current track repeats when it ends
  private var repeatsTrack: Bool {
    repeatMode == 1 || (repeatMode == -1 && loop)
  }

  /// Local audio plays like a stream: a downloaded file (a plain path or a
  /// file:// url, also the app's file://// form) or a bundled asset.
  static func playableURL(_ url: String) -> URL? {
    if url.hasPrefix("/") {
      return URL(fileURLWithPath: url)
    }
    if url.hasPrefix("file:"), let fileURL = URL(string: url) {
      return URL(fileURLWithPath: fileURL.path)
    }
    return URL(string: url)
  }

  // A new current track, keeping play / pause (main thread)
  private func moveTo(index: Int, startPosition: Double = 0) {
    let state = snapshot
    guard state.queue.indices.contains(index) else { return }
    update {
      $0.position = startPosition
      $0.duration = 0
      $0.buffered = 0
    }
    loadItem(at: index, startPosition: startPosition, playWhenReady: state.playWhenReady)
    emit(.playbackActiveTrackChanged)
  }

  // Loads queue[index] into the player and makes it current (main thread)
  private func loadItem(at index: Int, startPosition: Double, playWhenReady: Bool) {
    let state = snapshot
    guard state.queue.indices.contains(index) else { return }
    let source = state.queue[index]
    update {
      $0.currentIndex = index
      $0.source = source
    }
    guard let url = AudioEngine.playableURL(source.url) else {
      // Don't leave the previous track playing under this one's title
      unloadItem()
      update { $0.playWhenReady = false }
      emit(.playbackError, message: "Invalid audio URL")
      return
    }
    loop = source.loop
    let item = AVPlayerItem(url: url)
    observe(item)
    player.replaceCurrentItem(with: item)
    if startPosition > 0 {
      player.seek(to: CMTime(seconds: startPosition, preferredTimescale: 600))
    }
    artwork = nil
    loadArtwork(source.artwork)
    if playWhenReady {
      startPlaying()
    } else {
      player.pause()
    }
    updateNowPlaying()
  }

  func play(counted: Bool = true) {
    update { $0.playWhenReady = true }
    onCommand(counted) {
      guard self.player.currentItem != nil else {
        // Nothing loaded: nothing plays
        self.update { $0.playWhenReady = false }
        self.emit(.playbackState)
        return
      }
      self.startPlaying()
    }
  }

  func pause(counted: Bool = true) {
    update { $0.playWhenReady = false }
    onCommand(counted) {
      self.player.pause()
      self.updateNowPlaying()
    }
  }

  func stop(counted: Bool = true) {
    // JS reads "stopped" at once; the player follows on the main thread
    update { $0 = Snapshot() }
    onCommand(counted) { self.stopNow() }
  }

  // Stops and unloads (main thread). The snapshot was already reset by the
  // caller: resetting it here would wipe a queue JS set after the stop.
  private func stopNow() {
    unloadItem()
    resumeAfterInterruption = false
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    emit(.playbackQueueChanged)
  }

  // Removes the current item and its observers (main thread)
  private func unloadItem() {
    player.pause()
    player.replaceCurrentItem(with: nil)
    itemObservations.removeAll()
    itemObservers.forEach { NotificationCenter.default.removeObserver($0) }
    itemObservers.removeAll()
  }

  func seek(to seconds: Double, counted: Bool = true) {
    update { $0.position = seconds }
    onCommand(counted) {
      self.pendingSeeks += 1
      self.player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600)) { _ in
        self.onMain {
          self.pendingSeeks -= 1
          // the slider follows a seek from the lock screen too
          self.emit(.playbackState)
        }
      }
    }
  }

  func setRate(_ rate: Double) {
    onMain {
      self.rate = Float(rate)
      if self.snapshot.playWhenReady {
        self.player.rate = self.rate
      }
      self.updateNowPlaying()
    }
  }

  func setVolume(_ volume: Double) {
    onMain { self.player.volume = Float(volume) }
  }

  func addListener(_ listener: @escaping (PlaybackEvent) -> Void) -> Int {
    lock.lock()
    defer { lock.unlock() }
    let id = nextListenerId
    nextListenerId += 1
    listeners[id] = listener
    return id
  }

  func removeListener(_ id: Int) {
    lock.lock()
    listeners[id] = nil
    lock.unlock()
  }

  /// A new JS context (a reload) drops the previous context's listeners,
  /// which it can no longer remove and which would call into a JS runtime
  /// that is gone.
  func clearListeners() {
    lock.lock()
    listeners.removeAll()
    lock.unlock()
  }

  // MARK: - Playback (main thread)

  private func startPlaying() {
    guard player.currentItem != nil else { return }
    let session = AVAudioSession.sharedInstance()
    // .playback plays with the silent switch on, and in the background when
    // the app has the audio background mode
    try? session.setCategory(.playback, mode: .default)
    try? session.setActive(true)
    if let item = player.currentItem,
      item.duration.isNumeric,
      CMTimeCompare(player.currentTime(), item.duration) >= 0
    {
      player.seek(to: .zero)
    }
    player.playImmediately(atRate: rate)
    updateNowPlaying()
  }

  private func observe(_ item: AVPlayerItem) {
    itemObservations = [
      item.observe(\.status, options: [.new]) { item, _ in
        guard item.status == .failed else { return }
        self.onMain { self.failed(item.error?.localizedDescription) }
      },
      item.observe(\.duration, options: [.new]) { _, _ in
        self.onMain {
          self.refreshSnapshot()
          self.updateNowPlaying()
        }
      },
    ]
    itemObservers.forEach { NotificationCenter.default.removeObserver($0) }
    let center = NotificationCenter.default
    itemObservers = [
      center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { _ in
        self.itemEnded()
      },
      // A failure mid-stream (network lost): status stays readyToPlay
      center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) {
        notification in
        let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
        self.failed(error?.localizedDescription)
      },
    ]
  }

  // Playback failed: stop wanting to play and tell JS (main thread)
  private func failed(_ message: String?) {
    update { $0.playWhenReady = false }
    player.pause()
    emit(.playbackError, message: message ?? "Playback failed")
  }

  private func itemEnded() {
    let state = snapshot
    // The same item again: repeat one, or repeat queue with one track
    if repeatsTrack || (repeatMode == 2 && state.queue.count == 1) {
      player.seek(to: .zero)
      player.playImmediately(atRate: rate)
      updateNowPlaying()
      return
    }
    // Play on into the next track (back to the first with repeat queue)
    if state.currentIndex + 1 < state.queue.count {
      moveTo(index: state.currentIndex + 1)
      return
    }
    if repeatMode == 2 && !state.queue.isEmpty {
      moveTo(index: 0)
      return
    }
    update { $0.playWhenReady = false }
    emit(.playbackQueueEnded)
  }

  // Buffering only: the intent (playWhenReady) changes on commands and on
  // real outside pauses (interruption, headphones unplugged), never from the
  // status, whose late updates would undo a tap
  private func timeControlStatusChanged(_ status: AVPlayer.TimeControlStatus) {
    refreshSnapshot()
    emit(.playbackState)
  }

  // Headphones / Bluetooth disconnected: AVPlayer pauses, report it
  @objc private func audioRouteChanged(_ notification: Notification) {
    guard
      let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
      let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason),
      reason == .oldDeviceUnavailable
    else { return }
    onMain {
      guard self.snapshot.playWhenReady else { return }
      self.update { $0.playWhenReady = false }
      self.player.pause()
      self.emit(.playbackState)
    }
  }

  // A call or Siri: pause, and resume afterwards when iOS says to
  @objc private func audioSessionInterrupted(_ notification: Notification) {
    guard
      let info = notification.userInfo,
      let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
      let type = AVAudioSession.InterruptionType(rawValue: rawType)
    else { return }
    let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
    let shouldResume = AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume)
    onMain {
      switch type {
      case .began:
        self.resumeAfterInterruption = self.snapshot.playWhenReady
        self.update { $0.playWhenReady = false }
        self.player.pause()
        self.emit(.playbackState)
      case .ended:
        guard self.resumeAfterInterruption, shouldResume, self.player.currentItem != nil else {
          self.resumeAfterInterruption = false
          return
        }
        self.resumeAfterInterruption = false
        self.update { $0.playWhenReady = true }
        self.startPlaying()
        self.emit(.playbackState)
      @unknown default:
        break
      }
    }
  }

  private func refreshSnapshot() {
    let item = player.currentItem
    let duration = item?.duration
    let bufferedEnd = item?.loadedTimeRanges.last.map {
      CMTimeGetSeconds(CMTimeRangeGetEnd($0.timeRangeValue))
    }
    let position = CMTimeGetSeconds(player.currentTime())
    // A seek still running owns the position
    let seeking = pendingSeeks > 0
    update {
      if !seeking { $0.position = position.isFinite ? position : 0 }
      $0.duration = duration.map { $0.isNumeric ? CMTimeGetSeconds($0) : 0 } ?? 0
      $0.buffered = bufferedEnd.map { $0.isFinite ? $0 : 0 } ?? 0
      $0.buffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
    }
  }

  // Tells JS, and keeps Now Playing in step with what it is told (main thread)
  private func emit(_ type: PlaybackEventType, message: String? = nil) {
    refreshSnapshot()
    updateNowPlaying()
    let state = snapshot
    let event = PlaybackEvent(
      type: type,
      playWhenReady: state.playWhenReady,
      isBuffering: state.buffering,
      message: message,
      commandsApplied: Double(appliedCommands)
    )
    lock.lock()
    let current = Array(listeners.values)
    lock.unlock()
    current.forEach { $0(event) }
  }

  // MARK: - Remote controls (headset, car, Control Center, lock screen)

  private func setUpRemoteCommands() {
    guard !remoteCommandsSet else { return }
    remoteCommandsSet = true
    let center = MPRemoteCommandCenter.shared()
    let add: (MPRemoteCommand, @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) -> Void = {
      command, handler in
      command.isEnabled = true
      _ = command.addTarget(handler: handler)
    }
    add(center.playCommand) { [weak self] _ in
      self?.play(counted: false)
      return .success
    }
    add(center.pauseCommand) { [weak self] _ in
      self?.pause(counted: false)
      return .success
    }
    add(center.togglePlayPauseCommand) { [weak self] _ in
      guard let self = self else { return .commandFailed }
      if self.snapshot.playWhenReady { self.pause(counted: false) } else { self.play(counted: false) }
      return .success
    }
    // Skip back / forward 10 seconds, the audio block's step
    center.skipBackwardCommand.preferredIntervals = [NSNumber(value: AudioEngine.seekStep)]
    center.skipForwardCommand.preferredIntervals = [NSNumber(value: AudioEngine.seekStep)]
    add(center.skipBackwardCommand) { [weak self] _ in
      guard let self = self else { return .commandFailed }
      self.seek(to: max(0, self.snapshot.position - AudioEngine.seekStep), counted: false)
      return .success
    }
    add(center.skipForwardCommand) { [weak self] _ in
      guard let self = self else { return .commandFailed }
      let target = self.snapshot.position + AudioEngine.seekStep
      let duration = self.snapshot.duration
      self.seek(to: duration > 0 ? min(target, duration) : target, counted: false)
      return .success
    }
    // Next / previous track (headset double / triple press, car, lock screen)
    add(center.nextTrackCommand) { [weak self] _ in
      self?.skipToNext(counted: false)
      return .success
    }
    add(center.previousTrackCommand) { [weak self] _ in
      self?.skipToPrevious(counted: false)
      return .success
    }
    // Stop ends playback in the app too (the mini player goes away). With
    // the app listening, pause and tell it: its stop remembers where the
    // track was, then stops the player.
    add(center.stopCommand) { [weak self] _ in
      guard let self = self else { return .commandFailed }
      self.lock.lock()
      let listening = !self.listeners.isEmpty
      self.lock.unlock()
      if listening {
        self.pause(counted: false)
        self.onMain { self.emit(.remoteStop) }
      } else {
        self.stop(counted: false)
      }
      return .success
    }
    add(center.changePlaybackPositionCommand) { [weak self] event in
      guard let event = event as? MPChangePlaybackPositionCommandEvent else {
        return .commandFailed
      }
      self?.seek(to: event.positionTime, counted: false)
      return .success
    }
  }

  private func updateNowPlaying() {
    guard backgroundPlayback, let source = snapshot.source else { return }
    refreshSnapshot()
    let state = snapshot
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: source.title,
      MPMediaItemPropertyArtist: source.artist,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: state.position,
      MPNowPlayingInfoPropertyPlaybackRate: state.playWhenReady ? Double(rate) : 0,
    ]
    if state.duration > 0 {
      info[MPMediaItemPropertyPlaybackDuration] = state.duration
    }
    if let artwork = artwork {
      info[MPMediaItemPropertyArtwork] = artwork
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
  }

  // The track's artwork, or the app icon when it has none or it fails to
  // load: a small square on the lock screen, where the icon fits. Android
  // has no fallback, as its media card draws artwork full-bleed. (main thread)
  private func loadArtwork(_ urlString: String?) {
    guard backgroundPlayback else { return }
    guard let urlString = urlString, !urlString.isEmpty, let url = URL(string: urlString) else {
      artwork = appIconArtwork
      return
    }
    URLSession.shared.dataTask(with: url) { data, _, _ in
      let image = data.flatMap(UIImage.init(data:))
      DispatchQueue.main.async {
        guard self.snapshot.source?.artwork == urlString else { return }
        self.artwork = image.map { image in MPMediaItemArtwork(boundsSize: image.size) { _ in image } }
          ?? self.appIconArtwork
        self.updateNowPlaying()
      }
    }.resume()
  }

  // The app icon (its largest listed file, e.g. AppIcon60x60), loaded once
  private lazy var appIconArtwork: MPMediaItemArtwork? = {
    let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any]
    let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
    let names = (primary?["CFBundleIconFiles"] as? [String] ?? []).reversed()
      + [primary?["CFBundleIconName"] as? String].compactMap { $0 }
    guard let image = names.lazy.compactMap({ UIImage(named: $0) }).first else { return nil }
    return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
  }()
}
