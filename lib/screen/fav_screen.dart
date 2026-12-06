import 'dart:async';

import 'package:bmsc/component/recent_listening_grid.dart';
import 'package:bmsc/component/section_header.dart';
import 'package:bmsc/component/track_tile.dart';
import 'package:bmsc/database_manager.dart';
import 'package:bmsc/model/fav.dart';
import 'package:bmsc/model/local_track.dart';
import 'package:bmsc/service/audio_service.dart';
import 'package:bmsc/service/bilibili_service.dart';
import 'package:bmsc/service/local_music_service.dart';
import 'package:bmsc/service/section_habit_service.dart';
import 'package:bmsc/util/fav_selection.dart';
import 'package:bmsc/util/string.dart' as str_util;
import 'package:cached_network_image/cached_network_image.dart';
import 'package:bmsc/component/cover_frame.dart';
import 'package:flutter/material.dart';
import 'package:flutter_sticky_header/flutter_sticky_header.dart';
import '../service/shared_preferences_service.dart';
import 'fav_detail_screen.dart';
import 'local_music_screen.dart';
import 'login_screen.dart';
import 'recommendation_screen.dart';
import 'package:bmsc/util/logger.dart';

final logger = LoggerUtils.getLogger('FavScreen');

/// 收藏夹封面堆叠中，每层背层相对前一层向 ↗ 探出的固定步长（px）。
/// 三张卡片同大同比（16:9），按固定步长错位——右缘与顶边的
/// 探出宽度严格相等，避免按比例换算导致的探出宽度不一。
const _favCoverStackStep = 6.0;

class FavScreen extends StatefulWidget {
  final void Function(FavScreenState state)? onInit;

  /// 多选状态变化回调（供主页顶栏切换为批量操作栏）
  final void Function(bool active, int selectedCount)? onSelectionChanged;

  const FavScreen({super.key, this.onInit, this.onSelectionChanged});

  @override
  State<FavScreen> createState() => FavScreenState();
}

class FavScreenState extends State<FavScreen> {
  bool signedin = false;
  bool loadFailed = false;
  List<Fav> favList = [];
  List<Fav> collectedFavList = [];
  Set<int>? hideFav;

  /// 收藏夹批量隐藏多选状态（跨「我的收藏夹」与「收藏的收藏夹」）
  bool _selectionMode = false;
  Set<int> _selectedIds = {};

  /// 主页「我的收藏夹」「收藏的收藏夹」折叠状态（持久化，点击分区标题行切换）
  bool _mineCollapsed = false;
  bool _collectedCollapsed = false;

  static const _prefMineCollapsed = 'fav_section_mine_collapsed';
  static const _prefCollectedCollapsed = 'fav_section_collected_collapsed';

  Future<void> _loadCollapsedStates() async {
    final prefs = await SharedPreferencesService.instance;
    if (!mounted) return;
    setState(() {
      _mineCollapsed = prefs.getBool(_prefMineCollapsed) ?? false;
      _collectedCollapsed = prefs.getBool(_prefCollectedCollapsed) ?? false;
    });
  }

  Future<void> _toggleSectionCollapsed(bool isOwned) async {
    final next = isOwned ? !_mineCollapsed : !_collectedCollapsed;
    setState(() {
      if (isOwned) {
        _mineCollapsed = next;
      } else {
        _collectedCollapsed = next;
      }
    });
    final prefs = await SharedPreferencesService.instance;
    await prefs.setBool(
      isOwned ? _prefMineCollapsed : _prefCollectedCollapsed,
      next,
    );
  }

  bool get isSelectionMode => _selectionMode;
  int get selectedCount => _selectedIds.length;

  void _notifySelectionChanged() {
    widget.onSelectionChanged?.call(_selectionMode, _selectedIds.length);
  }

  /// 进入多选模式并预选指定收藏夹；若已在多选模式则切换其选中态
  void _enterSelectionMode(int initialId) {
    setState(() {
      if (_selectionMode) {
        _selectedIds = toggleFavSelection(_selectedIds, initialId);
      } else {
        _selectionMode = true;
        _selectedIds = {initialId};
      }
    });
    _notifySelectionChanged();
  }

  void _toggleSelection(int id) {
    setState(() {
      _selectedIds = toggleFavSelection(_selectedIds, id);
    });
    _notifySelectionChanged();
  }

  void _toggleSelectAllInSection(List<Fav> favs) {
    final visibleIds = _visibleFavs(favs).map((f) => f.id);
    setState(() {
      _selectedIds = toggleSelectAllFavs(_selectedIds, visibleIds);
    });
    _notifySelectionChanged();
  }

  /// 退出多选模式（由顶栏关闭按钮、系统返回键或退出登录触发）
  void exitSelectionMode() {
    if (!_selectionMode && _selectedIds.isEmpty) return;
    setState(() {
      _selectionMode = false;
      _selectedIds = {};
    });
    _notifySelectionChanged();
  }

  /// 刷新列表后裁剪已不可见的旧选中项
  void _pruneSelection() {
    if (!_selectionMode) return;
    final visibleIds = [
      ..._visibleFavs(favList).map((f) => f.id),
      ..._visibleFavs(collectedFavList).map((f) => f.id),
    ];
    final pruned = pruneFavSelection(_selectedIds, visibleIds);
    if (pruned.length != _selectedIds.length) {
      _selectedIds = pruned;
      _notifySelectionChanged();
    }
  }

  /// 批量隐藏已选中的收藏夹（支持撤销）
  Future<void> hideSelectedFavs() async {
    if (_selectedIds.isEmpty) return;
    final current = hideFav ?? <int>{};
    final result = applyBatchHide(current, _selectedIds);
    if (result.newlyHidden.isEmpty) {
      exitSelectionMode();
      return;
    }
    hideFav = result.nextHidden;
    final success = await SharedPreferencesService.saveFavHideList(hideFav!);
    if (!mounted) return;
    if (success) {
      final count = result.newlyHidden.length;
      final newlyHidden = result.newlyHidden;
      setState(() {
        _selectionMode = false;
        _selectedIds = {};
      });
      _notifySelectionChanged();
      final messenger = ScaffoldMessenger.of(context);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text('已隐藏 $count 个收藏夹'),
          persist: false,
          action: SnackBarAction(
            label: '撤销',
            onPressed: () async {
              final reverted = revertBatchHide(hideFav ?? <int>{}, newlyHidden);
              final ok =
                  await SharedPreferencesService.saveFavHideList(reverted);
              if (ok && mounted) {
                setState(() => hideFav = reverted);
              }
            },
          ),
        ),
      );
    } else {
      hideFav = revertBatchHide(hideFav!, result.newlyHidden);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('隐藏失败')),
      );
    }
  }

  List<Fav> _visibleFavs(List<Fav> favs) =>
      favs.where((f) => hideFav == null || !hideFav!.contains(f.id)).toList();

  /// 运行中登录态失效（如收藏操作触发 -101）时刷新到过期视图
  BilibiliService? _bs;
  VoidCallback? _sessionExpiredListener;

  bool get sessionExpired => _bs?.sessionExpired.value ?? false;

  /// 各收藏夹的本地缓存封面（供网格拼贴缩略图），键为收藏夹 id
  Map<int, List<String>> favCovers = {};

  /// 分区开关/排序的偏好读取 future 缓存：build 内临时新建 Future 会让
  /// FutureBuilder 每次 setState 都重新经历 waiting 态（吸顶 header
  /// 闪烁并多一轮异步等待）；设置页返回时由 refreshLoginState 重新
  /// 读取以应用变更
  late Future<bool> _showRecentFuture;
  late Future<bool> _showDailyFuture;
  late Future<bool> _showMineFuture;
  late Future<bool> _showCollectedFuture;
  late Future<bool> _showLocalFuture;
  late Future<List<String>> _sectionOrderFuture;

  /// 本地音乐板块预览：前 3 首 + 总数
  List<LocalTrack> _localTracks = [];
  int _localCount = 0;

  void _reloadSectionToggles() {
    _showRecentFuture = SharedPreferencesService.instance
        .then((prefs) => prefs.getBool('show_recent_listening') ?? true);
    _showDailyFuture = SharedPreferencesService.instance
        .then((prefs) => prefs.getBool('show_daily_recommendations') ?? true);
    _showMineFuture = SharedPreferencesService.instance
        .then((prefs) => prefs.getBool('show_my_favs') ?? true);
    _showCollectedFuture = SharedPreferencesService.instance
        .then((prefs) => prefs.getBool('show_collected_favs') ?? true);
    _showLocalFuture = SharedPreferencesService.instance
        .then((prefs) => prefs.getBool('show_local_music') ?? true);
    _sectionOrderFuture = SharedPreferencesService.getHomeSectionOrder();
  }

  @override
  void initState() {
    super.initState();
    _reloadSectionToggles();
    _loadCollapsedStates();
    widget.onInit?.call(this);
    // 播放页收藏/取消收藏后本地库会 bump favListVersion，
    // 此处重读本地缓存使主页收藏夹计数与封面即时更新
    DatabaseManager.favListVersion.addListener(_onFavListChanged);
    DatabaseManager.localMusicVersion.addListener(_onLocalMusicChanged);
    _loadLocalPreview();
    BilibiliService.instance.then((x) {
      if (!mounted) return;
      _bs = x;
      _sessionExpiredListener = () {
        if (!mounted) return;
        final nextSignedIn = _isSignedIn(x);
        setState(() {
          signedin = nextSignedIn;
        });
        if (!nextSignedIn) exitSelectionMode();
      };
      x.sessionExpired.addListener(_sessionExpiredListener!);
      setState(() {
        signedin = _isSignedIn(x);
      });
      if (signedin) {
        loadFavorites(local: true);
      }
    });
  }

  void _onFavListChanged() {
    loadFavorites(local: true);
  }

  void _onLocalMusicChanged() {
    _loadLocalPreview();
  }

  /// 登录态综合判定：有缓存 mid 且会话未失效（-101 过期信号）。
  /// 过期后不再以缓存 myInfo 撑起假登录态（收藏夹列表被匿名空
  /// 列表顶掉、收藏操作全部无响应）
  bool _isSignedIn(BilibiliService x) =>
      x.myInfo?.mid != null &&
      x.myInfo?.mid != 0 &&
      !x.sessionExpired.value;

  @override
  void dispose() {
    if (_bs != null && _sessionExpiredListener != null) {
      _bs!.sessionExpired.removeListener(_sessionExpiredListener!);
    }
    DatabaseManager.favListVersion.removeListener(_onFavListChanged);
    DatabaseManager.localMusicVersion.removeListener(_onLocalMusicChanged);
    super.dispose();
  }

  /// 本地音乐板块预览（仅 DB 查询 + 文件存在性清理，不访问网络）
  Future<void> _loadLocalPreview() async {
    final tracks = await LocalMusicService.getTracks();
    if (!mounted) return;
    setState(() {
      _localCount = tracks.length;
      _localTracks = tracks.take(3).toList();
    });
  }

  /// 点击预览条目：以完整曲库为队列从该曲开始播放
  Future<void> _playLocalTrack(int index) async {
    // 习惯学习：本次进入 App 首个主页板块播放的来源
    unawaited(SectionHabitService.recordPlaySource(kHomeSectionLocal));
    final tracks = await LocalMusicService.getTracks();
    if (index >= tracks.length) return;
    final service = await AudioService.instance;
    await service.playLocalTracks(tracks, index: index);
  }

  Future<void> refreshLoginState() async {
    // 设置页可能修改了分区开关，重新读取
    _reloadSectionToggles();
    final x = await BilibiliService.instance;
    if (!mounted) return;
    final nextSignedIn = _isSignedIn(x);
    setState(() {
      signedin = nextSignedIn;
    });
    if (nextSignedIn) {
      loadFavorites(local: true);
    } else {
      exitSelectionMode();
    }
  }

  Future<void> loadFavorites({bool local = false}) async {
    if (!mounted || !signedin) return;

    hideFav = await SharedPreferencesService.getFavHideList();

    if (local) {
      var cachedFavs = await DatabaseManager.getCachedFavList();
      var cachedCollectedFavs =
          await DatabaseManager.getCachedCollectedFavList();

      if (cachedFavs.isNotEmpty || cachedCollectedFavs.isNotEmpty) {
        if (!mounted) return;
        setState(() {
          favList = cachedFavs;
          collectedFavList = cachedCollectedFavs;
          _pruneSelection();
        });
        _loadFavCovers();
      } else {
        // 本地缓存为空（首次登录/刚清缓存）时本地加载静默无结果——
        // 回退到网络拉取，否则主页停留在空白状态（真机实测：
        // 登录后 got 0 cached favs 即止步）
        return loadFavorites();
      }

      logger.info(
          'got ${cachedFavs.length} cached favs and ${cachedCollectedFavs.length} collected favs');
    } else {
      BilibiliService.instance.then((x) async {
        if (!mounted) return;
        final uid = x.myInfo?.mid;
        if (uid == null || uid == 0) {
          return;
        }

        try {
          final ret = await x.getFavs(uid);
          final collectedRet = await x.getCollection(uid);

          if (!mounted) return;
          if (ret == null && collectedRet == null) {
            setState(() {
              loadFailed = true;
            });
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('加载失败')),
            );
            return;
          }
          setState(() {
            loadFailed = false;
            // 单侧加载失败（如瞬断网）时保留已有缓存数据，
            // 避免列表被清空
            favList = ret ?? favList;
            collectedFavList = collectedRet ?? collectedFavList;
            _pruneSelection();
          });
          _loadFavCovers();

          if (favList.isNotEmpty || collectedFavList.isNotEmpty) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('加载成功')),
            );
            logger.info(
                'got ${favList.length} favs and ${collectedFavList.length} collected favs from network');
          }
        } catch (e) {
          logger.severe('loadFavorites error: $e');

          if (!mounted) return;
          setState(() {
            loadFailed = true;
          });
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('加载失败')),
          );
        }
        logger.info('loadFavorites done');
      });
    }
  }

  /// 本次运行中已发起过封面补拉的收藏夹 id（每个收藏夹只补一次，
  /// 同时保证 _loadFavCovers ↔ _backfillMissingCovers 不会无限递归）
  final Set<int> _coverBackfillRequested = {};

  /// 加载各收藏夹的封面（仅 DB 查询，不访问网络），
  /// 供主页收藏夹网格的封面拼贴缩略图使用；
  /// 无本地歌曲封面缓存的回退到列表 API 返回的收藏夹自身封面。
  Future<void> _loadFavCovers() async {
    final covers = await DatabaseManager.getFavCoverPreviews(
      favList.map((f) => f.id).toList(),
      collectedFavList.map((f) => f.id).toList(),
    );
    for (final fav in [...favList, ...collectedFavList]) {
      final cover = fav.cover;
      if ((covers[fav.id] ?? []).isEmpty && cover != null && cover.isNotEmpty) {
        covers[fav.id] = [cover];
      }
    }
    if (!mounted) return;
    setState(() => favCovers = covers);
    _backfillMissingCovers(covers);
  }

  /// 封面不足 3 张的收藏夹：只有收藏夹自身封面一张图时堆叠会失效
  ///（只能垫纯色层），后台低并发补拉其第一页内容增量缓存，
  /// 让真实封面堆叠生效；完成后重新加载封面。
  Future<void> _backfillMissingCovers(Map<int, List<String>> covers) async {
    final missing = [
      for (final f in favList)
        if ((covers[f.id] ?? []).length < 3 &&
            !_coverBackfillRequested.contains(f.id))
          (f.id, true),
      for (final f in collectedFavList)
        if ((covers[f.id] ?? []).length < 3 &&
            !_coverBackfillRequested.contains(f.id))
          (f.id, false),
    ];
    if (missing.isEmpty) return;
    _coverBackfillRequested.addAll(missing.map((e) => e.$1));
    final bs = await BilibiliService.instance;
    // 逐个补齐（低并发），避免短时间大量请求触发风控
    for (final (id, isOwned) in missing) {
      if (isOwned) {
        await bs.cacheFavFirstPageMetas(id);
      } else {
        await bs.cacheCollectionFirstPageMetas(id);
      }
      if (!mounted) return;
    }
    if (!mounted) return;
    await _loadFavCovers();
  }

  Future<void> _showCreateFolderDialog() async {
    final nameController = TextEditingController();
    bool isPrivate = false;

    final result = await showDialog<(String, bool)>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('创建收藏夹'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                decoration: const InputDecoration(
                  labelText: '收藏夹名称',
                  hintText: '请输入收藏夹名称',
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Checkbox(
                    value: isPrivate,
                    onChanged: (value) => setState(() => isPrivate = value!),
                  ),
                  const Text('设为私密收藏夹'),
                ],
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () {
                if (nameController.text.trim().isEmpty) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('请输入收藏夹名称')),
                  );
                  return;
                }
                Navigator.pop(context, (
                  nameController.text.trim(),
                  isPrivate,
                ));
              },
              child: const Text('创建'),
            ),
          ],
        ),
      ),
    );

    if (result != null) {
      final folderId =
          await BilibiliService.instance.then((x) => x.createFavFolder(
                result.$1,
                hide: result.$2,
              ));

      if (folderId != null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('创建成功')),
          );
          loadFavorites();
        }
      } else {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('创建失败')),
          );
        }
      }
    }
  }

  Future<void> _showEditFolderDialog(Fav fav) async {
    final nameController = TextEditingController(text: fav.title);

    final result = await showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('编辑收藏夹'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                decoration: const InputDecoration(
                  labelText: '收藏夹名称',
                  hintText: '请输入收藏夹名称',
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () {
                if (nameController.text.trim().isEmpty) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('请输入收藏夹名称')),
                  );
                  return;
                }
                Navigator.pop(context, nameController.text.trim());
              },
              child: const Text('保存'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
          ],
        ),
      ),
    );

    if (result != null) {
      final success =
          await BilibiliService.instance.then((x) => x.editFavFolder(
                fav.id,
                result,
              ));

      if (success == true) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('修改成功')),
          );
          loadFavorites();
        }
      } else {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('修改失败')),
          );
        }
      }
    }
  }

  Future<void> _showDeleteConfirmation(Fav fav) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除收藏夹'),
        content: Text('确定要删除收藏夹"${fav.title}"吗？此操作不可恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error,
            ),
            child: const Text('删除'),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      final success =
          await BilibiliService.instance.then((x) => x.deleteFavFolder(fav.id));
      if (success == true) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('删除成功')),
          );
          loadFavorites();
        }
      } else {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('删除失败')),
          );
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // 不使用顶部「云收藏夹」栏，新建/刷新入口
      // 移至「我的收藏夹」分区标题行
      body: !signedin
          ? CustomScrollView(
              slivers: [
                // 未登录/登录已过期：B 站相关板块收起为登录引导，
                // 本地音乐板块不受影响（本地播放无需账号）
                SliverToBoxAdapter(
                  child: SizedBox(
                    height: MediaQuery.of(context).size.height * 0.35,
                    child: Center(
                      // 未登录：点击直接进入登录页，登录成功后原地刷新收藏夹
                      child: InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () async {
                          final loggedIn = await Navigator.push<bool>(
                            context,
                            MaterialPageRoute<bool>(
                                builder: (_) => const LoginScreen()),
                          );
                          if (loggedIn == true && mounted) {
                            await refreshLoginState();
                          }
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 24, vertical: 16),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                sessionExpired
                                    ? Icons.error_outline
                                    : Icons.lock_outline,
                                size: 48,
                                color: sessionExpired
                                    ? Theme.of(context).colorScheme.error
                                    : Colors.grey,
                              ),
                              const SizedBox(height: 12),
                              Text(
                                sessionExpired ? '登录已过期' : '请先登录',
                                style: TextStyle(
                                  fontSize: 16,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .secondary,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                sessionExpired ? '点击重新登录' : '点击登录',
                                style: TextStyle(
                                  fontSize: 13,
                                  color:
                                      Theme.of(context).colorScheme.primary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                ..._buildOrderedSection(kHomeSectionLocal),
              ],
            )
          : loadFailed && favList.isEmpty && collectedFavList.isEmpty
              ? Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Icon(Icons.error_outline,
                          size: 64, color: Colors.grey),
                      const SizedBox(height: 16),
                      Text(
                        '加载失败',
                        style: TextStyle(
                          fontSize: 16,
                          color: Theme.of(context).colorScheme.secondary,
                        ),
                      ),
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: loadFavorites,
                        child: const Text('重试'),
                      ),
                    ],
                  ),
                )
              : FutureBuilder<List<String>>(
                  future: _sectionOrderFuture,
                  builder: (context, snapshot) {
                    final order = snapshot.data ?? kDefaultHomeSectionOrder;
                    return CustomScrollView(
                      slivers: [
                        // 板块顺序由设置页「主页板块排序」决定，
                        // 各板块可见性规则不变（见 _buildOrderedSection）
                        for (final key in order) ..._buildOrderedSection(key),
                      ],
                    );
                  },
                ),
    );
  }

  /// 按 key 产出各板块 sliver（全部受「主页板块」设置开关控制）：
  /// - 每日推荐：header 吸顶，整行可点击；推荐基于收藏夹，无收藏夹时不显示
  /// - 最近在听：九宫格页卡，header 吸顶
  /// - 我的收藏夹：header 吸顶 + 封面拼贴九宫格；标题行常驻，保证空列表
  ///   时仍可从尾部按钮新建/刷新
  /// - 收藏的收藏夹：header 吸顶 + 封面拼贴九宫格，顶部通栏分隔条与
  ///   上一分区界限明确；无收藏时不显示
  List<Widget> _buildOrderedSection(String key) {
    switch (key) {
      case kHomeSectionDaily:
        return [
          if (favList.isNotEmpty || collectedFavList.isNotEmpty)
            _buildDailyRecommendSection(),
        ];
      case kHomeSectionRecent:
        return [_buildRecentSection()];
      case kHomeSectionMine:
        return [_buildMineSection()];
      case kHomeSectionCollected:
        return [_buildCollectedSection()];
      case kHomeSectionLocal:
        return [_buildLocalSection()];
      default:
        return const [];
    }
  }

  /// 板块「本地音乐」：受「主页板块」设置开关控制；不依赖登录态。
  /// header 吸顶可点击进入曲库页；内容预览前 3 首（点击即以完整
  /// 曲库为队列播放），空库时显示导入引导。
  Widget _buildLocalSection() {
    return FutureBuilder<bool>(
      future: _showLocalFuture,
      builder: (context, snapshot) {
        if (!snapshot.hasData || !snapshot.data!) {
          return const SliverToBoxAdapter(child: SizedBox());
        }
        final scheme = Theme.of(context).colorScheme;
        return SliverStickyHeader(
          header: SectionHeader(
            icon: Icons.library_music_outlined,
            title: '本地音乐',
            count: _localCount == 0 ? null : _localCount,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    '进入曲库',
                    style: TextStyle(fontSize: 13, color: scheme.secondary),
                  ),
                ),
                Icon(Icons.chevron_right, size: 18, color: scheme.secondary),
              ],
            ),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute<Widget>(
                  builder: (_) =>
                      const LocalMusicScreen(homeSection: kHomeSectionLocal)),
            ).then((_) => _loadLocalPreview()),
          ),
          sliver: SliverToBoxAdapter(child: _buildLocalPreview(scheme)),
        );
      },
    );
  }

  /// 本地音乐板块内容：前 3 首预览（TrackTile，与全局列表风格一致）；
  /// 空库时为导入引导卡片
  Widget _buildLocalPreview(ColorScheme scheme) {
    if (_localTracks.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute<Widget>(
                builder: (_) =>
                    const LocalMusicScreen(homeSection: kHomeSectionLocal)),
          ).then((_) => _loadLocalPreview()),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              children: [
                Icon(Icons.add_circle_outline, color: scheme.primary),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('导入本地音乐',
                          style: TextStyle(fontWeight: FontWeight.w600)),
                      Text(
                        '设备中的音频文件，无需联网也能听',
                        style: TextStyle(fontSize: 12, color: scheme.secondary),
                      ),
                    ],
                  ),
                ),
                Icon(Icons.chevron_right, size: 18, color: scheme.secondary),
              ],
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
      child: Column(
        children: [
          for (var i = 0; i < _localTracks.length; i++)
            TrackTile(
              pic: _localTracks[i].coverPath != null
                  ? 'file://${_localTracks[i].coverPath}'
                  : null,
              title: _localTracks[i].title,
              author: _localTracks[i].artist,
              album: _localTracks[i].album.isEmpty
                  ? null
                  : _localTracks[i].album,
              len: _localTracks[i].duration > 0
                  ? str_util.duration(_localTracks[i].duration)
                  : '--:--',
              onTap: () => _playLocalTrack(i),
            ),
        ],
      ),
    );
  }

  /// 板块「我的收藏夹」：受「主页板块」设置开关控制。
  /// 返回 sliver 供 CustomScrollView 使用。
  Widget _buildMineSection() {
    return FutureBuilder<bool>(
      future: _showMineFuture,
      builder: (context, snapshot) {
        if (!snapshot.hasData || !snapshot.data!) {
          return const SliverToBoxAdapter(child: SizedBox());
        }
        return SliverStickyHeader(
          header: SectionHeader(
            icon: Icons.folder_outlined,
            title: '我的收藏夹',
            count: favList.isEmpty ? null : _visibleCount(favList),
            collapsed: _mineCollapsed,
            onTap: () => _toggleSectionCollapsed(true),
            trailing: _selectionMode
                ? _buildSectionSelectAllButton(favList)
                : _buildFavActions(),
          ),
          sliver: _mineCollapsed
              ? const SliverToBoxAdapter(child: SizedBox())
              : _buildFavSectionBody(favList, true),
        );
      },
    );
  }

  /// 板块「收藏的收藏夹」：受「主页板块」设置开关控制；
  /// 无收藏时不显示。返回 sliver 供 CustomScrollView 使用。
  Widget _buildCollectedSection() {
    return FutureBuilder<bool>(
      future: _showCollectedFuture,
      builder: (context, snapshot) {
        if (!snapshot.hasData || !snapshot.data!) {
          return const SliverToBoxAdapter(child: SizedBox());
        }
        final visibleCollectedCount = _visibleCount(collectedFavList);
        return SliverMainAxisGroup(
          slivers: [
            if (visibleCollectedCount > 0) ...[
              const SliverToBoxAdapter(child: SectionDivider()),
              SliverStickyHeader(
                header: SectionHeader(
                  icon: Icons.star_outline,
                  title: '收藏的收藏夹',
                  count: visibleCollectedCount,
                  collapsed: _collectedCollapsed,
                  onTap: () => _toggleSectionCollapsed(false),
                  trailing: _selectionMode
                      ? _buildSectionSelectAllButton(collectedFavList)
                      : null,
                ),
                sliver: _collectedCollapsed
                    ? const SliverToBoxAdapter(child: SizedBox())
                    : _buildFavSectionBody(collectedFavList, false),
              ),
            ],
          ],
        );
      },
    );
  }

  /// 收藏夹板块内容（返回 sliver）：封面拼贴九宫格；
  /// 两个板块都为空时显示占位提示。
  /// 使用懒加载 SliverGrid 替代原 shrinkWrap GridView：
  /// 单元格按需构建，滚动经过时不再整区全量布局/重绘
  Widget _buildFavSectionBody(List<Fav> favs, bool isOwned) {
    if (favList.isEmpty && collectedFavList.isEmpty) {
      return SliverToBoxAdapter(
        child: SizedBox(
          height: MediaQuery.of(context).size.height * 0.5,
          child: Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.folder_outlined, size: 64, color: Colors.grey),
                const SizedBox(height: 16),
                Text(
                  '暂无收藏夹',
                  style: TextStyle(
                    fontSize: 16,
                    color: Theme.of(context).colorScheme.secondary,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }
    final visible = _visibleFavs(favs);
    return _buildFavGrid(visible, isOwned);
  }

  /// 板块二「最近在听」：受「显示最近在听」设置开关控制。
  /// 返回 sliver 供 CustomScrollView 使用。
  Widget _buildRecentSection() {
    return FutureBuilder<bool>(
      future: _showRecentFuture,
      builder: (context, snapshot) {
        if (!snapshot.hasData || !snapshot.data!) {
          return const SliverToBoxAdapter(child: SizedBox());
        }
        return const RecentListeningGrid();
      },
    );
  }

  /// 板块一「每日推荐」：吸顶分区标题，整行可点击进入推荐页，
  /// 底部通栏分隔条与下一分区界限明确。
  /// 仍受「显示每日推荐」设置开关控制。
  /// 返回 sliver 供 CustomScrollView 使用。
  Widget _buildDailyRecommendSection() {
    return FutureBuilder<bool>(
      future: _showDailyFuture,
      builder: (context, snapshot) {
        if (!snapshot.hasData || !snapshot.data!) {
          return const SliverToBoxAdapter(child: SizedBox());
        }
        final scheme = Theme.of(context).colorScheme;
        return SliverStickyHeader(
          header: SectionHeader(
            icon: Icons.auto_awesome,
            title: '每日推荐',
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    '基于收藏夹的推荐',
                    style: TextStyle(fontSize: 13, color: scheme.secondary),
                  ),
                ),
                Icon(Icons.chevron_right, size: 18, color: scheme.secondary),
              ],
            ),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute<Widget>(
                  builder: (_) => const RecommendationScreen()),
            ),
          ),
          sliver: const SliverToBoxAdapter(child: SectionDivider()),
        );
      },
    );
  }

  /// 多选模式下分区标题行尾部的「全选 / 取消全选」按钮。
  Widget? _buildSectionSelectAllButton(List<Fav> favs) {
    final visible = _visibleFavs(favs);
    if (visible.isEmpty) return null;
    final allSelected =
        isAllFavsSelected(_selectedIds, visible.map((f) => f.id));
    return TextButton(
      style: TextButton.styleFrom(
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        minimumSize: const Size(0, 32),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      onPressed: () => _toggleSelectAllInSection(favs),
      child: Text(allSelected ? '取消全选' : '全选'),
    );
  }

  /// 「我的收藏夹」标题行尾部动作：刷新 + 新建收藏夹
  ///（顶部「云收藏夹」栏移除后入口移至此处）。
  Widget _buildFavActions() {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          icon: const Icon(Icons.refresh, size: 20),
          tooltip: '刷新',
          visualDensity: VisualDensity.compact,
          onPressed: loadFavorites,
        ),
        IconButton(
          icon: const Icon(Icons.add, size: 20),
          tooltip: '创建收藏夹',
          visualDensity: VisualDensity.compact,
          onPressed: _showCreateFolderDialog,
        ),
      ],
    );
  }

  int _visibleCount(List<Fav> favs) =>
      favs.where((f) => hideFav == null || !hideFav!.contains(f.id)).length;

  /// 收藏夹九宫格（返回 sliver）：与「最近在听」一致的 3 列网格布局，
  /// 更紧凑；封面为夹内歌曲封面的堆叠拼贴（本地缓存），点击进入收藏夹，
  /// 封面右上角 ⋮ 按钮弹出操作菜单。
  /// SliverGrid.builder 懒加载：仅构建可视区附近的格子。
  Widget _buildFavGrid(List<Fav> favs, bool isOwned) {
    const spacing = 10.0;
    // 封面区高 = 主体封面（恰好 16:9）+ 两层固定步长探出；
    // 格高 = 封面区高 + 间距 + 两行标题 + 一行计数
    final cellWidth = (MediaQuery.sizeOf(context).width - 48 - spacing * 2) / 3;
    final coverHeight =
        (cellWidth - _favCoverStackStep * 2) * 9 / 16 + _favCoverStackStep * 2;
    // 文字区预算随系统字体缩放（标题 2 行 + 计数 1 行 + 少量余量），
    // 固定预算在系统大字体下会溢出（分屏/小窗同理）
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    final cellHeight = coverHeight + 4 + 46 * textScale;
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
      sliver: SliverGrid.builder(
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          mainAxisSpacing: spacing + 6,
          crossAxisSpacing: spacing,
          childAspectRatio: cellWidth / cellHeight,
        ),
        itemCount: favs.length,
        itemBuilder: (context, i) => _buildFavCell(favs[i], isOwned),
      ),
    );
  }

  Widget _buildFavCell(Fav fav, bool isOwned) {
    final scheme = Theme.of(context).colorScheme;
    final covers = favCovers[fav.id] ?? const <String>[];
    final selected = _selectionMode && _selectedIds.contains(fav.id);
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: _selectionMode
          ? () => _toggleSelection(fav.id)
          : () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (context) => FavDetailScreen(
                    fav: fav,
                    isCollected: !isOwned,
                    // 板块归因：详情页内的播放记到所属主页板块（习惯学习）
                    homeSection:
                        isOwned ? kHomeSectionMine : kHomeSectionCollected,
                  ),
                ),
              );
            },
      onLongPress: () => _enterSelectionMode(fav.id),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 封面堆叠：三张 16:9 卡片按固定步长向 ↗ 错位；
          // 各层自带圆角描边投影（见 _buildFavCover）
          _buildFavCover(covers, scheme, selected: selected),
          const SizedBox(height: 4),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      fav.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11, height: 1.3),
                    ),
                    Text(
                      '${fav.mediaCount} 个视频',
                      // 窄窗（分屏/小窗）下禁止换行：格高固定，
                      // 换行会把 cell 内容顶出底部
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 10, color: scheme.secondary),
                    ),
                  ],
                ),
              ),
              // 操作入口放在文字元信息旁（语义对象是收藏夹而非封面图），
              // 不再遮挡封面；多选模式下隐藏以避免与点击选中冲突
              if (!_selectionMode)
                InkWell(
                  customBorder: const CircleBorder(),
                  onTap: () => _showFavActions(fav, isOwned),
                  child: Padding(
                    padding: const EdgeInsets.all(2),
                    child: Icon(Icons.more_vert,
                        size: 16, color: scheme.secondary),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// 封面堆叠：三张完全同大的 16:9 卡片，按固定步长 [_favCoverStackStep]
  /// 向 ↗ 逐级错位——打分最高的封面为视觉主体（左下），背层的右缘
  /// 与顶边探出宽度严格相等（各一个步长），翻页方向明确且步进均匀；
  /// 不足 3 张封面时用纯色卡片垫底，保持「一叠」的形态。
  /// 无缓存时整体回退文件夹图标占位。
  ///（封面图为 B 站 CDN 16:9 裁剪 320×180，适配 3x 视网膜）
  Widget _buildFavCover(List<String> covers, ColorScheme scheme,
      {bool selected = false}) {
    final selectionOverlay = _selectionMode
        ? Positioned.fill(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOut,
              alignment: Alignment.center,
              color: selected
                  ? scheme.primary.withValues(alpha: 0.35)
                  : Colors.black.withValues(alpha: 0.22),
              child: Icon(
                selected
                    ? Icons.check_circle
                    : Icons.radio_button_unchecked,
                color: selected
                    ? Colors.white
                    : Colors.white.withValues(alpha: 0.85),
                size: 26,
              ),
            ),
          )
        : null;

    final placeholder = Container(
      color: scheme.primaryContainer,
      child: Icon(Icons.folder_outlined, color: scheme.primary, size: 32),
    );
    if (covers.isEmpty) {
      return AspectRatio(
        aspectRatio: 16 / 9,
        child: CoverFrame(
          child: Stack(
            fit: StackFit.expand,
            children: [
              placeholder,
              if (selectionOverlay != null) selectionOverlay,
            ],
          ),
        ),
      );
    }

    // i 为 null 时用纯色卡片垫底，半透明黑罩压暗分层次；
    // 黑罩替代 ColorFiltered(darken)：对半透明黑色两者效果一致
    //（均为 (1-a)·I），但省去每层的 ColorFiltered saveLayer。
    // 每层带描边；只有主体带投影（投影落在背层上即可分出层次），
    // 每个收藏夹只画一个模糊阴影，网格滚动时开销最小
    Widget layer(int? i, double scrim, double shadow,
            {bool showSelection = false}) =>
        CoverFrame(
          shadow: shadow,
          child: Stack(
            fit: StackFit.expand,
            children: [
              i != null
                  ? _coverImage(
                      covers[i], Container(color: scheme.primaryContainer))
                  : Container(color: scheme.primaryContainer),
              if (scrim > 0)
                Container(color: Colors.black.withValues(alpha: scrim)),
              if (showSelection && selectionOverlay != null) selectionOverlay,
            ],
          ),
        );

    return LayoutBuilder(
      builder: (context, constraints) {
        const step = _favCoverStackStep;
        // 三张卡片同大同比（16:9）：宽扣掉两个步长，高加回两个步长
        final cardW = constraints.maxWidth - step * 2;
        final cardH = cardW * 9 / 16;
        return SizedBox(
          height: cardH + step * 2,
          child: Stack(
            // 投影会画到堆叠边界之外，不能裁掉
            clipBehavior: Clip.none,
            children: [
              // 底层（第三张或纯色层）：最右上
              Positioned(
                right: 0,
                top: 0,
                width: cardW,
                height: cardH,
                child: layer(covers.length > 2 ? 2 : null, 0.3, 0),
              ),
              // 中层（第二张或纯色层）：向左下退一个步长
              Positioned(
                left: step,
                top: step,
                width: cardW,
                height: cardH,
                child: layer(covers.length > 1 ? 1 : null, 0.15, 0),
              ),
              // 主体（第一张）：左下
              Positioned(
                left: 0,
                bottom: 0,
                width: cardW,
                height: cardH,
                child: layer(0, 0, 1, showSelection: true),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _coverImage(String url, Widget fallback) {
    return CachedNetworkImage(
      // 与「最近在听」一致的 16:9 裁剪（320×180 适配 3x 视网膜），
      // 方形裁剪会把 16:9 原图两侧裁掉再放大，辨识度差
      imageUrl: '$url@320w_180h_1c',
      fit: BoxFit.cover,
      placeholder: (_, __) => fallback,
      errorWidget: (_, __, ___) => fallback,
    );
  }

  /// 收藏夹操作菜单（网格 ⋮ 按钮或长按触发）
  void _showFavActions(Fav fav, bool isOwned) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isOwned) ...[
              ListTile(
                leading: const Icon(Icons.playlist_add),
                title: const Text('添加到播放列表'),
                onTap: () async {
                  Navigator.pop(context);
                  // 习惯学习：主页「我的收藏夹」板块直接发起的播放
                  unawaited(SectionHabitService.recordPlaySource(
                      kHomeSectionMine));
                  final bvids = await DatabaseManager.getCachedFavBvids(fav.id);
                  if (!context.mounted) return;
                  if (bvids.isEmpty) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('本地缓存为空，请先打开收藏夹加载内容')),
                    );
                    return;
                  }
                  await AudioService.instance.then((x) => x.playByBvids(bvids));
                },
              ),
              ListTile(
                leading: const Icon(Icons.star_outline),
                title: const Text('设为默认收藏夹'),
                onTap: () async {
                  Navigator.pop(context);
                  await SharedPreferencesService.setDefaultFavFolder(
                      fav.id, fav.title);
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('已将 ${fav.title} 设为默认收藏夹'),
                      ),
                    );
                  }
                },
              ),
              ListTile(
                leading: const Icon(Icons.edit),
                title: const Text('编辑收藏夹'),
                onTap: () {
                  Navigator.pop(context);
                  _showEditFolderDialog(fav);
                },
              ),
              ListTile(
                leading: Icon(Icons.delete,
                    color: Theme.of(context).colorScheme.error),
                title: Text('删除收藏夹',
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error)),
                onTap: () {
                  Navigator.pop(context);
                  _showDeleteConfirmation(fav);
                },
              ),
            ],
            ListTile(
              leading: const Icon(Icons.visibility_off),
              title: const Text('隐藏收藏夹'),
              onTap: () async {
                Navigator.pop(context);
                hideFav ??= <int>{};
                hideFav!.add(fav.id);
                final success =
                    await SharedPreferencesService.saveFavHideList(hideFav!);
                if (success == true) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('隐藏成功')),
                    );
                    setState(() {});
                  }
                } else {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('隐藏失败')),
                    );
                  }
                  hideFav!.remove(fav.id);
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.checklist),
              title: const Text('批量隐藏'),
              onTap: () {
                Navigator.pop(context);
                _enterSelectionMode(fav.id);
              },
            ),
          ],
        ),
      ),
    );
  }
}
