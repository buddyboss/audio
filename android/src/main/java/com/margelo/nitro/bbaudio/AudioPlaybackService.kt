package com.margelo.nitro.bbaudio

import android.content.Intent
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService

/**
 * Background playback (configure(true) only): wraps AudioEngine's player in a
 * MediaSession. Media3 then shows the media notification and lock-screen
 * controls, and runs the service in the foreground while playing, so audio
 * goes on with the app in the background and after it is swiped away.
 *
 * Runs as a mediaPlayback foreground service: the app needs
 * FOREGROUND_SERVICE and FOREGROUND_SERVICE_MEDIA_PLAYBACK, which the build
 * adds only with background audio (scripts/patches). Without it this service
 * is never started.
 */
@OptIn(UnstableApi::class)
class AudioPlaybackService : MediaSessionService() {
  private var session: MediaSession? = null

  override fun onCreate() {
    super.onCreate()
    val builder = MediaSession.Builder(this, AudioEngine.remotePlayer(this))
      .setId("bb-audio-player")
      // Skip back / forward 10 s and stop in the notification and lock screen
      .setMediaButtonPreferences(AudioEngine.buttonPreferences())
    // Tapping the notification opens the app
    AudioEngine.launchIntent(this)?.let { builder.setSessionActivity(it) }
    session = builder.build().also { addSession(it) }
  }

  override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaSession? = session

  // The app was swiped away: keep playing (that's background playback), but
  // don't keep an idle service around.
  override fun onTaskRemoved(rootIntent: Intent?) {
    val player = session?.player
    if (player == null || !player.playWhenReady || player.mediaItemCount == 0) {
      stopSelf()
    }
  }

  override fun onDestroy() {
    // The player belongs to AudioEngine: release only the session
    session?.release()
    session = null
    AudioEngine.onServiceDestroyed()
    super.onDestroy()
  }
}
