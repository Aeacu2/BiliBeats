import 'dart:async';

import 'package:flutter/material.dart';

import '../screens/home_page.dart';
import '../screens/search_view.dart';
import '../screens/settings_sheet.dart';
import '../services/background_protection.dart';
import '../services/download_manager.dart';
import '../services/local_songs.dart';
import '../theme/app_theme.dart';
import '../theme/motion.dart';
import '../utils/snack.dart';
import '../widgets/docked_player.dart';
import '../widgets/download_management_sheet.dart';
import 'app_services.dart';
import '../services/store_files.dart';

/// The app's frame.
///
/// ```
///   [ 搜索 …                    ]  ⚙      ← fixed; never moves
///   ─────────────────────────────────
///   your music, or search
///   ─────────────────────────────────
///   [ mini player ]
/// ```
///
/// One page. The search bar is the way to everything that is not yet yours:
/// focus it for recommendations, type to filter your library, submit to
/// search Bilibili.
class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  final AppServices _services = AppServices.instance;

  final TextEditingController _searchText = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final ValueNotifier<String> _query = ValueNotifier('');
  bool _searchActive = false;
  late final AnimationController _searchAnim = AnimationController(
    vsync: this,
    duration: AppMotion.fast,
  );
  late final CurvedAnimation _searchCurve = CurvedAnimation(
    parent: _searchAnim,
    curve: AppMotion.standard,
    reverseCurve: AppMotion.standardReverse,
  );

  StreamSubscription<String>? _messagesSub;
  StreamSubscription<DownloadFailure>? _downloadErrorsSub;
  StreamSubscription<void>? _saveFailuresSub;
  StreamSubscription<String>? _localSongsSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _searchFocus.addListener(_syncSearchActive);
    _searchText.addListener(_onSearchTextChanged);
    _messagesSub = _services.handler.messages.listen(_showMessage);
    _downloadErrorsSub = DownloadManager.instance.errors.listen(
      (failure) => _showMessage('「${failure.track.title}」下载失败'),
    );
    _saveFailuresSub = StoreFiles.saveFailures.listen(
      (_) => _showMessage('保存失败，请检查存储空间'),
    );
    _localSongsSub = LocalSongs.messages.listen(_showMessage);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _messagesSub?.cancel();
    _downloadErrorsSub?.cancel();
    _saveFailuresSub?.cancel();
    _localSongsSub?.cancel();
    _searchFocus.removeListener(_syncSearchActive);
    _searchText.removeListener(_onSearchTextChanged);
    _searchCurve.dispose();
    _searchAnim.dispose();
    _searchFocus.dispose();
    _searchText.dispose();
    _query.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Persist the position before the system may reclaim the process.
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(_services.handler.saveSession());
    }
    if (state == AppLifecycleState.resumed) {
      unawaited(BackgroundProtection.requestNotifications());
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    showAppSnackBar(
      ScaffoldMessenger.of(context),
      message: message,
      duration: const Duration(seconds: 3),
    );
  }

  // ---------------------------------------------------------------------------
  // Search
  // ---------------------------------------------------------------------------

  void _onSearchTextChanged() {
    final text = _searchText.text;
    if (text == _query.value) return;
    _query.value = text;
    if (text.trim().isEmpty) _services.onlineSearch.clear();
    _syncSearchActive();
  }

  /// Search stays open once entered — scrolling results drops the keyboard
  /// (and focus) without throwing you back home. 取消 or Back leaves.
  void _syncSearchActive() {
    if (_searchActive || !_searchFocus.hasFocus) return;
    setState(() => _searchActive = true);
    if (AppMotion.reduceMotionOf(context)) {
      _searchAnim.value = 1.0;
    } else {
      _searchAnim.forward();
    }
  }

  Future<void> _submitOnline(String text) async {
    final query = text.trim();
    if (query.isEmpty) return;
    if (_searchText.text != text) _searchText.text = text;
    _searchFocus.unfocus();
    await _services.onlineSearch.search(query);
  }

  void _exitSearch() {
    final clearedByText = _searchText.text.isNotEmpty;
    _searchText.clear();
    _searchFocus.unfocus();
    if (!clearedByText) _services.onlineSearch.clear();
    setState(() => _searchActive = false);
    if (AppMotion.reduceMotionOf(context)) {
      _searchAnim.value = 0.0;
    } else {
      _searchAnim.reverse();
    }
  }

  @override
  Widget build(BuildContext context) {
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;

    return PopScope(
      canPop: !_searchActive,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _searchActive) _exitSearch();
      },
      child: Scaffold(
        backgroundColor: AppColors.background,
        body: Column(
          children: [
            SafeArea(bottom: false, child: _searchBar()),
            Expanded(
              // Home stays alive under search, so leaving search returns
              // to the same lens at the same scroll position.
              child: AnimatedBuilder(
                animation: _searchAnim,
                builder: (context, _) {
                  final settledOnSearch =
                      _searchActive && _searchAnim.isCompleted;
                  final searchVisible =
                      _searchActive || !_searchAnim.isDismissed;
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      Offstage(
                        offstage: settledOnSearch,
                        child: TickerMode(
                          enabled: !settledOnSearch,
                          child: HomePage(
                            key: const ValueKey('home'),
                            onSearch: _searchFocus.requestFocus,
                          ),
                        ),
                      ),
                      if (searchVisible)
                        IgnorePointer(
                          ignoring: !_searchActive,
                          child: FadeTransition(
                            opacity: _searchCurve,
                            child: ColoredBox(
                              color: AppColors.background,
                              child: SearchView(
                                key: const ValueKey('search'),
                                query: _query,
                                onSearchOnline: _submitOnline,
                              ),
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
            if (!keyboardOpen) const DockedPlayer(),
          ],
        ),
      ),
    );
  }

  Widget _searchBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 6, 6),
      child: Row(
        children: [
          Expanded(
            child: Container(
              // As tall as the clear button it holds.
              height: 48,
              decoration: BoxDecoration(
                color: AppColors.fieldFill,
                borderRadius: BorderRadius.circular(AppRadius.pill),
              ),
              child: Row(
                children: [
                  const SizedBox(width: 14),
                  const Icon(Icons.search_rounded,
                      color: AppColors.textMuted, size: 21),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _searchText,
                      focusNode: _searchFocus,
                      textInputAction: TextInputAction.search,
                      autocorrect: false,
                      style: AppTypography.body,
                      onSubmitted: _submitOnline,
                      decoration: InputDecoration(
                        isDense: true,
                        border: InputBorder.none,
                        hintText: '搜索',
                        hintStyle: AppTypography.body.copyWith(
                          color: AppColors.textFaint,
                        ),
                      ),
                    ),
                  ),
                  ValueListenableBuilder<String>(
                    valueListenable: _query,
                    builder: (context, query, _) => query.isEmpty
                        ? const SizedBox(width: 12)
                        : IconButton(
                            tooltip: '清除',
                            onPressed: () {
                              _searchText.clear();
                              _searchFocus.requestFocus();
                            },
                            icon: const Icon(Icons.cancel_rounded,
                                color: AppColors.textFaint, size: 18),
                          ),
                  ),
                ],
              ),
            ),
          ),
          AnimatedSwitcher(
            duration: AppMotion.durationOf(context, AppMotion.fast),
            switchInCurve: AppMotion.standard,
            switchOutCurve: AppMotion.standardReverse,
            child: _searchActive
                ? TextButton(
                    key: const ValueKey('cancel'),
                    onPressed: _exitSearch,
                    child: const Text('取消',
                        style: TextStyle(color: AppColors.textPrimary)),
                  )
                : Row(
                    key: const ValueKey('actions'),
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const _DownloadsButton(),
                      IconButton(
                        tooltip: '设置',
                        onPressed: () => SettingsSheet.show(context),
                        icon: const Icon(Icons.settings_outlined,
                            color: AppColors.textMuted, size: 23),
                      ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

/// Appears only while something is downloading or has failed: a ring with
/// the number in flight, or a warning to tap.
class _DownloadsButton extends StatelessWidget {
  const _DownloadsButton();

  @override
  Widget build(BuildContext context) {
    final library = AppServices.instance.library;
    return ListenableBuilder(
      listenable: library,
      builder: (context, _) {
        final active = library.activeDownloads.length;
        final failed = library.failedDownloadCount;
        if (active == 0 && failed == 0) return const SizedBox(width: 4);
        return IconButton(
          tooltip: '下载',
          onPressed: () => DownloadManagementSheet.show(context),
          icon: active > 0
              ? SizedBox(
                  width: 24,
                  height: 24,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      const SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      Text(
                        '$active',
                        style: AppTypography.caption.copyWith(
                          fontSize: 11,
                          color: AppColors.textPrimary,
                        ),
                      ),
                    ],
                  ),
                )
              : const Icon(Icons.error_outline_rounded,
                  color: AppColors.danger, size: 23),
        );
      },
    );
  }
}
