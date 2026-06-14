// =============================================================
// message.dart
//   - 채팅 메시지 정보를 담는 도메인 클래스.
//   - 문제 요구사항의 JSON 형식(usr_id, usr_nm, msg, rm_id, ...)을 그대로 따른다.
// =============================================================

/// 메시지 정보를 담당하는 클래스.
///
/// 한 메시지는 송신자, 수신될 방, 시간, 그리고 인코딩에 사용된 salt 정보까지
/// 포함한다. JSON 직렬화 키 이름은 문제 요구사항을 그대로 따른다.
class Message {
  final String userId;     // 송신 유저 ID  (JSON: "usr_id")
  final String userName;   // 송신 유저 표시 이름 (JSON: "usr_nm")
  final String text;       // 메시지 본문 (JSON: "msg")
  final String roomId;     // 방 ID (JSON: "rm_id")
  final String roomName;   // 방 표시 이름 (JSON: "rm_nm")
  final String saltKey;    // 인코딩에 사용된 salt (JSON: "slt_k")
  final int timestamp;     // 송신 시각 (millisecond epoch, JSON: "timestamp")

  Message({
    required this.userId,
    required this.userName,
    required this.text,
    required this.roomId,
    required this.roomName,
    required this.saltKey,
    required this.timestamp,
  });

  /// JSON 직렬화 — 문제 요구사항의 키 명세를 그대로 따른다.
  /// JSON 출력 모드에서 그대로 화면에 출력되는 형식이기도 하다.
  Map<String, dynamic> toJson() => {
        'usr_id': userId,
        'usr_nm': userName,
        'msg': text,
        'rm_id': roomId,
        'rm_nm': roomName,
        'slt_k': saltKey,
        'timestamp': timestamp,
      };

  /// JSON 역직렬화 (수신측에서 토큰을 복호화한 뒤 객체로 복원).
  factory Message.fromJson(Map<String, dynamic> json) => Message(
        userId: json['usr_id'] as String,
        userName: json['usr_nm'] as String,
        text: json['msg'] as String,
        roomId: json['rm_id'] as String,
        roomName: json['rm_nm'] as String,
        saltKey: json['slt_k'] as String,
        timestamp: (json['timestamp'] as num).toInt(),
      );
}
