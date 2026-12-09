import 'package:flutter/material.dart';

import '../models/track.dart';
import '../services/accompaniment.dart';
import '../services/bilibili_sdk.dart';
import '../services/lyrics_engine.dart';
import '../services/track_credit.dart';
import '../theme/app_theme.dart';
import '../utils/cover_picker.dart';
import 'cached_cover_image.dart';
import 'sheet.dart';

/// Picks artwork for the song that opened the sheet.
class TrackCoverSheet extends StatefulWidget {
  const TrackCoverSheet({super.key, required this.track});

  final Track track;

  static Future<String?> pick(BuildContext context, Track track) {
    return showAppSheet<String>(
      context,
      builder: (_) => TrackCoverSheet(track: track),
    );
  }

  @override
  State<TrackCoverSheet> createState() => _TrackCoverSheetState();
}

class _TrackCoverSheetState extends State<TrackCoverSheet> {
  bool get _hasVideo => !widget.track.isLocal && widget.track.bvid.isNotEmpty;
  late Future<String> _video = _loadVideo();
  late Future<List<AlbumCover>?> _albums = _loadAlbums();
  bool _picking = false;
  bool _galleryFailed = false;

  Future<String> _loadVideo() async {
    final track = widget.track;
    final host = Uri.tryParse(track.coverUrl)?.host ?? '';
    if (host.endsWith('.hdslb.com') || host.endsWith('.biliimg.com')) {
      return track.coverUrl;
    }
    final parts = await BilibiliSdk.fetchVideoInfo(track.bvid);
    return parts.isEmpty ? '' : parts.first.coverUrl;
  }

  Future<List<AlbumCover>?> _loadAlbums() {
    final track = widget.track;
    var title = track.title;
    var artist = TrackCredit.artistOf(track);
    if (_hasVideo && !track.isNamed) {
      final parsed = LyricsEngine.cleanTitle(track.partTitle ?? track.rawTitle);
      title = parsed['songTitle'] ?? title;
      artist = parsed['artist'] ?? '';
    }
    return LyricsEngine.searchAlbumCovers(
      title,
      artist: Accompaniment.isCredit(artist) ? '' : artist,
    );
  }

  Future<void> _choosePhoto() async {
    setState(() {
      _picking = true;
      _galleryFailed = false;
    });
    var failed = false;
    final path = await pickCoverImage('cover', onError: () => failed = true);
    if (!mounted) return;
    if (path != null && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context, path);
    } else {
      setState(() {
        _picking = false;
        _galleryFailed = failed;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SheetTitle('封面选项'),
        if (_hasVideo)
          FutureBuilder<String>(
            future: _video,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const _CoverStatus('正在读取视频封面…');
              }
              final url = snapshot.data;
              if (url == null || url.isEmpty) {
                return SheetAction(
                  icon: Icons.refresh_rounded,
                  label: '重新读取视频封面',
                  onTap: _picking
                      ? null
                      : () => setState(() => _video = _loadVideo()),
                );
              }
              return _choice(url, '视频原封面');
            },
          ),
        SheetAction(
          icon: Icons.photo_library_outlined,
          label: _picking ? '正在选择图片…' : '从相册或文件选择',
          onTap: _picking ? null : _choosePhoto,
        ),
        if (_galleryFailed) const _CoverStatus('无法读取图片，请重试'),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
          child: Semantics(
            header: true,
            child: const Text('匹配封面', style: AppTypography.headline),
          ),
        ),
        FutureBuilder<List<AlbumCover>?>(
          future: _albums,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const _CoverStatus('正在查找封面…');
            }
            final results = snapshot.data;
            if (results == null) {
              return SheetAction(
                icon: Icons.refresh_rounded,
                label: '重新查找匹配封面',
                onTap: _picking
                    ? null
                    : () => setState(() => _albums = _loadAlbums()),
              );
            }
            if (results.isEmpty) return const _CoverStatus('暂无匹配封面');
            return Column(
              children: [
                for (final result in results)
                  _choice(result.url, result.title, subtitle: result.artist),
              ],
            );
          },
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  Widget _choice(String url, String title, {String subtitle = ''}) {
    final selected = url == widget.track.coverUrl;
    return ListTile(
      minTileHeight: 56,
      contentPadding: const EdgeInsets.symmetric(horizontal: 20),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: CachedCoverImage(url: url, width: 42, height: 42),
      ),
      title: Text(title,
          style: AppTypography.body,
          maxLines: 1,
          overflow: TextOverflow.ellipsis),
      subtitle: subtitle.isEmpty
          ? null
          : Text(subtitle,
              style: AppTypography.caption,
              maxLines: 1,
              overflow: TextOverflow.ellipsis),
      selected: selected,
      trailing: selected
          ? const Icon(Icons.check_rounded, color: AppColors.accent)
          : null,
      onTap: _picking ? null : () => Navigator.pop(context, url),
    );
  }
}

class _CoverStatus extends StatelessWidget {
  const _CoverStatus(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      child: Semantics(
        liveRegion: true,
        child: Text(label, style: AppTypography.bodyMedium),
      ),
    );
  }
}
