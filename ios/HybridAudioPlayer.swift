import Foundation
import NitroModules

/**
 * The JS-facing AudioPlayer. Every instance drives the app-wide AudioEngine.
 */
class HybridAudioPlayer: HybridAudioPlayerSpec {
  // This instance's listeners, dropped when JS releases it
  private var listenerIds = Set<Int>()
  private let lock = NSLock()

  override init() {
    super.init()
    // One instance per JS context: a new one means the old context is gone
    AudioEngine.shared.clearListeners()
  }

  var position: Double { AudioEngine.shared.snapshot.position }
  var duration: Double { AudioEngine.shared.snapshot.duration }
  var buffered: Double { AudioEngine.shared.snapshot.buffered }
  var playWhenReady: Bool { AudioEngine.shared.snapshot.playWhenReady }
  var activeTrack: Track? { AudioEngine.shared.snapshot.source }
  var activeTrackIndex: Double { Double(AudioEngine.shared.snapshot.currentIndex) }
  var queue: [Track] { AudioEngine.shared.snapshot.queue }

  func setupPlayer(options: PlayerOptions) throws {
    AudioEngine.shared.configure(backgroundPlayback: options.backgroundPlayback)
  }

  func load(track: Track, startPosition: Double, playWhenReady: Bool) throws {
    AudioEngine.shared.load(source: track, startPosition: startPosition, playWhenReady: playWhenReady)
  }

  func setQueue(tracks: [Track], startIndex: Double, startPosition: Double, playWhenReady: Bool) throws {
    AudioEngine.shared.setQueue(
      sources: tracks,
      startIndex: Int(startIndex),
      startPosition: startPosition,
      playWhenReady: playWhenReady
    )
  }

  func skipToNext() throws { AudioEngine.shared.skipToNext() }

  func skipToPrevious() throws { AudioEngine.shared.skipToPrevious() }

  func skip(index: Double, initialPosition: Double) throws {
    AudioEngine.shared.skip(index: Int(index), initialPosition: initialPosition)
  }

  func add(tracks: [Track], insertBeforeIndex: Double) throws {
    AudioEngine.shared.add(sources: tracks, insertBeforeIndex: Int(insertBeforeIndex))
  }

  func remove(indexes: [Double]) throws {
    AudioEngine.shared.remove(indexes: indexes.map { Int($0) })
  }

  func move(fromIndex: Double, toIndex: Double) throws {
    AudioEngine.shared.move(fromIndex: Int(fromIndex), toIndex: Int(toIndex))
  }

  func setRepeatMode(mode: Double) throws { AudioEngine.shared.setRepeatMode(Int(mode)) }

  func play() throws { AudioEngine.shared.play() }

  func pause() throws { AudioEngine.shared.pause() }

  func stop() throws { AudioEngine.shared.stop() }

  func seekTo(seconds: Double) throws { AudioEngine.shared.seek(to: seconds) }

  func setRate(rate: Double) throws { AudioEngine.shared.setRate(rate) }

  func setVolume(volume: Double) throws { AudioEngine.shared.setVolume(volume) }

  func addEventListener(listener: @escaping (_ event: PlaybackEvent) -> Void) throws -> Double {
    let id = AudioEngine.shared.addListener(listener)
    lock.lock()
    listenerIds.insert(id)
    lock.unlock()
    return Double(id)
  }

  func removeEventListener(id: Double) throws {
    lock.lock()
    listenerIds.remove(Int(id))
    lock.unlock()
    AudioEngine.shared.removeListener(Int(id))
  }

  deinit {
    lock.lock()
    let ids = listenerIds
    listenerIds.removeAll()
    lock.unlock()
    ids.forEach { AudioEngine.shared.removeListener($0) }
  }
}
