// =============================================================
// crypto_service.dart
//   - 모든 채팅 메시지의 보안 인코딩을 담당하는 모듈.
//   - HS-256 (HMAC-SHA256) 알고리즘과 salt key 를 사용한다.
//   - 비밀번호 해시도 같이 담당.
// =============================================================

import 'dart:convert';            // jsonEncode, base64Url, utf8 등 인코딩 유틸
import 'dart:math';               // 보안용 난수 생성기 (Random.secure)
import 'package:crypto/crypto.dart'; // HMAC, SHA-256 구현 제공

/// HS-256 (HMAC-SHA256) 기반 인코딩/디코딩 서비스.
///
/// 전송 형식 (JWT 와 유사한 구조):
///   base64url(payload) + "." + base64url(HMAC_SHA256(payload, saltKey))
///
/// 수신측은 salt key 로 동일하게 HMAC 을 계산해 서명을 비교 → 일치하면
/// payload 를 디코딩, 불일치(위/변조)면 null 반환.
///
/// 학습 포인트:
///  - HMAC 은 "메시지 인증 코드"로, 메시지가 위/변조되지 않았음을 검증한다.
///  - salt key 는 송수신자만 알고 있어야 하며, 동일 메시지라도 salt 가 다르면
///    완전히 다른 서명이 나온다.
class CryptoService {
  /// 보안용 난수 생성기 (salt key 생성에 사용).
  /// dart:math 의 Random.secure() 는 OS 의 CSPRNG 를 사용한다.
  static final Random _rng = Random.secure();

  /// payload(JSON 직렬화 가능한 Map)를 HS-256 으로 인코딩한다.
  ///
  /// [payload]  : 전송할 데이터 (예: Message.toJson() 결과)
  /// [saltKey]  : 송수신 양측이 공유하는 비밀 키 (방마다 고유)
  /// 반환값     : "payloadB64.signatureB64" 형식의 문자열
  static String encrypt(Map<String, dynamic> payload, String saltKey) {
    // 1) JSON → UTF-8 바이트 → base64url 문자열로 인코딩.
    final payloadJson = jsonEncode(payload);
    final payloadB64 = base64Url.encode(utf8.encode(payloadJson));

    // 2) HMAC-SHA256 으로 payloadB64 에 대한 서명을 생성.
    //    Hmac(sha256, key) 형태로 키와 함께 HMAC 객체를 만든다.
    final hmac = Hmac(sha256, utf8.encode(saltKey));
    final signature = hmac.convert(utf8.encode(payloadB64));
    final sigB64 = base64Url.encode(signature.bytes);

    // 3) "payload.signature" 형식으로 합쳐 반환.
    return '$payloadB64.$sigB64';
  }

  /// 인코딩된 토큰을 검증 후 복호화한다.
  /// 서명 불일치/포맷 오류 시 null 반환.
  static Map<String, dynamic>? decrypt(String token, String saltKey) {
    // 1) "." 로 payload 와 서명을 분리.
    final parts = token.split('.');
    if (parts.length != 2) return null; // 포맷 오류
    final payloadB64 = parts[0];
    final sigB64 = parts[1];

    // 2) 동일한 saltKey 로 HMAC 을 재계산해 서명 비교.
    final hmac = Hmac(sha256, utf8.encode(saltKey));
    final expected = base64Url.encode(
      hmac.convert(utf8.encode(payloadB64)).bytes,
    );
    if (expected != sigB64) return null; // 위/변조 또는 키 불일치

    // 3) 검증 통과 → base64url 디코딩 후 JSON 파싱.
    try {
      final payloadJson = utf8.decode(base64Url.decode(payloadB64));
      return jsonDecode(payloadJson) as Map<String, dynamic>;
    } catch (_) {
      return null; // 디코딩 실패
    }
  }

  /// 무작위 16바이트 salt key 를 hex 문자열(32자)로 반환한다.
  /// 채팅방 생성 시 한 번만 호출되어 방마다 고유한 키가 부여된다.
  static String randomSaltKey() {
    final bytes = List<int>.generate(16, (_) => _rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// 비밀번호 해시 (SHA-256 + salt).
  /// 평문 비밀번호를 그대로 저장하지 않기 위함이며, salt 를 함께 사용해
  /// 동일 비밀번호라도 유저마다 다른 해시값이 나오도록 한다 (rainbow table 방어).
  static String hashPassword(String password, String salt) {
    final bytes = utf8.encode('$salt:$password');
    return sha256.convert(bytes).toString();
  }
}

/// 외부 패키지 없이 직접 구현한 UUID v4 생성기.
/// 채팅방 ID 발급 등에 사용된다.
///
/// 형식: 8-4-4-4-12 형식의 hex 문자열 (예: "f47ac10b-58cc-4372-a567-0e02b2c3d479")
class Uuid {
  static final Random _rng = Random.secure();

  /// UUID v4 (랜덤 기반) 생성.
  static String v4() {
    // 16바이트 랜덤 값을 생성한 뒤, 표준 규정에 맞게 일부 비트를 고정.
    final bytes = List<int>.generate(16, (_) => _rng.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version = 4 (상위 4비트)
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant = 10xx (RFC 4122)

    // hex 변환 헬퍼.
    String h(int n) => bytes[n].toRadixString(16).padLeft(2, '0');

    // 8-4-4-4-12 형식으로 조합.
    return '${h(0)}${h(1)}${h(2)}${h(3)}-${h(4)}${h(5)}-${h(6)}${h(7)}-'
        '${h(8)}${h(9)}-${h(10)}${h(11)}${h(12)}${h(13)}${h(14)}${h(15)}';
  }
}
