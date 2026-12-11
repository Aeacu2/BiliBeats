# BiliBeats

A Bilibili audio player in Flutter (Android first; iOS, macOS build too). Songs are
downloaded to disk and always played from local files. One user, sideloaded builds.

- Dart package `bilibeats`; Android/Apple id `com.bilibeats.app`; display name BiliBeats.
- On-disk file names still start with `bilibeat_` (`bilibeat_downloaded.json`,
  `bilibeat_audio/`…). They are data, not branding — do not rename them.
- UI copy is Simplified Chinese. Code, comments and commit messages are English.

## Commands

Flutter is at `~/flutter/bin` and is not on PATH in non-interactive shells.

```bash
export PATH="$HOME/flutter/bin:$PATH"
flutter analyze                 # must stay at "No issues found"
dart format lib test            # CI fails on unformatted code
flutter test                    # ~1.5 min; tests tagged `live` query NetEase/Bilibili for real
flutter test test/render_screens.dart test/render_account_screens.dart --update-goldens   # PNGs in build/screens/
tool/build_release.sh [ios|all] # obfuscated release; needs JDK 21+
tool/release.sh patch "note"    # bump version + CHANGELOG + commit + tag (no build)
```

Look at the rendered PNGs before calling a layout change done. In those renders the
library switch labels show as boxes (an artefact of the test font, not a bug).

## Layout

```
lib/
  main.dart                 audio_service init, AppServices, restore session
  app/                      AppShell (search bar + home/search + docked player),
                            AppServices (singletons), playback_actions (row-tap contract)
  screens/                  home_page, search_view, now_playing_page, playlist_page,
                            artist_page, settings_sheet
  widgets/                  song_tile (the one song row), mini_player, sheets, lyrics_view…
  state/                    LibraryController, LyricsController, search/recommendation controllers
  services/                 audio_player_handler (playback), audio_download_service,
                            download_manager, store_files (JSON files), database_service
                            (the library), prefs, search_history, local_songs, bilibili_sdk,
                            lyrics_engine (title parsing, song matching, lyric providers),
                            song_reader (the on-device model), song_judge (rules + model),
                            lyric_library (Kugou and QQ Music: search, lyrics),
                            lyrics_store, track_naming, track_credit,
                            library_transfer (the library as text, to another device),
                            trim_store (per-song start/end cuts), audio_folder,
                            bili_account, subtitle_match
  models/  theme/  utils/
test/                       *_test.dart; fake_audio_player + audio_test_harness for playback;
                            tools/ holds harnesses run by hand (rule replay, model parity)
tool/song_model/            the song model: data, training, export (Python)
docs/archive/               old review notes and a superseded feature list — history only
```

## How it fits together

- **Playback has one source of truth.** The queue lives in the native player; the UI
  reads `handler.nowPlaying / queueNotifier / playingNotifier`. Nothing in Dart tracks
  "the current song" separately. Only downloaded tracks enter the queue; a track that
  needs downloading is fetched first while the current one keeps playing
  (`handler.preparing`).
- **Persistence is whole-file JSON** in the documents directory, one file per store,
  read and written only through `StoreFiles` (versioned envelope; one write queue,
  temp file + rename; an unreadable file is set aside, never overwritten; a write
  still waiting is replaced by a newer one for the same file, so pass the whole file).
  `DatabaseService` is the library (downloads, history, play counts, playlists);
  `Prefs`, `SearchHistory`, `LyricsStore`, `TrimStore`, `BiliAccountStore` are their
  own stores. Screens do not read `DatabaseService` directly; they listen to
  `LibraryController`. Playlists live in `bilibeat_playlists2.json`, a song written as
  its id where it is exactly the download list's copy, else in full (a deleted
  download is rewritten in full into its playlists *before* the list drops it). The
  older `bilibeat_playlists.json` is never written: it is what an older build reads,
  and if one changes it, it is newer and moved over again.
- **`Track` identity is `bvid_p<page>`**; equality is by id, so use `TrackNotifier`
  (not `ValueNotifier<Track>`) where an edited copy must notify.
- **Song vs. video.** `rawTitle` is the video title and never changes. `title`/`uploader`
  start as the video's and become the song's once `Track.isNamed` (the `named` flag, set
  by 编辑信息 or by automatic matching). Always show the artist through
  `TrackCredit.artistOf` — never `track.uploader` directly. Parts of a multi-part video
  are titled `"<video> - P3: <part>"`; `Track.partTitle` extracts the part.
- **Matching (设置 → 自动匹配歌曲信息).** `TrackNaming` asks `LyricsEngine.identify`,
  which searches NetEase for structural readings of the title and accepts a song only
  with evidence: artist in the title/uploader, matching length, or a title that
  isolates the name. Compilations and anything over 15 minutes are never one song.
  Evidence also comes from Bilibili (`BilibiliSdk.fetchVideoHints`: tags, description,
  zone) — on a cover the tags name the original singer, so they confirm the song but
  not who is heard — and from the singer's NetEase catalogue.
  First of all, though, it uses the song Bilibili itself recognised in the audio
  (`VideoHints.musicTitle`, the "发现《…》" card): when the title or a tag names that
  song too, that is the song, and only who performs it is left to work out
  (`LyricsEngine._performers`: singers the title names, against the song's own
  artists — a cover, a duet, or the UP主's version). Recognised music the video does
  not name is only its backing track and is ignored. Named artists in the
  library feed the offline parser (`LyricsEngine.knownArtists`). `Track.matcher` records
  who named a song (0 = the listener, else `TrackNaming.matcher`): raise that constant
  when matching improves and older automatic answers are re-checked on next play.
  **A second reader.** `SongReader` (services/song_reader.dart) is a fine-tuned
  mmBERT-small run in plain Dart, off the UI isolate (`SongReaderService`; the
  weights are in `assets/song_model/`, not in git — see its README). It reads
  the same video and says song / performers / not a song, each a span of its
  input. `SongJudge` settles the two: the catalogue's answer where the model
  reads the same, the model's where it is sure alone (`SongJudge.sure`);
  where they agree on the song but not on who sings it, the song alone is
  named and the artist stays the UP主 (the song is right 57 times in 62 there,
  neither singer one time in three); otherwise no name. Without the asset, naming is the rules alone. Training,
  measuring and exporting are in `tool/song_model/` (README there): measure a
  matching change on its 800-video hold-out, not only on the 周深 fixture —
  the rules were tuned on the fixture and score 100% on it whatever they do
  elsewhere. `test/tools/rules_dump.dart` replays a labelled set through the
  rules against cached NetEase answers in seconds.
  (Both fixtures below are real videos' metadata: on the developer's machine
  only, not in the repository; the tests that read them skip without them.)
  The title corpus for the offline parser is `test/fixtures/real_bilibili_titles.json`;
  `test/fixtures/zhoushen_videos.json` is 126 surveyed videos with their tags, recognised
  music and hand-checked answers, replayed by `recognition_live_test.dart`. Check a
  matching change against it before believing it.
- **Backing tracks (伴奏).** `Accompaniment` reads a video title (伴奏, 消音, 去人声,
  off vocal… but not 无伴奏/去伴奏/消伴奏, which are the voice alone). A backing track
  is credited to the artist 伴奏 (`TrackCredit.artistOf` already, before naming; the
  matcher names it the song, credited 伴奏), so it gathers under 伴奏 among the artists
  and stays out of the singers' lists. 伴奏 is not a singer: lyrics read the singer
  from the video title instead, and it is neither taught to the title parser nor a
  recommendation artist. The listener can edit the credit away like any other.
- **Downloads** retry for about three minutes (`AudioDownloadService.retryDelays`,
  fresh link each time, resuming the `.part`); tests run with no retries
  (`test/flutter_test_config.dart`). Naming starts when a download does
  (`TrackNaming.prepare`) and is applied when the song lands, if it is unchanged.
- **Lyrics.** `LyricsController` follows the playing track. Lyrics the listener chose,
  pasted or calibrated are pinned in `LyricsStore` and never overwritten automatically.
  Sources, in order, for a song whose singer is known: Kugou (timed word by
  word — `LyricLine.words`, which `LyricsView` fills as the line is sung; where
  its lyrics are foreign and untranslated, NetEase's translated ones win),
  NetEase, QQ Music, LRCLIB. A library recording must carry the song's exact
  name and the singer, and the one nearest the video's length is taken.
  Whether a song is *listed* by Kugou or QQ says nothing about whether we
  named it right (measured on the hold-out: covers are listed under the
  original singer, the UP主's own version under nobody) — do not use it as
  evidence for matching.
- **Moving a library.** 设置 → 导出/导入资料库 (`LibraryTransfer`): the songs
  (video, part, the name they were given) and playlists as one sealed line of
  text on the clipboard. Importing only adds; downloads run two at a time and
  the queue (`bilibeat_import.json`) survives a restart.

- **Play counts and trims.** The handler counts a listen once half the song (at most
  four minutes) has really been heard (`PlayStat`, `bilibeat_plays.json`); 排序 →
  最常播放 / 很久没听 and recommendations read them. A trim (`TrimStore`,
  `bilibeat_trims.json`) is applied by seeking, not by clipping the source, so
  positions — and lyric timing — stay the file's.
- **Bilibili account and subtitles.** 设置 → 哔哩哔哩账号: in-app login page on
  Android (the WebView's HttpOnly session cookie is read natively, channel
  `bilibeats/account`) or a QR code. `BiliAccountStore` keeps the cookies in
  `bilibeat_private/bilibeat_account.json` (a folder iOS leaves out of backups); they are sent only for what needs an account —
  subtitles, favourites, and watch history. Favourites are previewed before
  importing (`FavoriteScan`, `FavoriteImportSheet`): title-based preselection,
  all videos visible, optional part expansion, download and taste opt-ins.
  `BiliFavorites` links folders by account/folder IDs to local playlists in
  `biliFavoriteSources`; imports only add. `ImportDownloadQueue` owns the shared
  persistent download queue (pause/resume/cancel/retry in download management).
  History recommendations are opt-in per account, scan at most four pages,
  ignore accidental starts, and do not permanently exclude watched videos.
  Login changes invalidate account-specific requests and caches, refresh the
  current song, and preserve manual lyric choices. API code -101 expires the
  matching login without invalidating a newer session. Subtitles (`BilibiliSdk.fetchSubtitles`, none without a
  login) are compared with lyrics in `SubtitleMatcher`: a match confirms the song,
  never the singer, and a poor match is no evidence against (recognition mishears
  singing). Uses: naming where the two readers could not settle a video
  (`TrackNaming._heardIn`), shifting automatic lyrics onto the video's clock, lyrics
  of last resort (source `bilibili`), and a suggested trim. The thresholds in
  `SubtitleMatch` are guesses until `tool/song_model/subtitles.py` has measured them.
- **Songs from the phone.** 设置 → 导入本地歌曲 (Android), or any audio file opened
  with / shared to BiliBeats (`MainActivity` is `singleTask` so it reaches the running
  player). `LocalAudio.kt` copies the file into the audio folder as `incoming_*.part`
  and reads its tags; `LocalSongs` keeps it as a download named `local_<sha1>`
  (`Track.isLocal`, empty `bvid`), named from its tags or `歌手 - 歌名` file name and
  never re-matched. Its file is its only copy: nothing can download it again, it is
  not exported by 导出资料库, and it seeds no recommendations. It is stored as
  `audio_<id>.m4a` whatever its format — ExoPlayer and the Files provider go by content.
- **Audio files.** On Android, `AudioFilesProvider` (Kotlin) shows the downloaded
  songs read-only in the system Files app as "BiliBeats", named after the songs;
  设置 → 音频文件 opens it. The files themselves stay in private storage.

## UI conventions

- Dark only. Colours, radii and type come from `theme/app_theme.dart`; motion from
  `theme/motion.dart`. No new hard-coded colours.
- Prefer the restrained 0.3.9/0.3.11 look. Keep 封面 and 歌词 as plain tabs at the
  top of the player, with cover choices in the cover view's options. Omit the
  redundant 正在播放 caption.
- Bring significant design, workflow, or architecture changes to the user for
  approval before implementation. Raise the opportunity and its trade-offs.
- As little text and as few visible controls as possible; secondary features live in a
  bottom sheet (`showAppSheet`, `SheetAction`, `PrimaryButton` in `widgets/sheet.dart`).
- Every list draws songs with `SongTile` and handles taps with `openTrack`.
- Touch targets are at least 48 pt; keep tooltips on icon-only buttons (tests and
  screen readers find controls by them). A glyph sits in the middle of its touch
  area: to line one up with a margin, move the target (let it reach into the
  gutter), never `alignment:` the glyph to an edge. `touch_targets_test.dart`
  checks every tooltip'd control on the player and home screens.
- Choices (sort order and the like) go in a sheet, not a popup menu.
- Player page spacing is computed in `_Spacing` (now_playing_page.dart): spare height is
  shared between the artwork and the control rows rather than left at one end.

## Gotchas

- Widget tests run on a fake clock: real IO and isolates (`compute`) only complete inside
  `tester.runAsync`. Load the library in `setUpAll` or `runAsync`, not in the test body.
- External HTTP is blocked in most tests (`useHermeticHttp`); the `live`-tagged files
  (`zhoushen_test.dart`, `recognition_live_test.dart`) use the real network on purpose
  and CI leaves them out.
- The Android keystore is `android/bilibeats-release.jks` (key alias `bilibeats`). An
  install is tied to the key inside, not to either name. It and
  `android/key.properties` are gitignored; never commit them.
- iOS has no CocoaPods — plugins integrate through Swift Package Manager.
- Release notes read like an Apple update note: formal, concise, no hype.
