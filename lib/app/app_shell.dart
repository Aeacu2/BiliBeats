import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../screens/home_page.dart';
import '../screens/search_view.dart';
import '../screens/settings_sheet.dart';
import '../services/background_protection.dart';
import '../services/download_manager.dart';
import '../services/import_download_queue.dart';
import '../services/local_songs.dart';
import '../theme/app_theme.dart';
import '../theme/motion.dart';
import '../utils/snack.dart';
import '../widgets/docked_player.dart';
import '../widgets/download_management_sheet.dart';
import 'app_services.dart';
import '../services/store_files.dart';

/// Keeps the library, search, and docked playback in the same frame.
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
  bool _preferOnlineSearch = false;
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
    HardwareKeyboard.instance.addHandler(_handleSearchShortcut);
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
    HardwareKeyboard.instance.removeHandler(_handleSearchShortcut);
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

  bool _handleSearchShortcut(KeyEvent event) {
    if (event is! KeyDownEvent || ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }
    final keyboard = HardwareKeyboard.instance;
    if (event.logicalKey == LogicalKeyboardKey.keyF &&
        (keyboard.isMetaPressed || keyboard.isControlPressed) &&
        !keyboard.isAltPressed &&
        !keyboard.isShiftPressed) {
      _searchFocus.requestFocus();
      return true;
    }
    final composing = _searchText.value.composing;
    if (_searchActive &&
        event.logicalKey == LogicalKeyboardKey.escape &&
        (!composing.isValid || composing.isCollapsed)) {
      _exitSearch();
      return true;
    }
    return false;
  }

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
    if (!_searchActive || query.isEmpty) return;
    if (_searchText.text != query) {
      _searchText.value = TextEditingValue(
        text: query,
        selection: TextSelection.collapsed(offset: query.length),
      );
    }
    _searchFocus.unfocus();
    await _services.onlineSearch.search(query);
  }

  void _exitSearch() {
    final clearedByText = _searchText.text.isNotEmpty;
    _searchText.clear();
    _searchFocus.unfocus();
    if (!clearedByText) _services.onlineSearch.clear();
    setState(() {
      _searchActive = false;
      _preferOnlineSearch = false;
    });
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
        body: SafeArea(
          bottom: false,
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints:
                  const BoxConstraints(maxWidth: AppLayout.contentWidth),
              child: Column(
                children: [
                  _searchBar(),
                  Expanded(
                    key: const ValueKey('shell-content'),
                    child: _content(),
                  ),
                  if (!keyboardOpen) const DockedPlayer(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _content() {
    return AnimatedBuilder(
      animation: _searchAnim,
      builder: (context, home) {
        final settledOnSearch = _searchActive && _searchAnim.isCompleted;
        final searchVisible = _searchActive || !_searchAnim.isDismissed;
        return Stack(
          fit: StackFit.expand,
          children: [
            // Keep the library mounted so its lens and scroll position survive.
            Offstage(
              offstage: settledOnSearch,
              child: TickerMode(
                enabled: !settledOnSearch,
                child: ExcludeFocus(
                  excluding: _searchActive,
                  child: ExcludeSemantics(
                    excluding: _searchActive,
                    child: home!,
                  ),
                ),
              ),
            ),
            if (searchVisible)
              IgnorePointer(
                ignoring: !_searchActive,
                child: ExcludeFocus(
                  excluding: !_searchActive,
                  child: ExcludeSemantics(
                    excluding: !_searchActive,
                    child: FadeTransition(
                      opacity: _searchCurve,
                      child: ColoredBox(
                        color: AppColors.background,
                        child: SearchView(
                          query: _query,
                          onSearchOnline: _submitOnline,
                          preferOnline: _preferOnlineSearch,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
      child: HomePage(onSearch: () {
        setState(() => _preferOnlineSearch = true);
        _searchFocus.requestFocus();
      }),
    );
  }

  Widget _searchBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 6, 6),
      child: Row(
        children: [
          Expanded(
            child: ValueListenableBuilder<String>(
              valueListenable: _query,
              builder: (context, query, _) => TextField(
                controller: _searchText,
                focusNode: _searchFocus,
                textInputAction: TextInputAction.search,
                autocorrect: false,
                style: AppTypography.body,
                onSubmitted: _submitOnline,
                decoration: InputDecoration(
                  filled: true,
                  fillColor: AppColors.fieldFill,
                  constraints: const BoxConstraints(minHeight: 48),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  border: const OutlineInputBorder(
                    borderRadius:
                        BorderRadius.all(Radius.circular(AppRadius.pill)),
                    borderSide: BorderSide.none,
                  ),
                  hintText: '搜索',
                  hintStyle: AppTypography.body.copyWith(
                    color: AppColors.textFaint,
                  ),
                  prefixIcon: const Icon(Icons.search_rounded,
                      color: AppColors.textMuted, size: 21),
                  suffixIcon: query.isEmpty
                      ? null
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
              ),
            ),
          ),
          if (_searchActive)
            TextButton(
              onPressed: _exitSearch,
              child: const Text('取消',
                  style: TextStyle(color: AppColors.textPrimary)),
            )
          else ...[
            const _DownloadsButton(),
            IconButton(
              tooltip: '设置',
              onPressed: () => SettingsSheet.show(context),
              icon: const Icon(Icons.settings_outlined,
                  color: AppColors.textMuted, size: 23),
            ),
          ],
        ],
      ),
    );
  }
}

class _DownloadsButton extends StatelessWidget {
  const _DownloadsButton();

  @override
  Widget build(BuildContext context) {
    final downloads = DownloadManager.instance;
    return StreamBuilder<void>(
      stream: downloads.taskChanges,
      builder: (context, _) => ValueListenableBuilder(
        valueListenable: ImportDownloadQueue.status,
        builder: (context, queue, _) {
          final active = downloads.activeCount;
          final failed = downloads.failedCount > 0 || queue.failed > 0;
          final status = [
            if (active > 0) '$active 首下载中',
            if (queue.pending > queue.failed)
              queue.paused ? '批量下载已暂停' : '有待处理的下载任务',
            if (failed) '有失败的下载',
          ];
          return Semantics(
            value: status.isEmpty ? null : status.join('，'),
            child: IconButton(
              tooltip: '下载管理',
              onPressed: () {
                FocusManager.instance.primaryFocus?.unfocus();
                DownloadManagementSheet.show(context);
              },
              icon: Badge(
                isLabelVisible: status.isNotEmpty,
                backgroundColor:
                    failed ? AppColors.accent : AppColors.textSecondary,
                offset: const Offset(2, -1),
                child: const Icon(Icons.download_rounded,
                    color: AppColors.textMuted, size: 23),
              ),
            ),
          );
        },
      ),
    );
  }
}
