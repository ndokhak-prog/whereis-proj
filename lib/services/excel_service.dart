import 'dart:io';

import 'package:excel/excel.dart';
import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;

import '../db/database_helper.dart';
import '../models/inventory_item.dart';
import '../utils/format.dart';
import 'file_io.dart';
import 'import_mode.dart';
import 'photo_service.dart';

export 'file_io.dart' show SavedFile;

/// 엑셀(.xlsx) 파일 형식
const kXlsxMime =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';

const kExcelHeaders = [
  '품목',
  '분류',
  '수량',
  '유효기한',
  '비고',
  '층',
  '장소1',
  '장소2',
  '장소3',
  '사진경로',
  '사진파일명',
  '등록일자',
];

/// 엑셀 파일 자체의 문제(형식 오류 등)를 사용자에게 알리기 위한 예외
class ExcelImportException implements Exception {
  final String message;
  const ExcelImportException(this.message);
  @override
  String toString() => message;
}

class ImportResult {
  final int inserted; // 대체: 전체 등록 수 / 추가: 신규 등록 + 교체 수
  final int replaced; // 대체: 삭제된 기존 물품 수
  final int added; // 추가: 새로 등록된 수
  final int updated; // 추가: 최신 데이터로 교체된 수
  final int skipped; // 추가: 동일하거나 기존이 더 최신이라 제외된 수
  final List<String> errors;
  final String? sourceName; // 가져온 파일명
  final String? sourcePath; // 가져온 파일 경로
  final int photoMissing; // 사진 파일을 찾지 못해 사진 없이 등록된 건수
  const ImportResult({
    required this.inserted,
    this.replaced = 0,
    this.added = 0,
    this.updated = 0,
    this.skipped = 0,
    required this.errors,
    this.sourceName,
    this.sourcePath,
    this.photoMissing = 0,
  });
}

/// 등록일자(밀리초)를 엑셀에 적기 쉬운 형식으로 바꾼다.
String formatTimestamp(int millis) => millis <= 0
    ? ''
    : DateFormat('yyyy-MM-dd HH:mm:ss')
        .format(DateTime.fromMillisecondsSinceEpoch(millis));

/// 엑셀의 등록일자 문자열을 밀리초로 바꾼다. 없거나 해석할 수 없으면 null.
int? parseTimestamp(String text) {
  final s = text.trim();
  if (s.isEmpty) return null;
  final asMillis = int.tryParse(s);
  if (asMillis != null) return asMillis;
  final dt = DateTime.tryParse(s.replaceFirst(' ', 'T'));
  return dt?.millisecondsSinceEpoch;
}

class ExcelService {
  /// 워크북을 만들어 엑셀 바이트로 돌려준다.
  static List<int> _encodeWorkbook(List<List<dynamic>> rows) {
    final excel = Excel.createExcel();
    final sheet = excel['보유목록'];
    for (var r = 0; r < rows.length; r++) {
      for (var c = 0; c < rows[r].length; c++) {
        final v = rows[r][c];
        sheet
            .cell(CellIndex.indexByColumnRow(columnIndex: c, rowIndex: r))
            .value = TextCellValue(v?.toString() ?? '');
      }
    }
    excel.delete('Sheet1');
    return excel.encode() ?? [];
  }

  /// 워크북을 저장하고 저장된 파일 정보를 돌려준다.
  ///
  /// [chooseFolder]가 false(기본)면 스마트폰에서 바로 볼 수 있는 '다운로드'
  /// 폴더에 저장한다. true면 사용자가 저장 위치를 고르는 시스템 대화상자를
  /// 띄우며, 기본 위치는 '다운로드'다. 사용자가 취소하면 null을 돌려준다.
  static Future<SavedFile?> _saveWorkbook(
    List<List<dynamic>> rows,
    String fileName, {
    bool chooseFolder = false,
  }) {
    return FileIo.saveBytes(_encodeWorkbook(rows), fileName,
        chooseFolder: chooseFolder);
  }

  static Future<SavedFile?> exportTemplate({bool chooseFolder = false}) async {
    final rows = [
      kExcelHeaders,
      ['생수', '기타', '2', '2027-12-31', '리필용', '1층', '주방', '팬트리', '바닥', '', '', ''],
      ['청소기 필터', '인테리어', '1', '', '6개월마다 교체', '발코니', '', '', '수납장', '', '', ''],
    ];
    return _saveWorkbook(rows, 'ndokhak_udiso_template.xlsx',
        chooseFolder: chooseFolder);
  }

  /// 내보낼 엑셀 행(헤더 + 물품 행)을 만든다.
  static Future<List<List<dynamic>>> buildExportRows() async {
    final items = await DatabaseHelper.instance.allItems();
    return [kExcelHeaders, ...items.map(_toRow)];
  }

  static Future<SavedFile?> exportAll({bool chooseFolder = false}) async {
    final rows = await buildExportRows();
    final stamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
    return _saveWorkbook(rows, 'ndokhak_udiso_$stamp.xlsx',
        chooseFolder: chooseFolder);
  }

  static List<dynamic> _toRow(InventoryItem i) => [
        i.itemName,
        i.category,
        i.quantity.toString(),
        i.expiryDate ?? '',
        i.note,
        i.floor,
        i.placeLarge,
        i.placeMedium,
        i.placeSmall,
        i.photoPath ?? '',
        i.photoPath == null ? '' : p.basename(i.photoPath!),
        // 등록일자가 없는 기존 건은 내보내는 시점의 날짜로 채운다
        formatTimestamp(i.createdAt > 0
            ? i.createdAt
            : DateTime.now().millisecondsSinceEpoch),
      ];

  /// 엑셀 파일을 골라 가져온다 ([mode] 기본값은 전체 교체).
  ///
  /// 안드로이드에서는 '다운로드' 폴더에서 시작하는 파일 선택 창을 띄우고,
  /// 그 외 환경에서는 file_picker를 사용한다.
  /// 사용자가 취소하면 빈 결과(inserted 0, errors 없음)를 돌려준다.
  static Future<ImportResult> importFromPicker({
    ImportMode mode = ImportMode.replace,
  }) async {
    final picked = await FileIo.pickFile(
      mimeTypes: const [kXlsxMime, 'application/vnd.ms-excel'],
      extensions: const ['xlsx'],
      dialogTitle: '엑셀 파일 선택',
    );
    if (picked == null) {
      return const ImportResult(inserted: 0, errors: []); // 사용자가 취소
    }
    return importFromBytes(
      picked.bytes,
      mode: mode,
      sourceName: picked.name,
      sourcePath: picked.location,
    );
  }

  /// 엑셀 내용(바이트)으로 물품을 가져온다.
  ///
  /// [mode]가 [ImportMode.replace]면 기존 물품과 첨부 사진을 모두 삭제하고
  /// 엑셀 내용으로 등록한다. [ImportMode.merge]면 품목명을 기준으로 기존
  /// 데이터와 비교해, 모든 데이터가 동일하면 제외하고 하나라도 다르면
  /// 등록일자가 최신인 데이터를 남긴다.
  /// 품목과 장소1이 비어 있는 행은 제외하며, 유효한 행이 없으면 기존 정보를
  /// 유지한다 (전면 삭제 방지).
  static Future<ImportResult> importFromBytes(
    List<int> bytes, {
    ImportMode mode = ImportMode.replace,
    String? sourceName,
    String? sourcePath,
  }) async {
    final Excel excel;
    try {
      excel = Excel.decodeBytes(bytes);
    } catch (e) {
      debugPrint('엑셀 디코드 실패: $e');
      throw const ExcelImportException(
          '엑셀 파일을 읽을 수 없습니다. .xlsx 형식인지 확인하세요');
    }
    final errors = <String>[];
    final items = <InventoryItem>[];
    final db = DatabaseHelper.instance;
    var photoMissing = 0;

    for (final tableName in excel.tables.keys) {
      final table = excel.tables[tableName]!;
      for (var r = 0; r < table.rows.length; r++) {
        final row = table.rows[r];

        String cell(int i) {
          if (i >= row.length) return '';
          final v = row[i]?.value;
          if (v == null) return '';
          if (v is TextCellValue) return v.value.toString().trim();
          if (v is IntCellValue) return v.value.toString();
          if (v is DoubleCellValue) {
            return v.value == v.value.roundToDouble()
                ? v.value.toInt().toString()
                : v.value.toString();
          }
          if (v is DateTimeCellValue) {
            return ymd(DateTime(v.year, v.month, v.day));
          }
          if (v is num) return v.toString();
          return v.toString().trim();
        }

        final isBlank = row.every((c) => c == null || c.value == null);
        if (isBlank) continue;
        if (r == 0 && cell(0) == '품목') continue;

        final name = cell(0);
        if (name.isEmpty) {
          errors.add('${r + 1}행: 품목이 비어 있어 제외됨');
          continue;
        }
        final placeLarge = cell(6);
        if (placeLarge.isEmpty) {
          errors.add('${r + 1}행: 장소1이 비어 있어 제외됨');
          continue;
        }

        final now = DateTime.now().millisecondsSinceEpoch;
        // 사진은 엑셀에 적힌 경로가 이 기기에 실제로 있을 때만 연결한다.
        // 경로가 없어도 파일명이 앱 사진 폴더에 있으면 그 사진을 연결한다.
        final photoRaw = cell(9);
        final photoName = cell(10);
        var photoPath = _existingPhoto(photoRaw);
        if (photoPath == null && photoName.isNotEmpty) {
          photoPath = await PhotoService.findByFileName(photoName);
        }
        if (photoPath == null && (photoRaw.isNotEmpty || photoName.isNotEmpty)) {
          photoMissing++;
        }
        // 등록일자 열(11)이 있으면 그 값을, 없으면 가져오는 시점을 등록일자로 쓴다
        final importedAt = parseTimestamp(cell(11)) ?? now;
        items.add(InventoryItem(
          itemName: name,
          category: cell(1),
          quantity: int.tryParse(cell(2)) ?? 1,
          expiryDate: _normalizeDate(cell(3)),
          note: cell(4),
          floor: cell(5),
          placeLarge: placeLarge,
          placeMedium: cell(7),
          placeSmall: cell(8),
          photoPath: photoPath,
          createdAt: importedAt,
          updatedAt: now,
        ));
      }
    }

    // 유효한 행이 없으면 기존 정보를 유지한다 (전면 삭제 방지)
    if (items.isEmpty) {
      return ImportResult(
        inserted: 0,
        errors: ['가져올 데이터가 없어 기존 정보를 유지했습니다', ...errors],
        sourceName: sourceName,
        sourcePath: sourcePath,
      );
    }

    // 교체 모드: 기존 물품과 첨부된 사진을 삭제하고 엑셀 내용으로 등록한다
    if (mode == ImportMode.replace) {
      final before = await db.allItems();
      final replaced = await db.replaceAllItems(items);
      // 새로 등록한 물품이 그대로 쓰는 사진은 지우지 않는다
      final keepPhotos =
          items.map((e) => e.photoPath).whereType<String>().toSet();
      for (final old in before) {
        final path = old.photoPath;
        if (path != null && !keepPhotos.contains(path)) {
          await PhotoService.deleteFile(path);
        }
      }
      for (final item in items) {
        await _ensureMasters(item);
      }
      return ImportResult(
        inserted: items.length,
        replaced: replaced,
        errors: errors,
        sourceName: sourceName,
        sourcePath: sourcePath,
        photoMissing: photoMissing,
      );
    }

    // 추가(병합) 모드
    return _importMerged(
      items,
      errors: errors,
      sourceName: sourceName,
      sourcePath: sourcePath,
      photoMissing: photoMissing,
    );
  }

  static Future<void> _ensureMasters(InventoryItem item) async {
    final db = DatabaseHelper.instance;
    await db.ensureMaster('item', item.itemName);
    await db.ensureMaster('category', item.category);
    await db.ensureMaster('floor', item.floor);
    await db.ensureMaster('place_large', item.placeLarge);
    await db.ensureMaster('place_medium', item.placeMedium);
    await db.ensureMaster('place_small', item.placeSmall);
  }

  /// 품목명을 기준으로 기존 물품과 병합한다.
  ///
  /// 모든 데이터가 동일하면 등록하지 않고, 한 항목이라도 다르면 등록일자가
  /// 최신인 데이터로 교체한다(기존이 더 최신이면 기존을 유지).
  static Future<ImportResult> _importMerged(
    List<InventoryItem> rows, {
    required List<String> errors,
    String? sourceName,
    String? sourcePath,
    required int photoMissing,
  }) async {
    final db = DatabaseHelper.instance;
    final existingByName = <String, InventoryItem>{};
    for (final item in await db.allItems()) {
      existingByName.putIfAbsent(item.itemName, () => item);
    }

    // 엑셀 안에 같은 품목명이 여러 행이면 등록일자가 최신인 행 하나만 쓴다
    final incomingByName = <String, InventoryItem>{};
    for (final item in rows) {
      final prev = incomingByName[item.itemName];
      if (prev == null ||
          item.createdAt > prev.createdAt ||
          (item.createdAt == prev.createdAt &&
              item.updatedAt >= prev.updatedAt)) {
        incomingByName[item.itemName] = item;
      }
    }

    var added = 0;
    var updated = 0;
    var skipped = 0;
    final applied = <InventoryItem>[];

    for (final entry in incomingByName.entries) {
      final incoming = entry.value;
      final existing = existingByName[entry.key];
      if (existing == null) {
        await db.insertItem(incoming);
        added++;
        applied.add(incoming);
        continue;
      }
      if (existing.sameDataAs(incoming)) {
        skipped++;
        continue;
      }
      // 등록일자가 같으면 수정일이 최신인 쪽을 남긴다
      final existingIsNewer = incoming.createdAt < existing.createdAt ||
          (incoming.createdAt == existing.createdAt &&
              existing.updatedAt > incoming.updatedAt);
      if (!existingIsNewer) {
        await db.updateItem(InventoryItem(
          id: existing.id,
          itemName: incoming.itemName,
          category: incoming.category,
          floor: incoming.floor,
          placeLarge: incoming.placeLarge,
          placeMedium: incoming.placeMedium,
          placeSmall: incoming.placeSmall,
          quantity: incoming.quantity,
          expiryDate: incoming.expiryDate,
          note: incoming.note,
          photoPath: incoming.photoPath,
          createdAt: incoming.createdAt,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        ));
        updated++;
        applied.add(incoming);
      } else {
        skipped++;
      }
    }

    for (final item in applied) {
      await _ensureMasters(item);
    }
    return ImportResult(
      inserted: added + updated,
      added: added,
      updated: updated,
      skipped: skipped,
      errors: errors,
      sourceName: sourceName,
      sourcePath: sourcePath,
      photoMissing: photoMissing,
    );
  }

  /// 엑셀에 적힌 사진 경로가 이 기기에 실제로 있을 때만 그 경로를 돌려준다.
  static String? _existingPhoto(String path) {
    if (path.isEmpty) return null;
    return File(path).existsSync() ? path : null;
  }

  static String? _normalizeDate(String s) {
    if (s.isEmpty) return null;
    final t = s.trim().replaceAll('.', '-').replaceAll('/', '-');
    final d = DateTime.tryParse(t);
    return d == null ? s.trim() : ymd(d);
  }
}
