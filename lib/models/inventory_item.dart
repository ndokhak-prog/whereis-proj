import 'package:path/path.dart' as p;

class InventoryItem {
  final int? id;
  final String itemName;
  final String category;
  final String floor;
  final String placeLarge;
  final String placeMedium;
  final String placeSmall;
  final int quantity;
  final String? expiryDate;
  final String note;
  final String? photoPath;
  final int createdAt;
  final int updatedAt;

  const InventoryItem({
    this.id,
    required this.itemName,
    this.category = '',
    this.floor = '',
    this.placeLarge = '',
    this.placeMedium = '',
    this.placeSmall = '',
    this.quantity = 1,
    this.expiryDate,
    this.note = '',
    this.photoPath,
    required this.createdAt,
    required this.updatedAt,
  });

  Map<String, Object?> toMap() => {
        'id': id,
        'item_name': itemName,
        'category': category,
        'floor': floor,
        'place_large': placeLarge,
        'place_medium': placeMedium,
        'place_small': placeSmall,
        'quantity': quantity,
        'expiry_date': expiryDate,
        'note': note,
        'photo_path': photoPath,
        'created_at': createdAt,
        'updated_at': updatedAt,
      };

  factory InventoryItem.fromMap(Map<String, Object?> m) => InventoryItem(
        id: m['id'] as int?,
        itemName: (m['item_name'] as String?) ?? '',
        category: (m['category'] as String?) ?? '',
        floor: (m['floor'] as String?) ?? '',
        placeLarge: (m['place_large'] as String?) ?? '',
        placeMedium: (m['place_medium'] as String?) ?? '',
        placeSmall: (m['place_small'] as String?) ?? '',
        quantity: (m['quantity'] as int?) ?? 1,
        expiryDate: m['expiry_date'] as String?,
        note: (m['note'] as String?) ?? '',
        photoPath: m['photo_path'] as String?,
        createdAt: (m['created_at'] as int?) ?? 0,
        updatedAt: (m['updated_at'] as int?) ?? 0,
      );

  /// DB id·등록일자·수정일자를 제외한 물품 데이터가 모두 같은지 비교한다.
  ///
  /// 사진은 기기마다 전체 경로가 달라질 수 있으므로 파일명만 비교한다.
  bool sameDataAs(InventoryItem other) {
    String photoName(String? path) =>
        path == null || path.isEmpty ? '' : p.basename(path);
    return itemName == other.itemName &&
        category == other.category &&
        floor == other.floor &&
        placeLarge == other.placeLarge &&
        placeMedium == other.placeMedium &&
        placeSmall == other.placeSmall &&
        quantity == other.quantity &&
        expiryDate == other.expiryDate &&
        note == other.note &&
        photoName(photoPath) == photoName(other.photoPath);
  }

  String get locationText {
    final parts = [floor, placeLarge, placeMedium, placeSmall]
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    return parts.isEmpty ? '(위치 미지정)' : parts.join(' > ');
  }
}
