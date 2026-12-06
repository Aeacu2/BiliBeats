import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/track.dart';
import '../services/bilibili_sdk.dart';
import '../services/search_history.dart';

/// Bilibili search results with pagination and search history.
///
/// Every request carries a token; a slow, older request can never write
/// into a newer query's results or loading state.
class OnlineSearchController extends ChangeNotifier {
  OnlineSearchController() {
    unawaited(_loadHistory());
  }

  List<Track> _results = const [];
  List<String> _history = const [];
  String _query = '';
  bool _loading = false;
  bool _failed = false;
  bool _loadingMore = false;
  bool _loadMoreFailed = false;
  BiliSearchContinuation? _nextPage;
  int _page = 1;
  int _token = 0;
  int _historyToken = 0;
  DateTime _lastFailure = DateTime.fromMillisecondsSinceEpoch(0);
  final Set<String> _seen = {};

  @override
  void dispose() {
    ++_token;
    ++_historyToken;
    super.dispose();
  }

  /// The query the current results belong to ('' before any search).
  String get query => _query;
  List<Track> get results => _results;
  List<String> get history => _history;
  bool get hasSearched => _query.isNotEmpty;
  bool get loading => _loading;
  bool get failed => _failed;
  bool get loadingMore => _loadingMore;
  bool get loadMoreFailed => _loadMoreFailed;
  bool get reachedEnd => _nextPage == null;

  Future<void> _loadHistory() async {
    final token = _historyToken;
    try {
      _updateHistory(token, await SearchHistory.get());
    } catch (e) {
      debugPrint('Search history read failed: $e');
    }
  }

  Future<void> _recordHistory(String query) async {
    final token = ++_historyToken;
    try {
      _updateHistory(token, await SearchHistory.add(query));
    } catch (e) {
      debugPrint('Search history write failed: $e');
    }
  }

  void _updateHistory(int token, List<String> history) {
    if (token != _historyToken || listEquals(_history, history)) return;
    _history = history;
    notifyListeners();
  }

  Future<void> search(String raw) async {
    final query = raw.trim();
    if (query.isEmpty || (_loading && query == _query)) return;

    final token = ++_token;
    _query = query;
    _results = const [];
    _seen.clear();
    _page = 1;
    _loading = true;
    _failed = false;
    _loadingMore = false;
    _loadMoreFailed = false;
    _nextPage = null;

    // Loading or saving local history cannot hold up a network search.
    final history = _recordHistory(query);
    notifyListeners();
    try {
      if (token != _token) return;
      final result = await BilibiliSdk.startSearch(query);
      if (token != _token) return;
      _results = [
        for (final t in result.tracks)
          if (_seen.add(t.id)) t,
      ];
      _nextPage = result.next;
    } catch (e) {
      if (token == _token) {
        debugPrint('Search error: $e');
        _failed = true;
      }
    } finally {
      if (token == _token) {
        _loading = false;
        notifyListeners();
      }
      await history;
    }
  }

  Future<void> retry() => search(_query);

  /// [force] is the 重试 button: a deliberate tap is not made to wait.
  Future<void> loadMore({bool force = false}) async {
    final next = _nextPage;
    if (next == null || _query.isEmpty || _loading || _failed || _loadingMore) {
      return;
    }
    // A failed page gets a quiet retry window instead of re-firing on every
    // scroll pixel.
    if (!force &&
        _loadMoreFailed &&
        DateTime.now().difference(_lastFailure) < const Duration(seconds: 3)) {
      return;
    }

    final token = _token;
    final page = _page + 1;
    _loadingMore = true;
    notifyListeners();

    try {
      final results = await next(page);
      if (token != _token) return;
      _results = [
        ..._results,
        for (final t in results)
          if (_seen.add(t.id)) t,
      ];
      _page = page;
      _loadMoreFailed = false;
      // Only an empty page proves the end; a page of duplicates does not.
      if (results.isEmpty) _nextPage = null;
    } catch (e) {
      debugPrint('Load more search error: $e');
      if (token != _token) return;
      _loadMoreFailed = true;
      _lastFailure = DateTime.now();
    }
    _loadingMore = false;
    notifyListeners();
  }

  /// Forgets the current results (the field was cleared).
  void clear() {
    if (_query.isEmpty &&
        _results.isEmpty &&
        !_loading &&
        !_loadingMore &&
        !_failed &&
        !_loadMoreFailed &&
        reachedEnd) {
      return;
    }
    ++_token;
    _query = '';
    _results = const [];
    _seen.clear();
    _page = 1;
    _loading = false;
    _failed = false;
    _loadingMore = false;
    _loadMoreFailed = false;
    _nextPage = null;
    notifyListeners();
  }

  Future<void> clearHistory() async {
    ++_historyToken;
    _history = const [];
    notifyListeners();
    await SearchHistory.clear();
  }
}
