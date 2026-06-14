// =============================================================
// user_store.dart
//   - 유저 정보의 영속화를 담당.
//   - 단순 JSON 파일에 모든 유저를 저장/로드.
//   - 서버 재시작 후에도 ID/비밀번호/표시 이름이 유지된다.
// =============================================================

import 'dart:convert';
import 'dart:io';

import '../models/user.dart';

/// 유저 정보 영속화 저장소.
///
/// 파일 형식 (예시):
/// ```json
/// {
///   "admin":    { "id": "admin", "name": "ADMIN", ... },
///   "jinseong": { "id": "jinseong", "name": "최진성", ... }
/// }
/// ```
class UserStore {
  /// 저장 파일 핸들 (보통 ".anitalk_users.json").
  final File _file;

  /// 메모리상의 유저 캐시. key = userId.
  final Map<String, User> _users = {};

  UserStore(String path) : _file = File(path);

  /// 파일에서 유저 목록을 로드.
  /// 파일이 없으면 ADMIN 시드 계정을 자동 생성하고 저장.
  Future<void> load() async {
    if (!await _file.exists()) {
      // 최초 실행 — ADMIN 시드 계정 자동 생성.
      // (ID: admin, PW: 0000, name: ADMIN, isAdmin: true)
      final admin = User.create(id: 'admin', name: 'ADMIN', isAdmin: true);
      _users[admin.id] = admin;
      await save();
      return;
    }

    // 기존 파일 읽기 → JSON 파싱 → 캐시에 적재.
    final raw = await _file.readAsString();
    if (raw.trim().isEmpty) return;
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    for (final entry in decoded.entries) {
      _users[entry.key] = User.fromJson(entry.value as Map<String, dynamic>);
    }
  }

  /// 캐시의 모든 유저를 파일에 저장 (덮어쓰기).
  Future<void> save() async {
    final encoded = jsonEncode({
      for (final e in _users.entries) e.key: e.value.toJson(),
    });
    await _file.writeAsString(encoded);
  }

  /// ID 로 유저 조회. 없으면 null.
  User? get(String id) => _users[id];

  /// ID 가 존재하는지 여부.
  bool has(String id) => _users.containsKey(id);

  /// 없으면 새로 만들어서 반환 (현재는 직접 사용하지 않지만 헬퍼로 둠).
  Future<User> getOrCreate(String id) async {
    final existing = _users[id];
    if (existing != null) return existing;
    final created = User.create(id: id, name: id);
    _users[id] = created;
    await save();
    return created;
  }

  /// 신규 등록 또는 갱신 후 파일에 저장.
  /// 비밀번호 변경, 이름 변경 등 모든 변경 사항이 이 메소드로 영속화된다.
  Future<void> upsert(User user) async {
    _users[user.id] = user;
    await save();
  }

  /// 전체 유저 목록 (관리/디버깅용).
  Iterable<User> all() => _users.values;
}
