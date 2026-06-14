// =============================================================
// time_format.dart
//   - DateTime / epoch millisecond 포맷팅 공통 유틸.
//   - 서버 ADMIN 로그와 클라이언트 출력에서 모두 사용된다.
// =============================================================

/// 현재 시각의 millisecond epoch 문자열.
/// ADMIN 로그 라인 끝의 `[<timestamp>]` 표기를 만들 때 사용한다.
String nowEpochMs() => DateTime.now().millisecondsSinceEpoch.toString();

/// `yyyy-MM-dd HH:mm:ss` 형식으로 변환.
/// 클라이언트의 채팅 메시지 출력에 사용된다.
String formatYmdHms(DateTime dt) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${dt.year}-${two(dt.month)}-${two(dt.day)} '
      '${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
}

/// `yyyy년 M월 d일 H시 mm분 ss초` 형식 (CHAT ROOM INFO 출력용).
String formatKoreanDateTime(DateTime dt) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${dt.year}년 ${dt.month}월 ${dt.day}일 '
      '${dt.hour}시 ${two(dt.minute)}분 ${two(dt.second)}초';
}
