import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app/app_services.dart';
import '../app/playback_actions.dart';
import '../models/track.dart';
import '../services/local_search.dart';
import '../state/online_search_controller.dart';
import '../state/recommendations_controller.dart';
import '../theme/app_theme.dart';
import '../utils/snack.dart';
import '../widgets/empty_state.dart';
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

  Future<void> _openBilibiliSearch() async {
    final url = Uri.https(
      'search.bilibili.com',
      '/all',
      {'keyword': _online.query},
    );
    try {
      if (await launchUrl(url, mode: LaunchMode.externalApplication)) return;
    } on PlatformException catch (e) {
      debugPrint('Could not open Bilibili search: $e');
    } on MissingPluginException catch (e) {
      debugPrint('Could not open Bilibili search: $e');
    }
    if (mounted) showAppToast(context, message: '无法打开 B 站网页');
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
      _inset(_PasteButton(onPressed: _pasteAndSearch), top: 0),
      if (history.isNotEmpty) ...[
        SliverToBoxAdapter(
          child: _SectionHeader(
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
              title: '推荐加载失败',
              action: _retry(_recs.refresh),
            ),
            top: 0,
          ),
        ];
      }
      return [
        _inset(
          const _SearchStatus(
            title: '听几首歌后，这里会出现推荐',
          ),
          top: 0,
        ),
      ];
    }
    return [
      if (_recs.failed)
        _inset(
          _SearchStatus(
            title: '换一批失败',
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
            onTap: () => widget.onSearchOnline(query),
          ),
        ),
      if (matches.isNotEmpty) ...[
        SliverToBoxAdapter(
          child: _SectionHeader(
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
            title: '设备上没有匹配的歌曲',
            announce: false,
          ),
        ),
      if (submitted) ...[
        if (matches.isNotEmpty || _online.results.isNotEmpty)
          SliverToBoxAdapter(
            child: _SectionHeader(
              title: '哔哩哔哩',
              subtitle: _online.results.isEmpty
                  ? null
                  : '${_online.results.length} 个结果',
              announce: true,
            ),
          ),
        ..._onlineResults(hasLocalMatches: matches.isNotEmpty),
      ],
    ];
  }

  List<Widget> _onlineResults({required bool hasLocalMatches}) {
    if (_online.loading) return const [_LoadingResults('正在搜索哔哩哔哩…')];
    if (_online.results.isEmpty) {
      return [
        _inset(
          EmptyState(
            icon: _online.failed
                ? Icons.cloud_off_outlined
                : Icons.search_off_rounded,
            title: _online.failed ? '在线搜索失败' : '没有搜索结果',
            action: _online.failed
                ? Wrap(
                    alignment: WrapAlignment.center,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    children: [
                      FilledButton.tonal(
                        onPressed: _online.retry,
                        style: FilledButton.styleFrom(
                          backgroundColor: AppColors.fieldFill,
                          foregroundColor: AppColors.textPrimary,
                          minimumSize: const Size(88, 44),
                        ),
                        child: const Text('重试'),
                      ),
                      TextButton(
                        onPressed: _openBilibiliSearch,
                        child: const Text('去 B 站搜'),
                      ),
                    ],
                  )
                : TextButton(
                    onPressed: _pasteAndSearch,
                    child: const Text('粘贴视频链接'),
                  ),
          ),
          top: hasLocalMatches ? 0 : 44,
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

  Widget _retry(VoidCallback onPressed) => TextButton(
        onPressed: onPressed,
        child: const Text('重试'),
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

class _SectionHeader extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget? action;
  final bool announce;

  const _SectionHeader({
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
      label: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 220),
        child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      labelStyle: AppTypography.bodyMedium.copyWith(
        color: AppColors.textPrimary,
      ),
      backgroundColor: AppColors.fieldFill,
      side: BorderSide.none,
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
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: TextButton.icon(
        onPressed: onPressed,
        icon: const Icon(Icons.content_paste_rounded, size: 18),
        label: const Text('粘贴并搜索'),
      ),
    );
  }
}

class _SearchPrompt extends StatelessWidget {
  final VoidCallback onTap;

  const _SearchPrompt({required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: TextButton.icon(
        icon: const Icon(Icons.travel_explore_rounded, size: 20),
        onPressed: onTap,
        label: const Text('在哔哩哔哩搜索'),
      ),
    );
  }
}

class _SearchStatus extends StatelessWidget {
  final String title;
  final Widget? action;
  final bool announce;

  const _SearchStatus({
    required this.title,
    this.action,
    this.announce = true,
  });

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Semantics(
            liveRegion: announce,
            child: Text(title, style: AppTypography.bodyMedium),
          ),
        ),
        if (action != null) action!,
      ],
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
