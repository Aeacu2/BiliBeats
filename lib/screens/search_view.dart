import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/app_services.dart';
import '../app/playback_actions.dart';
import '../models/track.dart';
import '../services/local_search.dart';
import '../state/online_search_controller.dart';
import '../state/recommendations_controller.dart';
import '../theme/app_theme.dart';
import '../utils/snack.dart';
import '../widgets/sheet.dart';
import '../widgets/shimmer.dart';
import '../widgets/song_tile.dart';

/// Typing searches the downloaded library. Submitting searches Bilibili and
/// keeps local matches available above the online results.
class SearchView extends StatefulWidget {
  final ValueListenable<String> query;
  final ValueChanged<String> onSearchOnline;

  const SearchView({
    super.key,
    required this.query,
    required this.onSearchOnline,
  });

  @override
  State<SearchView> createState() => _SearchViewState();
}

class _SearchViewState extends State<SearchView> {
  final AppServices _services = AppServices.instance;
  late Listenable _changes;

  OnlineSearchController get _online => _services.onlineSearch;
  RecommendationsController get _recs => _services.recommendations;

  bool _localExpanded = false;
  bool _historyExpanded = false;
  String _lastQuery = '';
  String? _localCacheQuery;
  List<Track> _localCache = const [];
  List<Track>? _localCacheSource;
  bool _paginationScheduled = false;

  static const int _localPreview = 3;
  static const int _historyPreview = 6;

  @override
  void initState() {
    super.initState();
    _listen();
    _lastQuery = widget.query.value.trim();
    if (_lastQuery.isEmpty) _recs.ensureLoaded();
  }

  @override
  void didUpdateWidget(covariant SearchView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.query == widget.query) return;
    oldWidget.query.removeListener(_onQueryChanged);
    _listen();
    _onQueryChanged();
  }

  @override
  void dispose() {
    widget.query.removeListener(_onQueryChanged);
    super.dispose();
  }

  void _listen() {
    widget.query.addListener(_onQueryChanged);
    _changes = Listenable.merge([
      widget.query,
      _services.library,
      _online,
      _recs,
    ]);
  }

  void _onQueryChanged() {
    final query = widget.query.value.trim();
    if (query == _lastQuery) return;
    _lastQuery = query;
    _localExpanded = false;
    if (query.isEmpty) _recs.ensureLoaded();
  }

  List<Track> _localMatches(String query) {
    final source = _services.library.downloaded;
    if (_localCacheQuery != query || !identical(_localCacheSource, source)) {
      _localCache = LocalSearch.search(source, query);
      _localCacheQuery = query;
      _localCacheSource = source;
    }
    return _localCache;
  }

  Future<void> _pasteAndSearch() async {
    final before = widget.query.value;
    String? pasted;
    try {
      pasted = (await Clipboard.getData(Clipboard.kTextPlain))
          ?.text
          ?.replaceAll(RegExp(r'[\r\n]+'), ' ')
          .trim();
    } on PlatformException {
      if (mounted) showAppToast(context, message: '无法读取剪贴板');
      return;
    }
    if (!mounted || before != widget.query.value) return;
    if (pasted == null || pasted.isEmpty) {
      showAppToast(context, message: '剪贴板里没有可搜索的文字');
      return;
    }
    widget.onSearchOnline(pasted);
  }

  Future<void> _clearHistory() async {
    final confirmed = await confirmAction(
      context,
      title: '清除搜索记录？',
      confirm: '清除',
    );
    if (!mounted || !confirmed) return;
    setState(() => _historyExpanded = false);
    await _online.clearHistory();
  }

  bool _onScroll(ScrollNotification notification) {
    final metrics = notification.metrics;
    if (_paginationScheduled ||
        notification.depth != 0 ||
        metrics.axis != Axis.vertical ||
        metrics.maxScrollExtent <= 0 ||
        metrics.extentAfter > 320) {
      return false;
    }

    // A scroll notification can arrive during layout. Let controller
    // notifications run after layout, and keep failed pages on manual retry.
    final query = widget.query.value.trim();
    _paginationScheduled = true;
    scheduleMicrotask(() {
      _paginationScheduled = false;
      if (!mounted || query != widget.query.value.trim()) return;
      if (query.isEmpty &&
          _recs.tracks.isNotEmpty &&
          !_recs.failed &&
          !_recs.loadMoreFailed) {
        unawaited(_recs.loadMore());
      } else if (_online.query == query &&
          _online.results.isNotEmpty &&
          !_online.loadMoreFailed) {
        unawaited(_online.loadMore());
      }
    });
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _changes,
      builder: (context, _) {
        final query = widget.query.value.trim();
        return NotificationListener<ScrollNotification>(
          onNotification: _onScroll,
          child: CustomScrollView(
            // A new query always starts at the top, even when the previous
            // one was scrolled far into its results.
            key: ValueKey(query),
            primary: false,
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            slivers: [
              if (query.isEmpty) ..._idle() else ..._results(query),
              const SliverToBoxAdapter(child: SizedBox(height: 24)),
            ],
          ),
        );
      },
    );
  }

  List<Widget> _idle() {
    final history = _online.history;
    return [
      _inset(_SearchIntro(onPaste: _pasteAndSearch)),
      if (history.isNotEmpty) ...[
        SliverToBoxAdapter(
          child: _SectionHeader(
            icon: Icons.history_rounded,
            title: '最近搜索',
            action: TextButton(
              onPressed: _clearHistory,
              child: const Text('清除记录'),
            ),
          ),
        ),
        _inset(
          Wrap(
            spacing: 8,
            children: [
              for (final query in history
                  .take(_historyExpanded ? history.length : _historyPreview))
                _HistoryChip(
                  label: query,
                  onTap: () => widget.onSearchOnline(query),
                ),
              if (history.length > _historyPreview)
                TextButton(
                  onPressed: () => setState(
                    () => _historyExpanded = !_historyExpanded,
                  ),
                  child: Text(_historyExpanded ? '收起' : '更多记录'),
                ),
            ],
          ),
          top: 0,
        ),
      ],
      SliverToBoxAdapter(
        child: _SectionHeader(
          icon: Icons.auto_awesome_outlined,
          title: '为你推荐',
          subtitle: _recs.loading && _recs.tracks.isNotEmpty ? '正在更新…' : null,
          action: _recs.tracks.isEmpty || _recs.failed
              ? null
              : TextButton(
                  onPressed:
                      _recs.loading ? null : () => _recs.refresh(another: true),
                  child: const Text('换一批'),
                ),
        ),
      ),
      ..._recommendations(),
    ];
  }

  List<Widget> _recommendations() {
    if (_recs.tracks.isEmpty) {
      if (!_recs.loaded && !_recs.failed) {
        return const [_LoadingResults('正在加载推荐…')];
      }
      if (_recs.failed) {
        return [
          _inset(
            _SearchStatus(
              icon: Icons.cloud_off_rounded,
              title: '推荐加载失败',
              detail: '稍后重试可重新获取推荐。',
              action: _retry(_recs.refresh),
            ),
            top: 0,
          ),
        ];
      }
      return [
        _inset(
          const _SearchStatus(
            icon: Icons.headphones_rounded,
            title: '听几首歌后，这里会出现推荐',
            detail: '播放记录、收藏和搜索可以帮助你发现更多音乐。',
          ),
          top: 0,
        ),
      ];
    }
    return [
      if (_recs.failed)
        _inset(
          _SearchStatus(
            icon: Icons.cloud_off_rounded,
            title: '换一批失败',
            detail: '你仍可浏览当前推荐。',
            action: _retry(() => _recs.refresh(another: true)),
          ),
          top: 0,
        ),
      _songs(_recs.tracks),
      if (!_recs.failed && !_recs.loading && !_recs.reachedEnd)
        _pagination(
          loading: _recs.loadingMore,
          failed: _recs.loadMoreFailed,
          onPressed: () => _recs.loadMore(force: true),
        ),
    ];
  }

  List<Widget> _results(String query) {
    final matches = _localMatches(query);
    final submitted = _online.query == query;
    final canCollapse = submitted && matches.length > _localPreview;
    final visible = canCollapse && !_localExpanded
        ? matches.take(_localPreview).toList()
        : matches;
    return [
      if (!submitted)
        _inset(
          _SearchPrompt(
            query: query,
            onTap: () => widget.onSearchOnline(query),
          ),
        ),
      if (matches.isNotEmpty) ...[
        SliverToBoxAdapter(
          child: _SectionHeader(
            icon: Icons.library_music_outlined,
            title: '我的音乐',
            subtitle: '${matches.length} 首匹配',
            action: canCollapse
                ? TextButton(
                    onPressed: () =>
                        setState(() => _localExpanded = !_localExpanded),
                    child: Text(
                      _localExpanded ? '收起' : '全部 ${matches.length} 首',
                    ),
                  )
                : null,
          ),
        ),
        _songs(visible, queue: _services.library.downloaded),
      ] else if (!submitted)
        _inset(
          const _SearchStatus(
            icon: Icons.library_music_outlined,
            title: '设备上没有匹配的歌曲',
            detail: '可继续在哔哩哔哩搜索。',
            announce: false,
          ),
        ),
      if (submitted) ...[
        SliverToBoxAdapter(
          child: _SectionHeader(
            icon: Icons.travel_explore_rounded,
            title: '哔哩哔哩',
            subtitle: _online.results.isEmpty
                ? null
                : '已找到 ${_online.results.length} 个结果',
            announce: true,
          ),
        ),
        ..._onlineResults(),
      ],
    ];
  }

  List<Widget> _onlineResults() {
    if (_online.loading) return const [_LoadingResults('正在搜索哔哩哔哩…')];
    if (_online.failed) {
      return [
        _inset(
          _SearchStatus(
            icon: Icons.cloud_off_rounded,
            title: '无法连接哔哩哔哩',
            detail: '请检查网络连接后重试。',
            action: _retry(_online.retry),
          ),
          top: 0,
        ),
      ];
    }
    if (_online.results.isEmpty) {
      return [
        _inset(
          _SearchStatus(
            icon: Icons.search_off_rounded,
            title: '没有找到匹配结果',
            detail: '试试更短的关键词，或直接粘贴视频链接或 BV 号。',
            action: _PasteButton(onPressed: _pasteAndSearch),
          ),
          top: 0,
        ),
      ];
    }
    return [
      _songs(_online.results),
      if (!_online.reachedEnd)
        _pagination(
          loading: _online.loadingMore,
          failed: _online.loadMoreFailed,
          onPressed: () => _online.loadMore(force: true),
        ),
    ];
  }

  Widget _songs(List<Track> tracks, {List<Track>? queue}) {
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(16, 0, 12, 0),
      sliver: SliverFixedExtentList.builder(
        itemExtent: SongTile.extentOf(context),
        itemCount: tracks.length,
        itemBuilder: (context, index) {
          final track = tracks[index];
          return SongTile(
            track: track,
            queue: queue,
            onTap: () => openTrack(context, track, queue: queue),
          );
        },
      ),
    );
  }

  Widget _retry(VoidCallback onPressed) => OutlinedButton.icon(
        onPressed: onPressed,
        icon: const Icon(Icons.refresh_rounded),
        label: const Text('重试'),
        style: OutlinedButton.styleFrom(
          foregroundColor: AppColors.textPrimary,
          side: const BorderSide(color: AppColors.hairlineStrong),
        ),
      );

  Widget _pagination({
    required bool loading,
    required bool failed,
    required VoidCallback onPressed,
  }) {
    return _inset(
      Align(
        child: loading
            ? const _LoadingLabel('正在加载更多…')
            : failed
                ? _SearchStatus(
                    icon: Icons.cloud_off_rounded,
                    title: '更多结果加载失败',
                    action: _retry(onPressed),
                  )
                : TextButton.icon(
                    onPressed: onPressed,
                    icon: const Icon(Icons.expand_more_rounded),
                    label: const Text('加载更多'),
                  ),
      ),
      top: 8,
    );
  }

  Widget _inset(Widget child, {double top = 12}) => SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.fromLTRB(20, top, 20, 0),
          child: child,
        ),
      );
}

class _SearchIntro extends StatelessWidget {
  final VoidCallback onPaste;

  const _SearchIntro({required this.onPaste});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [AppColors.indigoSurface, AppColors.backgroundElevated],
        ),
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: AppColors.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            header: true,
            child: const Text('搜索音乐', style: AppTypography.titleLarge),
          ),
          const SizedBox(height: 6),
          const Text(
            '输入歌名、歌手、BV 号或哔哩哔哩链接。',
            style: AppTypography.bodyMedium,
          ),
          const SizedBox(height: 10),
          _PasteButton(onPressed: onPaste),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget? action;
  final bool announce;

  const _SectionHeader({
    required this.icon,
    required this.title,
    this.subtitle,
    this.action,
    this.announce = false,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 14, 16, 4),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Row(
          children: [
            Icon(icon, color: AppColors.indigo, size: 21),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Semantics(
                    header: true,
                    child: Text(title, style: AppTypography.section),
                  ),
                  if (subtitle != null)
                    Semantics(
                      liveRegion: announce,
                      child: Text(subtitle!, style: AppTypography.caption),
                    ),
                ],
              ),
            ),
            if (action != null) ...[
              const SizedBox(width: 4),
              Flexible(
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: action!,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _HistoryChip extends StatelessWidget {
  final String label;
  final VoidCallback onTap;

  const _HistoryChip({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return ActionChip(
      avatar: const Icon(
        Icons.history_rounded,
        color: AppColors.textMuted,
        size: 17,
      ),
      label: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 220),
        child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      labelStyle: AppTypography.bodyMedium.copyWith(
        color: AppColors.textPrimary,
      ),
      backgroundColor: AppColors.surfaceRaised,
      side: const BorderSide(color: AppColors.hairline),
      shape: const StadiumBorder(),
      materialTapTargetSize: MaterialTapTargetSize.padded,
      onPressed: onTap,
    );
  }
}

class _PasteButton extends StatelessWidget {
  final VoidCallback onPressed;

  const _PasteButton({required this.onPressed});

  @override
  Widget build(BuildContext context) {
    return OutlinedButton.icon(
      onPressed: onPressed,
      icon: const Icon(Icons.content_paste_rounded, size: 18),
      label: const Text('粘贴并搜索'),
      style: OutlinedButton.styleFrom(
        foregroundColor: AppColors.textPrimary,
        side: const BorderSide(color: AppColors.hairlineStrong),
      ),
    );
  }
}

class _SearchPrompt extends StatelessWidget {
  final String query;
  final VoidCallback onTap;

  const _SearchPrompt({required this.query, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppRadius.md),
      side: const BorderSide(color: AppColors.hairlineStrong),
    );
    return Semantics(
      button: true,
      child: Material(
        color: AppColors.indigoSurface,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          customBorder: shape,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                const _SearchIcon(Icons.travel_explore_rounded),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('在哔哩哔哩搜索', style: AppTypography.headline),
                      const SizedBox(height: 3),
                      Text(
                        query,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.bodyMedium,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                const Icon(
                  Icons.arrow_forward_rounded,
                  color: AppColors.accentSoft,
                  size: 22,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SearchIcon extends StatelessWidget {
  final IconData icon;

  const _SearchIcon(this.icon);

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 42,
      height: 42,
      decoration: BoxDecoration(
        color: AppColors.white06,
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      child: Icon(icon, size: 23, color: AppColors.indigo),
    );
  }
}

class _SearchStatus extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? detail;
  final Widget? action;
  final bool announce;

  const _SearchStatus({
    required this.icon,
    required this.title,
    this.detail,
    this.action,
    this.announce = true,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.backgroundElevated,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: AppColors.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            liveRegion: announce,
            child: Row(
              children: [
                _SearchIcon(icon),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, style: AppTypography.headline),
                      if (detail != null) ...[
                        const SizedBox(height: 3),
                        Text(detail!, style: AppTypography.bodyMedium),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (action != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: action!,
            ),
        ],
      ),
    );
  }
}

class _LoadingResults extends StatelessWidget {
  final String label;

  const _LoadingResults(this.label);

  @override
  Widget build(BuildContext context) {
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      sliver: SliverToBoxAdapter(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _LoadingLabel(label),
            const ExcludeSemantics(
              child: Column(
                children: [
                  SkeletonTrackTile(),
                  SkeletonTrackTile(),
                  SkeletonTrackTile(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LoadingLabel extends StatelessWidget {
  final String label;

  const _LoadingLabel(this.label);

  @override
  Widget build(BuildContext context) {
    return Semantics(
      liveRegion: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ExcludeSemantics(
              child: SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
            const SizedBox(width: 10),
            Flexible(child: Text(label, style: AppTypography.bodyMedium)),
          ],
        ),
      ),
    );
  }
}
