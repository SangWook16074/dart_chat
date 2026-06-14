import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anitalk/crypto/crypto_service.dart';
import 'package:anitalk/models/message.dart';
import 'package:anitalk/protocol/protocol.dart';
import 'package:anitalk/server/anitalk_server.dart';
import 'package:anitalk/storage/user_store.dart';

/// 서버를 기동시키고 두 클라이언트(최진성, 조성은) + ADMIN 세션으로
/// 채팅방 생성/입장/메시지 송수신/방장 위임/방 이름 변경/소속외 메시지 실패 등을
/// 자동 검증한다.
Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('anitalk_test');
  final userFile = '${tmp.path}/users.json';
  final store = UserStore(userFile);
  await store.load();

  final server = AnitalkServer(host: '127.0.0.1', port: 8767, userStore: store);
  await server.start();

  try {
    await _runScenarios();
    stdout.writeln('\n=== ALL TESTS PASSED ===');
  } finally {
    await server.stop();
    tmp.deleteSync(recursive: true);
  }
}

class _Client {
  final String label;
  late WebSocket socket;
  final List<Map<String, dynamic>> inbox = [];
  // 이미 소비된 메시지의 다음 인덱스. waitFor 가 새 메시지만 찾도록 함.
  int cursor = 0;
  late StreamSubscription _sub;

  _Client(this.label);

  Future<void> connect() async {
    socket = await WebSocket.connect('ws://127.0.0.1:8767');
    _sub = socket.listen((data) {
      if (data is String) {
        inbox.add(jsonDecode(data) as Map<String, dynamic>);
      }
    });
  }

  Future<void> close() async {
    await _sub.cancel();
    await socket.close();
  }

  void send(String type, [Map<String, dynamic>? body]) {
    socket.add(jsonEncode(Envelope.make(type, body)));
  }

  /// 커서 이후의 새 메시지에서 predicate 매칭을 기다린다. 매칭 후 커서 전진.
  Future<Map<String, dynamic>> waitFor(
    bool Function(Map<String, dynamic>) predicate, {
    Duration timeout = const Duration(seconds: 2),
  }) async {
    final deadline = DateTime.now().add(timeout);
    int idx = cursor;
    while (DateTime.now().isBefore(deadline)) {
      while (idx < inbox.length) {
        if (predicate(inbox[idx])) {
          cursor = idx + 1;
          return inbox[idx];
        }
        idx++;
      }
      await Future.delayed(const Duration(milliseconds: 20));
    }
    throw Exception('[$label] timeout waiting for message. inbox=$inbox');
  }
}

void _assert(bool cond, String msg) {
  if (!cond) throw Exception('ASSERTION FAILED: $msg');
  stdout.writeln('  OK: $msg');
}

Future<void> _runScenarios() async {
  // --- Setup: ADMIN, 최진성, 조성은, 노정운 ---
  final admin = _Client('admin');
  await admin.connect();
  admin.send(MsgType.login, {'userId': 'admin', 'password': '0000'});
  await admin.waitFor((m) => m['type'] == MsgType.authOk);
  stdout.writeln('[setup] admin logged in');

  Future<void> loginAndSetName(_Client c, String id, String displayName) async {
    c.send(MsgType.login, {'userId': id, 'password': '0000'});
    final auth = await c.waitFor((m) => m['type'] == MsgType.authOk);
    if ((auth['isNew'] as bool?) ?? false) {
      c.send(MsgType.changeName, {'name': displayName});
      await c.waitFor((m) => m['type'] == MsgType.ack);
    }
  }

  final cjs = _Client('최진성');
  await cjs.connect();
  await loginAndSetName(cjs, 'jinseong', '최진성');

  final jsc = _Client('조성은');
  await jsc.connect();
  await loginAndSetName(jsc, 'sungeun', '조성은');

  final njw = _Client('노정운');
  await njw.connect();
  await loginAndSetName(njw, 'jungwoon', '노정운');

  final outsider = _Client('outsider');
  await outsider.connect();
  await loginAndSetName(outsider, 'outsider', '외부인');

  // --- 시나리오 1: CREATE CHAT ROOM → ENTER → SEND MESSAGE ---
  stdout.writeln('\n[Scenario 1] Create room, enter, send message');
  cjs.send(MsgType.createRoom);
  final created = await cjs.waitFor((m) => m['type'] == MsgType.roomCreated);
  final roomId = created['roomId'] as String;
  _assert(roomId.isNotEmpty, 'room created with id');

  // ADMIN 로그 확인
  await admin.waitFor((m) =>
      m['type'] == MsgType.adminLog &&
      (m['log'] as String).contains('CREATE ROOM'));
  _assert(true, 'admin received CREATE ROOM log');

  jsc.send(MsgType.enterRoom, {'roomId': roomId});
  await jsc.waitFor((m) => m['type'] == MsgType.roomEntered);

  njw.send(MsgType.enterRoom, {'roomId': roomId});
  await njw.waitFor((m) => m['type'] == MsgType.roomEntered);

  // 최진성이 메시지 전송
  cjs.send(MsgType.sendMessage, {
    'roomId': roomId,
    'message': 'Hello World!',
  });

  // 세 명 모두 브로드캐스트 수신
  final cjsRecv = await cjs.waitFor((m) => m['type'] == MsgType.broadcast);
  final jscRecv = await jsc.waitFor((m) => m['type'] == MsgType.broadcast);
  final njwRecv = await njw.waitFor((m) => m['type'] == MsgType.broadcast);

  // decrypt & verify
  final salt = cjsRecv['saltKey'] as String;
  final decoded = CryptoService.decrypt(cjsRecv['token'] as String, salt);
  _assert(decoded != null, 'message decrypted successfully');
  final msg = Message.fromJson(decoded!);
  _assert(msg.text == 'Hello World!', 'message text matches');
  _assert(msg.userName == '최진성', 'sender display name matches (한글)');
  _assert(msg.roomName.contains('최진성'), 'room name has member display names (한글)');
  _assert(jscRecv['token'] == cjsRecv['token'], 'all members got same encrypted payload');
  _assert(njwRecv['token'] == cjsRecv['token'], 'all members got same encrypted payload');

  // 위조 토큰은 복호화 실패
  final tampered = '${cjsRecv['token']}xxx';
  _assert(CryptoService.decrypt(tampered, salt) == null, 'tampered token rejected');

  // ADMIN 은 SEND CHAT 로그도 수신
  await admin.waitFor((m) =>
      m['type'] == MsgType.adminLog &&
      (m['log'] as String).contains('SEND CHAT'));
  _assert(true, 'admin received SEND CHAT log');

  // --- 시나리오 4: outsider 가 자신이 속하지 않은 방으로 메시지 전송 시도 ---
  stdout.writeln('\n[Scenario 4] Outsider sends message to non-member room');
  outsider.send(MsgType.sendMessage, {
    'roomId': roomId,
    'message': 'I should not see this',
  });
  final errResp = await outsider.waitFor((m) => m['type'] == MsgType.error);
  _assert(
    (errResp['reason'] as String).toLowerCase().contains('not a member'),
    'outsider blocked from sending',
  );

  // 다른 멤버들의 inbox 에 outsider 메시지가 없는지 확인.
  await Future.delayed(const Duration(milliseconds: 100));
  final cjsBroadcasts = cjs.inbox.where((m) => m['type'] == MsgType.broadcast).length;
  _assert(cjsBroadcasts == 1, 'no extra broadcast from outsider (got $cjsBroadcasts)');

  // --- 시나리오 6: CHAT ROOM INFO 조회 ---
  stdout.writeln('\n[Scenario 6] Room info visibility');
  cjs.send(MsgType.roomInfo, {'roomId': roomId});
  final infoCjs = await cjs.waitFor((m) => m['type'] == MsgType.roomInfoResponse);
  _assert(infoCjs['visible'] == true, 'member can see room info');
  _assert(infoCjs['masterId'] == 'jinseong', 'master is original creator');
  _assert((infoCjs['members'] as List).length == 3, '3 members in room');

  outsider.send(MsgType.roomInfo, {'roomId': roomId});
  final infoOut = await outsider.waitFor((m) => m['type'] == MsgType.roomInfoResponse);
  _assert(infoOut['visible'] == false, 'non-member cannot see room info');

  // --- 시나리오 5: 방장 퇴장 → 다음 입장자에게 위임 ---
  stdout.writeln('\n[Scenario 5] Master leaves, auto delegation');
  // 입장 순서: jinseong(master), sungeun, jungwoon
  // jinseong 이 나가면 sungeun 이 새 방장이 되어야 함.
  cjs.send(MsgType.exitRoom, {'roomId': roomId});
  await cjs.waitFor((m) => m['type'] == MsgType.ack);

  final masterLog = await admin.waitFor((m) =>
      m['type'] == MsgType.adminLog &&
      (m['log'] as String).contains('CH ROOM MASTER'));
  _assert(
    (masterLog['log'] as String).contains('조성은') &&
        (masterLog['log'] as String).contains('sungeun'),
    'master delegated to next entered user (조성은 [sungeun])',
  );

  // 방 정보로 다시 확인
  jsc.send(MsgType.roomInfo, {'roomId': roomId});
  final infoAfter = await jsc.waitFor((m) =>
      m['type'] == MsgType.roomInfoResponse && m['visible'] == true);
  _assert(infoAfter['masterId'] == 'sungeun', 'new master is sungeun');

  // --- 시나리오: 방 이름 변경 (방장만 가능) ---
  stdout.writeln('\n[Scenario] Change room name (master only)');
  // 노정운이 변경 시도 → 실패
  njw.send(MsgType.changeRoomName, {'roomId': roomId, 'name': 'should-fail'});
  final njwErr = await njw.waitFor((m) => m['type'] == MsgType.error);
  _assert(
    (njwErr['reason'] as String).toLowerCase().contains('master'),
    'non-master blocked from renaming',
  );
  // 조성은(현 방장)이 변경 → 성공
  jsc.send(MsgType.changeRoomName, {'roomId': roomId, 'name': 'A&I 단체방'});
  await jsc.waitFor((m) => m['type'] == MsgType.ack);
  await admin.waitFor((m) =>
      m['type'] == MsgType.adminLog &&
      (m['log'] as String).contains('CH ROOM NAME') &&
      (m['log'] as String).contains('A&I 단체방'));
  _assert(true, 'admin logged CH ROOM NAME event');

  // 이후 메시지의 rm_nm 이 새 이름으로 나오는지 확인.
  jsc.send(MsgType.sendMessage, {
    'roomId': roomId,
    'message': 'A&I 심화과정 수료를 축하드립니다.',
  });
  final jscEcho = await jsc.waitFor((m) =>
      m['type'] == MsgType.broadcast && jsc.inbox.length > 0);
  final payload2 = CryptoService.decrypt(jscEcho['token'] as String, jscEcho['saltKey'] as String);
  final msg2 = Message.fromJson(payload2!);
  _assert(msg2.roomName == 'A&I 단체방', 'room name reflects custom name in broadcast');

  // --- 시나리오: 한 유저가 여러 방에 동시 소속 ---
  stdout.writeln('\n[Scenario] User in multiple rooms');
  // 조성은이 새 방 생성, 노정운 입장.
  jsc.send(MsgType.createRoom);
  final created2 = await jsc.waitFor((m) =>
      m['type'] == MsgType.roomCreated && m['roomId'] != roomId);
  final roomId2 = created2['roomId'] as String;
  njw.send(MsgType.enterRoom, {'roomId': roomId2});
  await njw.waitFor((m) =>
      m['type'] == MsgType.roomEntered && m['roomId'] == roomId2);
  // 노정운은 이제 roomId, roomId2 두 곳에 소속.

  // 첫 방에 메시지를 보내고, 두번째 방에도 메시지를 보낸다.
  // (jsc 가 양쪽 방장으로서 둘 다 송신 가능)
  jsc.send(MsgType.sendMessage, {'roomId': roomId, 'message': 'msg-room1'});
  jsc.send(MsgType.sendMessage, {'roomId': roomId2, 'message': 'msg-room2'});

  await Future.delayed(const Duration(milliseconds: 200));
  final njwBroadcasts = njw.inbox.where((m) => m['type'] == MsgType.broadcast).toList();
  final njwRoomIds = njwBroadcasts.map((m) => m['roomId']).toSet();
  _assert(
    njwRoomIds.contains(roomId) && njwRoomIds.contains(roomId2),
    'user in multiple rooms receives messages from all',
  );

  // --- 시나리오: USER PASSWD 비밀번호 변경 ---
  stdout.writeln('\n[Scenario] Password change');
  cjs.send(MsgType.changePassword, {'newPassword': 'newpw123'});
  await cjs.waitFor((m) => m['type'] == MsgType.ack);
  // 기존 세션을 끊고 새 비번으로 재로그인
  await cjs.close();
  final cjs2 = _Client('최진성-v2');
  await cjs2.connect();
  cjs2.send(MsgType.login, {'userId': 'jinseong', 'password': '0000'});
  final failResp = await cjs2.waitFor(
      (m) => m['type'] == MsgType.authOk || m['type'] == MsgType.authFail);
  _assert(failResp['type'] == MsgType.authFail, 'old password rejected');
  cjs2.send(MsgType.login, {'userId': 'jinseong', 'password': 'newpw123'});
  await cjs2.waitFor((m) => m['type'] == MsgType.authOk);
  _assert(true, 'new password accepted');

  // --- Cleanup ---
  await admin.close();
  await jsc.close();
  await njw.close();
  await outsider.close();
  await cjs2.close();
}
