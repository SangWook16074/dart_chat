// =============================================================
// user.dart
//   - 유저 정보를 담는 도메인 클래스.
//   - 인증(verifyPassword)과 비밀번호 변경(changePassword) 메소드 포함.
// =============================================================

import '../crypto/crypto_service.dart';

/// 유저 정보를 담당하는 클래스.
///
/// 필드 설명:
///  - [id]            : 로그인 ID (변경 불가, 고유 식별자)
///  - [name]          : 화면에 표시되는 이름 (사용자가 USER NAME 명령으로 변경 가능)
///  - [passwordHash]  : SHA-256(salt + password) 해시 (평문 비번 저장 X)
///  - [passwordSalt]  : 유저별 고유 salt (해시 강화용)
///  - [isAdmin]       : 관리자 권한 여부 (true 면 모든 이벤트 로그 수신)
class User {
  final String id;            // 고유 ID. 한 번 정해지면 변경 불가
  String name;                // 표시 이름. 사용자가 변경 가능 (mutable)
  String passwordHash;        // 비밀번호 해시값
  final String passwordSalt;  // 비밀번호용 salt (변경 불가)
  bool isAdmin;               // 관리자 권한

  User({
    required this.id,
    required this.name,
    required this.passwordHash,
    required this.passwordSalt,
    this.isAdmin = false,
  });

  /// 신규 유저 생성 팩토리.
  /// 초기 비밀번호는 문제 요구사항에 따라 "0000".
  /// salt 는 무작위로 부여되며, 이를 기반으로 해시를 만들어 저장.
  factory User.create({required String id, required String name, bool isAdmin = false}) {
    final salt = CryptoService.randomSaltKey();
    return User(
      id: id,
      name: name,
      passwordSalt: salt,
      passwordHash: CryptoService.hashPassword('0000', salt), // 초기 비번 0000
      isAdmin: isAdmin,
    );
  }

  /// 입력된 평문 비밀번호가 저장된 해시와 일치하는지 검증.
  /// 같은 salt 로 해시를 다시 만들어 비교 → 일치하면 true.
  bool verifyPassword(String password) {
    return CryptoService.hashPassword(password, passwordSalt) == passwordHash;
  }

  /// 비밀번호 변경.
  /// 새 평문 비번을 받아 같은 salt 로 새 해시를 계산해 저장.
  void changePassword(String newPassword) {
    passwordHash = CryptoService.hashPassword(newPassword, passwordSalt);
  }

  /// JSON 직렬화 (UserStore 파일 저장에 사용).
  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'passwordHash': passwordHash,
        'passwordSalt': passwordSalt,
        'isAdmin': isAdmin,
      };

  /// JSON 역직렬화 팩토리.
  factory User.fromJson(Map<String, dynamic> json) => User(
        id: json['id'] as String,
        name: json['name'] as String,
        passwordHash: json['passwordHash'] as String,
        passwordSalt: json['passwordSalt'] as String,
        isAdmin: (json['isAdmin'] as bool?) ?? false,
      );
}
