// =============================================================
// anitalk_server.dart
//   - ANITALK 서버 본체.
//   - WebSocket 연결을 수락하고, 채팅방을 관리하며 메시지를 라우팅한다.
//   - ADMIN 유저에게 모든 이벤트 로그를 브로드캐스트한다.
// =============================================================

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../crypto/crypto_service.dart';
import '../models/chat_room.dart';
import '../models/message.dart';
import '../models/user.dart';
import '../protocol/protocol.dart';
import '../storage/user_store.dart';
import '../utils/time_format.dart';

/// 접속 중인 개별 클라이언트 세션.
/// 한 WebSocket 연결당 하나의 _Session 인스턴스가 만들어진다.
/// 로그인 전에는 user 가 null, 로그인 성공 시 채워진다.
class _Session {
  final WebSocket socket;
  User? user;
  _Session(this.socket);
}

/// ANITALK 서버 클래스.
///
/// 동작 흐름:
///  1. start() → HttpServer 바인딩 + WebSocket 업그레이드 대기
///  2. 새 연결 들어오면 _Session 생성, 메시지 핸들러 등록
///  3. 클라이언트가 보낸 JSON 메시지를 type 으로 분기해 적절한 핸들러 실행
///  4. ADMIN 유저에게는 모든 이벤트 로그를 함께 보냄
class AnitalkServer {
  /// 바인딩할 호스트와 포트.
  final String host;
  final int port;

  /// 유저 정보 영속 저장소.
  final UserStore userStore;

  /// 내부 HTTP 서버 (WebSocket 업그레이드용).
  HttpServer? _httpServer;

  /// 현재 접속 중인 모든 세션 목록.
  final List<_Session> _sessions = [];

  /// userId → 세션 인덱스. 메시지 브로드캐스트 시 O(1) 조회용.
  /// 로그인/연결해제 시점에 _sessions 와 함께 갱신한다.
  final Map<String, _Session> _sessionByUserId = {};

  /// 활성 채팅방 맵. key = room UUID.
  final Map<String, ChatRoom> _rooms = {};

  AnitalkServer({
    this.host = '127.0.0.1',
    this.port = 8765,
    required this.userStore,
  });

  /// 서버 기동.
  /// 유저 정보 로드 → HTTP 서버 바인딩 → 연결 수락 루프 시작.
  Future<void> start() async {
    await userStore.load();
    _httpServer = await HttpServer.bind(host, port);
    stdout.writeln('[ANITALK SERVER] Running at ws://$host:$port');
    _httpServer!.listen(_handleHttpRequest);
  }

  /// 서버 종료. 모든 세션을 끊고 HTTP 서버를 닫는다.
  Future<void> stop() async {
    for (final s in List.of(_sessions)) {
      await s.socket.close();
    }
    _sessions.clear();
    _sessionByUserId.clear();
    await _httpServer?.close(force: true);
    _httpServer = null;
  }

  /// HTTP 요청 핸들러.
  /// WebSocket 업그레이드 요청만 받아들이고, 일반 HTTP 는 400 으로 거절.
  Future<void> _handleHttpRequest(HttpRequest req) async {
    if (!WebSocketTransformer.isUpgradeRequest(req)) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
    try {
      // HTTP 연결을 WebSocket 으로 업그레이드 (핸드셰이크 자동 처리).
      final ws = await WebSocketTransformer.upgrade(req);
      _handleSocket(ws);
    } catch (e) {
      stderr.writeln('[ANITALK SERVER] upgrade error: $e');
    }
  }

  /// 새 WebSocket 연결에 대해 세션을 만들고 메시지 리스너 등록.
  void _handleSocket(WebSocket socket) {
    final session = _Session(socket);
    _sessions.add(session);
    socket.listen(
      (data) => _onMessage(session, data),
      onDone: () => _onDisconnect(session),
      onError: (_) => _onDisconnect(session),
      cancelOnError: true,
    );
  }

  /// 연결이 끊긴 세션 정리.
  /// 해당 유저가 소속된 모든 방에서 자동으로 퇴장 처리한다.
  void _onDisconnect(_Session session) {
    final user = session.user;
    _sessions.remove(session);
    if (user == null) return; // 로그인 안 된 세션이면 정리할 게 없음.
    _sessionByUserId.remove(user.id);

    // 해당 유저가 멤버인 모든 방을 찾는다.
    final affected = _rooms.values
        .where((r) => r.hasMember(user.id))
        .toList(growable: false);

    // 각 방에서 멤버 제거 → 방장 위임 가능성도 처리.
    for (final room in affected) {
      final newMaster = room.removeMember(user.id);
      if (newMaster != null) _broadcastMasterChange(room, newMaster);
      if (room.isEmpty()) _rooms.remove(room.id); // 빈 방은 삭제
    }
  }

  /// 클라이언트가 보낸 메시지 처리.
  /// JSON 으로 디코딩해 type 필드로 분기.
  Future<void> _onMessage(_Session session, dynamic raw) async {
    if (raw is! String) return; // 텍스트 프레임만 처리
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return; // 잘못된 JSON 은 무시
    }
    final type = msg['type'] as String?;

    // type 에 따라 적절한 핸들러로 분기.
    switch (type) {
      case MsgType.login:           await _handleLogin(session, msg);          break;
      case MsgType.changePassword:  await _handleChangePassword(session, msg); break;
      case MsgType.changeName:      await _handleChangeName(session, msg);     break;
      case MsgType.createRoom:      _handleCreateRoom(session);                break;
      case MsgType.enterRoom:       _handleEnterRoom(session, msg);            break;
      case MsgType.exitRoom:        _handleExitRoom(session, msg);             break;
      case MsgType.sendMessage:     _handleSendMessage(session, msg);          break;
      case MsgType.roomInfo:        _handleRoomInfo(session, msg);             break;
      case MsgType.changeRoomName:  _handleChangeRoomName(session, msg);       break;
      default:
        _sendError(session, 'Unknown message type: $type');
    }
  }

  // ---------------------------------------------------------------
  // 메시지 핸들러 — 각 핸들러는 사용자 명령 하나를 처리.
  // ---------------------------------------------------------------

  /// LOGIN 처리.
  /// 신규 ID 면 유저를 자동 생성(초기 비번 0000)하고 isNew: true 로 응답.
  /// 비밀번호가 틀리면 AUTH_FAIL 응답.
  Future<void> _handleLogin(_Session session, Map<String, dynamic> msg) async {
    final id = (msg['userId'] as String?)?.trim() ?? '';
    final pw = msg['password'] as String? ?? '';
    if (id.isEmpty) {
      _sendError(session, 'User ID required');
      return;
    }

    // 기존 유저 찾기. 없으면 자동 생성 (문제 요구사항: 최초 실행 유저).
    var user = userStore.get(id);
    var isNew = false;
    if (user == null) {
      // name 은 빈 문자열로 두고, 클라이언트가 CHANGE_NAME 으로 채우게 한다.
      user = User.create(id: id, name: '');
      await userStore.upsert(user);
      isNew = true;
    }

    // 비밀번호 검증 (해시 비교).
    if (!user.verifyPassword(pw)) {
      _send(session, Envelope.make(MsgType.authFail, {'reason': 'Invalid password'}));
      return;
    }

    // 인증 성공 → 세션에 유저 매핑, 클라이언트에 성공 응답.
    session.user = user;
    _sessionByUserId[user.id] = session;
    _send(session, Envelope.make(MsgType.authOk, {
      'userId': user.id,
      'userName': user.name,
      'isAdmin': user.isAdmin,
      'isNew': isNew, // 클라이언트는 이 값으로 이름 입력 프롬프트 여부 판단
    }));
  }

  /// CHANGE_NAME 처리. 표시 이름 변경.
  Future<void> _handleChangeName(_Session session, Map<String, dynamic> msg) async {
    final user = _requireAuth(session);
    if (user == null) return;

    final newName = (msg['name'] as String? ?? '').trim();
    if (newName.isEmpty) {
      _sendError(session, 'Name cannot be empty');
      return;
    }

    user.name = newName;
    await userStore.upsert(user);

    // ACK 응답에 새 이름을 함께 실어 클라이언트가 캐시 갱신할 수 있게 함.
    _send(session, Envelope.make(MsgType.ack, {
      'message': 'Name set to $newName',
      'userName': newName,
    }));
  }

  /// CHANGE_PASSWORD 처리.
  Future<void> _handleChangePassword(_Session session, Map<String, dynamic> msg) async {
    final user = _requireAuth(session);
    if (user == null) return;

    final newPw = msg['newPassword'] as String? ?? '';
    if (newPw.isEmpty) {
      _sendError(session, 'New password required');
      return;
    }

    user.changePassword(newPw);
    await userStore.upsert(user);
    _send(session, Envelope.make(MsgType.ack, {'message': 'Password changed'}));
  }

  /// CREATE_ROOM 처리.
  /// 새 방을 생성하고 생성자를 방장으로 지정.
  /// ADMIN 에게 CREATE ROOM 로그도 함께 전송.
  void _handleCreateRoom(_Session session) {
    final user = _requireAuth(session);
    if (user == null) return;

    // 방 객체 생성 (UUID, salt key 자동 부여).
    final room = ChatRoom.create(masterId: user.id);
    _rooms[room.id] = room;

    // 클라이언트에 생성 결과 응답.
    _send(session, Envelope.make(MsgType.roomCreated, {
      'roomId': room.id,
      'roomName': room.displayName(_nameOf),
      'saltKey': room.saltKey,
      'createdAt': room.createdAt.millisecondsSinceEpoch,
    }));

    _logAdmin('${user.name} [${user.id}] CREATE ROOM [${room.id}]');
  }

  /// ENTER_ROOM 처리. 초대 UUID 로 방에 입장.
  void _handleEnterRoom(_Session session, Map<String, dynamic> msg) {
    final user = _requireAuth(session);
    if (user == null) return;

    final roomId = msg['roomId'] as String? ?? '';
    final room = _rooms[roomId];
    if (room == null) {
      _sendError(session, 'Room not found: $roomId');
      return;
    }

    // 멤버 추가. 이미 멤버면 added = false (재입장 시도).
    final added = room.addMember(user.id);

    _send(session, Envelope.make(MsgType.roomEntered, {
      'roomId': room.id,
      'roomName': room.displayName(_nameOf),
      'saltKey': room.saltKey,
      'alreadyMember': !added,
    }));

    // 신규 입장일 때만 ADMIN 로그 기록.
    if (added) {
      _logAdmin('${user.name} [${user.id}] ENTER ROOM [${room.id}]');
    }
  }

  /// EXIT_ROOM 처리. 방에서 나가기.
  /// 방장이 나가는 경우 자동 위임 + ADMIN 로그.
  void _handleExitRoom(_Session session, Map<String, dynamic> msg) {
    final user = _requireAuth(session);
    if (user == null) return;

    final roomId = msg['roomId'] as String? ?? '';
    final room = _rooms[roomId];

    // 존재하지 않는 방이거나 멤버가 아니면 에러.
    if (room == null || !room.hasMember(user.id)) {
      _sendError(session, 'Not a member of room: $roomId');
      return;
    }

    // ChatRoom 가 방장 위임 로직을 알아서 처리. newMaster != null 이면 위임 발생.
    final newMaster = room.removeMember(user.id);

    _logAdmin('${user.name} [${user.id}] EXIT ROOM [${room.id}]');
    _send(session, Envelope.make(MsgType.ack, {'message': 'Exited room $roomId'}));

    if (newMaster != null) _broadcastMasterChange(room, newMaster);
    if (room.isEmpty()) _rooms.remove(room.id); // 빈 방은 제거
  }

  /// SEND_MESSAGE 처리. 방 내 모든 멤버에게 메시지 브로드캐스트.
  /// 소속되지 않은 방으로의 전송은 거절된다.
  void _handleSendMessage(_Session session, Map<String, dynamic> msg) {
    final user = _requireAuth(session);
    if (user == null) return;

    final roomId = msg['roomId'] as String? ?? '';
    final text = msg['message'] as String? ?? '';
    final room = _rooms[roomId];
    if (room == null) {
      _sendError(session, 'Room not found: $roomId');
      return;
    }

    // 권한 검사: 멤버가 아니면 전송 불가 (요구사항).
    if (!room.hasMember(user.id)) {
      _sendError(session, 'You are not a member of room: $roomId');
      return;
    }

    // 메시지 객체 구성. timestamp 는 현재 시각 (millisecond epoch).
    final ts = DateTime.now().millisecondsSinceEpoch;
    final message = Message(
      userId: user.id,
      userName: user.name,
      text: text,
      roomId: room.id,
      roomName: room.displayName(_nameOf),
      saltKey: room.saltKey,
      timestamp: ts,
    );

    // HS-256 으로 인코딩 (방의 salt key 사용).
    final encrypted = CryptoService.encrypt(message.toJson(), room.saltKey);

    // 방 내 모든 멤버에게 브로드캐스트.
    // (송신자 본인도 받아서 자신의 메시지가 화면에 출력됨)
    final envelope = Envelope.make(MsgType.broadcast, {
      'roomId': room.id,
      'token': encrypted,
      'saltKey': room.saltKey, // 수신측이 복호화에 사용할 키
    });
    for (final memberId in room.memberIds) {
      final memberSession = _sessionByUserId[memberId];
      if (memberSession == null) continue; // 오프라인이면 스킵
      _send(memberSession, envelope);
    }

    // ADMIN 에게는 raw + encrypted 둘 다 보여준다 (학습 목적/관찰자 시점).
    final rawJson = const JsonEncoder.withIndent('  ').convert(message.toJson());
    _adminBroadcast(
      'SEND CHAT ${user.name} [${room.id}] [$ts]\n'
      'payload\n'
      'raw data :\n$rawJson\n'
      'encrypted data :\n$encrypted',
    );
  }

  /// ROOM_INFO 처리. 채팅방 상세 정보 조회.
  /// 요구사항: 소속 유저가 아니면 아무것도 보이지 않아야 한다.
  void _handleRoomInfo(_Session session, Map<String, dynamic> msg) {
    final user = _requireAuth(session);
    if (user == null) return;

    final roomId = msg['roomId'] as String? ?? '';
    final room = _rooms[roomId];

    // 비소속이면 visible: false 로 응답 → 클라이언트는 아무것도 출력하지 않음.
    if (room == null || !room.hasMember(user.id)) {
      _send(session, Envelope.make(MsgType.roomInfoResponse, {'visible': false}));
      return;
    }

    // 소속자에게는 방 정보 전체 응답 (이름, 생성일, 방장, 멤버 목록).
    _send(session, Envelope.make(MsgType.roomInfoResponse, {
      'visible': true,
      'roomId': room.id,
      'roomName': room.displayName(_nameOf),
      'createdAt': room.createdAt.millisecondsSinceEpoch,
      'masterId': room.masterId,
      'members': room.memberIds.map((id) => {'id': id, 'name': _nameOf(id)}).toList(),
    }));
  }

  /// CHANGE_ROOM_NAME 처리. 방 이름 변경 (방장 전용).
  void _handleChangeRoomName(_Session session, Map<String, dynamic> msg) {
    final user = _requireAuth(session);
    if (user == null) return;

    final roomId = msg['roomId'] as String? ?? '';
    final newName = msg['name'] as String? ?? '';
    final room = _rooms[roomId];
    if (room == null) {
      _sendError(session, 'Room not found: $roomId');
      return;
    }

    // 방장 권한 검사.
    if (room.masterId != user.id) {
      _sendError(session, 'Only master can change room name');
      return;
    }

    room.customName = newName;
    _send(session, Envelope.make(MsgType.ack, {'message': 'Room name changed'}));

    _logAdmin(
      'CH ROOM NAME [${room.id}] BY ${user.name} [${user.id}] TO $newName',
    );
  }

  // ---------------------------------------------------------------
  // 헬퍼 메소드.
  // ---------------------------------------------------------------

  /// 인증된 세션의 User 반환. 미인증이면 ERROR 응답 후 null.
  /// 모든 핸들러 진입부의 보일러플레이트를 한 곳으로 모은다.
  User? _requireAuth(_Session session) {
    final user = session.user;
    if (user == null) {
      _sendError(session, 'Not authenticated');
      return null;
    }
    return user;
  }

  /// userId → 표시 이름 변환. 없으면 ID 그대로 반환.
  /// ChatRoom 의 displayName 콜백으로 주입된다.
  String _nameOf(String userId) {
    return userStore.get(userId)?.name ?? userId;
  }

  /// 방장 위임 이벤트를 ADMIN 에게 로그로 전달.
  void _broadcastMasterChange(ChatRoom room, String newMasterId) {
    final newMasterName = _nameOf(newMasterId);
    _logAdmin('CH ROOM MASTER [${room.id}] TO $newMasterName [$newMasterId]');
  }

  /// ADMIN 로그 한 줄을 timestamp 와 함께 전달.
  /// 모든 이벤트 로그가 동일한 `<message> [<epochMs>]` 포맷을 갖도록 강제한다.
  void _logAdmin(String message) {
    _adminBroadcast('$message [${nowEpochMs()}]');
  }

  /// 모든 ADMIN 유저의 세션에 로그를 전달한다.
  /// 요구사항: ADMIN 은 모든 채팅방 이벤트를 관찰할 수 있어야 함.
  void _adminBroadcast(String log) {
    for (final s in _sessions) {
      if (s.user?.isAdmin ?? false) {
        _send(s, Envelope.make(MsgType.adminLog, {'log': log}));
      }
    }
  }

  /// 세션에 JSON 메시지를 전송. 끊긴 연결 등은 무시.
  void _send(_Session session, Map<String, dynamic> data) {
    try {
      session.socket.add(jsonEncode(data));
    } catch (_) {
      // 닫힌 소켓 등은 조용히 무시. 정리는 onDone 핸들러가 처리.
    }
  }

  /// ERROR 응답 보내기.
  void _sendError(_Session session, String reason) {
    _send(session, Envelope.make(MsgType.error, {'reason': reason}));
  }
}
