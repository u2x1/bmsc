import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:flutter/rendering.dart';
import 'package:bmsc/component/playing_card.dart';
import 'package:bmsc/service/audio_service.dart';
import 'package:bmsc/service/shared_preferences_service.dart';
import 'package:bmsc/util/audio_export.dart';
import 'package:bmsc/util/local_file_names.dart';
import 'package:bmsc/util/logger.dart';
import 'package:bmsc/util/mp4_metadata_writer.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import '../component/track_tile.dart';
import '../database_manager.dart';
import 'dart:io';

final _logger = LoggerUtils.getLogger('CacheScreen');

class CacheScreen extends StatefulWidget {
  const CacheScreen({super.key});

  @override
  State<StatefulWidget> createState() => _CacheScreenState();
}

class _CacheScreenState extends State<CacheScreen> {
  List<Map<String, dynamic>> cachedFiles = [];
  List<Map<String, dynamic>> filteredFiles = [];
  bool isLoading = true;
  bool isSearching = false;
  final TextEditingController _searchController = TextEditingController();
  bool isSelectionMode = false;
  Set<String> selectedItems = {};

  @override
  void initState() {
    super.initState();
    loadCachedFiles();
    _searchController.addListener(_filterFiles);
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _filterFiles() {
    final query = _searchController.text.toLowerCase();
    setState(() {
      if (query.isEmpty) {
        filteredFiles = List.from(cachedFiles);
      } else {
        filteredFiles = cachedFiles.where((file) {
          final title = file['title'].toString().toLowerCase();
          final artist = file['artist'].toString().toLowerCase();
          final bvidTitle = file['bvid_title'].toString().toLowerCase();
          return title.contains(query) ||
              artist.contains(query) ||
              bvidTitle.contains(query);
        }).toList();
      }
    });
  }

  Future<void> loadCachedFiles() async {
    final db = await DatabaseManager.database;
    final dbResults = await db.query(
      DatabaseManager.cacheTable,
      orderBy: 'createdAt DESC',
    );
    _logger.info('loadCachedFiles: $dbResults');

    final partCountRows = await db.rawQuery(
      'SELECT bvid, COUNT(*) AS cnt FROM ${DatabaseManager.entityTable} GROUP BY bvid',
    );
    final partCounts = <String, int>{
      for (final r in partCountRows) r['bvid'] as String: (r['cnt'] as int),
    };

    final results = (await Future.wait(dbResults.map((x) async {
      var entity = (await db.query(
        DatabaseManager.entityTable,
        where: 'bvid = ? AND cid = ?',
        whereArgs: [x['bvid'], x['cid']],
      ))
          .firstOrNull;

      if (entity == null) {
        return null;
      }

      final bvid = x['bvid'] as String;
      final isMulti = (partCounts[bvid] ?? 1) > 1;
      final resolved = resolveTrackExportMetadata(
        partTitle: (entity['part_title'] ?? '').toString(),
        bvidTitle: (entity['bvid_title'] ?? '').toString(),
        artist: (entity['artist'] ?? '').toString(),
        isMultiPart: isMulti,
      );

      return {
        'filePath': x['filePath'],
        'fileSize': x['fileSize'],
        'bvid': bvid,
        'cid': x['cid'],
        'createdAt': x['createdAt'],
        'title': resolved.title,
        'artist': resolved.artist,
        'album': resolved.album,
        'part': entity['part'],
        'bvid_title': entity['bvid_title'],
        'artUri': entity['art_uri'],
      };
    })))
        .whereType<Map<String, dynamic>>()
        .toList();

    if (!mounted) return;
    setState(() {
      cachedFiles = results;
      filteredFiles = results;
      isLoading = false;
    });
  }

  String getFileSize(int sizeInBytes) {
    if (sizeInBytes < 1024 * 1024) {
      return '${(sizeInBytes / 1024).toStringAsFixed(2)} KB';
    }
    return '${(sizeInBytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  Future<int> deleteCaches(List<Map<String, dynamic>> fileDatas) async {
    final itemsToRemove = <Map<String, dynamic>>[];
    var failedCount = 0;
    // 正在播放的缓存文件受保护（iOS 经本地代理流式读文件，删除会中断播放）
    final protectedPaths = <String>{
      ...?await DatabaseManager.cacheFileGuard?.call()
    };

    for (var fileData in fileDatas) {
      final bvid = fileData['bvid'];
      final cid = fileData['cid'];
      final filePath = fileData['filePath'] as String;
      if (protectedPaths.contains(filePath)) {
        failedCount++;
        _logger.warning('Skip deleting cache in use (playing): $filePath');
        continue;
      }
      try {
        // 主文件 + .mime + .part 伴生文件一并删除
        await DatabaseManager.deleteCacheFiles(filePath);

        final db = await DatabaseManager.database;
        await db.delete(
          DatabaseManager.cacheTable,
          where: 'bvid = ? AND cid = ?',
          whereArgs: [bvid, cid],
        );

        itemsToRemove.addAll(cachedFiles
            .where((item) => item['bvid'] == bvid && item['cid'] == cid));
      } catch (e) {
        failedCount++;
        _logger.severe('Failed to delete cache ${bvid}_$cid', e);
      }
    }

    cachedFiles.removeWhere((item) => itemsToRemove.contains(item));
    // Re-run the filter so filteredFiles stays in sync with cachedFiles
    _filterFiles();
    return failedCount;
  }

  Future<void> clearAllCache() async {
    try {
      final failedCount = await deleteCaches(cachedFiles);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(
                  failedCount == 0 ? '缓存已清空' : '缓存清空完成，$failedCount 个文件删除失败')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('缓存清空失败: $e')),
        );
      }
    }
  }

  void _toggleSearch() {
    setState(() {
      if (isSearching) {
        isSearching = false;
        _searchController.clear(); // Clear search when closing
        filteredFiles = cachedFiles; // Reset to show all files
      } else {
        isSearching = true;
      }
    });
  }

  bool _hasEmbeddedTitleAndArtist(File file) {
    try {
      final meta = readMetadata(file, getImage: false);
      return (meta.title?.trim().isNotEmpty ?? false) &&
          (meta.artist?.trim().isNotEmpty ?? false);
    } catch (_) {
      return false;
    }
  }

  Future<bool> saveToDownloads(
      Map<String, dynamic> file, String downloadPath) async {
    try {
      final sourceFile = File(file['filePath']);
      if (!await sourceFile.exists()) {
        throw Exception('Source file not found');
      }

      final downloadDir = Directory(downloadPath);
      if (!await downloadDir.exists()) {
        await downloadDir.create(recursive: true);
      }

      final bvid = file['bvid'].toString();
      final cid = file['cid'] as int;
      final title = (file['title'] ?? '').toString();
      final artist = (file['artist'] ?? '').toString();
      final album = file['album'] as String?;
      final artUri = file['artUri']?.toString();
      final info = TrackExportInfo(
        title: title,
        artist: artist,
        album: album,
        artUri: artUri,
      );

      final desiredName = buildDownloadFileName(
        title: title,
        artist: artist,
        bvid: bvid,
        cid: cid,
      );
      var targetPath = p.join(downloadDir.path, desiredName);
      var target = File(targetPath);
      if (await target.exists()) {
        if (await hasSameAudioTail(sourceFile, target)) {
          // 同一音频已导出且已有歌名/歌手标签：直接视为成功；若为旧版无标签
          // 导出文件，则原地补写标签升级
          if (_hasEmbeddedTitleAndArtist(target)) return true;
        } else {
          // 不同文件同名（多 P 分 P 标题相同等）：追加 (cid) 区分，不覆盖
          final withCid = appendCidToFileName(desiredName, cid);
          targetPath = p.join(downloadDir.path, withCid);
          target = File(targetPath);
          if (await target.exists()) {
            if (await hasSameAudioTail(sourceFile, target)) {
              if (_hasEmbeddedTitleAndArtist(target)) return true;
            } else {
              final unique = uniqueFileName(
                withCid,
                (name) => File(p.join(downloadDir.path, name)).existsSync(),
              );
              targetPath = p.join(downloadDir.path, unique);
              target = File(targetPath);
            }
          }
        }
      }

      await writeAudioWithMetadata(
        source: sourceFile,
        target: target,
        info: info,
      );
      return true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('保存失败: $e')),
        );
      }
      return false;
    }
  }

  void _toggleSelectionMode() {
    setState(() {
      isSelectionMode = !isSelectionMode;
      if (!isSelectionMode) {
        selectedItems.clear();
      }
    });
  }

  void _toggleItemSelection(String id) {
    setState(() {
      if (selectedItems.contains(id)) {
        selectedItems.remove(id);
      } else {
        selectedItems.add(id);
      }

      if (selectedItems.isEmpty) {
        isSelectionMode = false;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: isSelectionMode
            ? IconButton(
                icon: const Icon(Icons.close),
                onPressed: _toggleSelectionMode,
              )
            : null,
        title: isSelectionMode
            ? Text('已选择 ${selectedItems.length} 项')
            : (isSearching
                ? TextField(
                    controller: _searchController,
                    autofocus: true,
                    decoration: const InputDecoration(
                      hintText: '搜索标题或作者...',
                      border: InputBorder.none,
                    ),
                  )
                : const Text('缓存管理')),
        actions: [
          if (!isSelectionMode) ...[
            IconButton(
              icon: Icon(isSearching ? Icons.close : Icons.search),
              onPressed: _toggleSearch,
            ),
            IconButton(
              icon: const Icon(Icons.delete_sweep),
              onPressed: () {
                showDialog(
                  context: context,
                  builder: (BuildContext context) {
                    return AlertDialog(
                      title: const Text('清空缓存'),
                      content: const Text('确定要清空所有缓存吗？'),
                      actions: [
                        TextButton(
                          child: const Text('取消'),
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                        FilledButton(
                          style: FilledButton.styleFrom(
                            backgroundColor:
                                Theme.of(context).colorScheme.error,
                            foregroundColor:
                                Theme.of(context).colorScheme.onError,
                          ),
                          child: const Text('确定'),
                          onPressed: () {
                            Navigator.of(context).pop();
                            clearAllCache();
                          },
                        ),
                      ],
                    );
                  },
                );
              },
            ),
          ] else ...[
            IconButton(
              icon: const Icon(Icons.save),
              onPressed: selectedItems.isEmpty
                  ? null
                  : () {
                      final targets = filteredFiles
                          .where((f) => selectedItems
                              .contains('${f['bvid']}_${f['cid']}'))
                          .toList();
                      final ctx = context;
                      showDialog(
                        context: context,
                        builder: (context) => AlertDialog(
                          title: const Text('保存到本地'),
                          content:
                              Text('确定要保存这 ${targets.length} 个缓存文件到本地下载目录吗？'),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(context),
                              child: const Text('取消'),
                            ),
                            FilledButton(
                              onPressed: () async {
                                Navigator.pop(context);
                                final downloadPath =
                                    await SharedPreferencesService
                                        .getDownloadPath();

                                var successCount = 0;
                                for (var file in targets) {
                                  if (await saveToDownloads(
                                      file, downloadPath)) {
                                    successCount++;
                                  }
                                }
                                if (ctx.mounted) {
                                  ScaffoldMessenger.of(ctx).showSnackBar(
                                    SnackBar(
                                        content: Text(
                                            '已保存 $successCount/${targets.length} 个文件到 $downloadPath')),
                                  );
                                }
                                _toggleSelectionMode();
                              },
                              child: const Text('确定'),
                            ),
                          ],
                        ),
                      );
                    },
            ),
            IconButton(
              icon: const Icon(Icons.delete),
              onPressed: selectedItems.isEmpty
                  ? null
                  : () {
                      final targets = filteredFiles
                          .where((f) => selectedItems
                              .contains('${f['bvid']}_${f['cid']}'))
                          .toList();
                      final ctx = context;
                      showDialog(
                        context: context,
                        builder: (context) => AlertDialog(
                          title: const Text('删除缓存'),
                          content: Text('确定要删除这 ${targets.length} 个缓存文件吗？'),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(context),
                              child: const Text('取消'),
                            ),
                            FilledButton(
                              style: FilledButton.styleFrom(
                                backgroundColor:
                                    Theme.of(context).colorScheme.error,
                                foregroundColor:
                                    Theme.of(context).colorScheme.onError,
                              ),
                              onPressed: () async {
                                Navigator.pop(context);
                                final failedCount = await deleteCaches(targets);
                                if (ctx.mounted) {
                                  ScaffoldMessenger.of(ctx).showSnackBar(
                                    SnackBar(
                                        content: Text(failedCount == 0
                                            ? '已删除 ${targets.length} 个缓存文件'
                                            : '删除完成，${targets.length - failedCount} 个成功，$failedCount 个失败')),
                                  );
                                }
                                _toggleSelectionMode();
                              },
                              child: const Text('确定'),
                            ),
                          ],
                        ),
                      );
                    },
            ),
          ],
        ],
      ),
      body: isLoading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: loadCachedFiles,
              child: filteredFiles.isEmpty
                  ? ListView(
                      // Wrap Center in ListView for RefreshIndicator to work
                      children: [
                        SizedBox(
                          height: MediaQuery.of(context).size.height *
                              0.8, // Push content to center
                          child: Center(
                            child: Text(
                              _searchController.text.isEmpty
                                  ? '没有缓存文件'
                                  : '没有找到匹配的文件',
                            ),
                          ),
                        ),
                      ],
                    )
                  : ListView.builder(
                      scrollCacheExtent: ScrollCacheExtent.pixels(10000),
                      itemCount: filteredFiles.length,
                      itemBuilder: (context, index) {
                        final file = filteredFiles[index];
                        final fileSize = getFileSize(file['fileSize']);
                        final id = '${file['bvid']}_${file['cid']}';

                        return TrackTile(
                          key: Key(id),
                          title: file['title'],
                          author: file['artist'],
                          len: fileSize,
                          pic: file['artUri'],
                          album: file['album'] as String?,
                          view: DateTime.fromMillisecondsSinceEpoch(
                            file['createdAt'],
                          ).toString().substring(0, 19),
                          color: isSelectionMode && selectedItems.contains(id)
                              ? Theme.of(context).colorScheme.primaryContainer
                              : null,
                          onTap: isSelectionMode
                              ? () => _toggleItemSelection(id)
                              : () => AudioService.instance.then((x) =>
                                  x.playLocalAudio(file['bvid'], file['cid'])),
                          onAddToPlaylistButtonPressed: () => AudioService
                              .instance
                              .then((x) => x.addToPlaylistCachedAudio(
                                  file['bvid'], file['cid'])),
                          onLongPress: isSelectionMode
                              ? null
                              : () {
                                  if (!isSelectionMode) {
                                    _toggleSelectionMode();
                                    _toggleItemSelection(id);
                                  }
                                },
                        );
                      },
                    ),
            ),
      bottomNavigationBar: const PlayingCard(),
    );
  }
}
