import 'package:flutter/material.dart';

import '../app/app_services.dart';
import '../models/track.dart';
import '../services/bilibili_sdk.dart';
import '../services/database_service.dart';
import '../services/lyrics_engine.dart';
import '../services/track_credit.dart';
import '../services/track_naming.dart';
import '../theme/app_theme.dart';
import '../theme/haptics.dart';
import '../utils/cover_picker.dart';
import 'cached_cover_image.dart';
import 'sheet.dart';

/// Edits a song's name, artist and cover.
///
/// The sheet belongs to the track it was opened for: saving applies to that
/// song even if playback has moved on underneath.
class TrackInfoSheet extends StatefulWidget {
  final Track track;

  const TrackInfoSheet({super.key, required this.track});

  static Future<void> show(BuildContext context, Track track) {
    return showAppSheet<void>(
      context,
      builder: (_) => TrackInfoSheet(track: track),
    );
  }

  @override
  State<TrackInfoSheet> createState() => _TrackInfoSheetState();
}

class _TrackInfoSheetState extends State<TrackInfoSheet> {
  late final TextEditingController _title =
      TextEditingController(text: widget.track.title);
  late final TextEditingController _artist =
      TextEditingController(text: TrackCredit.artistOf(widget.track));
  late String _cover = widget.track.coverUrl;

  bool _identifying = false;
  bool _pickingCover = false;
  bool _saving = false;
  int _opToken = 0;
  String? _notice;

  bool get _busy => _identifying || _pickingCover || _saving;

  @override
  void dispose() {
    ++_opToken;
    _title.dispose();
    _artist.dispose();
    super.dispose();
  }

  Future<void> _pickCover(int token) async {
    final path = await pickCoverImage('cover');
    if (path != null && mounted && token == _opToken) {
      setState(() => _cover = path);
    }
  }

  /// Whether [url] is a Bilibili image: the video's own cover.
  static bool _fromBilibili(String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    return host.contains('hdslb.com') || host.contains('biliimg.com');
  }

  /// A cover that is not the video's own (release artwork, a picked image)
  /// can also be put back to the video's.
  Future<void> _changeCover() async {
    if (_busy) return;
    final token = ++_opToken;
    setState(() {
      _pickingCover = true;
      _notice = null;
    });
    try {
      final track = widget.track;
      if (track.isLocal || track.bvid.isEmpty || _fromBilibili(_cover)) {
        await _pickCover(token);
        return;
      }
      Haptics.selection();
      final useVideo = await showAppSheet<bool>(
        context,
        builder: (sheet) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SheetAction(
              icon: Icons.photo_library_outlined,
              label: '从相册选择',
              onTap: () => Navigator.pop(sheet, false),
            ),
            SheetAction(
              icon: Icons.smart_display_outlined,
              label: '使用视频封面',
              onTap: () => Navigator.pop(sheet, true),
            ),
          ],
        ),
      );
      if (useVideo == null || !mounted || token != _opToken) return;
      if (!useVideo) {
        await _pickCover(token);
        return;
      }
      var cover = '';
      try {
        cover = (await BilibiliSdk.fetchVideoHints(track.bvid, cid: track.cid))
            .cover;
      } catch (error) {
        debugPrint('Video cover lookup failed: $error');
      }
      if (!mounted || token != _opToken) return;
      if (cover.isEmpty) {
        setState(() => _notice = '没有取到视频封面');
        return;
      }
      setState(() {
        _cover = cover;
        _notice = null;
      });
    } finally {
      if (mounted && token == _opToken) {
        setState(() => _pickingCover = false);
      }
    }
  }

  /// Always works from the original video title, so tapping again after an
  /// edit gives the same answer rather than re-parsing the edit.
  Future<void> _identify() async {
    if (_busy) return;
    final token = ++_opToken;
    Haptics.selection();
    setState(() {
      _identifying = true;
      _notice = null;
    });
    SongIdentity? found;
    try {
      found = await TrackNaming.identify(widget.track);
    } catch (error) {
      debugPrint('Identify failed: $error');
    }
    if (!mounted || token != _opToken) return;
    setState(() => _identifying = false);
    if (found == null) {
      // Said in the sheet itself: a snack bar would sit underneath it.
      setState(() => _notice = '没有匹配到这首歌');
      return;
    }
    _title.text = found.title;
    _artist.text = found.artist;
    final cover = found.coverUrl;
    if (cover != null) setState(() => _cover = cover);
  }

  Future<void> _save() async {
    if (_busy) return;
    final title = _title.text.trim();
    if (title.isEmpty) {
      setState(() => _notice = '请输入歌名');
      return;
    }
    final artist = _artist.text.trim();
    final track = widget.track;
    if (title == track.title &&
        artist == TrackCredit.artistOf(track) &&
        _cover == track.coverUrl) {
      Navigator.pop(context);
      return;
    }

    final token = ++_opToken;
    setState(() {
      _saving = true;
      _notice = null;
    });
    // A new cover alone does not make the video title the listener's own
    // name for the song: it stays open to automatic matching.
    final coverOnly = !track.isNamed &&
        title == track.title &&
        artist == TrackCredit.artistOf(track);
    try {
      final latest = coverOnly
          ? (await DatabaseService.downloadedTrack(track.id)) ?? track
          : track;
      if (!mounted || token != _opToken) return;
      final updated = coverOnly
          ? latest.copyWith(coverUrl: _cover)
          : track.copyWith(
              title: title,
              uploader: artist.isEmpty ? TrackCredit.artistOf(track) : artist,
              coverUrl: _cover,
              named: true,
              partName: track.partTitle,
              // The listener's own answer: the matcher never revisits it.
              matcher: 0,
              rawUploader: track.isNamed ? null : track.uploader,
            );
      await DatabaseService.updateTrackMetadata(updated);
      AppServices.instance.handler.updateTrackMetadata(updated);
      if (mounted && token == _opToken) Navigator.pop(context);
    } catch (error, stack) {
      debugPrint('Metadata save failed: $error\n$stack');
      if (!mounted || token != _opToken) return;
      setState(() {
        _saving = false;
        _notice = '保存失败，请重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final raw = widget.track.rawTitle;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                button: true,
                label: '更换封面',
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.md),
                  child: SizedBox(
                    width: 104,
                    height: 104,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        CachedCoverImage(
                          url: _cover,
                          width: 104,
                          height: 104,
                        ),
                        Align(
                          alignment: Alignment.bottomRight,
                          child: Container(
                            margin: const EdgeInsets.all(6),
                            padding: const EdgeInsets.all(5),
                            decoration: const BoxDecoration(
                              color: AppColors.black55,
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(Icons.photo_camera_outlined,
                                color: AppColors.textPrimary, size: 15),
                          ),
                        ),
                        Material(
                          type: MaterialType.transparency,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(AppRadius.md),
                            onTap: _busy ? null : _changeCover,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  children: [
                    _field(_title, '歌名'),
                    const SizedBox(height: 8),
                    _field(_artist, '歌手'),
                  ],
                ),
              ),
            ],
          ),
          if (raw.isNotEmpty) ...[
            const SizedBox(height: 14),
            Material(
              color: AppColors.fieldFill,
              borderRadius: BorderRadius.circular(AppRadius.md),
              child: InkWell(
                borderRadius: BorderRadius.circular(AppRadius.md),
                onTap: _busy ? null : _identify,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 10, 12, 10),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            raw,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.caption.copyWith(fontSize: 13),
                          ),
                        ),
                        const SizedBox(width: 12),
                        if (_identifying)
                          const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        else
                          const Icon(Icons.auto_awesome_rounded,
                              color: AppColors.accent, size: 18),
                        const SizedBox(width: 6),
                        Text(
                          '匹配',
                          style: AppTypography.bodyMedium
                              .copyWith(color: AppColors.accent),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
          if (_notice != null) ...[
            const SizedBox(height: 12),
            Text(
              _notice!,
              textAlign: TextAlign.center,
              style: AppTypography.caption,
            ),
          ],
          const SizedBox(height: 18),
          PrimaryButton(label: '保存', onPressed: _busy ? null : _save),
        ],
      ),
    );
  }

  Widget _field(TextEditingController controller, String hint) {
    return TextField(
      controller: controller,
      style: AppTypography.body,
      textInputAction: TextInputAction.done,
      decoration: InputDecoration(
        isDense: true,
        hintText: hint,
        hintStyle: AppTypography.body.copyWith(color: AppColors.textFaint),
        filled: true,
        fillColor: AppColors.fieldFill,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: BorderSide.none,
        ),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      ),
    );
  }
}
