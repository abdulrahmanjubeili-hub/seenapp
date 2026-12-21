import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'backup_restore_service.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SeenApp());
}

class SeenApp extends StatelessWidget {
  const SeenApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'seen',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF101012),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF4FD1C5),
          secondary: Color(0xFF4FD1C5),
          surface: Color(0xFF1B1B1F),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF16161A),
          foregroundColor: Colors.white,
          elevation: 0,
        ),
      ),
      builder: (context, child) {
        return Directionality(
          textDirection: TextDirection.rtl,
          child: child ?? const SizedBox.shrink(),
        );
      },
      home: const HomeScreen(),
    );
  }
}

class _AlbumSummary {
  final AssetPathEntity entity;
  final int count;
  final bool looksLikeScreenshot;

  const _AlbumSummary({
    required this.entity,
    required this.count,
    required this.looksLikeScreenshot,
  });
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  static const String _tagsKey = 'seen_tags_by_asset_v1';
  static const String _allTagsKey = 'seen_all_tags_v1';
  static const String _albumModeKey = 'seen_album_mode_v1';
  static const int _pageSize = 120;

  // طلب وفحص الإذن بنفس الخيار: صور فقط (بدون فيديو)
  static const PermissionRequestOption _permOption = PermissionRequestOption(
    androidPermission: AndroidPermission(
      type: RequestType.image,
      mediaLocation: false,
    ),
  );

  String _albumMode = 'auto';

  PermissionState? _permissionState;
  bool _hasAccess = false;
  bool _accessViaProbe = false;
  bool _isLoading = true;
  bool _isLoadingMore = false;
  bool _reloadInFlight = false;
  bool _hasMore = false;
  int _nextOffset = 0;
  String? _errorMessage;

  List<_AlbumSummary> _allAlbums = [];
  List<AssetPathEntity> _activePaths = [];
  String _activeSourceLabel = 'تلقائي (لقطات الشاشة)';

  List<AssetEntity> _assets = [];
  final Set<String> _loadedAssetIds = {};

  Map<String, List<String>> _imageTags = {};
  List<String> _allTags = [];

  String _selectedFilter = '__all__';
  String _searchQuery = '';
  final TextEditingController _searchController = TextEditingController();

  final Set<String> _selectedIds = {};
  bool get _isSelectionMode => _selectedIds.isNotEmpty;

  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scrollController.addListener(_onScroll);
    _bootstrap();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_isLoading) {
      // تحديث صامت: بدون Spinner وبدون ضياع مكان التمرير
      _loadGallery(requestDialog: false, silent: true);
    }
  }

  void _onScroll() {
    if (!_scrollController.hasClients) {
      return;
    }
    final position = _scrollController.position;
    if (position.pixels >= position.maxScrollExtent - 400 &&
        !_isLoadingMore &&
        _hasMore &&
        _activePaths.length == 1) {
      _loadMoreFromSinglePath();
    }
  }

  /// يتأكد أن الشبكة ممتلئة: إذا كانت نتيجة الفلترة قليلة ولا تملأ الشاشة
  /// (فلا يوجد تمرير)، يحمّل صفحات إضافية تلقائياً.
  void _scheduleFillCheck() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _isLoadingMore ||
          _isLoading ||
          !_hasMore ||
          _activePaths.length != 1) {
        return;
      }
      if (!_scrollController.hasClients) {
        // الشبكة غير ظاهرة (نتائج فارغة بسبب الفلتر) ← حمّل المزيد
        if (_hasAccess) {
          _loadMoreFromSinglePath();
        }
        return;
      }
      final position = _scrollController.position;
      if (position.pixels >= position.maxScrollExtent - 400) {
        _loadMoreFromSinglePath();
      }
    });
  }

  Future<void> _bootstrap() async {
    await _loadSavedState();
    await _loadGallery(requestDialog: true);
  }

  Future<void> _loadSavedState() async {
    final prefs = await SharedPreferences.getInstance();
    final rawMap = prefs.getString(_tagsKey);
    final rawTags = prefs.getStringList(_allTagsKey);
    final savedAlbumMode = prefs.getString(_albumModeKey);

    final decodedMap = <String, List<String>>{};
    if (rawMap != null && rawMap.isNotEmpty) {
      try {
        final dynamic jsonObj = jsonDecode(rawMap);
        if (jsonObj is Map) {
          jsonObj.forEach((key, value) {
            if (key is String && value is List) {
              decodedMap[key] = value
                  .map((e) => e.toString().trim())
                  .where((e) => e.isNotEmpty)
                  .toSet()
                  .toList();
            }
          });
        }
      } catch (_) {}
    }

    final tagsSet = <String>{...?rawTags};
    for (final list in decodedMap.values) {
      tagsSet.addAll(list);
    }

    if (!mounted) {
      return;
    }
    setState(() {
      _imageTags = decodedMap;
      _allTags = tagsSet.toList()..sort();
      _albumMode = (savedAlbumMode == null || savedAlbumMode.isEmpty)
          ? 'auto'
          : savedAlbumMode;
    });
  }

  Future<void> _persistTags() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_tagsKey, jsonEncode(_imageTags));
    await prefs.setStringList(_allTagsKey, _allTags);
  }

  Future<void> _persistAlbumMode(String mode) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_albumModeKey, mode);
  }

  bool _isScreenshotAlbumName(String rawName) {
    final lower = rawName.toLowerCase().trim();
    return lower.contains('screenshot') ||
        lower.contains('screen_shot') ||
        lower.contains('screen shot') ||
        lower.contains('لقطات') ||
        lower.contains('لقطة') ||
        lower.contains('الشاشة') ||
        lower.contains('شاشة');
  }

  Future<void> _loadGallery({
    required bool requestDialog,
    bool silent = false,
  }) async {
    if (!mounted) {
      return;
    }
    if (_reloadInFlight) {
      if (silent) {
        return;
      }
      while (_reloadInFlight) {
        await Future<void>.delayed(const Duration(milliseconds: 60));
        if (!mounted) {
          return;
        }
      }
    }
    _reloadInFlight = true;

    if (!silent) {
      setState(() {
        _isLoading = true;
        _errorMessage = null;
      });
    }

    try {
      final PermissionState ps = requestDialog
          ? await PhotoManager.requestPermissionExtend(
              requestOption: _permOption,
            )
          : await PhotoManager.getPermissionState(
              requestOption: _permOption,
            );

      debugPrint(
        'SEEN perm => ${ps.name} | isAuth=${ps.isAuth} | hasAccess=${ps.hasAccess}',
      );

      bool canRead = ps.isAuth || ps.hasAccess;

      // جلب المجلدات دائماً: هو الاختبار الحقيقي للوصول
      List<AssetPathEntity> paths = [];
      try {
        paths = await PhotoManager.getAssetPathList(
          type: RequestType.image,
          hasAll: true,
          filterOption: SeenBackupService.buildCaptureDateFilter(),
        );
      } catch (e) {
        debugPrint('SEEN getAssetPathList failed => $e');
      }
      debugPrint('SEEN albums => ${paths.length}');

      // شبكة أمان: الـ plugin قال "مرفوض" لكن المجلدات قُرئت فعلاً
      final bool viaProbe = !canRead && paths.isNotEmpty;
      if (viaProbe) {
        canRead = true;
      }

      if (!canRead) {
        if (!mounted) {
          return;
        }
        setState(() {
          _permissionState = ps;
          _hasAccess = false;
          _accessViaProbe = false;
          _allAlbums = [];
          _activePaths = [];
          _assets = [];
          _loadedAssetIds.clear();
          _hasMore = false;
          _isLoading = false;
        });
        return;
      }

      final summaries = <_AlbumSummary>[];
      for (final path in paths) {
        final count = await path.assetCountAsync;
        summaries.add(
          _AlbumSummary(
            entity: path,
            count: count,
            looksLikeScreenshot:
                !path.isAll && _isScreenshotAlbumName(path.name),
          ),
        );
      }

      summaries.sort((a, b) {
        if (a.entity.isAll && !b.entity.isAll) {
          return -1;
        }
        if (!a.entity.isAll && b.entity.isAll) {
          return 1;
        }
        if (a.looksLikeScreenshot && !b.looksLikeScreenshot) {
          return -1;
        }
        if (!a.looksLikeScreenshot && b.looksLikeScreenshot) {
          return 1;
        }
        return b.count.compareTo(a.count);
      });

      final List<AssetPathEntity> chosenPaths = [];
      String label = 'تلقائي (لقطات الشاشة)';

      List<AssetPathEntity> screenshotAlbums() => summaries
          .where((s) => s.looksLikeScreenshot && s.count > 0)
          .map((s) => s.entity)
          .toList();

      void fallbackToAll(String text) {
        final all = summaries.where((s) => s.entity.isAll).toList();
        if (all.isNotEmpty) {
          chosenPaths.add(all.first.entity);
          label = text;
        } else {
          label = 'لم يُعثر على صور';
        }
      }

      if (_albumMode == 'auto') {
        final matched = screenshotAlbums();
        if (matched.isNotEmpty) {
          chosenPaths.addAll(matched);
          label = matched.length == 1
              ? matched.first.name
              : 'لقطات الشاشة (${matched.length} مجلدات)';
        } else {
          // بدل الشاشة الفارغة: اعرض كل الصور
          fallbackToAll('كل الصور (لا يوجد مجلد لقطات)');
        }
      } else if (_albumMode == 'all') {
        fallbackToAll('كل الصور');
      } else {
        final specific =
            summaries.where((s) => s.entity.id == _albumMode).toList();
        if (specific.isNotEmpty) {
          chosenPaths.add(specific.first.entity);
          label = specific.first.entity.name;
        } else {
          final matched = screenshotAlbums();
          if (matched.isNotEmpty) {
            chosenPaths.addAll(matched);
            label = matched.first.name;
          } else {
            fallbackToAll('كل الصور');
          }
        }
      }

      final fetchedAssets = <AssetEntity>[];
      final seenIds = <String>{};
      bool more = false;
      int offset = 0;

      if (chosenPaths.length == 1) {
        final single = chosenPaths.first;
        final total = await single.assetCountAsync;
        if (total <= 2000) {
          // جلب المجلد كاملاً (حتى 2000 صورة) وفرزه محلياً حسب تاريخ الالتقاط
          // لضمان الترتيب الصحيح حتى لو أعاد MediaStore النتائج بترتيب عشوائي.
          for (int start = 0; start < total; start += 250) {
            final end = (start + 250) > total ? total : (start + 250);
            final chunk =
                await single.getAssetListRange(start: start, end: end);
            for (final a in chunk) {
              if (seenIds.add(a.id)) {
                fetchedAssets.add(a);
              }
            }
          }
          fetchedAssets.sort(SeenBackupService.compareAssetsNewestFirst);
          offset = fetchedAssets.length;
          more = false;
        } else {
          // في المجلدات الضخمة (> 2000 صورة) نستخدم التحميل التدريجي مع الفرز
          final want = (silent && _assets.length > _pageSize)
              ? _assets.length
              : _pageSize;
          final end = total < want ? total : want;
          if (end > 0) {
            final chunk = await single.getAssetListRange(start: 0, end: end);
            for (final a in chunk) {
              if (seenIds.add(a.id)) {
                fetchedAssets.add(a);
              }
            }
          }
          fetchedAssets.sort(SeenBackupService.compareAssetsNewestFirst);
          offset = end;
          more = end < total;
        }
      } else if (chosenPaths.length > 1) {
        for (final path in chosenPaths) {
          final total = await path.assetCountAsync;
          final cap = total > 2000 ? 2000 : total;
          for (int start = 0; start < cap; start += 250) {
            final end = (start + 250) > cap ? cap : (start + 250);
            final chunk = await path.getAssetListRange(start: start, end: end);
            for (final a in chunk) {
              if (seenIds.add(a.id)) {
                fetchedAssets.add(a);
              }
            }
          }
        }
        fetchedAssets.sort(SeenBackupService.compareAssetsNewestFirst);
        offset = fetchedAssets.length;
        more = false;
      }

      debugPrint('SEEN source="$label" | assets=${fetchedAssets.length}');

      if (!mounted) {
        return;
      }
      setState(() {
        _permissionState = ps;
        _hasAccess = true;
        _accessViaProbe = viaProbe;
        _allAlbums = summaries;
        _activePaths = chosenPaths;
        _activeSourceLabel = label;
        _assets = fetchedAssets;
        _loadedAssetIds
          ..clear()
          ..addAll(seenIds);
        _nextOffset = offset;
        _hasMore = more;
        _selectedIds.removeWhere((id) => !_loadedAssetIds.contains(id));
        _isLoading = false;
      });
      _scheduleFillCheck();
    } catch (e) {
      debugPrint('SEEN load error => $e');
      if (!mounted) {
        return;
      }
      setState(() {
        _errorMessage = e.toString();
        _isLoading = false;
      });
    } finally {
      _reloadInFlight = false;
    }
  }

  Future<void> _loadMoreFromSinglePath() async {
    if (_activePaths.length != 1 || _isLoadingMore || !_hasMore) {
      return;
    }
    setState(() => _isLoadingMore = true);
    try {
      final single = _activePaths.first;
      final total = await single.assetCountAsync;
      if (_nextOffset >= total) {
        if (!mounted) {
          return;
        }
        setState(() {
          _hasMore = false;
          _isLoadingMore = false;
        });
        return;
      }
      final end =
          (_nextOffset + _pageSize) > total ? total : (_nextOffset + _pageSize);
      final chunk =
          await single.getAssetListRange(start: _nextOffset, end: end);
      final added = <AssetEntity>[];
      for (final a in chunk) {
        if (_loadedAssetIds.add(a.id)) {
          added.add(a);
        }
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _assets.addAll(added);
        _assets.sort(SeenBackupService.compareAssetsNewestFirst);
        _nextOffset = end;
        _hasMore = end < total;
        _isLoadingMore = false;
      });
      _scheduleFillCheck();
    } catch (e) {
      if (!mounted) {
        return;
      }
      setState(() {
        _isLoadingMore = false;
        _errorMessage = e.toString();
      });
    }
  }

  Future<void> _selectAlbumMode(String mode) async {
    await _persistAlbumMode(mode);
    if (!mounted) {
      return;
    }
    setState(() {
      _albumMode = mode;
      _selectedIds.clear();
    });
    await _loadGallery(requestDialog: false);
  }

  List<String> get _filteredTagsList {
    final q = _searchQuery.trim().toLowerCase();
    if (q.isEmpty) {
      return _allTags;
    }
    return _allTags.where((t) => t.toLowerCase().contains(q)).toList();
  }

  List<AssetEntity> get _visibleAssets {
    final q = _searchQuery.trim().toLowerCase();
    return _assets.where((asset) {
      final tags = _imageTags[asset.id] ?? const [];
      if (_selectedFilter == '__untagged__' && tags.isNotEmpty) {
        return false;
      }
      if (_selectedFilter != '__all__' &&
          _selectedFilter != '__untagged__' &&
          !tags.contains(_selectedFilter)) {
        return false;
      }
      if (q.isNotEmpty) {
        final match = tags.any((t) => t.toLowerCase().contains(q));
        if (!match) {
          return false;
        }
      }
      return true;
    }).toList();
  }

  Future<void> _addTagsToAssets(
      List<String> assetIds, List<String> tags) async {
    final cleanTags =
        tags.map((t) => t.trim()).where((t) => t.isNotEmpty).toSet().toList();
    if (assetIds.isEmpty || cleanTags.isEmpty) {
      return;
    }

    setState(() {
      for (final tag in cleanTags) {
        if (!_allTags.contains(tag)) {
          _allTags.add(tag);
        }
      }
      _allTags.sort();

      for (final id in assetIds) {
        final current = <String>{...?_imageTags[id]};
        current.addAll(cleanTags);
        _imageTags[id] = current.toList()..sort();
      }
    });
    await _persistTags();
  }

  Future<void> _removeTagFromAssets(List<String> assetIds, String tag) async {
    if (assetIds.isEmpty) {
      return;
    }
    setState(() {
      for (final id in assetIds) {
        final list = List<String>.from(_imageTags[id] ?? const []);
        list.remove(tag);
        if (list.isEmpty) {
          _imageTags.remove(id);
        } else {
          _imageTags[id] = list;
        }
      }
    });
    await _persistTags();
  }

  Future<void> _renameTagGlobally(String oldName, String newName) async {
    final cleanNew = newName.trim();
    if (cleanNew.isEmpty || cleanNew == oldName) {
      return;
    }

    setState(() {
      final updated = <String, List<String>>{};
      _imageTags.forEach((id, tags) {
        final set = tags.map((t) => t == oldName ? cleanNew : t).toSet();
        updated[id] = set.toList()..sort();
      });
      _imageTags = updated;

      _allTags.remove(oldName);
      if (!_allTags.contains(cleanNew)) {
        _allTags.add(cleanNew);
      }
      _allTags.sort();

      if (_selectedFilter == oldName) {
        _selectedFilter = cleanNew;
      }
    });
    await _persistTags();
  }

  Future<void> _deleteTagGlobally(String tag) async {
    setState(() {
      final updated = <String, List<String>>{};
      _imageTags.forEach((id, tags) {
        final filtered = tags.where((t) => t != tag).toList();
        if (filtered.isNotEmpty) {
          updated[id] = filtered;
        }
      });
      _imageTags = updated;
      _allTags.remove(tag);
      if (_selectedFilter == tag) {
        _selectedFilter = '__all__';
      }
    });
    await _persistTags();
  }

  Future<void> _cleanUnusedTags() async {
    final used = <String>{};
    for (final tags in _imageTags.values) {
      used.addAll(tags);
    }
    setState(() {
      _allTags = used.toList()..sort();
      if (_selectedFilter != '__all__' &&
          _selectedFilter != '__untagged__' &&
          !_allTags.contains(_selectedFilter)) {
        _selectedFilter = '__all__';
      }
    });
    await _persistTags();
  }

  Future<List<String>> _deleteAssets(List<String> ids) async {
    if (ids.isEmpty) {
      return [];
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('حذف الصور'),
        content: Text(
          'سيتم حذف ${ids.length} صورة من الهاتف (وقد يطلب أندرويد تأكيداً إضافياً). هل أنت متأكد؟',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('حذف'),
          ),
        ],
      ),
    );

    if (confirmed != true) {
      return [];
    }

    try {
      final deleted = await PhotoManager.editor.deleteWithIds(ids);
      if (deleted.isEmpty) {
        return [];
      }
      final deletedSet = deleted.toSet();

      if (!mounted) {
        return deleted;
      }
      setState(() {
        _assets.removeWhere((a) => deletedSet.contains(a.id));
        _loadedAssetIds.removeAll(deletedSet);
        _selectedIds.removeAll(deletedSet);
        for (final id in deleted) {
          _imageTags.remove(id);
        }
      });
      await _persistTags();

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تم حذف ${deleted.length} صورة')),
        );
      }
      return deleted;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر الحذف: $e')),
        );
      }
      return [];
    }
  }

  Future<void> _showTagPickerSheet(List<String> targetIds,
      {bool removeMode = false}) async {
    if (targetIds.isEmpty) {
      return;
    }

    final availableTags = removeMode
        ? ({for (final id in targetIds) ...(_imageTags[id] ?? const <String>[])}
            .toList()
          ..sort())
        : List<String>.from(_allTags);

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1D1D22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        return _TagBottomSheet(
          title: removeMode
              ? 'إزالة تاج من (${targetIds.length}) صورة'
              : 'إضافة تاج لـ (${targetIds.length}) صورة',
          existingTags: availableTags,
          removeMode: removeMode,
          onSubmit: (tag) async {
            if (removeMode) {
              await _removeTagFromAssets(targetIds, tag);
            } else {
              await _addTagsToAssets(targetIds, [tag]);
            }
          },
        );
      },
    );
  }

  Future<void> _showAlbumPickerSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1D1D22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(ctx).size.height * 0.72,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
                  child: Row(
                    children: [
                      Icon(Icons.folder_open, color: Color(0xFF4FD1C5)),
                      SizedBox(width: 8),
                      Text(
                        'اختر مجلد الصور',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      ListTile(
                        leading: const Icon(Icons.auto_awesome_mosaic),
                        title: const Text('تلقائي (دمج مجلدات Screenshots)'),
                        subtitle: const Text(
                            'يبحث عن Screenshot / Screenshots / لقطات'),
                        selected: _albumMode == 'auto',
                        onTap: () {
                          Navigator.pop(ctx);
                          _selectAlbumMode('auto');
                        },
                      ),
                      ListTile(
                        leading: const Icon(Icons.photo_library_outlined),
                        title: const Text('كل صور الهاتف (All)'),
                        subtitle:
                            const Text('مفيد مؤقتاً إذا لم يظهر مجلد اللقطات'),
                        selected: _albumMode == 'all',
                        onTap: () {
                          Navigator.pop(ctx);
                          _selectAlbumMode('all');
                        },
                      ),
                      const Divider(height: 1),
                      if (_allAlbums.isEmpty)
                        const Padding(
                          padding: EdgeInsets.all(20),
                          child: Text(
                            'لم يُعثر على أي مجلد صور داخل MediaStore حتى الآن.',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: Colors.white70),
                          ),
                        )
                      else
                        for (final summary in _allAlbums)
                          if (!summary.entity.isAll)
                            ListTile(
                              leading: Icon(
                                summary.looksLikeScreenshot
                                    ? Icons.screenshot
                                    : Icons.folder,
                                color: summary.looksLikeScreenshot
                                    ? const Color(0xFF4FD1C5)
                                    : Colors.white70,
                              ),
                              title: Text(summary.entity.name),
                              subtitle: Text(
                                '${summary.count} صورة'
                                '${summary.looksLikeScreenshot ? ' • مجلد لقطات شاشة' : ''}',
                              ),
                              selected: _albumMode == summary.entity.id,
                              onTap: () {
                                Navigator.pop(ctx);
                                _selectAlbumMode(summary.entity.id);
                              },
                            ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _showTagManagerDialog() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1D1D22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (sheetCtx, setSheetState) {
            final counts = <String, int>{};
            for (final list in _imageTags.values) {
              for (final tag in list) {
                counts[tag] = (counts[tag] ?? 0) + 1;
              }
            }
            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(sheetCtx).size.height * 0.72,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 16, 12, 8),
                      child: Row(
                        children: [
                          const Icon(Icons.label_outline,
                              color: Color(0xFF4FD1C5)),
                          const SizedBox(width: 8),
                          const Expanded(
                            child: Text(
                              'إدارة التاجات',
                              style: TextStyle(
                                  fontSize: 16, fontWeight: FontWeight.bold),
                            ),
                          ),
                          TextButton(
                            onPressed: () async {
                              await _cleanUnusedTags();
                              if (sheetCtx.mounted) {
                                setSheetState(() {});
                              }
                            },
                            child: const Text('تنظيف الفارغ'),
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    if (_allTags.isEmpty)
                      const Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                          'لا توجد تاجات بعد. اضغط مطولاً على أي صورة أو افتحها لإضافة تاج.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white70),
                        ),
                      )
                    else
                      Flexible(
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: _allTags.length,
                          itemBuilder: (_, i) {
                            final tag = _allTags[i];
                            final count = counts[tag] ?? 0;
                            return ListTile(
                              title: Text(tag),
                              subtitle: Text('$count صورة'),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    tooltip: 'إعادة تسمية',
                                    icon: const Icon(Icons.edit_outlined),
                                    onPressed: () async {
                                      final renamed = await showDialog<String>(
                                        context: sheetCtx,
                                        builder: (_) => _TextInputDialog(
                                          title: 'إعادة تسمية التاج',
                                          initialValue: tag,
                                          confirmLabel: 'حفظ',
                                        ),
                                      );
                                      if (renamed != null &&
                                          renamed.trim().isNotEmpty) {
                                        await _renameTagGlobally(tag, renamed);
                                        if (sheetCtx.mounted) {
                                          setSheetState(() {});
                                        }
                                      }
                                    },
                                  ),
                                  IconButton(
                                    tooltip: 'حذف نهائي',
                                    icon: const Icon(Icons.delete_outline,
                                        color: Colors.redAccent),
                                    onPressed: () async {
                                      await _deleteTagGlobally(tag);
                                      if (sheetCtx.mounted) {
                                        setSheetState(() {});
                                      }
                                    },
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _showBackupDialog() async {
    final result = await SeenBackupService.showBackupDialog(
      context: context,
      currentImageTags: _imageTags,
      currentAllTags: _allTags,
    );
    if (result == null || !result.success || !mounted) {
      return;
    }
    setState(() {
      _imageTags = Map<String, List<String>>.from(result.imageTags);
      _allTags = List<String>.from(result.allTags);
      if (_selectedFilter != '__all__' &&
          _selectedFilter != '__untagged__' &&
          !_allTags.contains(_selectedFilter)) {
        _selectedFilter = '__all__';
      }
    });
    await _persistTags();
    _scheduleFillCheck();
  }

  Future<void> _openViewer(
      List<AssetEntity> visibleList, int initialIndex) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ImageViewerScreen(
          assets: visibleList,
          initialIndex: initialIndex,
          getTags: (id) => List<String>.from(_imageTags[id] ?? const []),
          getAllTags: () => List<String>.from(_allTags),
          onAddTag: (id, tag) async {
            await _addTagsToAssets([id], [tag]);
          },
          onRemoveTag: (id, tag) async {
            await _removeTagFromAssets([id], tag);
          },
          onDeleteAsset: (id) async {
            final deleted = await _deleteAssets([id]);
            return deleted.contains(id);
          },
        ),
      ),
    );
    if (mounted) {
      setState(() {});
    }
  }

  Widget _buildDiagnosticEmptyState() {
    final permLabel = _permissionState?.name ?? 'unknown';
    final permIsAuth = _permissionState?.isAuth ?? false;
    final permHasAccess = _permissionState?.hasAccess ?? false;
    final isLimited = _permissionState == PermissionState.limited;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: const Color(0xFF1B1B1F),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  !_hasAccess
                      ? Icons.lock_outline
                      : Icons.photo_library_outlined,
                  color: const Color(0xFF4FD1C5),
                  size: 28,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    !_hasAccess
                        ? 'التطبيق لا يملك إذن قراءة الصور'
                        : (_assets.isEmpty
                            ? 'لا توجد صور ظاهرة في هذا المجلد'
                            : 'لا توجد صور تطابق البحث أو التاج الحالي'),
                    style: const TextStyle(
                        fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (_errorMessage != null) ...[
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.redAccent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  'خطأ برمجي: $_errorMessage',
                  style: const TextStyle(color: Colors.redAccent, fontSize: 12),
                ),
              ),
              const SizedBox(height: 12),
            ],
            Text(
              'تشخيص سريع:\n'
              '• حالة الإذن (PermissionState): $permLabel\n'
              '• وصول كامل (isAuth): $permIsAuth | أي وصول (hasAccess): $permHasAccess\n'
              '• المجلدات المكتشفة في الهاتف: ${_allAlbums.length}\n'
              '• المصدر النشط: $_activeSourceLabel\n'
              '• الصور المحمّلة: ${_assets.length}'
              '${_accessViaProbe ? '\n• تنبيه: الـ plugin أبلغ برفض الإذن لكن قراءة المجلدات نجحت فعلياً' : ''}',
              style: const TextStyle(
                  fontSize: 13, color: Colors.white70, height: 1.6),
            ),
            if (isLimited) ...[
              const SizedBox(height: 10),
              const Text(
                'الوصول محدود: اختر "السماح بالكل" من إعدادات التطبيق ليظهر كل شيء.',
                style: TextStyle(
                    fontSize: 12, color: Colors.orangeAccent, height: 1.5),
              ),
            ],
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: () => _loadGallery(requestDialog: true),
                  icon: const Icon(Icons.refresh),
                  label: const Text('إعادة الفحص'),
                ),
                if (!_hasAccess || isLimited)
                  OutlinedButton.icon(
                    onPressed: () => PhotoManager.openSetting(),
                    icon: const Icon(Icons.settings),
                    label: const Text('فتح إعدادات التطبيق'),
                  ),
                if (_hasAccess) ...[
                  OutlinedButton.icon(
                    onPressed: _showAlbumPickerSheet,
                    icon: const Icon(Icons.folder_open),
                    label: const Text('اختيار مجلد يدوياً'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _selectAlbumMode('all'),
                    icon: const Icon(Icons.photo_library_outlined),
                    label: const Text('إظهار كل الصور'),
                  ),
                ],
                if (_assets.isNotEmpty &&
                    (_selectedFilter != '__all__' || _searchQuery.isNotEmpty))
                  OutlinedButton.icon(
                    onPressed: () {
                      setState(() {
                        _selectedFilter = '__all__';
                        _searchQuery = '';
                        _searchController.clear();
                      });
                    },
                    icon: const Icon(Icons.filter_alt_off),
                    label: const Text('إلغاء الفلترة'),
                  ),
              ],
            ),
            if (_hasAccess && _allAlbums.isNotEmpty && _assets.isEmpty) ...[
              const SizedBox(height: 16),
              const Text(
                'المجلدات الموجودة فعلياً على هاتفك (اضغط على أي مجلد لفتحه):',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final s in _allAlbums)
                    if (!s.entity.isAll)
                      ActionChip(
                        avatar: Icon(
                          s.looksLikeScreenshot
                              ? Icons.screenshot
                              : Icons.folder,
                          size: 16,
                        ),
                        label: Text('${s.entity.name} (${s.count})'),
                        onPressed: () => _selectAlbumMode(s.entity.id),
                      ),
                ],
              ),
            ],
            if (!_hasAccess) ...[
              const SizedBox(height: 14),
              const Text(
                'ملاحظة: افتح إعدادات الهاتف ← التطبيقات ← seen ← الأذونات ← الصور ومقاطع الفيديو ← السماح بالكل. '
                'وإذا غيّرت الـ Manifest فاحذف التطبيق من الهاتف ثم ثبّته من جديد.',
                style:
                    TextStyle(fontSize: 12, color: Colors.white60, height: 1.5),
              ),
            ] else if (_allAlbums.isEmpty) ...[
              const SizedBox(height: 14),
              const Text(
                'تأكد من عدم وجود ملف مخفي باسم .nomedia داخل مجلد Screenshot، ثم التقط لقطة شاشة جديدة واضغط إعادة الفحص.',
                style:
                    TextStyle(fontSize: 12, color: Colors.white60, height: 1.5),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final visible = _visibleAssets;
    final filteredTags = _filteredTagsList;

    return PopScope(
      canPop: !_isSelectionMode,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && _isSelectionMode) {
          setState(() => _selectedIds.clear());
        }
      },
      child: Scaffold(
        appBar: AppBar(
          leading: _isSelectionMode
              ? IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => setState(() => _selectedIds.clear()),
                )
              : null,
          title: Text(
            _isSelectionMode ? 'محدد: ${_selectedIds.length}' : 'seen',
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          actions: _isSelectionMode
              ? [
                  IconButton(
                    tooltip: 'تحديد الكل',
                    icon: const Icon(Icons.select_all),
                    onPressed: () {
                      setState(() {
                        if (_selectedIds.length == visible.length) {
                          _selectedIds.clear();
                        } else {
                          _selectedIds
                            ..clear()
                            ..addAll(visible.map((e) => e.id));
                        }
                      });
                    },
                  ),
                  IconButton(
                    tooltip: 'إضافة تاج للمحدد',
                    icon: const Icon(Icons.add_box_outlined),
                    onPressed: () => _showTagPickerSheet(_selectedIds.toList()),
                  ),
                  IconButton(
                    tooltip: 'إزالة تاج من المحدد',
                    icon: const Icon(Icons.label_off_outlined),
                    onPressed: () => _showTagPickerSheet(
                      _selectedIds.toList(),
                      removeMode: true,
                    ),
                  ),
                  IconButton(
                    tooltip: 'حذف المحدد',
                    icon: const Icon(Icons.delete_outline,
                        color: Colors.redAccent),
                    onPressed: () => _deleteAssets(_selectedIds.toList()),
                  ),
                ]
              : [
                  IconButton(
                    tooltip: 'تحديث',
                    icon: const Icon(Icons.refresh),
                    onPressed: () => _loadGallery(requestDialog: false),
                  ),
                  IconButton(
                    tooltip: 'اختيار المجلد',
                    icon: const Icon(Icons.folder_open),
                    onPressed: _showAlbumPickerSheet,
                  ),
                  IconButton(
                    tooltip: 'إدارة التاجات',
                    icon: const Icon(Icons.label_outline),
                    onPressed: _showTagManagerDialog,
                  ),
                  IconButton(
                    tooltip: 'نسخ احتياطي محلي',
                    icon: const Icon(Icons.backup_outlined),
                    onPressed: _showBackupDialog,
                  ),
                ],
        ),
        body: _isLoading
            ? const Center(child: CircularProgressIndicator())
            : Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: SizedBox(
                            height: 40,
                            child: TextField(
                              controller: _searchController,
                              onChanged: (value) {
                                setState(() => _searchQuery = value);
                                _scheduleFillCheck();
                              },
                              decoration: InputDecoration(
                                isDense: true,
                                filled: true,
                                fillColor: const Color(0xFF1B1B1F),
                                hintText: 'ابحث باسم التاج...',
                                prefixIcon: const Icon(Icons.search, size: 19),
                                suffixIcon: _searchQuery.isEmpty
                                    ? null
                                    : IconButton(
                                        icon: const Icon(Icons.clear, size: 18),
                                        onPressed: () {
                                          _searchController.clear();
                                          setState(() => _searchQuery = '');
                                          _scheduleFillCheck();
                                        },
                                      ),
                                contentPadding:
                                    const EdgeInsets.symmetric(horizontal: 10),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: BorderSide.none,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        InkWell(
                          onTap: _showAlbumPickerSheet,
                          borderRadius: BorderRadius.circular(10),
                          child: Container(
                            height: 40,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(
                              color: const Color(0xFF1B1B1F),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.folder,
                                    size: 16, color: Color(0xFF4FD1C5)),
                                const SizedBox(width: 4),
                                ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 105),
                                  child: Text(
                                    _activeSourceLabel,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  SizedBox(
                    height: 46,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 4),
                      children: [
                        _buildFilterChip('الكل (${_assets.length})', '__all__'),
                        _buildFilterChip('غير مصنف', '__untagged__'),
                        for (final tag in filteredTags)
                          _buildFilterChip(tag, tag),
                      ],
                    ),
                  ),
                  Expanded(
                    child: (!_hasAccess || visible.isEmpty)
                        ? _buildDiagnosticEmptyState()
                        : RefreshIndicator(
                            onRefresh: () => _loadGallery(
                                requestDialog: false, silent: true),
                            child: GridView.builder(
                              controller: _scrollController,
                              padding: const EdgeInsets.all(6),
                              gridDelegate:
                                  const SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: 3,
                                crossAxisSpacing: 6,
                                mainAxisSpacing: 6,
                              ),
                              itemCount:
                                  visible.length + (_isLoadingMore ? 1 : 0),
                              itemBuilder: (context, index) {
                                if (index >= visible.length) {
                                  return const Center(
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2),
                                  );
                                }
                                final asset = visible[index];
                                final isSelected =
                                    _selectedIds.contains(asset.id);
                                final tags = _imageTags[asset.id] ?? const [];

                                return _AssetGridTile(
                                  asset: asset,
                                  isSelected: isSelected,
                                  isSelectionMode: _isSelectionMode,
                                  tags: tags,
                                  onTap: () {
                                    if (_isSelectionMode) {
                                      setState(() {
                                        if (isSelected) {
                                          _selectedIds.remove(asset.id);
                                        } else {
                                          _selectedIds.add(asset.id);
                                        }
                                      });
                                    } else {
                                      _openViewer(visible, index);
                                    }
                                  },
                                  onLongPress: () {
                                    setState(() {
                                      if (isSelected) {
                                        _selectedIds.remove(asset.id);
                                      } else {
                                        _selectedIds.add(asset.id);
                                      }
                                    });
                                  },
                                );
                              },
                            ),
                          ),
                  ),
                  if (_isSelectionMode)
                    SafeArea(
                      top: false,
                      child: Container(
                        color: const Color(0xFF16161A),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        child: Row(
                          children: [
                            Expanded(
                              child: FilledButton.icon(
                                onPressed: () =>
                                    _showTagPickerSheet(_selectedIds.toList()),
                                icon: const Icon(Icons.add),
                                label: const Text('إضافة تاج للمحدد'),
                              ),
                            ),
                            const SizedBox(width: 8),
                            OutlinedButton(
                              onPressed: () => _showTagPickerSheet(
                                _selectedIds.toList(),
                                removeMode: true,
                              ),
                              child: const Text('إزالة تاج'),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
      ),
    );
  }

  Widget _buildFilterChip(String label, String value) {
    final isSelected = _selectedFilter == value;
    return Padding(
      padding: const EdgeInsets.only(left: 6),
      child: FilterChip(
        selected: isSelected,
        label: Text(label, style: const TextStyle(fontSize: 12)),
        selectedColor: const Color(0xFF4FD1C5).withValues(alpha: 0.28),
        checkmarkColor: const Color(0xFF4FD1C5),
        onSelected: (_) {
          setState(() {
            if (isSelected && value != '__all__') {
              _selectedFilter = '__all__';
            } else {
              _selectedFilter = value;
            }
          });
          _scheduleFillCheck();
        },
      ),
    );
  }
}

class _AssetGridTile extends StatefulWidget {
  final AssetEntity asset;
  final bool isSelected;
  final bool isSelectionMode;
  final List<String> tags;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  const _AssetGridTile({
    required this.asset,
    required this.isSelected,
    required this.isSelectionMode,
    required this.tags,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  State<_AssetGridTile> createState() => _AssetGridTileState();
}

class _AssetGridTileState extends State<_AssetGridTile> {
  Future<Uint8List?>? _thumbFuture;

  @override
  void initState() {
    super.initState();
    _thumbFuture = widget.asset.thumbnailDataWithSize(
      const ThumbnailSize.square(260),
      quality: 75,
    );
  }

  @override
  void didUpdateWidget(covariant _AssetGridTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.asset.id != widget.asset.id) {
      _thumbFuture = widget.asset.thumbnailDataWithSize(
        const ThumbnailSize.square(260),
        quality: 75,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Stack(
          fit: StackFit.expand,
          children: [
            FutureBuilder<Uint8List?>(
              future: _thumbFuture,
              builder: (_, snapshot) {
                final bytes = snapshot.data;
                if (bytes == null) {
                  return Container(
                    color: const Color(0xFF1D1D22),
                    child: snapshot.connectionState == ConnectionState.done
                        ? const Icon(Icons.broken_image_outlined,
                            color: Colors.white30)
                        : null,
                  );
                }
                return Image.memory(bytes, fit: BoxFit.cover);
              },
            ),
            if (widget.tags.isNotEmpty)
              Positioned(
                bottom: 4,
                right: 4,
                left: 4,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      widget.tags.length == 1
                          ? widget.tags.first
                          : '${widget.tags.first} +${widget.tags.length - 1}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 10, color: Colors.white),
                    ),
                  ),
                ),
              ),
            if (widget.isSelectionMode)
              Positioned.fill(
                child: Container(
                  decoration: BoxDecoration(
                    color: widget.isSelected
                        ? const Color(0xFF4FD1C5).withValues(alpha: 0.25)
                        : Colors.black.withValues(alpha: 0.12),
                    border: widget.isSelected
                        ? Border.all(color: const Color(0xFF4FD1C5), width: 2.5)
                        : null,
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            if (widget.isSelectionMode)
              Positioned(
                top: 6,
                right: 6,
                child: Icon(
                  widget.isSelected
                      ? Icons.check_circle
                      : Icons.radio_button_unchecked,
                  color: widget.isSelected
                      ? const Color(0xFF4FD1C5)
                      : Colors.white70,
                  size: 22,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class ImageViewerScreen extends StatefulWidget {
  final List<AssetEntity> assets;
  final int initialIndex;
  final List<String> Function(String id) getTags;
  final List<String> Function() getAllTags;
  final Future<void> Function(String id, String tag) onAddTag;
  final Future<void> Function(String id, String tag) onRemoveTag;
  final Future<bool> Function(String id) onDeleteAsset;

  const ImageViewerScreen({
    super.key,
    required this.assets,
    required this.initialIndex,
    required this.getTags,
    required this.getAllTags,
    required this.onAddTag,
    required this.onRemoveTag,
    required this.onDeleteAsset,
  });

  @override
  State<ImageViewerScreen> createState() => _ImageViewerScreenState();
}

class _ImageViewerScreenState extends State<ImageViewerScreen> {
  late final PageController _pageController;
  late List<AssetEntity> _items;
  late int _currentIndex;
  bool _isZoomed = false;

  @override
  void initState() {
    super.initState();
    _items = List<AssetEntity>.from(widget.assets);
    _currentIndex = widget.initialIndex.clamp(0, _items.length - 1);
    _pageController = PageController(initialPage: _currentIndex);
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  AssetEntity get _current => _items[_currentIndex];

  Future<void> _openAddTagSheet() async {
    final targetId = _current.id;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1D1D22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (_) => _TagBottomSheet(
        title: 'إضافة تاج لهذه الصورة',
        existingTags: widget.getAllTags(),
        removeMode: false,
        onSubmit: (tag) async {
          await widget.onAddTag(targetId, tag);
          if (mounted) {
            setState(() {});
          }
        },
      ),
    );
  }

  Future<void> _deleteCurrent() async {
    final target = _current;
    final deleted = await widget.onDeleteAsset(target.id);
    if (!deleted || !mounted) {
      return;
    }
    setState(() {
      _items.removeAt(_currentIndex);
      if (_items.isNotEmpty && _currentIndex >= _items.length) {
        _currentIndex = _items.length - 1;
      }
    });
    if (_items.isEmpty && mounted) {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_items.isEmpty) {
      return const SizedBox.shrink();
    }
    final currentTags = widget.getTags(_current.id);
    final dt = SeenBackupService.effectiveCaptureDate(_current);
    final dateText =
        '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')} '
        '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black.withValues(alpha: 0.8),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${_currentIndex + 1} / ${_items.length}',
              style: const TextStyle(fontSize: 15),
            ),
            Text(
              dateText,
              style: const TextStyle(fontSize: 11, color: Colors.white60),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'إضافة تاج',
            icon: const Icon(Icons.add),
            onPressed: _openAddTagSheet,
          ),
          IconButton(
            tooltip: 'حذف الصورة',
            icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
            onPressed: _deleteCurrent,
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: PageView.builder(
              controller: _pageController,
              physics: _isZoomed
                  ? const NeverScrollableScrollPhysics()
                  : const PageScrollPhysics(),
              itemCount: _items.length,
              onPageChanged: (index) {
                setState(() {
                  _currentIndex = index;
                  _isZoomed = false;
                });
              },
              itemBuilder: (_, index) => _FullImageView(
                asset: _items[index],
                onZoomChanged: (zoomed) {
                  if (_isZoomed != zoomed) {
                    setState(() => _isZoomed = zoomed);
                  }
                },
              ),
            ),
          ),
          SafeArea(
            top: false,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
              color: const Color(0xFF16161A),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final tag in currentTags)
                    InputChip(
                      label: Text(tag),
                      onDeleted: () async {
                        await widget.onRemoveTag(_current.id, tag);
                        if (mounted) {
                          setState(() {});
                        }
                      },
                    ),
                  ActionChip(
                    avatar: const Icon(Icons.add, size: 16),
                    label: const Text('تاج جديد'),
                    onPressed: _openAddTagSheet,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _FullImageView extends StatefulWidget {
  final AssetEntity asset;
  final ValueChanged<bool> onZoomChanged;

  const _FullImageView({
    required this.asset,
    required this.onZoomChanged,
  });

  @override
  State<_FullImageView> createState() => _FullImageViewState();
}

class _FullImageViewState extends State<_FullImageView> {
  final TransformationController _controller = TransformationController();
  Future<File?>? _fileFuture;
  Future<Uint8List?>? _fallbackFuture;

  @override
  void initState() {
    super.initState();
    _fileFuture = widget.asset.file;
  }

  @override
  void didUpdateWidget(covariant _FullImageView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.asset.id != widget.asset.id) {
      _controller.value = Matrix4.identity();
      _fileFuture = widget.asset.file;
      _fallbackFuture = null;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Widget _buildFallback() {
    _fallbackFuture ??= widget.asset.thumbnailDataWithSize(
      const ThumbnailSize(1280, 1280),
      quality: 90,
    );
    return FutureBuilder<Uint8List?>(
      future: _fallbackFuture,
      builder: (_, snap) {
        final bytes = snap.data;
        if (bytes == null) {
          return const Center(
            child: Icon(Icons.broken_image_outlined,
                size: 48, color: Colors.white38),
          );
        }
        return Image.memory(bytes, fit: BoxFit.contain);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return InteractiveViewer(
      transformationController: _controller,
      minScale: 1.0,
      maxScale: 4.0,
      onInteractionEnd: (_) {
        final scale = _controller.value.getMaxScaleOnAxis();
        widget.onZoomChanged(scale > 1.05);
      },
      child: Center(
        child: FutureBuilder<File?>(
          future: _fileFuture,
          builder: (_, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const CircularProgressIndicator();
            }
            final file = snapshot.data;
            if (file == null) {
              return _buildFallback();
            }
            return Image.file(
              file,
              fit: BoxFit.contain,
              errorBuilder: (context, error, stackTrace) => _buildFallback(),
            );
          },
        ),
      ),
    );
  }
}

class _TagBottomSheet extends StatefulWidget {
  final String title;
  final List<String> existingTags;
  final bool removeMode;
  final Future<void> Function(String tag) onSubmit;

  const _TagBottomSheet({
    required this.title,
    required this.existingTags,
    required this.removeMode,
    required this.onSubmit,
  });

  @override
  State<_TagBottomSheet> createState() => _TagBottomSheetState();
}

class _TagBottomSheetState extends State<_TagBottomSheet> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit(String value) async {
    final clean = value.trim();
    if (clean.isEmpty) {
      return;
    }
    await widget.onSubmit(clean);
    if (mounted) {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + bottomInset),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.title,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            if (!widget.removeMode) ...[
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _controller,
                      autofocus: false,
                      textInputAction: TextInputAction.done,
                      onSubmitted: _submit,
                      decoration: const InputDecoration(
                        hintText: 'اكتب تاجاً جديداً...',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => _submit(_controller.text),
                    child: const Text('إضافة'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
            ],
            if (widget.existingTags.isEmpty)
              Text(
                widget.removeMode
                    ? 'لا توجد تاجات على الصور المحددة.'
                    : 'لا توجد تاجات محفوظة بعد.',
                style: const TextStyle(color: Colors.white60, fontSize: 13),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: SingleChildScrollView(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final tag in widget.existingTags)
                        ActionChip(
                          avatar: Icon(
                            widget.removeMode ? Icons.close : Icons.add,
                            size: 16,
                          ),
                          label: Text(tag),
                          onPressed: () => _submit(tag),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _TextInputDialog extends StatefulWidget {
  final String title;
  final String initialValue;
  final String confirmLabel;

  const _TextInputDialog({
    required this.title,
    required this.initialValue,
    required this.confirmLabel,
  });

  @override
  State<_TextInputDialog> createState() => _TextInputDialogState();
}

class _TextInputDialogState extends State<_TextInputDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialValue);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: const InputDecoration(border: OutlineInputBorder()),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('إلغاء'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}
