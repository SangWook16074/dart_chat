// =============================================================
// chat_room.dart
//   - 채팅방 정보를 담는 도메인 클래스.
//   - 멤버 입장/퇴장, 방장 위임, 표시 이름 계산 등 방 관련 로직 포함.
// =============================================================

import '../crypto/crypto_service.dart';

/// 채팅방 정보를 담당하는 클래스.
///
/// 핵심 동작:
///  - 멤버는 입장 순서대로 [memberIds] 리스트에 저장된다.
///  - 방장이 퇴장하면 입장 순서상 다음 유저에게 권한이 자동 위임된다.
///  - 표시 이름은 [customName] 이 있으면 그것, 없으면 멤버 이름들을 "," 로 join.
class ChatRoom {
  /// 방의 고유 ID. 초대 UUID 로도 사용됨.
  final String id;

  /// 방장이 [CHAT ROOM CH NAME] 명령으로 지정한 커스텀 이름.
  /// null/빈 문자열이면 멤버 이름 join 으로 표시.
  String? customName;

  /// 현재 방장의 user ID. 방장이 나가면 다른 유저로 갱신됨.
  String masterId;

  /// 방 생성 시각 (CHAT ROOM INFO 조회 시 표시됨).
  final DateTime createdAt;

  /// 이 방 전용 salt key. 모든 메시지 HS-256 인코딩에 사용됨.
  /// 방마다 고유하므로 다른 방의 메시지를 가로채도 복호화 불가능.
  final String saltKey;

  /// 입장 순서를 보존하는 멤버 ID 리스트.
  /// 방장 위임 시 "가장 먼저 들어온 순" 을 결정하기 위해 List 사용.
  final List<String> memberIds = [];

  ChatRoom({
    required this.id,
    required this.masterId,
    required this.createdAt,
    required this.saltKey,
    this.customName,
  });

  /// 신규 채팅방 생성 팩토리.
  /// 생성자가 자동으로 방장이 되며 첫 멤버로 등록된다.
  factory ChatRoom.create({required String masterId}) {
    final room = ChatRoom(
      id: Uuid.v4(),                       // 무작위 UUID v4 부여
      masterId: masterId,                  // 생성자가 방장
      createdAt: DateTime.now(),
      saltKey: CryptoService.randomSaltKey(), // 방별 고유 salt
    );
    room.memberIds.add(masterId); // 방장도 멤버 리스트에 포함
    return room;
  }

  /// 멤버 추가. 이미 멤버면 false 반환 (재입장 무시).
  bool addMember(String userId) {
    if (memberIds.contains(userId)) return false;
    memberIds.add(userId);
    return true;
  }

  /// 멤버 제거. 방장이 나가는 경우 자동 위임이 일어난다.
  ///
  /// 반환값:
  ///  - 방장 위임이 발생한 경우 새 방장 ID
  ///  - 위임 없음 (일반 멤버 퇴장이거나, 마지막 멤버 퇴장) → null
  String? removeMember(String userId) {
    if (!memberIds.contains(userId)) return null;
    memberIds.remove(userId);

    // 떠나는 사람이 방장이고 남은 멤버가 있으면 → 가장 먼저 입장한 유저에게 위임.
    if (userId == masterId && memberIds.isNotEmpty) {
      masterId = memberIds.first;
      return masterId;
    }
    return null;
  }

  /// 해당 유저가 이 방의 멤버인지 확인.
  /// 메시지 전송 권한 검사 등에 사용됨.
  bool hasMember(String userId) => memberIds.contains(userId);

  /// 방에 멤버가 한 명도 없는지 (서버가 빈 방 정리할 때 사용).
  bool isEmpty() => memberIds.isEmpty;

  /// 표시될 채팅방 이름 계산.
  ///
  /// [nameOf] : userId → 표시 이름 변환 함수 (서버의 UserStore 조회).
  ///
  /// 우선순위:
  ///  1) customName 이 설정되어 있으면 그것
  ///  2) 없으면 멤버 이름들을 입장 순서대로 ", " 로 연결 (예: "최진성, 조성은")
  String displayName(String Function(String userId) nameOf) {
    if (customName != null && customName!.isNotEmpty) return customName!;
    return memberIds.map(nameOf).join(', ');
  }
}
