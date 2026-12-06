import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../app/app_services.dart';
import '../app/playback_actions.dart';
import '../models/playlist.dart';
import '../models/track.dart';
import '../services/background_protection.dart';
import '../state/library_controller.dart';
import '../theme/app_theme.dart';
import '../theme/haptics.dart';
import '../theme/motion.dart';
import '../widgets/cached_cover_image.dart';
import '../widgets/empty_state.dart';
import '../widgets/sheet.dart';
import '../widgets/song_tile.dart';
import 'artist_page.dart';
import 'playlist_page.dart';
import '../services/prefs.dart';

/// Home: your music.
///
/// What you played lately across the top, then the library through one of
/// three lenses — 歌曲, 歌单, 歌手 — switched in place by a full-width
/// switch that stays pinned under the search bar. Each lens carries its own
/// actions inside its content (play / shuffle / sort above the songs, a
/// 新建 tile among the playlists), so the switch looks the same in all
/// three. Finding and downloading new music lives in the search bar above.
class HomePage extends StatefulWidget {
  /// Puts the cursor in the search bar (the empty library's way forward).
  final VoidCallback onSearch;

  const HomePage({super.key, required this.onSearch});

  @override
  State<HomePage> createState() => _HomePageState();
}

enum _Lens { songs, playlists, artists }

class _HomePageState extends State<HomePage>
    with SingleTickerProviderStateMixin {
  LibraryController get _library => AppServices.instance.library;

  _Lens _lens = _Lens.songs;

  late final AnimationController _lensFade = AnimationController(
    vsync: this,
    value: 1.0,
    duration: AppMotion.fast,
  );
  late final CurvedAnimation _lensOpacity = CurvedAnimation(
    parent: _lensFade,
    curve: AppMotion.standard,
  );

  /// Android only: shown until background protection is on or dismissed.
  bool _showProtectionHint = false;

  @override
  void initState() {
    super.initState();
    unawaited(_checkProtection());
  }

  @override
  void dispose() {
    _lensOpacity.dispose();
    _lensFade.dispose();
    super.dispose();
  }

  Future<void> _checkProtection() async {
    if (!BackgroundProtection.supported) return;
    if (await Prefs.get('protectionHintDismissed') == true) {
      return;
    }
    final enabled = await BackgroundProtection.isEnabled();
    if (mounted && !enabled) setState(() => _showProtectionHint = true);
  }

  void _select(_Lens lens) {
    if (lens == _lens) return;
    Haptics.selection();
    setState(() => _lens = lens);
    if (AppMotion.reduceMotionOf(context)) {
      _lensFade.value = 1.0;
    } else {
      _lensFade.forward(from: 0.0);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _library,
      builder: (context, _) {
        return CustomScrollView(
          slivers: [
            if (_showProtectionHint)
              SliverToBoxAdapter(
                child: _ProtectionHint(
                  onEnable: () async {
                    await BackgroundProtection.request();
                    if (mounted) setState(() => _showProtectionHint = false);
                  },
                  onDismiss: () {
                    setState(() => _showProtectionHint = false);
                    Prefs.set('protectionHintDismissed', true);
                  },
                ),
              ),
            if (_library.recent.isNotEmpty)
              SliverToBoxAdapter(child: _RecentRail(tracks: _library.recent)),
            SliverPersistentHeader(
              pinned: true,
              delegate: _LensBar(lens: _lens, onSelect: _select),
            ),
            SliverFadeTransition(
              opacity: _lensOpacity,
              sliver: SliverMainAxisGroup(slivers: _lensBody(context)),
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 24)),
          ],
        );
      },
    );
  }

  List<Widget> _lensBody(BuildContext context) {
    switch (_lens) {
      case _Lens.songs:
        final songs = _library.sortedDownloaded;
        if (songs.isEmpty) {
          return [
            SliverToBoxAdapter(
              child: _library.loaded
                  ? _EmptyLibrary(onSearch: widget.onSearch)
                  : const EmptyState(
                      icon: Icons.library_music_outlined,
                      title: '正在读取资料库…',
                    ),
            ),
          ];
        }
        return [
          SliverToBoxAdapter(
            child: _SongActions(library: _library, songs: songs),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
            sliver: SliverFixedExtentList.builder(
              itemExtent: SongTile.extentOf(context),
              itemCount: songs.length,
              itemBuilder: (context, index) {
                final track = songs[index];
                return SongTile(
                  track: track,
                  queue: songs,
                  onTap: () => openTrack(context, track, queue: songs),
                );
              },
            ),
          ),
        ];

      case _Lens.playlists:
        final playlists = _library.playlists;
        // Keep creation near the top even after the library grows.
        final createAt = playlists.isEmpty ? 0 : 1;
        return [
          SliverToBoxAdapter(
            child: _CollectionLabel(
              title: '我的歌单',
              count: '${playlists.length} 个',
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
            sliver: _collectionGrid(
              maxWidth: 160,
              gap: 16,
              rowGap: 18,
              aspectRatio: 0.76,
              titleSize: 15,
              titleHeight: 1.4,
              itemCount: playlists.length + 1,
              itemBuilder: (context, index) => index == createAt
                  ? const _NewPlaylistCard()
                  : _PlaylistCard(
                      playlist: playlists[index < createAt ? index : index - 1],
                    ),
            ),
          ),
        ];

      case _Lens.artists:
        final artists = _library.artists;
        if (artists.isEmpty) {
          return const [
            SliverToBoxAdapter(
              child: EmptyState(
                icon: Icons.person_outline_rounded,
                title: '下载歌曲后，会按歌手自动归类',
              ),
            ),
          ];
        }
        return [
          SliverToBoxAdapter(
            child:
                _CollectionLabel(title: '我的歌手', count: '${artists.length} 位'),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
            sliver: _collectionGrid(
              maxWidth: 130,
              gap: 14,
              rowGap: 14,
              aspectRatio: 0.68,
              titleSize: 14,
              titleHeight: 1.35,
              itemCount: artists.length,
              itemBuilder: (context, index) =>
                  _ArtistCard(artist: artists[index]),
            ),
          ),
        ];
    }
  }

  Widget _collectionGrid({
    required double maxWidth,
    required double gap,
    required double rowGap,
    required double aspectRatio,
    required double titleSize,
    required double titleHeight,
    required int itemCount,
    required IndexedWidgetBuilder itemBuilder,
  }) {
    return SliverLayoutBuilder(builder: (context, constraints) {
      final width = constraints.crossAxisExtent;
      final columns = ((width + gap) / (maxWidth + gap)).ceil().clamp(1, 100);
      final itemWidth = (width - gap * (columns - 1)) / columns;
      final scale = MediaQuery.textScalerOf(context);
      final labels =
          8 + scale.scale(titleSize) * titleHeight + scale.scale(12) * 1.3;
      final height = (itemWidth + labels + 4).ceilToDouble();
      return SliverGrid.builder(
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          mainAxisSpacing: rowGap,
          crossAxisSpacing: gap,
          mainAxisExtent:
              height.clamp(itemWidth / aspectRatio, double.infinity),
        ),
        itemCount: itemCount,
        itemBuilder: itemBuilder,
      );
    });
  }
}

/// 歌曲 · 歌单 · 歌手 — one switch across the full width, pinned under the
/// search bar once scrolled to.
class _LensBar extends SliverPersistentHeaderDelegate {
  final _Lens lens;
  final ValueChanged<_Lens> onSelect;

  _LensBar({required this.lens, required this.onSelect});

  static const _tabs = {
    _Lens.songs: ('歌曲', Icons.music_note_rounded),
    _Lens.playlists: ('歌单', Icons.queue_music_rounded),
    _Lens.artists: ('歌手', Icons.person_outline_rounded),
  };

  static const double _height = 48;

  @override
  double get minExtent => _height + 16;

  @override
  double get maxExtent => _height + 16;

  @override
  bool shouldRebuild(covariant _LensBar old) => old.lens != lens;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlaps) {
    return ColoredBox(
      color: AppColors.background,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
        child: Material(
          color: AppColors.fieldFill,
          shape: const StadiumBorder(),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            children: [
              // The selected segment's pill slides between positions.
              AnimatedAlign(
                duration: AppMotion.durationOf(context, AppMotion.base),
                curve: AppMotion.standard,
                alignment: Alignment(lens.index - 1.0, 0),
                child: FractionallySizedBox(
                  widthFactor: 1 / _Lens.values.length,
                  heightFactor: 1,
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: AppColors.indigoSurface,
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                        border: Border.all(color: AppColors.hairlineStrong),
                      ),
                    ),
                  ),
                ),
              ),
              Row(
                children: [
                  for (final entry in _tabs.entries)
                    Expanded(
                      child: _LensLabel(
                        label: entry.value.$1,
                        icon: entry.value.$2,
                        selected: entry.key == lens,
                        onTap: () => onSelect(entry.key),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A pill border inset by [inset], so the segment's ink ripple matches
/// the sliding pill indicator while keeping the full 48 pt tap target.
class _InsetPillBorder extends StadiumBorder {
  final EdgeInsets inset;

  const _InsetPillBorder(this.inset);

  Rect _deflate(Rect rect) {
    final deflated = inset.deflateRect(rect);
    if (deflated.width >= 0 && deflated.height >= 0) return deflated;
    return Rect.fromCenter(
      center: rect.center,
      width: math.max(0.0, deflated.width),
      height: math.max(0.0, deflated.height),
    );
  }

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) =>
      super.getOuterPath(_deflate(rect), textDirection: textDirection);

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) =>
      super.getInnerPath(_deflate(rect), textDirection: textDirection);

  @override
  void paint(Canvas canvas, Rect rect, {TextDirection? textDirection}) =>
      super.paint(canvas, _deflate(rect), textDirection: textDirection);

  @override
  StadiumBorder scale(double t) => _InsetPillBorder(inset * t);

  @override
  bool operator ==(Object other) =>
      other is _InsetPillBorder && other.inset == inset && other.side == side;

  @override
  int get hashCode => Object.hash(inset, side);
}

class _LensLabel extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  const _LensLabel({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          customBorder: const _InsetPillBorder(EdgeInsets.all(4)),
          onTap: onTap,
          child: Center(
            child: AnimatedDefaultTextStyle(
              duration: AppMotion.durationOf(context, AppMotion.fast),
              curve: AppMotion.standard,
              style: DefaultTextStyle.of(context).style.merge(
                    AppTypography.headline.copyWith(
                      fontSize: 14,
                      color: selected ? AppColors.indigo : AppColors.textMuted,
                    ),
                  ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (MediaQuery.textScalerOf(context).scale(14) <= 18) ...[
                    Icon(icon,
                        size: 17,
                        color:
                            selected ? AppColors.indigo : AppColors.textMuted),
                    const SizedBox(width: 6),
                  ],
                  Flexible(child: Text(label, maxLines: 1)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CollectionLabel extends StatelessWidget {
  final String title;
  final String count;

  const _CollectionLabel({required this.title, required this.count});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 10,
        runSpacing: 4,
        children: [
          Semantics(
              header: true, child: Text(title, style: AppTypography.section)),
          Text(count, style: AppTypography.caption),
        ],
      ),
    );
  }
}

/// 播放 · 随机 · sort, above the song list.
class _SongActions extends StatelessWidget {
  final LibraryController library;
  final List<Track> songs;

  const _SongActions({required this.library, required this.songs});

  @override
  Widget build(BuildContext context) {
    final selectedSort = _SortButton._options.firstWhere(
      (option) => option.$1 == library.sort,
    );
    final heading = Semantics(
      header: true,
      child: Text('已下载 · ${songs.length} 首', style: AppTypography.section),
    );
    final sortLabel = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 98),
      child: Text(selectedSort.$3,
          textAlign: TextAlign.end, style: AppTypography.caption),
    );
    final sortButton = _SortButton(library: library);
    final buttons = Row(
      children: [
        Expanded(
          child: PrimaryButton(
            icon: Icons.play_arrow_rounded,
            label: '播放',
            onPressed: () => playCollection(songs),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: PrimaryButton(
            icon: Icons.shuffle_rounded,
            label: '随机',
            secondary: true,
            onPressed: () => playCollection(songs, shuffle: true),
          ),
        ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 14, 8),
      child: LayoutBuilder(builder: (context, constraints) {
        final inline = constraints.maxWidth >= 600 &&
            MediaQuery.textScalerOf(context).scale(15) <= 20;
        if (inline) {
          return Row(
            children: [
              Expanded(child: heading),
              SizedBox(width: 250, child: buttons),
              const SizedBox(width: 24),
              sortLabel,
              sortButton,
            ],
          );
        }
        return Column(
          children: [
            Row(children: [Expanded(child: heading), sortLabel, sortButton]),
            Padding(padding: const EdgeInsets.only(right: 6), child: buttons),
          ],
        );
      }),
    );
  }
}

class _SortButton extends StatelessWidget {
  final LibraryController library;

  const _SortButton({required this.library});

  static const _options = [
    (LibrarySort.recent, Icons.download_done_rounded, '最近下载'),
    (LibrarySort.played, Icons.history_rounded, '最近播放'),
    (LibrarySort.mostPlayed, Icons.trending_up_rounded, '最常播放'),
    (LibrarySort.forgotten, Icons.hourglass_bottom_rounded, '很久没听'),
    (LibrarySort.title, Icons.sort_by_alpha_rounded, '歌名'),
    (LibrarySort.artist, Icons.person_outline_rounded, '歌手'),
  ];

  /// The order is chosen in the app's one kind of sheet, like every other
  /// secondary choice.
  void _choose(BuildContext context) {
    showAppSheet<void>(
      context,
      builder: (sheet) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SheetTitle('排序'),
          for (final (sort, icon, label) in _options)
            SheetAction(
              icon: icon,
              label: label,
              color: sort == library.sort ? AppColors.accent : null,
              trailing: sort == library.sort
                  ? const Icon(Icons.check_rounded,
                      color: AppColors.accent, size: 22)
                  : null,
              onTap: () {
                Haptics.selection();
                Navigator.of(sheet).pop();
                library.setSort(sort);
              },
            ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: '排序',
      onPressed: () => _choose(context),
      icon: const Icon(Icons.swap_vert_rounded,
          color: AppColors.textSecondary, size: 24),
    );
  }
}

/// The latest listen leads a horizontal row of recent tracks.
class _RecentRail extends StatelessWidget {
  final List<Track> tracks;

  const _RecentRail({required this.tracks});

  static const double _size = 92;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final height = math.max(
      _size + 12 + scaler.scale(13) * 1.3,
      28 + scaler.scale(17) * 1.25 + scaler.scale(13) * 1.3 + 8,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 6, 20, 12),
          child: Semantics(
            header: true,
            child: const Text('最近听过', style: AppTypography.section),
          ),
        ),
        SizedBox(
          height: height,
          child: LayoutBuilder(builder: (context, constraints) {
            final width = constraints.maxWidth;
            final leadWidth = tracks.length == 1
                ? math.min(width - 40, 410.0)
                : (width * .72).clamp(192.0, 340.0);
            return ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              scrollDirection: Axis.horizontal,
              itemCount: math.min(tracks.length, 12),
              separatorBuilder: (_, __) => const SizedBox(width: 14),
              itemBuilder: (context, index) {
                final track = tracks[index];
                if (index == 0) {
                  return SizedBox(
                    width: leadWidth,
                    child: _RecentLead(track: track),
                  );
                }
                return SizedBox(
                  width: _size,
                  child: _MediaCard(
                    onTap: () => openTrack(context, track),
                    artwork: CachedCoverImage(
                      url: track.coverUrl,
                      width: _size,
                      height: _size,
                    ),
                    labels: [
                      Text(
                        track.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.caption.copyWith(
                          fontSize: 13,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                );
              },
            );
          }),
        ),
        const SizedBox(height: 12),
      ],
    );
  }
}

class _RecentLead extends StatelessWidget {
  final Track track;

  const _RecentLead({required this.track});

  @override
  Widget build(BuildContext context) {
    final artist = LibraryController.artistOf(track);
    void play() => openTrack(context, track);
    return Semantics(
      button: true,
      label: '再次播放：${track.title}，$artist',
      onTap: play,
      child: ExcludeSemantics(
        child: Material(
          color: AppColors.backgroundElevated,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.lg),
            side: const BorderSide(color: AppColors.hairlineStrong),
          ),
          clipBehavior: Clip.antiAlias,
          child: Ink(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [AppColors.indigoSurface, AppColors.backgroundElevated],
              ),
            ),
            child: InkWell(
              onTap: play,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(AppRadius.md),
                      child: CachedCoverImage(
                        url: track.coverUrl,
                        width: 76,
                        height: 76,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(track.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTypography.headline),
                          const SizedBox(height: 4),
                          Text(artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style:
                                  AppTypography.caption.copyWith(fontSize: 13)),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    const DecoratedBox(
                      decoration: BoxDecoration(
                        color: AppColors.indigo,
                        shape: BoxShape.circle,
                      ),
                      child: SizedBox.square(
                        dimension: 36,
                        child: Icon(Icons.play_arrow_rounded,
                            color: AppColors.background, size: 23),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EmptyLibrary extends StatelessWidget {
  final VoidCallback onSearch;

  const _EmptyLibrary({required this.onSearch});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [AppColors.indigoSurface, AppColors.backgroundElevated],
          ),
          borderRadius: BorderRadius.circular(AppRadius.lg),
          border: Border.all(color: AppColors.hairline),
        ),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.library_music_outlined,
                  size: 32, color: AppColors.indigo),
              const SizedBox(height: 16),
              const Text('还没有歌曲', style: AppTypography.titleLarge),
              const SizedBox(height: 8),
              const Text('在 B 站找到想听的音乐，下载后可离线播放。',
                  style: AppTypography.bodyMedium),
              const SizedBox(height: 20),
              FilledButton.icon(
                onPressed: onSearch,
                icon: const Icon(Icons.search_rounded, size: 20),
                label: const Text('搜索并下载'),
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.indigo,
                  foregroundColor: AppColors.background,
                  minimumSize: const Size(48, 48),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Tactile press card for home media items: compresses gently on press and
/// highlights strictly inside the artwork's own rounded or circular shape.
class _MediaCard extends StatefulWidget {
  final VoidCallback onTap;
  final bool circle;
  final Widget artwork;
  final List<Widget> labels;

  const _MediaCard({
    required this.onTap,
    required this.artwork,
    required this.labels,
    this.circle = false,
  });

  @override
  State<_MediaCard> createState() => _MediaCardState();
}

class _MediaCardState extends State<_MediaCard> {
  bool _pressed = false;
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final instant = AppMotion.durationOf(context, AppMotion.instant);
    final reduceMotion = AppMotion.reduceMotionOf(context);
    final active = _pressed || _hovered || _focused;
    final overlayColor = _pressed
        ? AppColors.white12
        : active
            ? AppColors.white06
            : Colors.transparent;
    final framed = Stack(
      fit: StackFit.expand,
      children: [
        widget.artwork,
        IgnorePointer(
          child: AnimatedContainer(
            duration: instant,
            curve: AppMotion.standard,
            color: overlayColor,
          ),
        ),
      ],
    );
    return InkWell(
      onTap: widget.onTap,
      onHighlightChanged: (v) {
        if (_pressed != v) setState(() => _pressed = v);
      },
      onHover: (v) {
        if (_hovered != v) setState(() => _hovered = v);
      },
      onFocusChange: (v) {
        if (_focused != v) setState(() => _focused = v);
      },
      splashFactory: NoSplash.splashFactory,
      overlayColor: const WidgetStatePropertyAll(Colors.transparent),
      child: AnimatedScale(
        scale: !reduceMotion && _pressed ? 0.96 : 1.0,
        duration: instant,
        curve: AppMotion.standard,
        child: Column(
          crossAxisAlignment: widget.circle
              ? CrossAxisAlignment.center
              : CrossAxisAlignment.start,
          children: [
            AspectRatio(
              aspectRatio: 1,
              child: widget.circle
                  ? ClipOval(child: framed)
                  : ClipRRect(
                      borderRadius: BorderRadius.circular(AppRadius.md),
                      child: framed,
                    ),
            ),
            const SizedBox(height: 8),
            ...widget.labels,
          ],
        ),
      ),
    );
  }
}

class _PlaylistCard extends StatelessWidget {
  final Playlist playlist;

  const _PlaylistCard({required this.playlist});

  @override
  Widget build(BuildContext context) {
    final favorites = playlist.id == Playlist.favoritesId;
    final own = playlist.coverUrl ?? '';
    final cover = own.isNotEmpty
        ? own
        : (playlist.tracks.isNotEmpty ? playlist.tracks.first.coverUrl : '');

    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: _MediaCard(
        onTap: () => PlaylistPage.open(context, playlist.id),
        artwork: LayoutBuilder(
          builder: (context, box) => Stack(
            fit: StackFit.expand,
            children: [
              if (cover.isNotEmpty)
                CachedCoverImage(
                  url: cover,
                  width: box.maxWidth,
                  height: box.maxWidth,
                )
              else
                ColoredBox(
                  color: AppColors.fieldFill,
                  child: Icon(
                    favorites
                        ? Icons.favorite_rounded
                        : Icons.queue_music_rounded,
                    size: 40,
                    color: favorites ? AppColors.accent : AppColors.white24,
                  ),
                ),
              if (favorites && cover.isNotEmpty)
                const Positioned(
                  left: 10,
                  bottom: 10,
                  child: Icon(Icons.favorite_rounded,
                      color: AppColors.accent,
                      size: 22,
                      shadows: [
                        Shadow(color: AppColors.black55, blurRadius: 8),
                      ]),
                ),
            ],
          ),
        ),
        labels: [
          Text(
            playlist.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTypography.body.copyWith(fontWeight: FontWeight.w500),
          ),
          Text('${playlist.tracks.length} 首', style: AppTypography.caption),
        ],
      ),
    );
  }
}

/// A gallery tile for making a playlist.
class _NewPlaylistCard extends StatelessWidget {
  const _NewPlaylistCard();

  @override
  Widget build(BuildContext context) {
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: _MediaCard(
        onTap: () => createAndOpenPlaylist(context),
        artwork: DecoratedBox(
          decoration: BoxDecoration(
            color: AppColors.indigoSurface,
            borderRadius: BorderRadius.circular(AppRadius.md),
            border: Border.all(color: AppColors.hairlineStrong),
          ),
          child: const Center(
            child: Icon(Icons.add_rounded, size: 36, color: AppColors.indigo),
          ),
        ),
        labels: [
          Text(
            '新建歌单',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTypography.body.copyWith(
              fontWeight: FontWeight.w500,
              color: AppColors.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}

class _ArtistCard extends StatelessWidget {
  final ArtistGroup artist;

  const _ArtistCard({required this.artist});

  @override
  Widget build(BuildContext context) {
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: _MediaCard(
        circle: true,
        onTap: () => ArtistPage.open(context, artist.name),
        artwork: LayoutBuilder(
          builder: (context, box) => CachedCoverImage(
            url: artist.coverUrl,
            width: box.maxWidth,
            height: box.maxWidth,
          ),
        ),
        labels: [
          Text(
            artist.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style:
                AppTypography.bodyMedium.copyWith(color: AppColors.textPrimary),
          ),
          Text('${artist.tracks.length} 首', style: AppTypography.caption),
        ],
      ),
    );
  }
}

class _ProtectionHint extends StatelessWidget {
  final VoidCallback onEnable;
  final VoidCallback onDismiss;

  const _ProtectionHint({required this.onEnable, required this.onDismiss});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 12),
      child: Material(
        color: AppColors.fieldFill,
        borderRadius: BorderRadius.circular(AppRadius.md),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.only(left: 14),
          child: Row(
            children: [
              const Icon(Icons.shield_moon_outlined,
                  color: AppColors.textSecondary, size: 20),
              const SizedBox(width: 10),
              const Expanded(
                child: Text(
                  '防止后台播放被系统关闭',
                  maxLines: 2,
                  style: AppTypography.bodyMedium,
                ),
              ),
              TextButton(
                onPressed: onEnable,
                child:
                    const Text('开启', style: TextStyle(color: AppColors.accent)),
              ),
              IconButton(
                tooltip: '不再提示',
                onPressed: onDismiss,
                icon: const Icon(Icons.close_rounded,
                    color: AppColors.textFaint, size: 18),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
