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

  /// Songs that can play now. The buttons are hidden when [showActions] is
  /// false and disabled when this is empty.
  final List<Track> playable;
  final int count;
  final bool showActions;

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
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 18),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppRadius.xl),
          border: Border.all(color: AppColors.hairline),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [AppColors.indigoSurface, AppColors.backgroundElevated],
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: LayoutBuilder(builder: (context, constraints) {
            final artworkSize = (constraints.maxWidth * .32).clamp(60.0, 144.0);
            final radius = BorderRadius.circular(
              round ? artworkSize / 2 : AppRadius.md,
            );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    ClipRRect(
                      borderRadius: radius,
                      child: coverUrl.isNotEmpty
                          ? CachedCoverImage(
                              url: coverUrl,
                              width: artworkSize,
                              height: artworkSize)
                          : SizedBox.square(
                              dimension: artworkSize,
                              child: ColoredBox(
                                color: AppColors.surfaceRaised,
                                child: Icon(placeholder,
                                    size: artworkSize * .45,
                                    color: placeholderColor),
                              ),
                            ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Semantics(
                            header: true,
                            child: Text(title,
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                                style: AppTypography.titleLarge),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            playable.length == count
                                ? '$count 首'
                                : '$count 首 · ${playable.length} 首可离线播放',
                            style: AppTypography.bodyMedium,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (showActions && count > 0) ...[
                  const SizedBox(height: 16),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 400),
                    child: Row(
                      children: [
                        Expanded(
                          child: PrimaryButton(
                            icon: Icons.play_arrow_rounded,
                            label: '播放',
                            onPressed: playable.isEmpty
                                ? null
                                : () => playCollection(playable),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: PrimaryButton(
                            icon: Icons.shuffle_rounded,
                            label: '随机',
                            secondary: true,
                            onPressed: playable.isEmpty
                                ? null
                                : () => playCollection(playable, shuffle: true),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            );
          }),
        ),
      ),
    );
  }
}
