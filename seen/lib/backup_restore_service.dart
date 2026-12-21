import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';

typedef BackupProgressCallback = void Function(
  int current,
  int total,
  String status,
);

class BackupResult {
  final bool success;
  final bool cancelled;
  final String message;
  final String? filePath;
  final int taggedCount;
  final int allTagsCount;

  const BackupResult({
    required this.success,
    this.cancelled = false,
    required this.message,
    this.filePath,
    this.taggedCount = 0,
    this.allTagsCount = 0,
  });
}

class RestoreResult {
  final bool success;
  final bool cancelled;
  final String message;
  final int matchedById;
  final int matchedByMeta;
  final int unmatchedCount;
  final int totalTags;
  final Map<String, List<String>> imageTags;
  final List<String> allTags;

  const RestoreResult({
    required this.success,
    this.cancelled = false,
    required this.message,
    this.matchedById = 0,
    this.matchedByMeta = 0,
    this.unmatchedCount = 0,
    this.totalTags = 0,
    this.imageTags = const {},
    this.allTags = const [],
  });
}

enum _BackupAction { export, import }

class _RawBackupEntry {
  final String id;
  String? title;
  String? relativePath;
  int? fileSize;
  DateTime? createDateTime;
  final Set<String> tags = {};

  _RawBackupEntry({required this.id});
}

class SeenBackupService {
  static const int _backupVersion = 2;
  static const int _maxBackupFileBytes = 20 * 1024 * 1024; // 20 MB safety cap

  // ---------------- Sorting helpers (Date Taken / تاريخ الالتقاط) ----------------

  /// Returns a filter group requesting newest images first by capture date.
  static FilterOptionGroup buildCaptureDateFilter({bool needTitle = false}) {
    return FilterOptionGroup(
      imageOption: FilterOption(
        needTitle: needTitle,
        sizeConstraint: const SizeConstraint(ignoreSize: true),
      ),
      orders: const [
        OrderOption(
          type: OrderOptionType.createDate,
          asc: false,
        ),
      ],
    );
  }

  /// Uses createDateTime (date taken) and falls back to modifiedDateTime
  /// if createDateTime is missing/epoch (common on some saved screenshots).
  static DateTime effectiveCaptureDate(AssetEntity asset) {
    final DateTime created = asset.createDateTime;
    if (created.millisecondsSinceEpoch > 86400000) {
      return created;
    }
    return asset.modifiedDateTime;
  }

  /// Deterministic newest-first comparator with ID tie-breaker.
  static int compareAssetsNewestFirst(AssetEntity a, AssetEntity b) {
    final int dateCompare =
        effectiveCaptureDate(b).compareTo(effectiveCaptureDate(a));
    if (dateCompare != 0) {
      return dateCompare;
    }
    final int? idA = int.tryParse(a.id);
    final int? idB = int.tryParse(b.id);
    if (idA != null && idB != null) {
      return idB.compareTo(idA);
    }
    return b.id.compareTo(a.id);
  }

  // ---------------- Internal helpers ----------------

  static List<String> _cleanTags(Iterable<dynamic> raw) {
    final Set<String> set = {};
    for (final dynamic item in raw) {
      final String t = item.toString().trim();
      if (t.isNotEmpty) {
        set.add(t);
      }
    }
    return set.toList()..sort();
  }

  static Future<List<AssetEntity>> _loadAllDeviceImages() async {
    final List<AssetPathEntity> paths = await PhotoManager.getAssetPathList(
      type: RequestType.image,
      onlyAll: true,
      filterOption: buildCaptureDateFilter(needTitle: true),
    );
    if (paths.isEmpty) {
      return const [];
    }

    final AssetPathEntity allPath = paths.first;
    final int totalCount = await allPath.assetCountAsync;
    if (totalCount == 0) {
      return const [];
    }

    const int pageSize = 500;
    final List<AssetEntity> assets = [];
    for (int page = 0; page * pageSize < totalCount; page++) {
      final List<AssetEntity> batch =
          await allPath.getAssetListPaged(page: page, size: pageSize);
      if (batch.isEmpty) {
        break;
      }
      assets.addAll(batch);
      if (batch.length < pageSize) {
        break;
      }
    }
    return assets;
  }

  static Future<String?> _safeTitle(AssetEntity asset) async {
    final String? cached = asset.title;
    if (cached != null && cached.trim().isNotEmpty) {
      return cached.trim();
    }
    try {
      final String asyncTitle = await asset.titleAsync;
      return asyncTitle.trim().isEmpty ? null : asyncTitle.trim();
    } catch (_) {
      return null;
    }
  }

  static Future<int?> _safeFileSize(AssetEntity asset) async {
    try {
      final File? file = await asset.file;
      if (file != null && await file.exists()) {
        return await file.length();
      }
    } catch (_) {}
    return null;
  }

  static DateTime? _parseDate(dynamic raw) {
    if (raw is String && raw.trim().isNotEmpty) {
      return DateTime.tryParse(raw.trim());
    }
    return null;
  }

  static int? _parseInt(dynamic raw) {
    if (raw is int) {
      return raw;
    }
    if (raw is num) {
      return raw.toInt();
    }
    if (raw is String) {
      return int.tryParse(raw);
    }
    return null;
  }

  // ---------------- Export ----------------

  static Future<BackupResult> createBackup({
    required Map<String, List<String>> imageTags,
    required List<String> allTags,
    BackupProgressCallback? onProgress,
  }) async {
    try {
      onProgress?.call(0, 4, 'جارٍ تجهيز البيانات...');

      final List<String> cleanAllTags = _cleanTags(allTags);
      final Map<String, List<String>> cleanImageTags = {};
      final Set<String> tagsUnion = {...cleanAllTags};

      for (final MapEntry<String, List<String>> entry in imageTags.entries) {
        final List<String> cleaned = _cleanTags(entry.value);
        if (cleaned.isNotEmpty) {
          cleanImageTags[entry.key] = cleaned;
          tagsUnion.addAll(cleaned);
        }
      }

      final List<String> finalAllTags = tagsUnion.toList()..sort();

      onProgress?.call(1, 4, 'جارٍ قراءة بيانات الصور الموسومة...');

      final Map<String, AssetEntity> byId = {};
      if (cleanImageTags.isNotEmpty) {
        try {
          final PermissionState perm = await PhotoManager.getPermissionState(
            requestOption: const PermissionRequestOption(),
          );
          if (perm.hasAccess) {
            final List<AssetEntity> allAssets = await _loadAllDeviceImages();
            for (final AssetEntity asset in allAssets) {
              byId[asset.id] = asset;
            }
          }
        } catch (_) {
          // Continue exporting IDs/tags even if gallery metadata read fails.
        }
      }

      onProgress?.call(2, 4, 'جارٍ بناء ملف النسخة الاحتياطية...');

      final assetsMeta = [];
      for (final MapEntry<String, List<String>> entry
          in cleanImageTags.entries) {
        final AssetEntity? asset = byId[entry.key];
        String? title;
        String? relativePath;
        int? fileSize;
        String? createIso;
        String? modifiedIso;
        int? width;
        int? height;

        if (asset != null) {
          title = await _safeTitle(asset);
          try {
            relativePath = asset.relativePath;
          } catch (_) {}
          fileSize = await _safeFileSize(asset);
          createIso = effectiveCaptureDate(asset).toIso8601String();
          modifiedIso = asset.modifiedDateTime.toIso8601String();
          width = asset.width;
          height = asset.height;
        }

        assetsMeta.add({
          'id': entry.key,
          'title': title,
          'relativePath': relativePath,
          'fileSize': fileSize,
          'createDateTime': createIso,
          'modifiedDateTime': modifiedIso,
          'width': width,
          'height': height,
          'tags': entry.value,
        });
      }

      final Map<String, dynamic> backupData = {
        'version': _backupVersion,
        'app': 'seen',
        'createdAt': DateTime.now().toIso8601String(),
        'taggedCount': cleanImageTags.length,
        'allTags': finalAllTags,
        'imageTags': cleanImageTags,
        'assetsMeta': assetsMeta,
      };

      final String jsonString =
          const JsonEncoder.withIndent('  ').convert(backupData);
      final Uint8List jsonBytes = Uint8List.fromList(utf8.encode(jsonString));

      final String timestamp = DateTime.now()
          .toIso8601String()
          .replaceAll(':', '-')
          .split('.')
          .first;
      final String fileName = 'seen_backup_$timestamp.json';

      onProgress?.call(3, 4, 'اختر مكان حفظ الملف...');

      final String? savedPath = await FilePicker.platform.saveFile(
        dialogTitle: 'اختر مكان حفظ النسخة الاحتياطية',
        fileName: fileName,
        type: FileType.any,
        bytes: jsonBytes,
      );

      if (savedPath == null) {
        return const BackupResult(
          success: false,
          cancelled: true,
          message: 'تم إلغاء التصدير',
        );
      }

      onProgress?.call(4, 4, 'تم الحفظ بنجاح');

      return BackupResult(
        success: true,
        message: 'تم حفظ النسخة الاحتياطية: $fileName',
        filePath: savedPath,
        taggedCount: cleanImageTags.length,
        allTagsCount: finalAllTags.length,
      );
    } catch (e) {
      return BackupResult(
        success: false,
        message: 'فشل إنشاء النسخة الاحتياطية: $e',
      );
    }
  }

  // ---------------- Import / Restore ----------------

  static Future<RestoreResult> restoreFromBackup({
    required Map<String, List<String>> existingImageTags,
    required List<String> existingAllTags,
    required bool merge,
    BackupProgressCallback? onProgress,
  }) async {
    try {
      onProgress?.call(0, 4, 'جارٍ التحقق من إذن الصور...');

      final PermissionState perm = await PhotoManager.getPermissionState(
        requestOption: const PermissionRequestOption(),
      );
      if (!perm.hasAccess) {
        return const RestoreResult(
          success: false,
          message:
              'امنح التطبيق إذن الوصول للصور أولاً حتى يتمكن من مطابقة النسخة الاحتياطية.',
        );
      }

      onProgress?.call(1, 4, 'اختر ملف النسخة الاحتياطية (.json)...');

      final FilePickerResult? picked = await FilePicker.platform.pickFiles(
        dialogTitle: 'اختر ملف النسخة الاحتياطية',
        type: FileType.any,
        withData: true,
      );

      if (picked == null || picked.files.isEmpty) {
        return const RestoreResult(
          success: false,
          cancelled: true,
          message: 'تم إلغاء الاستيراد',
        );
      }

      final PlatformFile pickedFile = picked.files.first;
      if (pickedFile.size > _maxBackupFileBytes) {
        return const RestoreResult(
          success: false,
          message: 'الملف المختار كبير جداً ولا يبدو كملف نسخ احتياطي لـ seen.',
        );
      }

      String rawJson;
      if (pickedFile.bytes != null) {
        rawJson = utf8.decode(pickedFile.bytes!);
      } else if (pickedFile.path != null) {
        rawJson = await File(pickedFile.path!).readAsString(encoding: utf8);
      } else {
        return const RestoreResult(
          success: false,
          message: 'تعذّر قراءة محتوى الملف المختار.',
        );
      }

      if (rawJson.startsWith('\uFEFF')) {
        rawJson = rawJson.substring(1);
      }

      final dynamic decoded = jsonDecode(rawJson);
      if (decoded is! Map) {
        return const RestoreResult(
          success: false,
          message: 'صيغة الملف غير صالحة (يجب أن يكون ملف JSON لـ seen).',
        );
      }

      final int version = _parseInt(decoded['version']) ?? 1;
      if (version > _backupVersion) {
        return const RestoreResult(
          success: false,
          message: 'ملف النسخة الاحتياطية من إصدار أحدث من التطبيق.',
        );
      }

      onProgress?.call(2, 4, 'جارٍ فهرسة صور الهاتف للمطابقة...');

      final Map<String, _RawBackupEntry> rawEntries = {};
      final Set<String> importedAllTags = {};

      final dynamic listObj = decoded['allTags'];
      if (listObj is List) {
        importedAllTags.addAll(_cleanTags(listObj));
      }

      // Support v1 & v2 imageTags
      final dynamic mapObj = decoded['imageTags'];
      if (mapObj is Map) {
        mapObj.forEach((dynamic k, dynamic v) {
          if (k is String && v is List) {
            final _RawBackupEntry entry =
                rawEntries.putIfAbsent(k, () => _RawBackupEntry(id: k));
            entry.tags.addAll(_cleanTags(v));
          }
        });
      }

      // Enrich / support v2 assetsMeta
      final dynamic metaList = decoded['assetsMeta'];
      if (metaList is List) {
        for (final dynamic item in metaList) {
          if (item is! Map) {
            continue;
          }
          final String? id = item['id']?.toString().trim();
          if (id == null || id.isEmpty) {
            continue;
          }
          final _RawBackupEntry entry =
              rawEntries.putIfAbsent(id, () => _RawBackupEntry(id: id));
          final String? title = item['title']?.toString().trim();
          if (title != null && title.isNotEmpty) {
            entry.title = title;
          }
          final String? relPath = item['relativePath']?.toString().trim();
          if (relPath != null && relPath.isNotEmpty) {
            entry.relativePath = relPath;
          }
          entry.fileSize ??= _parseInt(item['fileSize']);
          entry.createDateTime ??= _parseDate(item['createDateTime']);

          final dynamic itemTags = item['tags'];
          if (itemTags is List) {
            entry.tags.addAll(_cleanTags(itemTags));
          }
        }
      }

      final List<AssetEntity> allAssets = await _loadAllDeviceImages();
      final Map<String, AssetEntity> byId = {};
      final Map<String, List<AssetEntity>> byTitle = {};

      for (final AssetEntity asset in allAssets) {
        byId[asset.id] = asset;
        final String? title = await _safeTitle(asset);
        if (title != null) {
          byTitle.putIfAbsent(title.toLowerCase(), () => []).add(asset);
        }
      }

      onProgress?.call(3, 4, 'جارٍ مطابقة الصور واستعادة التاجات...');

      final Map<String, int?> fileSizeCache = {};
      final Map<String, List<String>> restoredMap = {};
      final Set<String> restoredTagsUnion = {...importedAllTags};

      int matchedById = 0;
      int matchedByMeta = 0;
      int unmatchedCount = 0;

      for (final _RawBackupEntry entry in rawEntries.values) {
        if (entry.tags.isEmpty) {
          continue;
        }
        restoredTagsUnion.addAll(entry.tags);

        AssetEntity? matched;
        bool isDirectIdMatch = false;

        // 1. Direct ID match
        final AssetEntity? direct = byId[entry.id];
        if (direct != null) {
          matched = direct;
          isDirectIdMatch = true;
        } else if (entry.title != null) {
          final List<AssetEntity> candidates =
              byTitle[entry.title!.toLowerCase()] ?? const [];

          // 2. Title + file size match
          if (candidates.isNotEmpty && entry.fileSize != null) {
            final List<AssetEntity> sizeMatches = [];
            for (final AssetEntity candidate in candidates) {
              int? candidateSize;
              if (fileSizeCache.containsKey(candidate.id)) {
                candidateSize = fileSizeCache[candidate.id];
              } else {
                candidateSize = await _safeFileSize(candidate);
                fileSizeCache[candidate.id] = candidateSize;
              }
              if (candidateSize == entry.fileSize) {
                sizeMatches.add(candidate);
              }
            }
            if (sizeMatches.length == 1) {
              matched = sizeMatches.first;
            } else if (sizeMatches.length > 1) {
              matched = _pickBestCandidate(sizeMatches, entry);
            }
          }

          // 3. Title + capture date (+/- 2 seconds) match
          if (matched == null &&
              candidates.isNotEmpty &&
              entry.createDateTime != null) {
            final int targetMs = entry.createDateTime!.millisecondsSinceEpoch;
            final List<AssetEntity> dateMatches = candidates.where((c) {
              final int diff =
                  (effectiveCaptureDate(c).millisecondsSinceEpoch - targetMs)
                      .abs();
              return diff <= 2000;
            }).toList();
            if (dateMatches.isNotEmpty) {
              matched = _pickBestCandidate(dateMatches, entry);
            }
          }

          // 4. Unique title match
          if (matched == null && candidates.length == 1) {
            matched = candidates.first;
          }
        }

        if (matched != null) {
          final List<String> existing = restoredMap[matched.id] ?? const [];
          final Set<String> combined = {...existing, ...entry.tags};
          restoredMap[matched.id] = combined.toList()..sort();
          if (isDirectIdMatch) {
            matchedById++;
          } else {
            matchedByMeta++;
          }
        } else {
          unmatchedCount++;
        }
      }

      final Map<String, List<String>> finalImageTags;
      final List<String> finalAllTags;

      if (!merge) {
        finalImageTags = restoredMap;
        finalAllTags = restoredTagsUnion.toList()..sort();
      } else {
        final Map<String, List<String>> merged = {};
        for (final MapEntry<String, List<String>> entry
            in existingImageTags.entries) {
          merged[entry.key] = _cleanTags(entry.value);
        }
        for (final MapEntry<String, List<String>> entry
            in restoredMap.entries) {
          final Set<String> mergedTags = {
            ...?merged[entry.key],
            ...entry.value,
          };
          merged[entry.key] = mergedTags.toList()..sort();
        }
        finalImageTags = merged;
        final Set<String> mergedAllTagsSet = {
          ..._cleanTags(existingAllTags),
          ...restoredTagsUnion,
        };
        finalAllTags = mergedAllTagsSet.toList()..sort();
      }

      onProgress?.call(4, 4, 'اكتملت الاستعادة!');

      return RestoreResult(
        success: true,
        message: 'تمت الاستعادة بنجاح',
        matchedById: matchedById,
        matchedByMeta: matchedByMeta,
        unmatchedCount: unmatchedCount,
        totalTags: finalAllTags.length,
        imageTags: finalImageTags,
        allTags: finalAllTags,
      );
    } on FormatException {
      return const RestoreResult(
        success: false,
        message: 'الملف المختار ليس ملف JSON صالحاً أو أنه تالف.',
      );
    } catch (e) {
      return RestoreResult(
        success: false,
        message: 'فشل استيراد النسخة الاحتياطية: $e',
      );
    }
  }

  static AssetEntity _pickBestCandidate(
    List<AssetEntity> candidates,
    _RawBackupEntry entry,
  ) {
    final List<AssetEntity> sorted = List<AssetEntity>.from(candidates);
    if (sorted.length == 1) {
      return sorted.first;
    }
    if (entry.relativePath != null) {
      final String normPath = entry.relativePath!.toLowerCase();
      for (final AssetEntity c in sorted) {
        if ((c.relativePath ?? '').toLowerCase() == normPath) {
          return c;
        }
      }
    }
    if (entry.createDateTime != null) {
      final int targetMs = entry.createDateTime!.millisecondsSinceEpoch;
      sorted.sort((a, b) {
        final int diffA =
            (effectiveCaptureDate(a).millisecondsSinceEpoch - targetMs).abs();
        final int diffB =
            (effectiveCaptureDate(b).millisecondsSinceEpoch - targetMs).abs();
        return diffA.compareTo(diffB);
      });
    }
    return sorted.first;
  }

  // ---------------- Clean 2-Button Dialog ----------------

  /// Opens a minimal dialog with ONLY two main buttons: Export & Import.
  /// Returns a [RestoreResult] if the user completed an import, otherwise null.
  static Future<RestoreResult?> showBackupDialog({
    required BuildContext context,
    required Map<String, List<String>> currentImageTags,
    required List<String> currentAllTags,
  }) async {
    final _BackupAction? action = await showDialog<_BackupAction>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('النسخ الاحتياطي'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'لديك ${currentImageTags.length} صورة موسومة و${currentAllTags.length} تاج.',
              style: const TextStyle(fontSize: 13),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: () => Navigator.pop(ctx, _BackupAction.export),
              icon: const Icon(Icons.save_alt),
              label: const Text('تصدير النسخة الاحتياطية'),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: () => Navigator.pop(ctx, _BackupAction.import),
              icon: const Icon(Icons.file_open),
              label: const Text('استيراد النسخة الاحتياطية'),
            ),
          ],
        ),
      ),
    );

    if (action == null || !context.mounted) {
      return null;
    }

    if (action == _BackupAction.export) {
      await showDialog<BackupResult>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _ExportProgressDialog(
          imageTags: currentImageTags,
          allTags: currentAllTags,
        ),
      );
      return null;
    }

    final bool? merge = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('طريقة الاستيراد'),
        content: const Text(
          'هل تريد دمج النسخة الاحتياطية مع التاجات الحالية أم استبدالها بالكامل؟',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('استبدال كامل'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('دمج (موصى به)'),
          ),
        ],
      ),
    );

    if (merge == null || !context.mounted) {
      return null;
    }

    return showDialog<RestoreResult>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ImportProgressDialog(
        existingImageTags: currentImageTags,
        existingAllTags: currentAllTags,
        merge: merge,
      ),
    );
  }
}

class _ExportProgressDialog extends StatefulWidget {
  final Map<String, List<String>> imageTags;
  final List<String> allTags;

  const _ExportProgressDialog({
    required this.imageTags,
    required this.allTags,
  });

  @override
  State<_ExportProgressDialog> createState() => _ExportProgressDialogState();
}

class _ExportProgressDialogState extends State<_ExportProgressDialog> {
  int _current = 0;
  int _total = 4;
  String _status = 'جارٍ البدء...';
  BackupResult? _result;
  bool _isComplete = false;

  @override
  void initState() {
    super.initState();
    _startExport();
  }

  Future<void> _startExport() async {
    final BackupResult result = await SeenBackupService.createBackup(
      imageTags: widget.imageTags,
      allTags: widget.allTags,
      onProgress: (current, total, status) {
        if (mounted) {
          setState(() {
            _current = current;
            _total = total;
            _status = status;
          });
        }
      },
    );

    if (!mounted) {
      return;
    }
    if (result.cancelled) {
      Navigator.of(context).pop(result);
      return;
    }
    setState(() {
      _result = result;
      _isComplete = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool success = _result?.success == true;

    return AlertDialog(
      title: Row(
        children: [
          Icon(
            _isComplete
                ? (success ? Icons.check_circle : Icons.error)
                : Icons.backup,
            color: _isComplete
                ? (success ? Colors.green : theme.colorScheme.error)
                : theme.colorScheme.primary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              _isComplete ? 'نتيجة التصدير' : 'جارٍ التصدير',
              style: const TextStyle(fontSize: 17),
            ),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!_isComplete) ...[
            LinearProgressIndicator(
              value: _total > 0 ? (_current / _total).clamp(0.0, 1.0) : null,
            ),
            const SizedBox(height: 12),
            Text(_status, style: const TextStyle(fontSize: 13)),
          ],
          if (_isComplete && _result != null) ...[
            Text(_result!.message, style: const TextStyle(fontSize: 13)),
            if (success) ...[
              const SizedBox(height: 8),
              Text(
                '• الصور الموسومة: ${_result!.taggedCount}\n• عدد التاجات: ${_result!.allTagsCount}',
                style: TextStyle(
                  fontSize: 13,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ],
      ),
      actions: [
        if (_isComplete)
          FilledButton(
            onPressed: () => Navigator.of(context).pop(_result),
            child: const Text('تم'),
          ),
      ],
    );
  }
}

class _ImportProgressDialog extends StatefulWidget {
  final Map<String, List<String>> existingImageTags;
  final List<String> existingAllTags;
  final bool merge;

  const _ImportProgressDialog({
    required this.existingImageTags,
    required this.existingAllTags,
    required this.merge,
  });

  @override
  State<_ImportProgressDialog> createState() => _ImportProgressDialogState();
}

class _ImportProgressDialogState extends State<_ImportProgressDialog> {
  int _current = 0;
  int _total = 4;
  String _status = 'جارٍ البدء...';
  RestoreResult? _result;
  bool _isComplete = false;

  @override
  void initState() {
    super.initState();
    _startImport();
  }

  Future<void> _startImport() async {
    final RestoreResult result = await SeenBackupService.restoreFromBackup(
      existingImageTags: widget.existingImageTags,
      existingAllTags: widget.existingAllTags,
      merge: widget.merge,
      onProgress: (current, total, status) {
        if (mounted) {
          setState(() {
            _current = current;
            _total = total;
            _status = status;
          });
        }
      },
    );

    if (!mounted) {
      return;
    }
    if (result.cancelled) {
      Navigator.of(context).pop(result);
      return;
    }
    setState(() {
      _result = result;
      _isComplete = true;
    });
  }

  Widget _buildStatRow(IconData icon, Color color, String text) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 13))),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool success = _result?.success == true;

    return AlertDialog(
      title: Row(
        children: [
          Icon(
            _isComplete
                ? (success ? Icons.check_circle : Icons.error)
                : Icons.restore,
            color: _isComplete
                ? (success ? Colors.green : theme.colorScheme.error)
                : theme.colorScheme.primary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              _isComplete ? 'نتيجة الاستيراد' : 'جارٍ الاستيراد',
              style: const TextStyle(fontSize: 17),
            ),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!_isComplete) ...[
            LinearProgressIndicator(
              value: _total > 0 ? (_current / _total).clamp(0.0, 1.0) : null,
            ),
            const SizedBox(height: 12),
            Text(_status, style: const TextStyle(fontSize: 13)),
          ],
          if (_isComplete && _result != null) ...[
            Text(_result!.message, style: const TextStyle(fontSize: 13)),
            if (success) ...[
              const SizedBox(height: 10),
              _buildStatRow(
                Icons.check_circle_outline,
                Colors.green,
                'مطابقة مباشرة بالمعرّف: ${_result!.matchedById} صورة',
              ),
              if (_result!.matchedByMeta > 0)
                _buildStatRow(
                  Icons.auto_fix_high,
                  theme.colorScheme.primary,
                  'مطابقة ذكية بالاسم/الحجم/التاريخ: ${_result!.matchedByMeta} صورة',
                ),
              if (_result!.unmatchedCount > 0)
                _buildStatRow(
                  Icons.warning_amber_outlined,
                  Colors.orange,
                  'غير موجودة حالياً في الهاتف: ${_result!.unmatchedCount} سجل',
                ),
              _buildStatRow(
                Icons.label_outline,
                theme.colorScheme.onSurfaceVariant,
                'إجمالي التاجات بعد الاستعادة: ${_result!.totalTags}',
              ),
            ],
          ],
        ],
      ),
      actions: [
        if (_isComplete)
          FilledButton(
            onPressed: () => Navigator.of(context).pop(_result),
            child: const Text('تم'),
          ),
      ],
    );
  }
}
