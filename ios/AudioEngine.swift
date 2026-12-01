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
  private var endObserver: NSObjectProtocol?
  private var remoteTargets: [(MPRemoteCommand, Any)] = []
  private var artwork: MPMediaItemArtwork?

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

  // JS commands applied so far, sent with every event (see commandsApplied)
  private var appliedCommands = 0

  private func onCommand(_ block: @escaping () -> Void) {
    onMain {
      block()
      self.appliedCommands += 1
    }
  }

  // Remote controls (headset, Bluetooth, car, Control Center) always work
  // while audio plays; background playback adds Now Playing on the lock
  // screen, where the app keeps playing
  // The app build declares background audio (the Play Music setting adds
  // "audio" to UIBackgroundModes); without it iOS suspends playback
  private static var backgroundPlaybackSupported: Bool {
    let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
    return modes?.contains("audio") == true
  }

  /// `requested` nil: follow the build; false: off; true: on if supported.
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
  func setQueue(sources: [Track], startIndex: Int, startPosition: Double, playWhenReady: Bool) {
    guard !sources.isEmpty else { return }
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
    onCommand {
      self.loadItem(at: index, startPosition: startPosition, playWhenReady: playWhenReady)
    }
  }

  func skipToNext() {
    onCommand {
      let state = self.snapshot
      guard state.currentIndex + 1 < state.queue.count else { return }
      self.moveTo(index: state.currentIndex + 1)
    }
  }

  /// The previous track, or the start of this one after its first seconds.
  func skipToPrevious() {
    onCommand {
      let state = self.snapshot
      if state.currentIndex > 0 && CMTimeGetSeconds(self.player.currentTime()) < 3 {
        self.moveTo(index: state.currentIndex - 1)
      } else {
        self.player.seek(to: .zero)
        self.refreshSnapshot()
        self.updateNowPlaying()
        self.emit(.playbackState)
      }
    }
  }

  /// Makes queue[index] current, starting at `initialPosition` seconds.
  func skip(index: Int, initialPosition: Double) {
    onCommand {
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
      setQueue(sources: sources, startIndex: 0, startPosition: 0, playWhenReady: false)
      return
    }
    onCommand {
      self.update {
        let at = (0...$0.queue.count).contains(insertBeforeIndex) ? insertBeforeIndex : $0.queue.count
        $0.queue.insert(contentsOf: sources, at: at)
        if at <= $0.currentIndex { $0.currentIndex += sources.count }
      }
    }
  }

  /// Removes the tracks at `indexes`; a removed current track moves on.
  func remove(indexes: [Int]) {
    onCommand {
      let state = self.snapshot
      let valid = Array(Set(indexes.filter { state.queue.indices.contains($0) })).sorted(by: >)
      guard !valid.isEmpty else { return }
      if valid.count == state.queue.count {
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
    }
  }

  func move(fromIndex: Int, toIndex: Int) {
    onCommand {
      let state = self.snapshot
      guard state.queue.indices.contains(fromIndex), state.queue.indices.contains(toIndex),
        fromIndex != toIndex
      else { return }
      var queue = state.queue
      queue.insert(queue.remove(at: fromIndex), at: toIndex)
      let currentId = state.source?.id
      self.update {
        $0.queue = queue
        $0.currentIndex = queue.firstIndex { $0.id == currentId } ?? $0.currentIndex
      }
    }
  }

  // 0: off, 1: the current track, 2: the queue; -1 (default): per track loop
  private var repeatMode = -1

  func setRepeatMode(_ mode: Int) {
    onCommand { self.repeatMode = mode }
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
      $0.currentIndex = index
      $0.source = state.queue[index]
      $0.position = startPosition
      $0.duration = 0
      $0.buffered = 0
    }
    loadItem(at: index, startPosition: startPosition, playWhenReady: state.playWhenReady)
    emit(.playbackActiveTrackChanged)
  }

  // Loads queue[index] into the player (main thread)
  private func loadItem(at index: Int, startPosition: Double, playWhenReady: Bool) {
    let state = snapshot
    guard state.queue.indices.contains(index) else { return }
    let source = state.queue[index]
    guard let url = AudioEngine.playableURL(source.url) else {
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

  func play() {
    update { $0.playWhenReady = true }
    onCommand { self.startPlaying() }
  }

  func pause() {
    update { $0.playWhenReady = false }
    onCommand {
      self.player.pause()
      self.updateNowPlaying()
    }
  }

  func stop() {
    // JS reads "stopped" at once; the player follows on the main thread
    update { $0 = Snapshot() }
    onCommand { self.stopNow() }
  }

  // Stops and unloads (main thread)
  private func stopNow() {
    update { $0 = Snapshot() }
    do {
      player.pause()
      self.player.replaceCurrentItem(with: nil)
      self.itemObservations.removeAll()
      if let endObserver = self.endObserver {
        NotificationCenter.default.removeObserver(endObserver)
        self.endObserver = nil
      }
      MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
  }

  func seek(to seconds: Double) {
    update { $0.position = seconds }
    onCommand {
      self.player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600)) { [weak self] _ in
        DispatchQueue.main.async {
          self?.refreshSnapshot()
          self?.updateNowPlaying()
          // the slider follows a seek from the lock screen too
          self?.emit(.playbackState)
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
      item.observe(\.status, options: [.new]) { [weak self] item, _ in
        guard item.status == .failed else { return }
        DispatchQueue.main.async {
          self?.update { $0.playWhenReady = false }
          self?.emit(.playbackError, message: item.error?.localizedDescription ?? "Playback failed")
        }
      },
      item.observe(\.duration, options: [.new]) { [weak self] _, _ in
        DispatchQueue.main.async {
          self?.refreshSnapshot()
          self?.updateNowPlaying()
        }
      },
    ]
    if let endObserver = endObserver {
      NotificationCenter.default.removeObserver(endObserver)
    }
    endObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] _ in
      self?.itemEnded()
    }
  }

  private func itemEnded() {
    if repeatsTrack {
      player.seek(to: .zero)
      player.playImmediately(atRate: rate)
      return
    }
    // Play on into the next track (back to the first with repeat queue)
    let state = snapshot
    if state.currentIndex + 1 < state.queue.count {
      moveTo(index: state.currentIndex + 1)
      return
    }
    if repeatMode == 2 && !state.queue.isEmpty {
      moveTo(index: 0)
      return
    }
    update { $0.playWhenReady = false }
    refreshSnapshot()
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
      self.updateNowPlaying()
      self.emit(.playbackState)
    }
  }

  @objc private func audioSessionInterrupted(_ notification: Notification) {
    guard
      let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
      let type = AVAudioSession.InterruptionType(rawValue: rawType),
      type == .began
    else { return }
    onMain {
      self.update { $0.playWhenReady = false }
      self.player.pause()
      self.emit(.playbackState)
    }
  }

  private func refreshSnapshot() {
    let item = player.currentItem
    let duration = item?.duration
    let bufferedEnd = item?.loadedTimeRanges.last.map {
      CMTimeGetSeconds(CMTimeRangeGetEnd($0.timeRangeValue))
    }
    let position = CMTimeGetSeconds(player.currentTime())
    update {
      $0.position = position.isFinite ? position : 0
      $0.duration = duration.map { $0.isNumeric ? CMTimeGetSeconds($0) : 0 } ?? 0
      $0.buffered = bufferedEnd.map { $0.isFinite ? $0 : 0 } ?? 0
      $0.buffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
    }
  }

  private func emit(_ type: PlaybackEventType, message: String? = nil) {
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

  // MARK: - Lock screen / Control Center (background playback only)

  private func setUpRemoteCommands() {
    guard remoteTargets.isEmpty else { return }
    let center = MPRemoteCommandCenter.shared()
    let add: (MPRemoteCommand, @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) -> Void = {
      command, handler in
      command.isEnabled = true
      self.remoteTargets.append((command, command.addTarget(handler: handler)))
    }
    add(center.playCommand) { [weak self] _ in
      self?.play()
      return .success
    }
    add(center.pauseCommand) { [weak self] _ in
      self?.pause()
      return .success
    }
    add(center.togglePlayPauseCommand) { [weak self] _ in
      guard let self = self else { return .commandFailed }
      if self.snapshot.playWhenReady { self.pause() } else { self.play() }
      return .success
    }
    // Skip back / forward 10 seconds, the audio block's step
    center.skipBackwardCommand.preferredIntervals = [NSNumber(value: AudioEngine.seekStep)]
    center.skipForwardCommand.preferredIntervals = [NSNumber(value: AudioEngine.seekStep)]
    add(center.skipBackwardCommand) { [weak self] _ in
      guard let self = self else { return .commandFailed }
      self.seek(to: max(0, self.snapshot.position - AudioEngine.seekStep))
      return .success
    }
    add(center.skipForwardCommand) { [weak self] _ in
      guard let self = self else { return .commandFailed }
      let target = self.snapshot.position + AudioEngine.seekStep
      let duration = self.snapshot.duration
      self.seek(to: duration > 0 ? min(target, duration) : target)
      return .success
    }
    // Next / previous track (headset double / triple press, car, lock screen)
    add(center.nextTrackCommand) { [weak self] _ in
      self?.skipToNext()
      return .success
    }
    add(center.previousTrackCommand) { [weak self] _ in
      self?.skipToPrevious()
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
        self.pause()
        self.emit(.remoteStop)
      } else {
        self.stop()
      }
      return .success
    }
    add(center.changePlaybackPositionCommand) { [weak self] event in
      guard let event = event as? MPChangePlaybackPositionCommandEvent else {
        return .commandFailed
      }
      self?.seek(to: event.positionTime)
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

  private func loadArtwork(_ urlString: String?) {
    guard backgroundPlayback, let urlString = urlString, let url = URL(string: urlString) else {
      return
    }
    URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
      guard let data = data, let image = UIImage(data: data) else { return }
      DispatchQueue.main.async {
        guard let self = self, self.snapshot.source?.artwork == urlString else { return }
        self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        self.updateNowPlaying()
      }
    }.resume()
  }
}
