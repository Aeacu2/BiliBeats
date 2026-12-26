import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:just_audio/just_audio.dart' as ja;

import '../models/play_stat.dart';
import '../models/playback_state.dart';
import '../models/track.dart';
import 'audio_download_service.dart';
import 'bilibili_sdk.dart';
import 'database_service.dart';
import 'download_manager.dart';
import 'store_files.dart';
import 'track_credit.dart';
import 'track_naming.dart';
import 'trim_store.dart';
import 'prefs.dart';

export '../models/playback_state.dart';

/// Playback engine.
///
/// **One source of truth.** The whole queue lives in the native player
/// (ExoPlayer / AVQueuePlayer) as local files, each tagged with its [Track].
/// What the app shows as "now playing" is read back from the native player's
/// current item — never predicted or tracked separately in Dart. The earlier
/// design kept a Dart playlist and mirrored a small window of it natively,
/// then tried to reconcile the two; whenever they drifted (slow downloads,
/// background throttling, failed starts) the screen showed one song while
/// another was audible. That class of bug cannot occur here.
///
/// **Nothing unplayable enters the queue.** Every queued item is already on
/// disk. A track that still needs downloading is fetched *before* the queue
/// changes, while the current song keeps playing and keeps being shown;
/// [preparing] tells the UI what is being fetched.
///
/// **Survives process death.** The queue, current track and position are
/// saved continuously and restored on the next launch ([restoreSession]).
///
/// **Background-safe on Android.** The media service stays in the foreground
/// while paused (see `main.dart`), so resuming after an audio interruption
/// never has to start a foreground service from the background — which
/// Android 12+ forbids and answers by killing the process. After a long
/// pause the service is stopped deliberately ([_idleStopAfter]).
///
/// **Even loudness.** Each track carries Bilibili's own EBU R128 loudness
/// measurement; playback is levelled to one target ([_targetLufs]) so a
/// quiet live recording and a loud studio master sit at the same volume.
class BiliBeatsAudioHandler extends BaseAudioHandler with SeekHandler {
  /// [loudnessLookup] fetches a missing loudness figure for older downloads;
  /// it defaults to Bilibili for the real player and to nothing when a
  /// [player] is injected (tests stay offline).
  factory BiliBeatsAudioHandler({
    ja.AudioPlayer? player,
    bool manageAudioSession = true,
    Future<double?> Function(String bvid, int cid)? loudnessLookup,
    @visibleForTesting ja.AndroidLoudnessEnhancer? enhancer,
  }) {
    if (player != null) {
      return BiliBeatsAudioHandler._(
          player, enhancer, manageAudioSession, loudnessLookup);
    }
    // Android cannot raise a player's volume above 1.0; quiet tracks are
    // lifted by the platform's loudness enhancer instead.
    final effect =
        !kIsWeb && Platform.isAndroid ? ja.AndroidLoudnessEnhancer() : null;
    return BiliBeatsAudioHandler._(
      ja.AudioPlayer(
        // Interruptions are handled below so a resume can be cancelled
        // once the service has been stopped.
        handleInterruptions: false,
        // A missing or corrupt file skips ahead instead of stalling.
        maxSkipsOnError: 3,
        audioPipeline: effect == null
            ? null
            : ja.AudioPipeline(androidAudioEffects: [effect]),
      ),
      effect,
      manageAudioSession,
      loudnessLookup ?? BilibiliSdk.fetchLoudness,
    );
  }

  BiliBeatsAudioHandler._(
    this._player,
    this._enhancer,
    bool manageAudioSession,
    this._loudnessLookup,
  ) {
    _listenToPlayer();
    _subs.add(DatabaseService.downloadRemovedStream.listen(removeTracks));
    if (manageAudioSession) unawaited(_configureAudioSession());
    unawaited(_loadNormalizationPref());
    unawaited(_loadAppGainPref());
  }

  final ja.AudioPlayer _player;
  final ja.AndroidLoudnessEnhancer? _enhancer;
  final Future<double?> Function(String bvid, int cid)? _loudnessLookup;

  // ---------------------------------------------------------------------------
  // Observable state (read by the UI; all derived from the native player)
  // ---------------------------------------------------------------------------

  /// The track the native player is on. Notifies on metadata edits too.
  final TrackNotifier nowPlaying = TrackNotifier();

  final ValueNotifier<bool> playingNotifier = ValueNotifier(false);

  final ValueNotifier<Duration> durationNotifier = ValueNotifier(Duration.zero);

  final ValueNotifier<PlaybackQueueSnapshot> queueNotifier =
      ValueNotifier(PlaybackQueueSnapshot.empty);

  /// A requested track that is being downloaded before it can start. The
  /// current song keeps playing (and keeps being shown) meanwhile.
  final ValueNotifier<Track?> preparing = ValueNotifier(null);

  final ValueNotifier<SleepTimerState> sleepTimerNotifier =
      ValueNotifier(SleepTimerState.off);

  /// Whether tracks are levelled to a common loudness (音量均衡).
  final ValueNotifier<bool> normalizeVolume = ValueNotifier(true);

  /// The app's own volume (设置 → 音量), in dB on top of the level every
  /// track is brought to: the music stays where it was set when another
  /// app changes the system's media volume. 0 is that level.
  final ValueNotifier<double> appGain = ValueNotifier(0);

  final StreamController<String> _messages =
      StreamController<String>.broadcast();

  /// Short, user-facing notices (a start that failed, a skipped file).
  Stream<String> get messages => _messages.stream;

  Track? get currentTrack => nowPlaying.value;
  bool get isPlaying => _player.playing;
  bool get isShuffle => _player.shuffleModeEnabled;
  LoopMode get loopMode => _loopMode;
  PlaybackQueueSnapshot get queueSnapshot => queueNotifier.value;
  SleepTimerState get sleepTimerState => sleepTimerNotifier.value;
  Duration get position => _player.position;

  /// One subscription to the player's position for the life of the app:
  /// each time the plugin's own stream lost its last listener (the mini
  /// player leaving for the keyboard) it left a timer running behind.
  Stream<Duration> get positionStream => _positions.stream;
  final StreamController<Duration> _positions =
      StreamController<Duration>.broadcast();

  // ---------------------------------------------------------------------------
  // Internal state
  // ---------------------------------------------------------------------------

  LoopMode _loopMode = LoopMode.all;

  /// Latest metadata per id. Native tags are immutable, so edits made while
  /// a track is queued are applied when reading tags back.
  final Map<String, Track> _latest = {};
  bool _queueMetadataChanged = false;
  ja.SequenceState? _publishedSequence;

  /// Bumped by every queue-replacing request. A slower, older request that
  /// finishes later cannot overwrite a newer one.
  int _selection = 0;

  /// While > 0 a new queue is being installed; publishing is held until it
  /// lands so an intermediate state is never shown.
  int _installing = 0;

  /// Target of an in-flight skip, so rapid Next presses each move one track.
  int? _navTarget;

  bool _recordHistory = true;
  String? _queuedBeforePlayback;
  Future<void>? _restoring;
  bool _resumeAfterInterruption = false;
  int _autoAdvanceHolds = 0;
  bool _disposed = false;
  bool _appGainSet = false;
  bool _normalizationReady = false;
  Future<void>? _queueLock;

  static const Duration _idleStopAfter = Duration(minutes: 30);
  Timer? _idleTimer;
  Timer? _stuckTimer;
  _SteadyShuffleOrder? _shuffleOrder;
  Timer? _sessionSaveTimer;
  Timer? _progressSaveTimer;

  final List<StreamSubscription<dynamic>> _subs = [];

  Future<T> _serializedQueue<T>(Future<T> Function() action) async {
    final previous = _queueLock;
    final completer = Completer<void>();
    _queueLock = completer.future;
    try {
      if (previous != null) await previous;
      return await action();
    } finally {
      if (identical(_queueLock, completer.future)) _queueLock = null;
      completer.complete();
    }
  }

  void _emitMessage(String message) {
    if (!_disposed && !_messages.isClosed) _messages.add(message);
  }

  bool _isQueued(String trackId) => _player.sequenceState.sequence.any(
      (source) => source.tag is Track && (source.tag as Track).id == trackId);

  void _handoffPreparing({String? exceptTrackId}) {
    if (_disposed) return;
    final superseded = preparing.value;
    preparing.value = null;
    if (superseded != null && superseded.id != exceptTrackId) {
      // A song still being fetched for an earlier tap goes on downloading:
      // from here on where its progress can be seen and it can be found.
      unawaited(DownloadManager.instance.startDownload(superseded));
    }
  }

  Track _resolve(Track tag) => _latest[tag.id] ?? tag;

  Track? _trackOf(ja.IndexedAudioSource? source) {
    final tag = source?.tag;
    return tag is Track ? _resolve(tag) : null;
  }

  /// Sequence indices in play order.
  static List<int> _order(ja.SequenceState state) => state.shuffleModeEnabled
      ? state.shuffleIndices
      : List<int>.generate(state.sequence.length, (i) => i);

  // ---------------------------------------------------------------------------
  // Native player → published state
  // ---------------------------------------------------------------------------

  void _listenToPlayer() {
    unawaited(TrimStore.ensureLoaded());
    _subs.add(_player.sequenceStateStream.listen((_) => _publish()));
    _subs.add(_player.positionStream.listen((position) {
      if (_disposed) return;
      if (!_positions.isClosed) _positions.add(position);
      _countListening(position);
      _applyTrim(position);
    }));

    _subs.add(_player.playingStream.listen((playing) {
      if (_disposed) return;
      playingNotifier.value = playing;
      _broadcastState();
      _onPlayingChanged(playing);
    }));

    _subs.add(_player.playbackEventStream.listen(
      (_) => _broadcastState(),
      onError: (Object error, StackTrace stack) {
        debugPrint('Playback event error: $error');
        _broadcastState();
      },
    ));

    _subs.add(_player.durationStream.listen(_onDuration));
    _subs.add(_player.processingStateStream.listen(_onProcessingState));
    _subs.add(_player.positionDiscontinuityStream.listen(_onDiscontinuity));

    _subs.add(_player.errorStream.listen((error) {
      debugPrint('Player error: ${error.code} ${error.message}');
      _emitMessage('有歌曲无法播放，已跳过');
    }));
  }

  void _publish() {
    if (_disposed || _installing > 0) return;

    final state = _player.sequenceState;
    final old = queueNotifier.value;
    final published = _publishedSequence;
    var tracks = old.tracks;
    // just_audio reuses these lists for index and loop-mode notifications.
    // Only queue edits, shuffle changes and metadata edits need a new list.
    if (_queueMetadataChanged ||
        !identical(published?.sequence, state.sequence) ||
        published?.shuffleModeEnabled != state.shuffleModeEnabled ||
        (state.shuffleModeEnabled &&
            !identical(published?.shuffleIndices, state.shuffleIndices))) {
      tracks = [
        for (final i in _order(state))
          if (_trackOf(state.sequence[i]) case final Track track) track,
      ];
      _queueMetadataChanged = false;
    }
    _publishedSequence = state;

    final current = _trackOf(state.currentSource);
    final nativeIndex = state.currentIndex;
    final index = switch ((current, nativeIndex, state.shuffleModeEnabled)) {
      (null, _, _) || (_, null, _) => -1,
      (_, final int i, true) => state.shuffleIndices.indexOf(i),
      (_, final int i, false) => i,
    };

    final previous = nowPlaying.value;
    if (current?.id != previous?.id) {
      _announce(current);
    } else if (current != null && !identical(current, previous)) {
      // Same track, edited metadata.
      nowPlaying.value = current;
      mediaItem.add(_mediaItemFor(current));
      _applyLoudness(current);
    }

    final tracksChanged =
        !identical(old.tracks, tracks) && !_sameInstances(old.tracks, tracks);
    if (tracksChanged ||
        old.currentIndex != index ||
        old.isShuffle != state.shuffleModeEnabled ||
        old.loopMode != _loopMode) {
      queueNotifier.value = tracksChanged
          ? PlaybackQueueSnapshot(
              tracks: tracks,
              currentIndex: index,
              isShuffle: state.shuffleModeEnabled,
              loopMode: _loopMode,
            )
          : old.withPlayback(index, state.shuffleModeEnabled, _loopMode);
      if (tracksChanged) {
        queue.add(List<MediaItem>.unmodifiable(tracks.map(_mediaItemFor)));
      }
    }

    _broadcastState();
    _scheduleSessionSave();
  }

  static bool _sameInstances(List<Track> a, List<Track> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i])) return false;
    }
    return true;
  }

  void _announce(Track? track) {
    if (_disposed) return;
    if (_queuedBeforePlayback != track?.id) _queuedBeforePlayback = null;
    nowPlaying.value = track;
    _applyLoudness(track);
    if (track == null) {
      durationNotifier.value = Duration.zero;
      mediaItem.add(null);
      return;
    }
    _backfillLoudness(track);

    final known = _player.duration;
    durationNotifier.value = known != null && known > Duration.zero
        ? known
        : Duration(seconds: track.duration > 0 ? track.duration : 0);
    mediaItem.add(_mediaItemFor(track));

    if (_recordHistory) unawaited(DatabaseService.addRecentlyPlayed(track));
  }

  void _onDuration(Duration? duration) {
    if (_disposed || duration == null || duration <= Duration.zero) return;
    durationNotifier.value = duration;
    final track = nowPlaying.value;
    final item = mediaItem.value;
    if (track != null &&
        item != null &&
        item.id == track.id &&
        item.duration != duration) {
      mediaItem.add(item.copyWith(duration: duration));
    }
  }

  void _onProcessingState(ja.ProcessingState state) {
    if (_disposed || state != ja.ProcessingState.completed) return;
    if (_sleepMode == SleepTimerMode.endOfTrack) _fireSleepTimer();
    // End of a non-looping queue: park at the start, paused, rather than
    // leaving the player "playing" a finished queue.
    final token = _selection;
    unawaited(() async {
      await _player.pause();
      if (_disposed ||
          token != _selection ||
          _installing > 0 ||
          _player.playing ||
          _player.processingState != ja.ProcessingState.completed) {
        return;
      }
      final order = _order(_player.sequenceState);
      if (order.isNotEmpty) {
        await _player.seek(_startAt(order.first), index: order.first);
      }
    }());
  }

  // ---------------------------------------------------------------------------
  // Play counts
  // ---------------------------------------------------------------------------

  String? _listeningTo;
  Duration _heard = Duration.zero;
  Duration _lastPosition = Duration.zero;
  bool _counted = false;

  /// Adds up what is actually heard of the current song — seeking ahead
  /// does not count — and records one play once that is enough
  /// ([PlayStat.needed]).
  void _countListening(Duration position) {
    if (_disposed) return;
    final track = nowPlaying.value;
    if (track == null) return;
    if (track.id != _listeningTo) {
      _listeningTo = track.id;
      _heard = Duration.zero;
      _counted = false;
      _trimEntered = false;
      _trimEnded = false;
    } else if (_player.playing) {
      final step = position - _lastPosition;
      if (step > Duration.zero && step < const Duration(seconds: 3)) {
        _heard += step;
      }
    }
    _lastPosition = position;
    if (_counted || !_recordHistory) return;
    final trim = TrimStore.of(track.id);
    final length = trim == null
        ? durationNotifier.value
        : (trim.end ?? durationNotifier.value) - trim.start;
    if (_heard >= PlayStat.needed(length)) {
      _counted = true;
      unawaited(DatabaseService.recordPlay(track));
    }
  }

  // ---------------------------------------------------------------------------
  // Trims (TrimStore)
  // ---------------------------------------------------------------------------

  bool _trimEntered = false;
  bool _trimEnded = false;

  /// A trimmed song starts at its trim start and ends at its trim end.
  /// Positions stay the file's, so lyrics keep their timing. The start is
  /// applied as the song begins only: seeking back into the intro by hand
  /// is allowed.
  void _applyTrim(Duration position) {
    if (_disposed) return;
    final track = nowPlaying.value;
    if (track == null) return;
    final trim = TrimStore.of(track.id);
    if (!_trimEntered) {
      _trimEntered = true;
      if (trim != null &&
          position < trim.start &&
          position < const Duration(seconds: 2)) {
        unawaited(_player.seek(trim.start));
        return;
      }
    }
    final end = trim?.end;
    if (end == null || !_player.playing) return;
    if (position < end - const Duration(seconds: 1)) {
      _trimEnded = false;
    } else if (position >= end && !_trimEnded) {
      _trimEnded = true;
      if (_sleepMode == SleepTimerMode.endOfTrack) {
        _fireSleepTimer();
      } else if (_repeatCurrent) {
        _listeningTo = null;
        unawaited(_player.seek(trim!.start));
      } else {
        unawaited(_skip(1));
      }
    }
  }

  /// Where the song at sequence [index] begins: its trim start, if any.
  /// Seeking there directly, rather than to zero and letting [_applyTrim]
  /// move on, keeps the cut intro from being heard for a moment — and from
  /// being heard at all when the song was already playing (the trim start
  /// is only applied as a song begins).
  Duration _startAt(int index) {
    final sequence = _player.sequenceState.sequence;
    if (index < 0 || index >= sequence.length) return Duration.zero;
    final track = _trackOf(sequence[index]);
    return track == null
        ? Duration.zero
        : TrimStore.of(track.id)?.start ?? Duration.zero;
  }

  void _onDiscontinuity(ja.PositionDiscontinuity discontinuity) {
    if (_disposed) return;
    if (discontinuity.reason == ja.PositionDiscontinuityReason.seek) {
      // A small jump looks like playback in the position stream. Reset its
      // baseline using the player's explicit seek event.
      _lastPosition = discontinuity.event.updatePosition;
      return;
    }
    if (discontinuity.reason != ja.PositionDiscontinuityReason.autoAdvance) {
      return;
    }
    // A song repeated (单曲循环) is heard again: count it again.
    _listeningTo = null;
    // Fallback for end-of-track sleep when the position check missed the
    // last tick.
    if (_sleepMode == SleepTimerMode.endOfTrack) _fireSleepTimer();
  }

  void _onPlayingChanged(bool playing) {
    if (_disposed) return;
    _idleTimer?.cancel();
    _progressSaveTimer?.cancel();

    if (playing) {
      final queued = _queuedBeforePlayback;
      _queuedBeforePlayback = null;
      final track = currentTrack;
      _backfillLoudness(track);
      if (queued != null && track?.id == queued) {
        unawaited(DatabaseService.addRecentlyPlayed(track!));
      }
      _progressSaveTimer = Timer.periodic(
        const Duration(seconds: 20),
        (_) {
          if (!_disposed) unawaited(saveSession());
        },
      );
      return;
    }

    unawaited(saveSession());
    // Paused, nothing needs the CPU kept awake; it is taken again on play.
    _releaseNative('releaseMediaWakeLock');
    if (_player.processingState != ja.ProcessingState.idle) {
      _idleTimer = Timer(_idleStopAfter, () {
        if (!_disposed && !_player.playing) unawaited(stop());
      });
    }
  }

  void _broadcastState() {
    if (_disposed || _installing > 0) return;
    final playing = _player.playing;
    final state = _player.sequenceState;
    final current = state.currentIndex;
    // Runs on every playback event: in order, the play position is the index.
    final queueIndex = current == null
        ? null
        : state.shuffleModeEnabled
            ? state.shuffleIndices.indexOf(current)
            : current < state.sequence.length
                ? current
                : -1;

    // An unplayable file leaves the player idle for a moment while it moves
    // on. Reported as idle, that moment makes the system end the media
    // session under music that then carries on without it. If the player
    // does not move on (nothing in the queue can be played) it is paused,
    // so that what is reported stays true.
    final skipping =
        playing && _player.processingState == ja.ProcessingState.idle;
    if (skipping) {
      _stuckTimer ??= Timer(const Duration(seconds: 5), () {
        _stuckTimer = null;
        if (!_disposed &&
            _player.playing &&
            _player.processingState == ja.ProcessingState.idle) {
          unawaited(_player.pause());
        }
      });
    } else {
      _stuckTimer?.cancel();
      _stuckTimer = null;
    }

    playbackState.add(playbackState.value.copyWith(
      controls: [
        MediaControl.skipToPrevious,
        if (playing) MediaControl.pause else MediaControl.play,
        MediaControl.skipToNext,
      ],
      systemActions: const {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
      },
      androidCompactActionIndices: const [0, 1, 2],
      processingState: skipping
          ? AudioProcessingState.loading
          : const {
              ja.ProcessingState.idle: AudioProcessingState.idle,
              ja.ProcessingState.loading: AudioProcessingState.loading,
              ja.ProcessingState.buffering: AudioProcessingState.buffering,
              ja.ProcessingState.ready: AudioProcessingState.ready,
              ja.ProcessingState.completed: AudioProcessingState.completed,
            }[_player.processingState]!,
      playing: playing,
      updatePosition: _player.position,
      bufferedPosition: _player.bufferedPosition,
      speed: _player.speed,
      queueIndex: queueIndex != null && queueIndex >= 0 ? queueIndex : null,
      repeatMode: switch (_loopMode) {
        LoopMode.off => AudioServiceRepeatMode.none,
        LoopMode.all => AudioServiceRepeatMode.all,
        LoopMode.one => AudioServiceRepeatMode.one,
      },
      shuffleMode: state.shuffleModeEnabled
          ? AudioServiceShuffleMode.all
          : AudioServiceShuffleMode.none,
    ));
  }

  MediaItem _mediaItemFor(Track track) {
    final known = nowPlaying.value?.id == track.id ? _player.duration : null;
    return MediaItem(
      id: track.id,
      album: 'BiliBeats',
      title: track.title,
      artist: TrackCredit.artistOf(track),
      duration: known ??
          (track.duration > 0 ? Duration(seconds: track.duration) : null),
      artUri: track.coverUrl.isEmpty
          ? null
          : track.coverUrl.startsWith('/')
              ? Uri.file(track.coverUrl)
              : Uri.tryParse(track.coverUrl),
    );
  }

  // ---------------------------------------------------------------------------
  // Loudness normalization
  // ---------------------------------------------------------------------------

  /// The level every track is brought to. −14 LUFS is what Bilibili's own
  /// player (and most streaming services) normalize to.
  static const double _targetLufs = -14.0;

  /// Assumed for tracks not measured yet — typical for uploaded music — so
  /// an unknown track does not blare next to levelled ones.
  static const double _assumedLufs = -11.0;

  static const double _maxCutDb = 14.0;
  static const double _maxBoostDb = 8.0;

  final Set<String> _loudnessRequested = {};

  /// Gain in dB that brings [loudness] to the target (0 when switched off).
  @visibleForTesting
  double gainFor(double? loudness) {
    if (!normalizeVolume.value) return 0.0;
    return (_targetLufs - (loudness ?? _assumedLufs))
        .clamp(-_maxCutDb, _maxBoostDb)
        .toDouble();
  }

  static const double minAppGainDb = -30.0;

  /// Above the levelled loudness: the enhancer's, so Android only.
  static const double _maxAppBoostDb = 6.0;

  /// How far [appGain] may go up: nothing where nothing can be boosted.
  double get maxAppGainDb => canBoost ? _maxAppBoostDb : 0.0;

  /// Whether the player can play louder than the file (Android's loudness
  /// enhancer).
  bool get canBoost => _enhancer != null;

  /// What a track of [loudness] is played at: a volume (0–1) for a cut, a
  /// gain in dB through the enhancer for a boost — the levelling and the
  /// app's own volume ([appGain]) together.
  @visibleForTesting
  ({double volume, double boostDb}) levelFor(double? loudness) =>
      _level(gainFor(loudness));

  ({double volume, double boostDb}) _level(double level) {
    // A boost that cannot be made is not counted against a cut: on a
    // quiet track turned down, the cut is heard all the same.
    if (!canBoost && level > 0) level = 0;
    final gain = (level + appGain.value)
        .clamp(-60.0, _maxBoostDb + _maxAppBoostDb)
        .toDouble();
    return gain >= 0
        ? (volume: 1.0, boostDb: canBoost ? gain : 0.0)
        : (volume: pow(10, gain / 20).toDouble(), boostDb: 0.0);
  }

  /// Sets the app's volume, [save]d once the slider is let go.
  Future<void> setAppGain(double db, {bool save = true}) async {
    _appGainSet = true;
    if (_disposed) return;
    final clamped = db.clamp(minAppGainDb, maxAppGainDb).toDouble();
    if (appGain.value != clamped) {
      appGain.value = clamped;
      _applyLoudness(nowPlaying.value);
    }
    if (save) await Prefs.set('appGainDb', clamped);
  }

  Future<void> _loadAppGainPref() async {
    final saved = await Prefs.get('appGainDb');
    if (_disposed || _appGainSet) return;
    if (saved is num) {
      final clamped =
          saved.toDouble().clamp(minAppGainDb, maxAppGainDb).toDouble();
      if (appGain.value != clamped) {
        appGain.value = clamped;
        _applyLoudness(nowPlaying.value);
      }
    }
  }

  void _applyLoudness(Track? track) {
    if (_disposed) return;
    final level = track == null ? _level(0) : levelFor(track.loudness);
    final gain = level.boostDb;
    final volume = level.volume;
    unawaited(_player.setVolume(volume).catchError((Object error) {
      debugPrint('setVolume failed: $error');
    }));
    final enhancer = _enhancer;
    if (enhancer != null) {
      unawaited(() async {
        try {
          await enhancer.setTargetGain(gain > 0 ? gain : 0.0);
          await enhancer.setEnabled(gain > 0);
        } catch (error) {
          debugPrint('Loudness enhancer failed: $error');
        }
      }());
    }
  }

  /// Looks up loudness for older downloads when levelling is in use.
  void _backfillLoudness(Track? track) {
    final lookup = _loudnessLookup;
    if (_disposed ||
        !_normalizationReady ||
        !normalizeVolume.value ||
        !_player.playing ||
        lookup == null ||
        track == null ||
        track.loudness != null ||
        track.bvid.isEmpty ||
        !_loudnessRequested.add(track.id)) {
      return;
    }
    unawaited(() async {
      try {
        final loudness = await lookup(track.bvid, track.cid);
        if (_disposed || loudness == null) return;
        await DatabaseService.setTrackLoudness(track.id, loudness);
        if (_disposed || !_isQueued(track.id)) return;
        _latest[track.id] = _resolve(track).copyWith(loudness: loudness);
        _queueMetadataChanged = true;
        _publish();
      } catch (error) {
        debugPrint('Loudness lookup failed: $error');
      } finally {
        // A missing response can be temporary (offline or rate limited).
        // Allow another attempt when the track is played again.
        _loudnessRequested.remove(track.id);
      }
    }());
  }

  Future<void> setNormalizeVolume(bool on) async {
    if (_disposed) return;
    if (_normalizationReady && normalizeVolume.value == on) return;
    _normalizationReady = true;
    normalizeVolume.value = on;
    _applyLoudness(nowPlaying.value);
    _backfillLoudness(nowPlaying.value);
    await Prefs.set('normalizeVolume', on);
  }

  Future<void> _loadNormalizationPref() async {
    Object? saved;
    try {
      saved = await Prefs.get('normalizeVolume');
    } catch (error) {
      debugPrint('Could not read the normalization preference: $error');
    }
    if (_disposed || _normalizationReady) return;
    _normalizationReady = true;
    if (saved == false && normalizeVolume.value) {
      normalizeVolume.value = false;
      _applyLoudness(nowPlaying.value);
    }
    _backfillLoudness(nowPlaying.value);
  }

  // ---------------------------------------------------------------------------
  // Audio session: interruptions and headphone unplug
  // ---------------------------------------------------------------------------

  Future<void> _configureAudioSession() async {
    try {
      final session = await AudioSession.instance;
      if (_disposed) return;
      await session.configure(const AudioSessionConfiguration.music());
      if (_disposed) return;

      _subs.add(session.interruptionEventStream.listen((event) {
        if (_disposed) return;
        if (event.begin) {
          switch (event.type) {
            case AudioInterruptionType.duck:
              // The OS ducks media streams itself.
              break;
            case AudioInterruptionType.pause:
            case AudioInterruptionType.unknown:
              if (_player.playing) {
                // Only a transient interruption (a call, a navigation
                // prompt) earns an automatic resume.
                _resumeAfterInterruption =
                    event.type == AudioInterruptionType.pause;
                unawaited(_player.pause());
              }
          }
        } else {
          final resume = _resumeAfterInterruption &&
              event.type == AudioInterruptionType.pause;
          _resumeAfterInterruption = false;
          if (resume) _startPlayback();
        }
      }));

      _subs.add(session.becomingNoisyEventStream.listen((_) {
        if (_disposed) return;
        _resumeAfterInterruption = false;
        unawaited(_player.pause());
      }));
    } catch (error, stack) {
      debugPrint('Audio session setup failed: $error\n$stack');
    }
  }

  // ---------------------------------------------------------------------------
  // Queue installation
  // ---------------------------------------------------------------------------

  /// Replaces the native queue. Returns false when superseded or failed.
  Future<bool> _install(
    List<Track> tracks,
    int startIndex, {
    required int token,
    Duration position = Duration.zero,
    bool autoplay = true,
    bool recordHistory = true,
    bool? shuffle,
    List<int>? restoredShuffleOrder,
    LoopMode? loopMode,
  }) async {
    if (_disposed || tracks.isEmpty) return false;
    if (startIndex < 0 || startIndex >= tracks.length) return false;

    // The folder is looked up once, not once per song in the queue.
    final folder = await AudioDownloadService.audioFolder();
    if (_disposed || token != _selection) return false;
    final sources = <ja.AudioSource>[
      for (final track in tracks)
        ja.AudioSource.file(
          AudioDownloadService.audioPathIn(folder, track.id),
          tag: track,
        ),
    ];
    return _serializedQueue(() async {
      if (_disposed || token != _selection) return false;
      _navTarget = null;

      // What is playing now, to go back to if the new queue cannot be loaded:
      // the player lets go of the old one before it tries the new.
      final previous = List<ja.AudioSource>.of(_player.audioSources);
      final previousIndex = _player.sequenceState.currentIndex;
      final previousPosition = _player.position;
      final previousShuffleMode = _player.shuffleModeEnabled;
      final previousShuffleOrder = _shuffleOrder;
      final previousLoopMode = _loopMode;

      _installing++;
      var interrupted = false;
      Object? failure;
      StackTrace? failureStack;
      var history = recordHistory;
      try {
        if (shuffle != null && shuffle != previousShuffleMode) {
          await _player.setShuffleModeEnabled(shuffle);
        }
        final order = _SteadyShuffleOrder(restoredShuffleOrder);
        _shuffleOrder = order;
        await _player.setAudioSources(
          sources,
          initialIndex: startIndex,
          initialPosition: position,
          shuffleOrder: order,
        );
        // Shuffled once, for this queue. The player shuffles again every
        // time it reloads (after the idle stop, after a file that would not
        // play), which made 上一首 lead somewhere new.
        order.steady = true;
        if (loopMode != null) _loopMode = loopMode;
        await _applyNativeLoopMode();
      } on ja.PlayerInterruptedException {
        interrupted = true;
        _loopMode = previousLoopMode;
        _shuffleOrder = previousShuffleOrder;
        if (_player.shuffleModeEnabled != previousShuffleMode) {
          try {
            await _player.setShuffleModeEnabled(previousShuffleMode);
          } catch (_) {}
        }
        try {
          await _applyNativeLoopMode();
        } catch (_) {}
      } catch (error, stack) {
        failure = error;
        failureStack = stack;
        _loopMode = previousLoopMode;
        _shuffleOrder = previousShuffleOrder;
        if (_player.shuffleModeEnabled != previousShuffleMode) {
          try {
            await _player.setShuffleModeEnabled(previousShuffleMode);
          } catch (_) {}
        }
        try {
          await _applyNativeLoopMode();
        } catch (_) {}
        if (previous.isNotEmpty && !_disposed && token == _selection) {
          try {
            final safeIndex = previousIndex != null &&
                    previousIndex >= 0 &&
                    previousIndex < previous.length
                ? previousIndex
                : null;
            await _player.setAudioSources(
              previous,
              initialIndex: safeIndex,
              initialPosition: previousPosition,
              shuffleOrder: previousShuffleOrder,
            );
            history = false;
          } catch (restoreError) {
            debugPrint('Could not return to the previous queue: $restoreError');
          }
        }
      } finally {
        _installing--;
      }

      if (!_disposed && _installing == 0 && token == _selection) {
        _recordHistory = history;
        _publish();
        _recordHistory = true;
      }

      if (_disposed || interrupted || token != _selection) return false;

      if (failure != null) {
        debugPrint('Queue install failed: $failure\n$failureStack');
        _emitMessage('无法播放「${tracks[startIndex].title}」');
        return false;
      }

      if (autoplay) _startPlayback();
      return true;
    });
  }

  void _startPlayback() {
    if (_disposed) return;
    _idleTimer?.cancel();
    unawaited(_player.play().catchError((Object error, StackTrace stack) {
      debugPrint('Play failed: $error\n$stack');
    }));
  }

  /// Downloads [track] without touching the current queue.
  Future<bool> _downloadForPlayback(Track track, int token) async {
    preparing.value = track;
    TrackNaming.prepare(track);
    try {
      await AudioDownloadService.ensureDownloaded(track);
      return !_disposed && token == _selection;
    } on DownloadCancelled {
      return false;
    } catch (error, stack) {
      debugPrint('Download before play failed: $error\n$stack');
      if (!_disposed && token == _selection) {
        _emitMessage('「${track.title}」下载失败，未能播放');
      }
      return false;
    } finally {
      if (!_disposed && token == _selection) preparing.value = null;
    }
  }

  /// Downloaded tracks, keyed by id, with their latest stored metadata.
  Future<Map<String, Track>> _library() async {
    final library = await DatabaseService.getDownloadedTracks();
    return {for (final track in library) track.id: _resolve(track)};
  }

  // ---------------------------------------------------------------------------
  // Public playback API
  // ---------------------------------------------------------------------------

  /// Plays [track] within [queue] (default: the whole downloaded library).
  /// Only downloaded items of [queue] are queued. If [track] itself is not
  /// downloaded yet it is downloaded first; until then nothing changes.
  Future<void> playTrack(Track track, {List<Track>? queue}) async {
    if (_disposed) return;
    final token = ++_selection;
    _handoffPreparing(exceptTrackId: track.id);

    final wasLocal = await AudioDownloadService.isDownloaded(track);
    if (_disposed || token != _selection) return;
    if (!wasLocal && !await _downloadForPlayback(track, token)) return;
    // Android does not let a backgrounded app start its media service:
    // a song that finished downloading behind the lock screen waits, queued
    // and ready, for the listener to come back.
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final behind = !wasLocal &&
        !_player.playing &&
        lifecycle != null &&
        lifecycle != AppLifecycleState.resumed;

    final library = await _library();
    if (_disposed || token != _selection) return;

    final base = (queue == null || queue.isEmpty) ? library.values : queue;
    final tracks = <Track>[];
    final seen = <String>{};
    for (final item in base) {
      final local = library[item.id];
      if (local != null && seen.add(local.id)) tracks.add(local);
    }

    var start = tracks.indexWhere((t) => t.id == track.id);
    if (start < 0) {
      tracks.insert(0, library[track.id] ?? _resolve(track));
      start = 0;
    }

    final position = TrimStore.of(tracks[start].id)?.start ?? Duration.zero;
    if (wasLocal && await _seekInCurrentQueue(tracks, start, position, token)) {
      return;
    }
    await _install(
      tracks,
      start,
      token: token,
      position: position,
      autoplay: !behind,
    );
  }

  Future<bool> _seekInCurrentQueue(
    List<Track> tracks,
    int to,
    Duration position,
    int token,
  ) =>
      _serializedQueue(() async {
        if (_disposed ||
            token != _selection ||
            _player.processingState != ja.ProcessingState.ready) {
          return false;
        }
        final sequence = _player.sequenceState.sequence;
        if (sequence.length != tracks.length) return false;
        for (var i = 0; i < tracks.length; i++) {
          if (!identical(_trackOf(sequence[i]), tracks[i])) return false;
        }
        _navTarget = null;
        try {
          await _player.seek(position, index: to);
        } catch (error) {
          debugPrint('Seeking in the existing queue failed: $error');
          return false;
        }
        if (!_disposed && token == _selection && !_player.playing) {
          _startPlayback();
        }
        return true;
      });

  /// Starts a whole collection (本地, 收藏, a playlist) with list looping.
  /// Non-downloaded items are left out.
  Future<void> playCollection(
    List<Track> collection, {
    bool shuffle = false,
  }) async {
    if (_disposed) return;
    final token = ++_selection;
    _handoffPreparing();

    final library = await _library();
    if (_disposed || token != _selection) return;

    final tracks = <Track>[];
    final seen = <String>{};
    for (final item in collection) {
      final local = library[item.id];
      if (local != null && seen.add(local.id)) tracks.add(local);
    }
    if (tracks.isEmpty) {
      _emitMessage('没有已下载的歌曲可以播放');
      return;
    }

    final start = shuffle ? Random().nextInt(tracks.length) : 0;
    await _install(
      tracks,
      start,
      token: token,
      position: TrimStore.of(tracks[start].id)?.start ?? Duration.zero,
      shuffle: shuffle,
      loopMode: LoopMode.all,
    );
  }

  /// Adds a track without changing the current item or starting playback.
  /// An explicit request for an online track first downloads it for offline use.
  Future<QueueAddResult> enqueueTrack(Track track, {required bool next}) async {
    if (_disposed) return QueueAddResult.unavailable;
    final token = _selection;
    if (!await AudioDownloadService.isDownloadedById(track.id)) {
      if (track.isLocal || _disposed) return QueueAddResult.unavailable;
      await DownloadManager.instance.startDownload(track);
    }
    final folder = await AudioDownloadService.audioFolder();
    return _serializedQueue(() async {
      if (_disposed || token != _selection) return QueueAddResult.queueChanged;
      final downloaded = await DatabaseService.downloadedTrack(track.id);
      final local = downloaded == null ? null : _resolve(downloaded);
      if (local == null ||
          !await AudioDownloadService.isDownloadedById(track.id)) {
        return QueueAddResult.unavailable;
      }
      if (_disposed || token != _selection) return QueueAddResult.queueChanged;
      final state = _player.sequenceState;
      final order = _order(state);
      final current = state.currentIndex;
      final existing =
          state.sequence.indexWhere((s) => _trackOf(s)?.id == local.id);
      if (existing >= 0 && (!next || existing == current)) {
        return QueueAddResult.alreadyQueued;
      }
      final rank =
          next && current != null ? order.indexOf(current) + 1 : order.length;
      return _editNativeQueue(() async {
        if (existing >= 0) {
          final from = order.indexOf(existing);
          await _moveInPlayOrder(state, from, rank - (from < rank ? 1 : 0));
        } else {
          final source = ja.AudioSource.file(
            AudioDownloadService.audioPathIn(folder, local.id),
            tag: local,
          );
          if (order.isEmpty) {
            final shuffleOrder = _SteadyShuffleOrder();
            await _player.setAudioSources([source],
                initialPosition: TrimStore.of(local.id)?.start ?? Duration.zero,
                shuffleOrder: shuffleOrder);
            _shuffleOrder = shuffleOrder..steady = true;
            await _applyNativeLoopMode();
            _queuedBeforePlayback = local.id;
          } else {
            final shuffleOrder =
                state.shuffleModeEnabled ? _shuffleOrder : null;
            shuffleOrder?.insertionRank = rank;
            try {
              await _player.insertAudioSource(
                  state.shuffleModeEnabled ? order.length : rank, source);
            } finally {
              shuffleOrder?.insertionRank = null;
            }
          }
        }
        return QueueAddResult.added;
      }, recordHistory: order.isNotEmpty);
    });
  }

  /// Moves a queued item relative to its drop target in the current play order.
  Future<void> moveQueuedTrack(String id, String targetId,
          {required bool after}) =>
      _serializedQueue(() async {
        if (_disposed || id == targetId) return;
        final state = _player.sequenceState;
        if (_trackOf(state.currentSource)?.id == id) return;
        final order = _order(state);
        final from =
            order.indexWhere((i) => _trackOf(state.sequence[i])?.id == id);
        final target = order
            .indexWhere((i) => _trackOf(state.sequence[i])?.id == targetId);
        if (from < 0 || target < 0) return;
        final to = target + (after ? 1 : 0) - (from < target ? 1 : 0);
        await _editNativeQueue(() => _moveInPlayOrder(state, from, to));
      });

  Future<void> removeQueuedTrack(String id) => _serializedQueue(() async {
        if (_disposed) return;
        final state = _player.sequenceState;
        final index = state.sequence.indexWhere((s) => _trackOf(s)?.id == id);
        if (index < 0 ||
            index == state.currentIndex ||
            state.sequence.length <= 1) {
          return;
        }
        await _editNativeQueue(() => _player.removeAudioSourceAt(index));
      });

  Future<T> _editNativeQueue<T>(Future<T> Function() edit,
      {bool recordHistory = true}) async {
    _navTarget = null;
    _installing++;
    try {
      return await edit();
    } finally {
      _installing--;
      if (!_disposed) {
        _recordHistory = recordHistory;
        try {
          _publish();
        } finally {
          _recordHistory = true;
        }
      }
    }
  }

  Future<void> _moveInPlayOrder(
      ja.SequenceState state, int from, int to) async {
    if (from == to) return;
    if (!state.shuffleModeEnabled) {
      await _player.moveAudioSource(from, to);
      return;
    }
    final order = _shuffleOrder!;
    order.indices.insert(to, order.indices.removeAt(from));
    // With a steady order, just_audio publishes the existing permutation
    // to the native player without shuffling it a second time.
    try {
      await _player.shuffle();
    } catch (_) {
      order.indices.insert(from, order.indices.removeAt(to));
      await _player.shuffle();
      rethrow;
    }
  }

  /// Restores the last session, paused. Safe to call more than once: every
  /// caller waits for the one restore (a media button that starts the
  /// service presses play while the launch is still restoring).
  Future<void> restoreSession() => _restoring ??= _restore();

  Future<void> _restore() async {
    if (_disposed || _player.audioSources.isNotEmpty) return;

    final token = _selection;
    final session = await _savedSession();
    if (_disposed || session == null) return;

    final library = await _library();
    if (_disposed || token != _selection) return;

    final tracks = [
      for (final id in session.trackIds)
        if (library[id] != null) library[id]!,
    ];
    if (tracks.isEmpty) return;

    var start = tracks.indexWhere((t) => t.id == session.currentId);
    final position = start < 0 ? Duration.zero : session.position;
    if (start < 0) start = 0;

    List<int>? restoredShuffleOrder;
    if (session.shuffle && session.shuffledTrackIds.isNotEmpty) {
      final indices = {for (final (i, track) in tracks.indexed) track.id: i};
      restoredShuffleOrder = [
        for (final id in session.shuffledTrackIds)
          if (indices.remove(id) case final int index) index,
        ...indices.values,
      ];
    }

    await _install(
      tracks,
      start,
      token: token,
      position: position,
      autoplay: false,
      recordHistory: false,
      shuffle: session.shuffle,
      restoredShuffleOrder: restoredShuffleOrder,
      loopMode: session.loopMode,
    );
  }

  static const String _sessionFile = 'bilibeat_session.json';

  /// The session the last launch left; null when there is none it can read.
  static Future<PlaybackSession?> _savedSession() async {
    try {
      final text = await StoreFiles.readText(_sessionFile);
      if (text == null) return null;
      return PlaybackSession.fromMap(StoreFiles.unwrap(jsonDecode(text)));
    } catch (e) {
      debugPrint('Saved session not restored: $e');
      return null;
    }
  }

  /// Persists the current session now.
  Future<void> saveSession() async {
    _sessionSaveTimer?.cancel();
    if (_disposed || _installing > 0) return;
    final state = _player.sequenceState;
    final sequence = state.sequence;
    // Never overwrite a saved session with the empty state of a launch that
    // has not restored yet.
    if (sequence.isEmpty) return;

    await StoreFiles.save(
        _sessionFile,
        PlaybackSession(
          trackIds: [
            for (final source in sequence)
              if (source.tag case final Track track) track.id,
          ],
          shuffledTrackIds: state.shuffleModeEnabled
              ? [
                  for (final index in _order(state))
                    if (sequence[index].tag case final Track track) track.id,
                ]
              : const [],
          currentId: nowPlaying.value?.id,
          position: _player.position,
          shuffle: _player.shuffleModeEnabled,
          loopMode: _loopMode,
        ).toMap());
  }

  void _scheduleSessionSave() {
    _sessionSaveTimer?.cancel();
    if (_disposed) return;
    _sessionSaveTimer = Timer(const Duration(seconds: 2), () {
      if (!_disposed) unawaited(saveSession());
    });
  }

  @override
  Future<void> play() async {
    if (_disposed) return;
    final token = _selection;
    _resumeAfterInterruption = false;
    if (_player.audioSources.isEmpty) {
      // A media button can cold-start the service before the UI restores.
      await restoreSession();
      if (_disposed || token != _selection || _player.audioSources.isEmpty) {
        return;
      }
    }
    if (_player.processingState == ja.ProcessingState.completed) {
      final order = _order(_player.sequenceState);
      if (order.isNotEmpty) {
        await _player.seek(_startAt(order.first), index: order.first);
        if (_disposed || token != _selection) return;
      }
    }
    _startPlayback();
  }

  @override
  Future<void> pause() async {
    if (_disposed) return;
    _resumeAfterInterruption = false;
    await _player.pause();
  }

  Future<void> togglePlayPause() => _player.playing ? pause() : play();

  @override
  Future<void> stop() async {
    _resumeAfterInterruption = false;
    // A song still being fetched to play must not start once stopped.
    ++_selection;
    _navTarget = null;
    if (!_disposed) {
      final pending = preparing.value;
      preparing.value = null;
      if (pending != null) AudioDownloadService.cancel(pending);
    }
    _idleTimer?.cancel();
    _progressSaveTimer?.cancel();
    _clearSleepTimer();
    await _serializedQueue(() async {
      if (_disposed) return;
      await saveSession();
      await _player.stop();
      _broadcastState();
      await super.stop();
      // With the activity still there the plugin's service is stopped but
      // not destroyed, and only its destruction lets go of the wake lock.
      _releaseNative('releaseMediaService');
    });
  }

  void _releaseNative(String method) {
    if (kIsWeb || !Platform.isAndroid) return;
    unawaited(const MethodChannel('bilibeats/permissions')
        .invokeMethod<void>(method)
        // No activity attached: nothing to ask, and nothing lost.
        .catchError((Object _) {}));
  }

  @override
  Future<void> onTaskRemoved() async {
    // Swiping the app away while paused ends the session; while playing,
    // music keeps going like any other player.
    if (!_player.playing) await stop();
  }

  @override
  Future<void> seek(Duration position) {
    // Past the end is the next song; a lyric line timed beyond a shorter
    // recording must not skip it.
    final total = _player.duration;
    if (total != null && total > Duration.zero && position > total) {
      final last = total - const Duration(milliseconds: 500);
      position = last.isNegative ? Duration.zero : last;
    }
    return _player.seek(position);
  }

  @override
  Future<void> skipToNext() => _skip(1);

  @override
  Future<void> skipToPrevious() async {
    if (_installing > 0) await _queueLock;
    if (_disposed) return;
    final current = _player.sequenceState.currentIndex;
    if (_navTarget == null && current != null) {
      final start = _startAt(current);
      if (_player.position > start + const Duration(seconds: 3)) {
        await _player.seek(start);
        return;
      }
    }
    await _skip(-1);
  }

  /// Manual skips move through the queue even under repeat-one (only
  /// automatic advance repeats the track).
  Future<void> _skip(int offset) async {
    if (_installing > 0) await _queueLock;
    if (_disposed) return;
    final state = _player.sequenceState;
    final order = _order(state);
    final from = _navTarget ?? state.currentIndex;
    if (order.isEmpty || from == null) return;

    final position = order.indexOf(from);
    if (position < 0) return;

    var next = position + offset;
    var pauseAtEnd = false;
    if (next >= order.length) {
      // Past the end of a non-looping queue: park at the start, paused.
      pauseAtEnd = _loopMode == LoopMode.off;
      next = 0;
    } else if (next < 0) {
      next = _loopMode == LoopMode.off ? 0 : order.length - 1;
    }

    final target = order[next];
    if (target < 0 || target >= state.sequence.length) return;
    final expectedId = _trackOf(state.sequence[target])?.id;
    _navTarget = target;
    final token = _selection;
    try {
      if (pauseAtEnd) {
        await _player.pause();
        if (_disposed || token != _selection || _installing > 0) return;
      }
      final seq = _player.sequenceState.sequence;
      if (target < 0 || target >= seq.length) return;
      if (expectedId != null && _trackOf(seq[target])?.id != expectedId) {
        return;
      }
      await _player.seek(_startAt(target), index: target);
    } finally {
      if (_navTarget == target) _navTarget = null;
    }
  }

  /// [index] is a position in play order (the published queue).
  @override
  Future<void> skipToQueueItem(int index) async {
    if (_disposed) return;
    final tracks = queueSnapshot.tracks;
    if (index < 0 || index >= tracks.length) return;
    await selectQueueTrack(tracks[index].id);
  }

  /// Jumps to a queued track by id (ids survive reshuffles; indices don't).
  Future<void> selectQueueTrack(String trackId) => _serializedQueue(() async {
        if (_disposed) return;
        final sequence = _player.sequenceState.sequence;
        final index =
            sequence.indexWhere((source) => _trackOf(source)?.id == trackId);
        if (index < 0) return;
        await _player.seek(_startAt(index), index: index);
        if (!_disposed && !_player.playing) _startPlayback();
      });

  /// Drops tracks whose files were deleted.
  Future<void> removeTracks(Set<String> ids) async {
    if (_disposed || ids.isEmpty) return;
    await _serializedQueue(() async {
      if (_disposed) return;
      _navTarget = null;
      // What was known about a deleted download does not describe the song
      // if it is ever downloaded again.
      ids.forEach(_latest.remove);
      // Published once the removal has landed: in between, the player's old
      // index points at the song after the one that is playing.
      _installing++;
      try {
        var limit = _player.sequenceState.sequence.length;
        while (!_disposed) {
          final sequence = _player.sequenceState.sequence;
          var removeIndex = -1;
          final scanStart =
              (limit < sequence.length ? limit : sequence.length) - 1;
          for (var i = scanStart; i >= 0; i--) {
            final track = _trackOf(sequence[i]);
            if (track != null && ids.contains(track.id)) {
              removeIndex = i;
              break;
            }
          }
          if (removeIndex < 0) break;
          limit = removeIndex;
          await _player.removeAudioSourceAt(removeIndex);
        }
      } finally {
        _installing--;
      }
      if (_disposed) return;
      if (_installing == 0) _publish();
      if (_player.sequenceState.sequence.isEmpty) {
        await _player.stop();
        if (!_disposed && _player.sequenceState.sequence.isEmpty) {
          _announce(null);
          _publish();
        }
      }
    });
  }

  /// 列表循环 → 单曲循环 → 随机播放 → 列表循环.
  Future<void> cyclePlayMode() async {
    if (_disposed) return;
    if (_player.shuffleModeEnabled) {
      await setShuffle(false);
      await setLoopMode(LoopMode.all);
    } else if (_loopMode != LoopMode.one) {
      await setLoopMode(LoopMode.one);
    } else {
      await setLoopMode(LoopMode.all);
      await setShuffle(true);
    }
  }

  Future<void> setLoopMode(LoopMode mode) => _serializedQueue(() async {
        if (_disposed) return;
        _loopMode = mode;
        await _applyNativeLoopMode();
        _publish();
      });

  Future<void> setShuffle(bool on) => _serializedQueue(() async {
        if (_disposed) return;
        if (on) {
          // Reshuffle around the current track so it stays first.
          _shuffleOrder?.steady = false;
          try {
            await _player.shuffle();
          } finally {
            _shuffleOrder?.steady = true;
          }
        }
        await _player.setShuffleModeEnabled(on);
        _publish();
      });

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) =>
      setLoopMode(switch (repeatMode) {
        AudioServiceRepeatMode.none => LoopMode.off,
        AudioServiceRepeatMode.one => LoopMode.one,
        _ => LoopMode.all,
      });

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) =>
      setShuffle(shuffleMode != AudioServiceShuffleMode.none);

  bool get _repeatCurrent => _autoAdvanceHolds > 0 || _loopMode == LoopMode.one;

  Future<void> _applyNativeLoopMode() => _player.setLoopMode(
        _repeatCurrent
            ? ja.LoopMode.one
            : _loopMode == LoopMode.all
                ? ja.LoopMode.all
                : ja.LoopMode.off,
      );

  /// While held (lyric editing), the current track repeats instead of
  /// moving on, so the song being timed stays the song being heard.
  VoidCallback holdAutoAdvance() {
    _autoAdvanceHolds++;
    if (!_disposed && _autoAdvanceHolds == 1) unawaited(_applyNativeLoopMode());

    var released = false;
    return () {
      if (released) return;
      released = true;
      _autoAdvanceHolds--;
      if (!_disposed && _autoAdvanceHolds == 0) {
        unawaited(_applyNativeLoopMode());
      }
    };
  }

  /// Applies edited metadata to queued copies of the track.
  void updateTrackMetadata(Track updated) {
    if (_disposed) return;
    _latest[updated.id] = updated;
    _queueMetadataChanged = true;
    _publish();
  }

  // ---------------------------------------------------------------------------
  // Sleep timer
  // ---------------------------------------------------------------------------

  SleepTimerMode _sleepMode = SleepTimerMode.off;
  DateTime? _sleepDeadline;
  Timer? _sleepTimer;
  Timer? _sleepTicker;
  StreamSubscription<Duration>? _sleepPositionSub;

  /// Duration mode pauses after a fixed time; end-of-track pauses when the
  /// current song ends. Pausing keeps the timer; stop clears it.
  void setSleepTimer(SleepTimerMode mode, {Duration? duration}) {
    if (_disposed) return;
    _clearSleepTimer(publish: false);

    switch (mode) {
      case SleepTimerMode.off:
        break;
      case SleepTimerMode.duration:
        final length = duration ?? const Duration(minutes: 30);
        if (length <= Duration.zero) break;
        _sleepMode = SleepTimerMode.duration;
        _sleepDeadline = DateTime.now().add(length);
        _sleepTimer = Timer(length, _fireSleepTimer);
      case SleepTimerMode.endOfTrack:
        if (nowPlaying.value == null) break;
        _sleepMode = SleepTimerMode.endOfTrack;
        _sleepPositionSub = positionStream.listen((position) {
          if (_disposed) return;
          final total = _player.duration;
          if (total == null || !_player.playing) return;
          if (total - position <= const Duration(milliseconds: 300)) {
            _fireSleepTimer();
          }
        });
    }

    if (_sleepMode != SleepTimerMode.off) {
      _sleepTicker = Timer.periodic(
        const Duration(seconds: 1),
        (_) => _publishSleepTimer(),
      );
    }
    _publishSleepTimer();
  }

  void _fireSleepTimer() {
    if (_disposed || _sleepMode == SleepTimerMode.off) return;
    _clearSleepTimer();
    unawaited(pause());
  }

  void _clearSleepTimer({bool publish = true}) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTicker?.cancel();
    _sleepTicker = null;
    unawaited(_sleepPositionSub?.cancel());
    _sleepPositionSub = null;
    _sleepMode = SleepTimerMode.off;
    _sleepDeadline = null;
    if (publish && !_disposed) _publishSleepTimer();
  }

  void _publishSleepTimer() {
    if (_disposed) return;
    var remaining = Duration.zero;
    switch (_sleepMode) {
      case SleepTimerMode.off:
        break;
      case SleepTimerMode.duration:
        final deadline = _sleepDeadline;
        if (deadline != null) remaining = deadline.difference(DateTime.now());
      case SleepTimerMode.endOfTrack:
        final id = nowPlaying.value?.id;
        final end = id == null ? null : TrimStore.of(id)?.end;
        final total = end ?? _player.duration ?? durationNotifier.value;
        remaining = total - _player.position;
    }
    sleepTimerNotifier.value = SleepTimerState(
      mode: _sleepMode,
      remaining: remaining.isNegative ? Duration.zero : remaining,
    );
  }

  /// Test-only teardown.
  @visibleForTesting
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    ++_selection;
    _idleTimer?.cancel();
    _stuckTimer?.cancel();
    _sessionSaveTimer?.cancel();
    _progressSaveTimer?.cancel();
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTicker?.cancel();
    _sleepTicker = null;
    await _sleepPositionSub?.cancel();
    _sleepPositionSub = null;
    _sleepMode = SleepTimerMode.off;
    _sleepDeadline = null;
    for (final sub in _subs) {
      await sub.cancel();
    }
    _subs.clear();
    nowPlaying.dispose();
    playingNotifier.dispose();
    durationNotifier.dispose();
    queueNotifier.dispose();
    preparing.dispose();
    sleepTimerNotifier.dispose();
    normalizeVolume.dispose();
    appGain.dispose();
    await _messages.close();
    await _positions.close();
  }
}

/// A shuffle that stays as it was dealt until asked to deal again.
class _SteadyShuffleOrder extends ja.DefaultShuffleOrder {
  _SteadyShuffleOrder([this._restored]);

  List<int>? _restored;
  bool steady = false;
  int? insertionRank;

  @override
  void insert(int index, int count) {
    final restored = _restored;
    _restored = null;
    if (restored != null && restored.length == count && indices.isEmpty) {
      indices.addAll(restored);
      steady = true;
      return;
    }
    super.insert(index, count);
    final rank = insertionRank;
    if (rank != null && count == 1) {
      indices.remove(index);
      indices.insert(rank, index);
    }
  }

  @override
  void shuffle({int? initialIndex}) {
    if (steady && indices.isNotEmpty) return;
    super.shuffle(initialIndex: initialIndex);
  }
}
