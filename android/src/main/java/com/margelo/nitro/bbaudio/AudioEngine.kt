package com.margelo.nitro.bbaudio

import android.Manifest
import android.app.ActivityManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.ForwardingPlayer
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.util.Util
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.extractor.DefaultExtractorsFactory
import androidx.media3.session.CommandButton
import androidx.media3.session.MediaSession
import com.margelo.nitro.NitroModules
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

/**
 * The one ExoPlayer for audio blocks, for the whole process: every
 * HybridAudioPlayer (one per JS instance) drives it, and with background
 * playback AudioPlaybackService wraps it in a MediaSession, so it outlives the
 * app's screen and, after a swipe, a new JS context picks it up again.
 *
 * ExoPlayer is main-thread only. Commands from JS are posted to the main
 * thread; JS reads the position, duration and state synchronously from a
 * snapshot that the main thread keeps up to date.
 */
// Constant-bitrate seeking and the media button preferences are Media3's
// "unstable" (may change between versions) API
@OptIn(UnstableApi::class)
internal object AudioEngine {
  private const val TAG = "BBAudioPlayer"
  private const val PROGRESS_INTERVAL_MS = 250L
  // Remote skip back / forward (notification, lock screen, headset, car),
  // the same step as the audio block's buttons
  private const val SEEK_STEP_MS = 10_000L
  // Manifest.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK is API 34+; the
  // string works on every version
  private const val FOREGROUND_SERVICE_MEDIA_PLAYBACK =
    "android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK"

  private val main = Handler(Looper.getMainLooper())
  private var player: ExoPlayer? = null
  private var remotePlayer: Player? = null
  // Without background playback: an in-app session, so headset / Bluetooth
  // buttons control audio while the app is open (no service, no notification)
  private var inAppSession: MediaSession? = null
  private var appContext: Context? = null

  @Volatile var backgroundPlayback = false
    private set
  @Volatile var source: Track? = null
    private set
  @Volatile var queue: List<Track> = emptyList()
    private set
  @Volatile var currentIndex = 0
    private set

  // Snapshot for synchronous reads from the JS thread
  @Volatile var position = 0.0
    private set
  @Volatile var duration = 0.0
    private set
  @Volatile var buffered = 0.0
    private set
  @Volatile var playWhenReady = false
    private set
  @Volatile private var buffering = false

  // Applied to the player when it is created, and on change
  private var rate = 1f
  private var volume = 1f

  // Commands from JS not yet applied on the main thread. While any is
  // pending, the snapshot keeps JS's intent (play / pause, position) instead
  // of the player's not-yet-updated values, so a buffering or progress event
  // in between can't report the old state and undo the tap.
  private val pendingCommands = AtomicInteger(0)

  // JS commands applied so far, sent with every event (see commandsApplied)
  private val appliedCommands = AtomicInteger(0)

  // Whether AudioPlaybackService was started (once per playback session)
  private var serviceStarted = false

  private val listeners = ConcurrentHashMap<Int, (PlaybackEvent) -> Unit>()
  private val nextListenerId = AtomicInteger(1)

  // Runs a command on the main thread, never letting it crash the app: a
  // command can arrive after the queue changed (an index out of range now),
  // and a failure is reported as a playback error instead
  private fun runOnMain(block: () -> Unit) {
    val safe = {
      try {
        block()
      } catch (error: Exception) {
        Log.w(TAG, "Audio player command failed", error)
        emit(PlaybackEventType.PLAYBACK_ERROR, error.message ?: "Audio player command failed")
      }
    }
    if (Looper.myLooper() == Looper.getMainLooper()) safe() else main.post(safe)
  }

  /**
   * A JS command, pending until applied on the main thread; then the snapshot
   * is refreshed from the player. `intent` runs at once on the calling thread
   * (JS reads it straight away), after the command counts as pending, so a
   * progress refresh in between can't overwrite it. `counted`: a playback
   * command JS counts too (see PlaybackEvent.commandsApplied).
   */
  private fun command(counted: Boolean = true, intent: () -> Unit = {}, block: () -> Unit) {
    pendingCommands.incrementAndGet()
    intent()
    runOnMain {
      try {
        block()
      } finally {
        if (counted) appliedCommands.incrementAndGet()
        if (pendingCommands.decrementAndGet() == 0) {
          player?.let { updateSnapshot(it) }
        }
      }
    }
  }

  private fun context(): Context? =
    appContext ?: NitroModules.applicationContext?.applicationContext?.also { appContext = it }

  /** The player and its remote-control wrapper, created on first use (main thread). */
  private fun player(context: Context): ExoPlayer {
    player?.let { return it }
    if (appContext == null) appContext = context.applicationContext
    // Files without a seek table (common for MP3) can only be seeked with
    // constant-bitrate seeking; without it a seek is ignored or re-downloads
    // from the start, and the slider jumps back
    val extractors = DefaultExtractorsFactory()
      .setConstantBitrateSeekingEnabled(true)
      .setConstantBitrateSeekingAlwaysEnabled(true)
    val exoPlayer = ExoPlayer.Builder(context.applicationContext)
      .setMediaSourceFactory(DefaultMediaSourceFactory(context.applicationContext, extractors))
      .setSeekBackIncrementMs(SEEK_STEP_MS)
      .setSeekForwardIncrementMs(SEEK_STEP_MS)
      .setAudioAttributes(
        AudioAttributes.Builder()
          .setUsage(C.USAGE_MEDIA)
          .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
          .build(),
        // Handle audio focus: pause for calls and other apps' audio
        true,
      )
      // Pause when headphones are unplugged
      .setHandleAudioBecomingNoisy(true)
      .build()
    exoPlayer.addListener(playerListener)
    exoPlayer.setPlaybackSpeed(rate)
    exoPlayer.volume = volume
    player = exoPlayer
    exoPlayer.setWakeMode(wakeMode())
    // The player as remote controls (media sessions) see it: their stop ends
    // playback in the app too, and without background playback their play is
    // refused while the app is in the background
    remotePlayer = object : ForwardingPlayer(exoPlayer) {
      override fun play() {
        if (canPlayRemotely()) super.play()
      }

      override fun setPlayWhenReady(playWhenReady: Boolean) {
        if (!playWhenReady || canPlayRemotely()) super.setPlayWhenReady(playWhenReady)
      }

      override fun stop() {
        remoteStop()
      }
    }
    updateInAppSession()
    return exoPlayer
  }

  /** The player as media sessions see it (main thread). */
  fun remotePlayer(context: Context): Player {
    player(context)
    return remotePlayer!!
  }

  // The session's button layout: skip back / forward 10 seconds around play,
  // previous / next track beside them (shown when there is one), stop in the
  // overflow
  fun buttonPreferences(): List<CommandButton> = listOf(
    CommandButton.Builder(CommandButton.ICON_SKIP_BACK_10)
      .setPlayerCommand(Player.COMMAND_SEEK_BACK)
      .setDisplayName("Back 10 seconds")
      .setSlots(CommandButton.SLOT_BACK)
      .build(),
    CommandButton.Builder(CommandButton.ICON_SKIP_FORWARD_10)
      .setPlayerCommand(Player.COMMAND_SEEK_FORWARD)
      .setDisplayName("Forward 10 seconds")
      .setSlots(CommandButton.SLOT_FORWARD)
      .build(),
    CommandButton.Builder(CommandButton.ICON_PREVIOUS)
      .setPlayerCommand(Player.COMMAND_SEEK_TO_PREVIOUS)
      .setDisplayName("Previous")
      .setSlots(CommandButton.SLOT_BACK_SECONDARY)
      .build(),
    CommandButton.Builder(CommandButton.ICON_NEXT)
      .setPlayerCommand(Player.COMMAND_SEEK_TO_NEXT)
      .setDisplayName("Next")
      .setSlots(CommandButton.SLOT_FORWARD_SECONDARY)
      .build(),
    CommandButton.Builder(CommandButton.ICON_STOP)
      .setPlayerCommand(Player.COMMAND_STOP)
      .setDisplayName("Stop")
      .setSlots(CommandButton.SLOT_OVERFLOW)
      .build(),
  )

  /** Opens the app (tapping the notification / session). */
  fun launchIntent(context: Context): PendingIntent? =
    context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
      PendingIntent.getActivity(
        context,
        0,
        it,
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
      )
    }

  // Without background playback, audio plays only with the app open
  private fun canPlayRemotely(): Boolean {
    if (backgroundPlayback) return true
    val info = ActivityManager.RunningAppProcessInfo()
    ActivityManager.getMyMemoryState(info)
    return info.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
  }

  // A stop from a remote control. With the app running, pause and tell JS:
  // its stop remembers where the track was (to resume there), then stops the
  // player. Without it (playing on after a swipe), stop here.
  private fun remoteStop() {
    if (listeners.isEmpty()) {
      stop(counted = false)
      return
    }
    player?.pause()
    emit(PlaybackEventType.REMOTE_STOP)
  }

  // The in-app session exists only without background playback (with it,
  // AudioPlaybackService has the session); main thread
  private fun updateInAppSession() {
    val context = appContext ?: return
    val remotePlayer = remotePlayer ?: return
    if (backgroundPlayback) {
      inAppSession?.release()
      inAppSession = null
      return
    }
    if (inAppSession != null) return
    val builder = MediaSession.Builder(context, remotePlayer)
      .setId("bb-audio-player-in-app")
      .setMediaButtonPreferences(buttonPreferences())
    launchIntent(context)?.let { builder.setSessionActivity(it) }
    inAppSession = builder.build()
  }

  // Keeps the CPU and Wi-Fi awake while playing in the background. Needs
  // WAKE_LOCK (declared by Firebase messaging); without it, no wake lock.
  private fun wakeMode(): Int {
    val context = appContext ?: return C.WAKE_MODE_NONE
    val canWake =
      context.checkSelfPermission(Manifest.permission.WAKE_LOCK) == PackageManager.PERMISSION_GRANTED
    return if (backgroundPlayback && canWake) C.WAKE_MODE_NETWORK else C.WAKE_MODE_NONE
  }

  // The app build declares background audio (the Play Music setting adds
  // this permission); without it the playback service cannot start
  private fun backgroundPlaybackSupported(): Boolean {
    val context = context() ?: return false
    return try {
      val info = context.packageManager.getPackageInfo(
        context.packageName,
        PackageManager.GET_PERMISSIONS,
      )
      info.requestedPermissions?.contains(FOREGROUND_SERVICE_MEDIA_PLAYBACK) == true
    } catch (error: PackageManager.NameNotFoundException) {
      false
    }
  }

  /** `requested` null: follow the build; false: off; true: on if supported. */
  fun configure(requested: Boolean?) {
    this.backgroundPlayback = requested != false && backgroundPlaybackSupported()
    runOnMain {
      player?.setWakeMode(wakeMode())
      updateInAppSession()
    }
  }

  fun load(source: Track, startPosition: Double, playWhenReady: Boolean) =
    setQueue(listOf(source), 0, startPosition, playWhenReady)

  /** Plays `sources` in order from `startIndex` (ExoPlayer plays on). */
  fun setQueue(
    sources: List<Track>,
    startIndex: Int,
    startPosition: Double,
    playWhenReady: Boolean,
    counted: Boolean = true,
  ) {
    if (sources.isEmpty()) {
      if (counted) command {}
      return
    }
    val index = startIndex.coerceIn(0, sources.size - 1)
    command(counted, intent = {
      queue = sources
      currentIndex = index
      source = sources[index]
      position = startPosition
      duration = 0.0
      buffered = 0.0
      this.playWhenReady = playWhenReady
    }) {
      val context = context() ?: return@command
      val player = player(context)
      player.setMediaItems(sources.map(::mediaItem), index, (startPosition * 1000).toLong())
      player.repeatMode = repeatModeFor(sources[index])
      player.prepare()
      player.playWhenReady = playWhenReady
      if (playWhenReady) startServiceIfNeeded(context)
      emit(PlaybackEventType.PLAYBACK_QUEUE_CHANGED)
    }
  }

  fun skipToNext() = command { player?.seekToNextMediaItem() }

  // The previous track, or the start of this one after its first seconds
  fun skipToPrevious() = command { player?.seekToPrevious() }

  /** Makes queue[index] current, starting at `initialPosition` seconds. */
  fun skip(index: Int, initialPosition: Double) {
    if (index !in queue.indices) {
      command {}
      return
    }
    command(intent = { position = initialPosition }) {
      player?.seekTo(index, (initialPosition * 1000).toLong())
    }
  }

  // A queue edit (not counted): the mirror changes at once, the player follows
  private fun editQueue(edited: List<Track>, block: (ExoPlayer) -> Unit) =
    command(counted = false, intent = { queue = edited }) {
      val player = player ?: return@command
      block(player)
      syncCurrent(player)
      emit(PlaybackEventType.PLAYBACK_QUEUE_CHANGED)
    }

  /** Inserts `sources` before `insertBeforeIndex` (-1: at the end). */
  fun add(sources: List<Track>, insertBeforeIndex: Int) {
    if (sources.isEmpty()) return
    // Nothing queued yet: the queue starts with them, paused
    if (queue.isEmpty()) {
      setQueue(sources, 0, 0.0, false, counted = false)
      return
    }
    val at = if (insertBeforeIndex in 0..queue.size) insertBeforeIndex else queue.size
    editQueue(queue.toMutableList().apply { addAll(at, sources) }) {
      it.addMediaItems(at, sources.map(::mediaItem))
    }
  }

  /** Removes the tracks at `indexes`; a removed current track moves on. */
  fun remove(indexes: List<Int>) {
    val valid = indexes.filter { it in queue.indices }.distinct().sortedDescending()
    if (valid.isEmpty()) return
    if (valid.size == queue.size) {
      stop(counted = false)
      return
    }
    editQueue(queue.toMutableList().apply { valid.forEach { removeAt(it) } }) { player ->
      valid.forEach { player.removeMediaItem(it) }
    }
  }

  fun move(fromIndex: Int, toIndex: Int) {
    if (fromIndex !in queue.indices || toIndex !in queue.indices || fromIndex == toIndex) return
    editQueue(queue.toMutableList().apply { add(toIndex, removeAt(fromIndex)) }) {
      it.moveMediaItem(fromIndex, toIndex)
    }
  }

  // 0: off, 1: the current track, 2: the queue; -1 (default): per track loop
  @Volatile private var repeatMode = -1

  fun setRepeatMode(mode: Int) =
    command(counted = false, intent = { repeatMode = mode }) {
      player?.let { it.repeatMode = repeatModeFor(track(it)) }
    }

  private fun repeatModeFor(source: Track?) = when (repeatMode) {
    0 -> Player.REPEAT_MODE_OFF
    1 -> Player.REPEAT_MODE_ONE
    2 -> Player.REPEAT_MODE_ALL
    else -> if (source?.loop == true) Player.REPEAT_MODE_ONE else Player.REPEAT_MODE_OFF
  }

  // The Track a media item was built from
  private fun track(player: Player): Track? =
    player.currentMediaItem?.localConfiguration?.tag as? Track

  /**
   * The player's current track into the mirror, and tells JS when it is a new
   * one. `transition`: the player moved to another item (the next one
   * started, or a skip), so another index is a new track even with the same
   * id; after a queue edit only another id is (the current one was removed).
   * A repeat of the same item is not a new track.
   */
  private fun syncCurrent(player: Player, transition: Boolean = false) {
    val current = track(player) ?: return
    val index = player.currentMediaItemIndex
    val changed = current.id != source?.id || (transition && index != currentIndex)
    currentIndex = index
    source = current
    player.repeatMode = repeatModeFor(current)
    if (changed) emit(PlaybackEventType.PLAYBACK_ACTIVE_TRACK_CHANGED)
  }

  fun play() = command(intent = { playWhenReady = true }) {
    val player = player
    if (player == null || player.mediaItemCount == 0) {
      // Nothing loaded: nothing plays
      playWhenReady = false
      emit(PlaybackEventType.PLAYBACK_STATE)
      return@command
    }
    // Also prepares again after an error, and restarts an ended queue
    Util.handlePlayButtonAction(player)
    context()?.let { startServiceIfNeeded(it) }
  }

  fun pause() = command(intent = { playWhenReady = false }) { player?.pause() }

  fun stop(counted: Boolean = true) = command(counted, intent = {
    source = null
    queue = emptyList()
    currentIndex = 0
    position = 0.0
    duration = 0.0
    buffered = 0.0
    playWhenReady = false
    buffering = false
  }) {
    player?.stop()
    player?.clearMediaItems()
    serviceStarted = false
    context()?.let { it.stopService(Intent(it, AudioPlaybackService::class.java)) }
    emit(PlaybackEventType.PLAYBACK_QUEUE_CHANGED)
  }

  fun seekTo(seconds: Double) = command(intent = { position = seconds }) {
    player?.seekTo((seconds * 1000).toLong())
  }

  fun setRate(rate: Double) {
    this.rate = rate.toFloat()
    runOnMain { player?.setPlaybackSpeed(this.rate) }
  }

  fun setVolume(volume: Double) {
    this.volume = volume.toFloat()
    runOnMain { player?.volume = this.volume }
  }

  fun addListener(listener: (PlaybackEvent) -> Unit): Int {
    val id = nextListenerId.getAndIncrement()
    listeners[id] = listener
    return id
  }

  fun removeListener(id: Int) {
    listeners.remove(id)
  }

  /**
   * A new JS context (reload, the app reopened while audio played on) drops
   * the previous context's listeners, which it can no longer remove and which
   * would call into a JS runtime that is gone.
   */
  fun clearListeners() {
    listeners.clear()
  }

  // With background playback, the MediaSession service shows the notification
  // and lock-screen controls and keeps playing in the background. Started
  // while the app is in the foreground (a play from the app).
  private fun startServiceIfNeeded(context: Context) {
    if (!backgroundPlayback || serviceStarted) return
    try {
      context.startService(Intent(context, AudioPlaybackService::class.java))
      serviceStarted = true
    } catch (error: Exception) {
      // e.g. not allowed from the background: playback goes on in-app
      Log.w(TAG, "Could not start the playback service", error)
    }
  }

  private fun mediaItem(source: Track): MediaItem =
    MediaItem.Builder()
      .setMediaId(source.id)
      .setUri(playableUri(source.url))
      // Read back by track(): the item knows its Track, whatever the queue
      .setTag(source)
      .setMediaMetadata(
        MediaMetadata.Builder()
          .setTitle(source.title)
          .setArtist(source.artist)
          .setArtworkUri(source.artwork?.takeIf { it.isNotEmpty() }?.let(Uri::parse))
          .build(),
      )
      .build()

  /**
   * Local audio plays like a stream: a downloaded file (a plain path or a
   * file:// url, also the app's file://// form) or a bundled asset (a release
   * build's require() resolves to a raw resource name).
   */
  private fun playableUri(url: String): Uri {
    val context = appContext
    return when {
      url.startsWith("/") -> Uri.fromFile(java.io.File(url))
      url.startsWith("file:") -> Uri.fromFile(java.io.File(Uri.parse(url).path ?: url))
      !url.contains(":") && !url.contains("/") && context != null ->
        Uri.parse("android.resource://${context.packageName}/raw/$url")
      else -> Uri.parse(url)
    }
  }

  private fun updateSnapshot(player: Player) {
    duration = player.duration.takeIf { it != C.TIME_UNSET }?.let { it / 1000.0 } ?: 0.0
    buffered = player.bufferedPosition / 1000.0
    buffering = player.playbackState == Player.STATE_BUFFERING
    // A JS command still queued owns the intent and the position
    if (pendingCommands.get() == 0) {
      position = player.currentPosition / 1000.0
      playWhenReady = player.playWhenReady
    }
  }

  /** AudioPlaybackService was destroyed: start it again on the next play. */
  fun onServiceDestroyed() {
    runOnMain { serviceStarted = false }
  }

  private fun emit(type: PlaybackEventType, message: String? = null) {
    val event =
      PlaybackEvent(type, playWhenReady, buffering, message, appliedCommands.get().toDouble())
    listeners.values.forEach { listener ->
      try {
        listener(event)
      } catch (error: Exception) {
        Log.w(TAG, "Audio player listener failed", error)
      }
    }
  }

  // Playing or buffering towards playing: not ended, failed or paused
  private fun isRunning(player: Player) =
    player.playWhenReady &&
      (player.playbackState == Player.STATE_READY || player.playbackState == Player.STATE_BUFFERING)

  // Keeps the snapshot's position current while playing
  private val progressTick = object : Runnable {
    override fun run() {
      val player = player ?: return
      updateSnapshot(player)
      if (isRunning(player)) main.postDelayed(this, PROGRESS_INTERVAL_MS)
    }
  }

  private val playerListener = object : Player.Listener {
    override fun onEvents(player: Player, events: Player.Events) {
      updateSnapshot(player)
      if (
        events.containsAny(
          Player.EVENT_PLAY_WHEN_READY_CHANGED,
          Player.EVENT_PLAYBACK_STATE_CHANGED,
          Player.EVENT_IS_PLAYING_CHANGED,
          // a seek, also a remote one (lock screen, skip 10 s)
          Player.EVENT_POSITION_DISCONTINUITY,
        )
      ) {
        emit(PlaybackEventType.PLAYBACK_STATE)
        main.removeCallbacks(progressTick)
        if (isRunning(player)) main.postDelayed(progressTick, PROGRESS_INTERVAL_MS)
      }
      // A new current track: the next one started, or a skip (also remote)
      if (events.contains(Player.EVENT_MEDIA_ITEM_TRANSITION)) {
        syncCurrent(player, transition = true)
      }
      if (
        events.contains(Player.EVENT_PLAYBACK_STATE_CHANGED) &&
        player.playbackState == Player.STATE_ENDED
      ) {
        emit(PlaybackEventType.PLAYBACK_QUEUE_ENDED)
      }
    }

    override fun onPlayerError(error: PlaybackException) {
      emit(PlaybackEventType.PLAYBACK_ERROR, error.message ?: error.errorCodeName)
    }
  }
}
