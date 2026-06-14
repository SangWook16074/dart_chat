// =============================================================
// protocol.dart
//   - 클라이언트 <-> 서버 간 WebSocket 메시지 타입 정의.
//   - 모든 메시지는 { "type": "...", ... } 형태의 JSON 객체.
// =============================================================

/// 메시지 타입 상수 모음.
///
/// 직접 문자열을 쓰면 오타 위험이 있으므로, 컴파일 타임에 검증되는 const 로 정의.
class MsgType {
  // ---------- 클라이언트 → 서버 ----------
  static const login          = 'LOGIN';            // 로그인 요청 (userId, password)
  static const changePassword = 'CHANGE_PASSWORD';  // 비밀번호 변경 (newPassword)
  static const changeName     = 'CHANGE_NAME';      // 표시 이름 변경 (name)
  static const createRoom     = 'CREATE_ROOM';      // 채팅방 생성
  static const enterRoom      = 'ENTER_ROOM';       // 입장 (roomId)
  static const exitRoom       = 'EXIT_ROOM';        // 퇴장 (roomId)
  static const sendMessage    = 'SEND_MESSAGE';     // 메시지 전송 (roomId, message)
  static const roomInfo       = 'ROOM_INFO';        // 방 정보 조회 (roomId)
  static const changeRoomName = 'CHANGE_ROOM_NAME'; // 방 이름 변경 (roomId, name)

  // ---------- 서버 → 클라이언트 ----------
  static const authOk           = 'AUTH_OK';            // 로그인 성공 (userId, userName, isAdmin, isNew)
  static const authFail         = 'AUTH_FAIL';          // 로그인 실패 (reason)
  static const broadcast        = 'BROADCAST';          // 방 메시지 브로드캐스트 (roomId, token, saltKey)
  static const roomInfoResponse = 'ROOM_INFO_RESPONSE'; // 방 정보 응답 (visible, roomName, members, ...)
  static const error            = 'ERROR';              // 에러 응답 (reason)
  static const ack              = 'ACK';                // 일반 성공 응답 (message)
  static const adminLog         = 'ADMIN_LOG';          // ADMIN 전용 이벤트 로그 (log)
  static const roomCreated      = 'ROOM_CREATED';       // 방 생성 완료 (roomId, roomName, saltKey, ...)
  static const roomEntered      = 'ROOM_ENTERED';       // 입장 완료 (roomId, roomName, alreadyMember, ...)
}

/// 메시지 빌더 헬퍼.
///
/// `Envelope.make(MsgType.login, {'userId': 'x'})` 형태로 사용해
/// `{"type": "LOGIN", "userId": "x"}` 를 만든다.
class Envelope {
  /// 타입과 본문을 합쳐 하나의 메시지 Map 으로 반환.
  /// body 가 null 이어도 type 만 있는 메시지를 생성 가능.
  static Map<String, dynamic> make(String type, [Map<String, dynamic>? body]) {
    return {
      'type': type,
      if (body != null) ...body, // spread 로 body 의 모든 키를 같은 레벨에 펼침
    };
  }
}
