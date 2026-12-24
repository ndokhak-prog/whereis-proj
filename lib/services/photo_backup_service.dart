import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;

import 'file_io.dart';
import 'import_mode.dart';
import 'photo_service.dart';

/// 사진 백업 파일(.zip)의 형식 문제를 사용자에게 알리기 위한 예외
class PhotoBackupException implements Exception {
  final String message;
  const PhotoBackupException(this.message);
  @override
  String toString() => message;
}

/// zip 안의 사진과 각 사진의 수정 시각(밀리초)
class PhotoZipData {
  final Map<String, List<int>> photos;
  final Map<String, int> modifiedMillis;
  const PhotoZipData({required this.photos, required this.modifiedMillis});
}

class PhotoImportResult {
  final int restored; // 저장한 사진 수 (added + updated)
  final int added; // 추가 모드: 새로 저장한 수
  final int updated; // 추가 모드: 더 최신이라 덮어쓴 수
  final int skipped; // 추가 모드: 동일하거나 기존이 더 최신이라 제외한 수
  final String? sourceName; // 가져온 백업 파일명
  const PhotoImportResult({
    required this.restored,
    this.added = 0,
    this.updated = 0,
    this.skipped = 0,
    this.sourceName,
  });
}

/// 사진 전체를 zip 하나로 백업하고, 그 zip으로 사진을 복원한다.
///
/// 사진은 앱 내부 저장소에만 있어서 앱을 지우면 함께 사라진다. 백업 파일을
/// 폰에서 볼 수 있는 '다운로드' 폴더에 두면 PC 등으로 옮겨 보관할 수 있고,
/// 복원하면 엑셀의 `사진경로` 값과 다시 연결된다.
class PhotoBackupService {
  PhotoBackupService._();

  /// zip 안에 수정 시각을 함께 적어 두는 정보 파일
  static const _metaName = '__udiso_photo_meta__.json';

  /// (파일명 → 내용)을 zip 바이트로 묶는다.
  /// [modifiedMillis]를 주면 사진별 수정 시각(밀리초)도 함께 저장한다.
  static List<int> buildZip(
    Map<String, List<int>> files, {
    Map<String, int> modifiedMillis = const {},
  }) {
    final archive = Archive();
    files.forEach((name, bytes) {
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
    });
    if (modifiedMillis.isNotEmpty) {
      final meta = utf8.encode(jsonEncode(modifiedMillis));
      archive.addFile(ArchiveFile(_metaName, meta.length, meta));
    }
    return ZipEncoder().encode(archive) ?? const <int>[];
  }

  /// zip 바이트에서 사진과 수정 시각 정보를 읽는다. zip이 아니면 예외.
  static PhotoZipData readPhotoZip(List<int> bytes) {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (e) {
      throw const PhotoBackupException('사진 백업 파일(.zip)이 아니거나 손상되었습니다');
    }
    final photos = <String, List<int>>{};
    var modifiedMillis = <String, int>{};
    for (final file in archive) {
      if (!file.isFile) continue;
      final name = p.basename(file.name);
      final content = file.content;
      final data = content is List<int>
          ? content
          : List<int>.from(content as Iterable);
      if (name == _metaName) {
        try {
          final decoded = jsonDecode(utf8.decode(data));
          if (decoded is Map<String, dynamic>) {
            modifiedMillis = decoded.map(
              (k, v) => MapEntry(k, (v as num).toInt()),
            );
          }
        } catch (_) {}
        continue;
      }
      photos[name] = data;
    }
    return PhotoZipData(photos: photos, modifiedMillis: modifiedMillis);
  }

  /// 앱에 저장된 모든 사진을 zip 바이트로 만든다.
  static Future<List<int>> buildPhotoZip() async {
    final photos = await PhotoService.allPhotos();
    if (photos.isEmpty) {
      throw const PhotoBackupException('내보낼 사진이 없습니다');
    }
    final files = <String, List<int>>{};
    final modifiedMillis = <String, int>{};
    for (final file in photos) {
      final name = p.basename(file.path);
      files[name] = await file.readAsBytes();
      modifiedMillis[name] = (await file.stat()).modified.millisecondsSinceEpoch;
    }
    return buildZip(files, modifiedMillis: modifiedMillis);
  }

  /// zip 바이트의 사진들을 앱 사진 폴더에 복원하고 결과를 돌려준다.
  ///
  /// [ImportMode.replace]면 모든 사진을 덮어쓴다(현재 방식).
  /// [ImportMode.merge]면 파일명·내용을 비교해 동일하면 제외하고, 내용이
  /// 다르면 수정일이 최신인 사진을 남긴다. 없는 파일명은 새로 저장한다.
  static Future<PhotoImportResult> restorePhotoZip(
    List<int> bytes, {
    ImportMode mode = ImportMode.replace,
  }) async {
    final data = readPhotoZip(bytes);
    if (data.photos.isEmpty) {
      throw const PhotoBackupException('사진 백업 파일 안에 사진이 없습니다');
    }
    var added = 0;
    var updated = 0;
    var skipped = 0;

    for (final entry in data.photos.entries) {
      final name = entry.key;
      final content = entry.value;
      final backupMod = data.modifiedMillis[name];
      final existingPath = await PhotoService.findByFileName(name);

      if (existingPath != null) {
        final existing = File(existingPath);
        if (_sameBytes(await existing.readAsBytes(), content)) {
          skipped++;
          continue;
        }
        if (mode == ImportMode.merge) {
          final existingMod =
              (await existing.stat()).modified.millisecondsSinceEpoch;
          // 수정 시각 정보가 없는 예전 백업은 최신으로 간주한다
          final incomingMod = backupMod ?? DateTime.now().millisecondsSinceEpoch;
          if (incomingMod <= existingMod) {
            skipped++;
            continue;
          }
        }
        await PhotoService.savePhotoBytes(name, content);
        await _applyModified(existingPath, backupMod);
        updated++;
      } else {
        final savedPath = await PhotoService.savePhotoBytes(name, content);
        await _applyModified(savedPath, backupMod);
        added++;
      }
    }
    return PhotoImportResult(
      restored: added + updated,
      added: added,
      updated: updated,
      skipped: skipped,
    );
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static Future<void> _applyModified(String path, int? millis) async {
    if (millis == null || millis <= 0) return;
    try {
      await File(path)
          .setLastModified(DateTime.fromMillisecondsSinceEpoch(millis));
    } catch (_) {}
  }

  /// 사진 전체를 zip으로 내보낸다(백업). 사용자가 취소하면 null.
  static Future<SavedFile?> exportPhotos({bool chooseFolder = false}) async {
    final bytes = await buildPhotoZip();
    final stamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
    return FileIo.saveBytes(
      bytes,
      'ndokhak_udiso_photos_$stamp.zip',
      chooseFolder: chooseFolder,
    );
  }

  /// 사진 백업 파일(.zip)을 골라 복원한다. 사용자가 취소하면 restored 0.
  static Future<PhotoImportResult> importPhotos({
    ImportMode mode = ImportMode.replace,
  }) async {
    final picked = await FileIo.pickFile(
      mimeTypes: const ['application/zip', 'application/x-zip-compressed'],
      extensions: const ['zip'],
      dialogTitle: '사진 백업 파일(.zip) 선택',
    );
    if (picked == null) {
      return const PhotoImportResult(restored: 0); // 사용자가 취소
    }
    final result = await restorePhotoZip(picked.bytes, mode: mode);
    return PhotoImportResult(
      restored: result.restored,
      added: result.added,
      updated: result.updated,
      skipped: result.skipped,
      sourceName: picked.name,
    );
  }
}
