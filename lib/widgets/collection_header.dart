import 'package:flutter/material.dart';

import '../app/playback_actions.dart';
import '../models/track.dart';
import '../theme/app_theme.dart';
import 'cached_cover_image.dart';
import 'sheet.dart';

/// The top of a collection page (a playlist, an artist): artwork, its name,
/// and the two ways to start it.
class CollectionHeader extends StatelessWidget {
  final String title;
  final String coverUrl;

  /// Shown when there is no artwork to use.
  final IconData placeholder;
  final Color placeholderColor;

  /// Artists get a portrait-like circle; playlists a rounded square.
  final bool round;

  /// Songs that can play now. Playback actions are shown when this is nonempty.
  final List<Track> playable;
  final int count;
  final bool showActions;
  final String? downloadLabel;
  final VoidCallback? onDownload;

  const CollectionHeader({
    super.key,
    required this.title,
    required this.coverUrl,
    required this.playable,
    required this.count,
    this.placeholder = Icons.queue_music_rounded,
    this.placeholderColor = AppColors.textMuted,
    this.round = false,
    this.showActions = true,
    this.downloadLabel,
    this.onDownload,
  });

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final art = (size.shortestSide * 0.39).clamp(96.0, 176.0);
    final radius = BorderRadius.circular(round ? art / 2 : AppRadius.lg);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 14),
      child: Column(
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: radius,
              boxShadow: const [
                BoxShadow(
                  color: AppColors.black50,
                  blurRadius: 36,
                  spreadRadius: -10,
                  offset: Offset(0, 18),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: radius,
              child: coverUrl.isNotEmpty
                  ? CachedCoverImage(url: coverUrl, width: art, height: art)
                  : SizedBox(
                      width: art,
                      height: art,
                      child: ColoredBox(
                        color: AppColors.fieldFill,
                        child: Icon(placeholder,
                            size: 56, color: placeholderColor),
                      ),
                    ),
            ),
          ),
          const SizedBox(height: 18),
          Semantics(
            header: true,
            child: Text(
              title,
              maxLines: 2,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.titleLarge,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            playable.length == count
                ? '$count 首'
                : '$count 首 · ${playable.length} 首可离线播放',
            textAlign: TextAlign.center,
            style: AppTypography.caption.copyWith(fontSize: 13),
          ),
          if (showActions && playable.isNotEmpty) ...[
            const SizedBox(height: 18),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: Row(
                children: [
                  Expanded(
                    child: PrimaryButton(
                      icon: Icons.play_arrow_rounded,
                      label: '播放',
                      onPressed: () => playCollection(playable),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: PrimaryButton(
                      icon: Icons.shuffle_rounded,
                      label: '随机',
                      secondary: true,
                      onPressed: () => playCollection(playable, shuffle: true),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (showActions && downloadLabel != null) ...[
            SizedBox(height: playable.isEmpty ? 18 : 10),
            if (playable.isEmpty)
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 400),
                child: PrimaryButton(
                  icon: Icons.download_rounded,
                  label: downloadLabel!,
                  onPressed: onDownload,
                ),
              )
            else
              TextButton.icon(
                icon: const Icon(Icons.download_rounded, size: 18),
                label: Text(downloadLabel!),
                onPressed: onDownload,
              ),
          ],
        ],
      ),
    );
  }
}
