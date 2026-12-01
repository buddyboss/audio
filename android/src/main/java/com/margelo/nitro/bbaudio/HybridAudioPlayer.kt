package com.margelo.nitro.bbaudio

import androidx.annotation.Keep
import com.facebook.proguard.annotations.DoNotStrip
import java.util.Collections

/**
 * The JS-facing AudioPlayer. Every instance drives the process-wide
 * AudioEngine, so a new JS context sees what is already playing.
 */
@DoNotStrip
@Keep
class HybridAudioPlayer : HybridAudioPlayerSpec() {
  // This instance's listeners, dropped when JS releases it
  private val listenerIds = Collections.synchronizedSet(mutableSetOf<Int>())

  init {
    // One instance per JS context: a new one means the old context is gone
    AudioEngine.clearListeners()
  }

  override val position: Double
    get() = AudioEngine.position

  override val duration: Double
    get() = AudioEngine.duration

  override val buffered: Double
    get() = AudioEngine.buffered

  override val playWhenReady: Boolean
    get() = AudioEngine.playWhenReady

  override val activeTrack: Track?
    get() = AudioEngine.source

  override val activeTrackIndex: Double
    get() = AudioEngine.currentIndex.toDouble()

  override val queue: Array<Track>
    get() = AudioEngine.queue.toTypedArray()

  override fun setupPlayer(options: PlayerOptions) = AudioEngine.configure(options.backgroundPlayback)

  override fun load(track: Track, startPosition: Double, playWhenReady: Boolean) =
    AudioEngine.load(track, startPosition, playWhenReady)

  override fun setQueue(
    tracks: Array<Track>,
    startIndex: Double,
    startPosition: Double,
    playWhenReady: Boolean,
  ) = AudioEngine.setQueue(tracks.toList(), startIndex.toInt(), startPosition, playWhenReady)

  override fun skipToNext() = AudioEngine.skipToNext()

  override fun skipToPrevious() = AudioEngine.skipToPrevious()

  override fun skip(index: Double, initialPosition: Double) =
    AudioEngine.skip(index.toInt(), initialPosition)

  override fun add(tracks: Array<Track>, insertBeforeIndex: Double) =
    AudioEngine.add(tracks.toList(), insertBeforeIndex.toInt())

  override fun remove(indexes: DoubleArray) = AudioEngine.remove(indexes.map { it.toInt() })

  override fun move(fromIndex: Double, toIndex: Double) =
    AudioEngine.move(fromIndex.toInt(), toIndex.toInt())

  override fun setRepeatMode(mode: Double) = AudioEngine.setRepeatMode(mode.toInt())

  override fun play() = AudioEngine.play()

  override fun pause() = AudioEngine.pause()

  override fun stop() = AudioEngine.stop()

  override fun seekTo(seconds: Double) = AudioEngine.seekTo(seconds)

  override fun setRate(rate: Double) = AudioEngine.setRate(rate)

  override fun setVolume(volume: Double) = AudioEngine.setVolume(volume)

  override fun addEventListener(listener: (event: PlaybackEvent) -> Unit): Double {
    val id = AudioEngine.addListener(listener)
    listenerIds.add(id)
    return id.toDouble()
  }

  override fun removeEventListener(id: Double) {
    listenerIds.remove(id.toInt())
    AudioEngine.removeListener(id.toInt())
  }

  override fun dispose() {
    synchronized(listenerIds) {
      listenerIds.forEach { AudioEngine.removeListener(it) }
      listenerIds.clear()
    }
    super.dispose()
  }
}
