// =============================================================
// anitalk_cli.dart
//   - ANITALK CLI 클라이언트.
//   - 사용자 명령을 파싱하여 WebSocket 메시지로 변환하고, 서버 응답을
//     사용자가 설정한 출력 모드(Normal / JSON)로 표시한다.
//   - stdin 비동기 처리: stdin.readLineSync() 는 이벤트 루프를 블록해서
//     WebSocket 비동기 수신이 막히므로, 자체 라인 버퍼 + Completer 큐 구현.
// =============================================================

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../crypto/crypto_service.dart';
import '../models/message.dart';
import '../protocol/protocol.dart';
import '../utils/time_format.dart';

/// 메시지 출력 모드. SET CH --chat-print-mode= 명령으로 전환됨.
enum PrintMode { normal, json }

/// 박스 출력에 공통으로 쓰는 가로 구분선.
const String _hr = '=========================================================';
const String _hrLight = '---------------------------------------------------------';

/// AnitalkCli — CLI 클라이언트 본체.
///
/// 책임:
///  - WebSocket 연결 관리 (connect / disconnect)
///  - 사용자 로그인 흐름 (login, loginWithRetry, 신규 유저의 표시 이름 입력)
///  - 명령어 파싱 및 실행 루프 (run / _executeCommand / parseCommand)
///  - 서버 메시지 수신 처리 (_onMessage)
///  - 메시지 복호화 및 출력 형식 적용 (formatMessage)
class AnitalkCli {
  /// 접속할 WebSocket 서버 URL (예: ws://127.0.0.1:8765).
  final String serverUrl;

  /// 활성 WebSocket 핸들과 메시지 구독.
  WebSocket? _socket;
  StreamSubscription? _sub;

  /// 로그인된 유저 정보 캐시.
  String? _userId;
  String? _userName;
  bool _isAdmin = false;
  bool _authenticated = false;

  /// 현재 출력 모드 (기본: Normal).
  PrintMode _printMode = PrintMode.normal;

  /// 다중 방 동시 수신을 위한 방 이름 캐시 (roomId → roomName).
  /// LIST 명령으로 표시되는 "내가 속한 방" 목록의 source 이기도 함.
  final Map<String, String> _roomNames = {};

  /// 마지막으로 생성/입장한 방 ID. CHAT ROOM CH NAME 의 컨텍스트로 사용.
  String? _lastRoomId;

  // -----------------------------------------------
  // 비동기 요청 동기화용 Completer.
  //   - 명령을 보내고 응답이 올 때까지 await 하는 패턴에 사용.
  // -----------------------------------------------
  Completer<Map<String, dynamic>>? _authCompleter;     // LOGIN 응답 대기
  Completer<Map<String, dynamic>>? _roomInfoCompleter; // ROOM_INFO 응답 대기
  Completer<Map<String, dynamic>>? _nameCompleter;     // CHANGE_NAME 응답 대기

  // -----------------------------------------------
  // stdin 비동기 처리.
  //   - stdin.readLineSync() 는 동기 블로킹이라 이벤트 루프를 멈춰서
  //     WebSocket 수신 메시지가 다음 입력 전까지 처리되지 않는 문제가 있다.
  //   - 따라서 stdin 을 stream 으로 구독해 라인 단위로 버퍼링하고,
  //     _readLine() 호출 시 버퍼에서 꺼내거나 다음 라인을 await 한다.
  // -----------------------------------------------
  final List<String> _lineBuffer = [];                  // 도착했지만 아직 소비되지 않은 라인
  final List<Completer<String>> _waitingReaders = [];   // 라인을 기다리는 reader 들
  StreamSubscription? _stdinSub;

  AnitalkCli({this.serverUrl = 'ws://127.0.0.1:8765'});

  /// stdin 구독을 최초 1회 설정한다.
  /// 라인이 도착하면:
  ///   - 대기 중인 reader 가 있으면 즉시 complete
  ///   - 없으면 버퍼에 저장 (다음 _readLine 호출 시 꺼내감)
  void _ensureStdinSubscribed() {
    if (_stdinSub != null) return;
    _stdinSub = stdin
        .transform(systemEncoding.decoder) // 바이트 → 문자
        .transform(const LineSplitter())   // 문자 → 라인
        .listen((line) {
      if (_waitingReaders.isNotEmpty) {
        _waitingReaders.removeAt(0).complete(line);
      } else {
        _lineBuffer.add(line);
      }
    }, onDone: () {
      // stdin 종료 시 대기 중인 reader 들을 에러로 깨운다 (무한 대기 방지).
      for (final w in _waitingReaders) {
        if (!w.isCompleted) w.completeError(StateError('stdin closed'));
      }
      _waitingReaders.clear();
    });
  }

  /// stdin 에서 한 줄 비동기 읽기 (이벤트 루프 블록 없음).
  /// 버퍼에 라인이 있으면 즉시, 없으면 다음 입력까지 대기.
  Future<String> _readLine() {
    _ensureStdinSubscribed();
    if (_lineBuffer.isNotEmpty) {
      return Future.value(_lineBuffer.removeAt(0));
    }
    final c = Completer<String>();
    _waitingReaders.add(c);
    return c.future;
  }

  /// `프롬프트` 와 함께 한 줄 입력 받기.
  Future<String> _prompt(String label) async {
    stdout.write(label);
    return (await _readLine()).trim();
  }

  /// WebSocket 연결을 맺고 수신 핸들러 등록.
  Future<void> connect() async {
    _socket = await WebSocket.connect(serverUrl);
    _sub = _socket!.listen(
      _onMessage,
      onDone: () {
        stdout.writeln('\n[CLI] Disconnected from server.');
      },
      onError: (e) {
        stderr.writeln('[CLI] Socket error: $e');
      },
    );
  }

  /// 연결 정리. WebSocket + stdin 구독을 모두 닫는다.
  Future<void> disconnect() async {
    await _sub?.cancel();
    await _socket?.close();
    await _stdinSub?.cancel();
    _stdinSub = null;
  }

  // ---------------------------------------------------------------
  // 로그인 흐름.
  // ---------------------------------------------------------------

  /// 인증 1회 시도: ID/PW 입력 → 서버로 LOGIN 송신 → 결과 처리.
  /// 신규 유저면 표시 이름까지 입력 받아 CHANGE_NAME 으로 등록.
  Future<bool> login() async {
    final id = await _prompt('ID : ');
    if (id.isEmpty) {
      stdout.writeln('[CLI] User ID is required.');
      return false;
    }
    stdout.write('PW : ');
    final pw = await _readLine();

    // 서버에 LOGIN 송신 후 AUTH_OK / AUTH_FAIL 응답을 await.
    _authCompleter = Completer<Map<String, dynamic>>();
    _send(MsgType.login, {'userId': id, 'password': pw});
    final resp = await _authCompleter!.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => {'type': MsgType.authFail},
    );

    if (resp['type'] != MsgType.authOk) {
      stdout.writeln('[CLI] Login failed: ${resp['reason'] ?? 'unknown'}');
      return false;
    }

    _userId = resp['userId'] as String;
    _userName = resp['userName'] as String;
    _isAdmin = (resp['isAdmin'] as bool?) ?? false;
    _authenticated = true;

    // 최초 로그인 또는 이름 미설정 상태면 표시 이름을 받아서 등록.
    final isNew = (resp['isNew'] as bool?) ?? false;
    if (isNew || _userName == null || _userName!.isEmpty) {
      await _promptInitialDisplayName();
    }

    stdout.writeln('[CLI] Logged in as $_userName ($_userId)'
        '${_isAdmin ? ' [ADMIN]' : ''}');
    return true;
  }

  /// 최초 로그인 시 표시 이름을 받아 서버에 등록할 때까지 반복.
  /// 이름이 빈 채로는 다음 단계로 진행할 수 없다.
  Future<void> _promptInitialDisplayName() async {
    stdout.writeln('[CLI] 최초 로그인입니다. 표시할 이름을 입력해주세요.');
    while (_userName == null || _userName!.isEmpty) {
      final newName = await _prompt('Name : ');
      if (newName.isEmpty) {
        stdout.writeln('[CLI] 이름은 비워둘 수 없습니다.');
        continue;
      }
      final ok = await _changeName(newName);
      if (!ok) {
        stdout.writeln('[CLI] 이름 설정 실패. 다시 입력해주세요.');
      }
    }
  }

  /// 로그인 실패 시 재시도 루프. 사용자가 'n' 응답하면 false 반환.
  /// 비밀번호 오타 등으로 프로그램이 즉시 종료되는 것을 막아준다.
  Future<bool> loginWithRetry() async {
    while (true) {
      final ok = await login();
      if (ok) return true;
      final ans = (await _prompt('Retry? [Y/n] : ')).toLowerCase();
      if (ans == 'n' || ans == 'no') return false;
    }
  }

  /// CHANGE_NAME 송신 후 응답을 기다린다.
  /// 성공: true 반환 + _userName 갱신.
  /// 실패: false 반환.
  Future<bool> _changeName(String newName) async {
    final completer = Completer<Map<String, dynamic>>();
    _nameCompleter = completer;
    _send(MsgType.changeName, {'name': newName});
    final resp = await completer.future
        .timeout(const Duration(seconds: 3), onTimeout: () => {'ok': false});
    if (resp['ok'] == true) {
      _userName = resp['userName'] as String;
      return true;
    }
    return false;
  }

  // ---------------------------------------------------------------
  // 명령어 실행 루프.
  // ---------------------------------------------------------------

  /// 메인 명령어 루프. QUIT/EXIT 입력 시 종료.
  /// 비동기 stdin 사용으로 입력 대기 중에도 서버 메시지가 즉시 화면에 표시됨.
  Future<void> run() async {
    while (true) {
      stdout.write('> ');
      final String line;
      try {
        line = await _readLine();
      } catch (_) {
        break; // stdin 종료 시 루프 탈출
      }
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      if (trimmed == 'QUIT' || trimmed == 'EXIT') break;
      await _executeCommand(trimmed);
    }
  }

  /// 입력된 명령어를 파싱하여 적절한 동작 수행.
  Future<void> _executeCommand(String input) async {
    final cmd = parseCommand(input);
    if (cmd == null) {
      stdout.writeln('[CLI] Unknown command: $input');
      return;
    }
    switch (cmd.type) {
      case CommandType.userPasswd:
        _send(MsgType.changePassword, {'newPassword': cmd.args['newPassword']});
        break;
      case CommandType.userName:
        await _handleUserNameCommand(cmd.args['newName'] as String? ?? '');
        break;
      case CommandType.createRoom:
        _send(MsgType.createRoom);
        break;
      case CommandType.roomEnter:
        _send(MsgType.enterRoom, {'roomId': cmd.args['roomId']});
        break;
      case CommandType.sendMessage:
        _send(MsgType.sendMessage, {
          'roomId': cmd.args['roomId'],
          'message': cmd.args['message'],
        });
        break;
      case CommandType.exitRoom:
        _handleExitRoomCommand(cmd.args['roomId'] as String);
        break;
      case CommandType.listRooms:
        _printRoomList();
        break;
      case CommandType.help:
        _printHelp();
        break;
      case CommandType.roomInfo:
        await _requestRoomInfo(cmd.args['roomId'] as String);
        break;
      case CommandType.changeRoomName:
        await _handleChangeRoomNameCommand();
        break;
      case CommandType.setPrintMode:
        setPrintMode(cmd.args['mode'] as String);
        break;
    }
  }

  /// USER NAME 명령: 표시 이름 변경 후 결과 안내.
  Future<void> _handleUserNameCommand(String rawNewName) async {
    final newName = rawNewName.trim();
    if (newName.isEmpty) {
      stdout.writeln('[CLI] 이름을 입력해주세요.');
      return;
    }
    final ok = await _changeName(newName);
    stdout.writeln(ok
        ? '[CLI] 이름이 $_userName 로 변경되었습니다.'
        : '[CLI] 이름 변경 실패.');
  }

  /// EXIT <UUID>: 서버에 송신 + 로컬 추적에서도 제거.
  void _handleExitRoomCommand(String exitId) {
    _send(MsgType.exitRoom, {'roomId': exitId});
    _roomNames.remove(exitId);
    if (_lastRoomId == exitId) _lastRoomId = null;
  }

  /// CHAT ROOM CH NAME: 마지막 방을 컨텍스트로 새 이름 입력 받아 변경 요청.
  Future<void> _handleChangeRoomNameCommand() async {
    if (_lastRoomId == null) {
      stdout.writeln('[CLI] No room context. Create or enter a room first.');
      return;
    }
    final newName = await _prompt('New room name : ');
    if (newName.isEmpty) return;
    _send(MsgType.changeRoomName, {'roomId': _lastRoomId, 'name': newName});
  }

  /// ROOM_INFO 요청 후 응답을 기다려 화면에 출력.
  /// 비소속자에게는 visible: false 가 오므로 아무것도 출력하지 않는다.
  Future<void> _requestRoomInfo(String roomId) async {
    _roomInfoCompleter = Completer<Map<String, dynamic>>();
    _send(MsgType.roomInfo, {'roomId': roomId});
    final resp = await _roomInfoCompleter!.future
        .timeout(const Duration(seconds: 3), onTimeout: () => {'visible': false});
    if (resp['visible'] != true) {
      // 소속 유저가 아니면 아무것도 출력하지 않는다 (요구사항).
      return;
    }
    _renderRoomInfo(resp);
  }

  /// CHAT ROOM INFO 출력 (요구사항의 출력 형식 그대로).
  /// 방장은 이름 앞에 '*' 표시.
  void _renderRoomInfo(Map<String, dynamic> info) {
    final roomName = info['roomName'] as String;
    final createdAt = DateTime.fromMillisecondsSinceEpoch(
      (info['createdAt'] as num).toInt(),
    );
    final masterId = info['masterId'] as String;
    final members = (info['members'] as List).cast<Map<String, dynamic>>();

    stdout.writeln('채팅방 : [$roomName]');
    stdout.writeln('채팅방 생성일 : ${formatKoreanDateTime(createdAt)}');
    stdout.writeln('');
    for (final m in members) {
      final isMaster = m['id'] == masterId;
      stdout.writeln('${isMaster ? '*' : ' '}${m['name']}');
    }
  }

  /// LIST 명령 출력 — 내가 속한 방 목록을 박스 형태로 표시.
  void _printRoomList() {
    final lines = <String>[' [내가 속한 채팅방]', _hrLight];
    if (_roomNames.isEmpty) {
      lines.add(' (속한 방이 없습니다. CREATE CHAT ROOM 또는 ROOM ENTER 를 사용하세요.)');
    } else {
      var i = 1;
      for (final entry in _roomNames.entries) {
        lines.add(' $i. ${entry.value}');
        lines.add('    UUID : ${entry.key}');
        i++;
      }
    }
    _printBox(lines);
  }

  /// HELP 명령 출력 — 사용 가능한 모든 명령어 안내.
  void _printHelp() {
    _printBox(const [
      ' [ANITALK 명령어]',
      _hrLight,
      ' USER PASSWD <새비번>          - 비밀번호 변경',
      ' USER NAME <새이름>            - 표시 이름 변경',
      ' CREATE CHAT ROOM              - 채팅방 생성 (생성자가 방장)',
      ' ROOM ENTER <UUID>             - 초대 UUID 로 입장',
      ' SEND MESSAGE <text> <UUID>    - 방에 메시지 전송',
      ' EXIT <UUID>                   - 방 퇴장',
      ' CHAT ROOM INFO <UUID>         - 방 정보 조회',
      ' CHAT ROOM CH NAME             - 방 이름 변경 (방장 전용)',
      ' SET CH --chat-print-mode=Normal|Json',
      '                               - 출력 모드 설정',
      ' LIST                          - 내가 속한 방 목록',
      ' HELP                          - 이 도움말',
      ' QUIT / EXIT                   - 클라이언트 종료',
    ]);
  }

  /// 본문 라인들을 위/아래 구분선으로 감싸 출력하는 공통 박스 헬퍼.
  void _printBox(List<String> bodyLines) {
    stdout.writeln('');
    stdout.writeln(_hr);
    for (final line in bodyLines) {
      stdout.writeln(line);
    }
    stdout.writeln(_hr);
    stdout.writeln('');
  }

  /// 출력 모드 설정 (Normal / Json). 잘못된 값은 무시하고 안내.
  void setPrintMode(String mode) {
    final lower = mode.toLowerCase();
    if (lower == 'normal') {
      _printMode = PrintMode.normal;
    } else if (lower == 'json') {
      _printMode = PrintMode.json;
    } else {
      stdout.writeln('[CLI] Unknown print mode: $mode (Normal | Json)');
      return;
    }
    stdout.writeln('[CLI] Print mode set to: $mode');
  }

  /// 수신한 Message 객체를 현재 출력 모드에 맞게 문자열로 변환.
  ///
  /// [multiRoomContext] : true 면 "[방이름]" 을 메시지에 포함 (여러 방 동시 수신 시).
  ///
  /// Normal 출력 예:
  ///   [2026-06-06 13:00:00] 최진성 : Hello World!
  ///   [2026-06-06 13:00:00] [최진성, 조성은, 노정운] 최진성 : Hello World!
  ///
  /// JSON 출력: Message.toJson() 의 indent 2 형식.
  String formatMessage(Message m, {required bool multiRoomContext}) {
    if (_printMode == PrintMode.json) {
      return const JsonEncoder.withIndent('  ').convert(m.toJson());
    }
    final stamp = formatYmdHms(DateTime.fromMillisecondsSinceEpoch(m.timestamp));
    if (multiRoomContext) {
      return '[$stamp] [${m.roomName}] ${m.userName} : ${m.text}';
    }
    return '[$stamp] ${m.userName} : ${m.text}';
  }

  // ---------------------------------------------------------------
  // 서버 메시지 수신 핸들러.
  // ---------------------------------------------------------------

  /// WebSocket 으로부터 받은 메시지를 type 으로 분기 처리.
  void _onMessage(dynamic raw) {
    if (raw is! String) return;
    Map<String, dynamic> data;
    try {
      data = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final type = data['type'] as String?;
    switch (type) {
      case MsgType.authOk:
      case MsgType.authFail:
        // 로그인 응답 → 대기 중인 login() 을 깨운다.
        _authCompleter?.complete(data);
        _authCompleter = null;
        break;
      case MsgType.roomInfoResponse:
        // ROOM_INFO 응답 → 대기 중인 _requestRoomInfo() 를 깨운다.
        _roomInfoCompleter?.complete(data);
        _roomInfoCompleter = null;
        break;
      case MsgType.roomCreated:
        _handleRoomCreated(data);
        break;
      case MsgType.roomEntered:
        _handleRoomEntered(data);
        break;
      case MsgType.broadcast:
        _handleBroadcast(data);
        break;
      case MsgType.adminLog:
        // ADMIN 전용 로그는 ADMIN 유저에게만 출력.
        if (_isAdmin) stdout.writeln(data['log']);
        break;
      case MsgType.error:
        _handleErrorMessage(data);
        break;
      case MsgType.ack:
        _handleAckMessage(data);
        break;
    }
  }

  /// ROOM_CREATED 처리: 방 컨텍스트 갱신 + 안내 박스 출력.
  void _handleRoomCreated(Map<String, dynamic> data) {
    final rid = data['roomId'] as String;
    final rname = data['roomName'] as String;
    _lastRoomId = rid;
    _roomNames[rid] = rname;
    _printBox([
      ' [채팅방 생성 완료]',
      _hrLight,
      ' 방 이름   : $rname',
      ' 초대 UUID : $rid',
      _hrLight,
      ' 다른 유저에게 위 UUID 를 공유하면 입장할 수 있습니다.',
      '   예) ROOM ENTER $rid',
      ' 이 방에 메시지를 보내려면:',
      '   예) SEND MESSAGE Hello! $rid',
    ]);
  }

  /// ROOM_ENTERED 처리: 방 컨텍스트 갱신 + 안내 박스 출력.
  void _handleRoomEntered(Map<String, dynamic> data) {
    final rid = data['roomId'] as String;
    final rname = data['roomName'] as String;
    _lastRoomId = rid;
    _roomNames[rid] = rname;
    final header = data['alreadyMember'] == true
        ? ' [이미 입장한 방] $rname'
        : ' [채팅방 입장] $rname';
    _printBox([header, ' 방 UUID : $rid']);
  }

  /// ERROR 처리: 이름 변경 대기 중이면 그 completer 로, 아니면 화면 출력.
  void _handleErrorMessage(Map<String, dynamic> data) {
    if (_nameCompleter != null && !_nameCompleter!.isCompleted) {
      _nameCompleter!.complete({'ok': false, 'reason': data['reason']});
      _nameCompleter = null;
      return;
    }
    stdout.writeln('[CLI] Error: ${data['reason']}');
  }

  /// ACK 처리: userName 필드가 있으면 CHANGE_NAME 응답 → completer 라우팅.
  /// 그 외 일반 ACK 는 화면에 메시지 출력.
  void _handleAckMessage(Map<String, dynamic> data) {
    final isChangeNameAck = _nameCompleter != null &&
        !_nameCompleter!.isCompleted &&
        data['userName'] != null;
    if (isChangeNameAck) {
      _nameCompleter!.complete({'ok': true, 'userName': data['userName']});
      _nameCompleter = null;
      return;
    }
    stdout.writeln('[CLI] ${data['message']}');
  }

  /// BROADCAST 처리. 토큰 복호화 → 출력 모드에 맞춰 화면 표시.
  void _handleBroadcast(Map<String, dynamic> data) {
    final token = data['token'] as String;
    final saltKey = data['saltKey'] as String;
    final payload = CryptoService.decrypt(token, saltKey);
    if (payload == null) {
      // 서명 검증 실패 — 위/변조되었거나 키가 잘못된 경우.
      stdout.writeln('[CLI] Failed to decrypt message');
      return;
    }
    final m = Message.fromJson(payload);
    _roomNames[m.roomId] = m.roomName; // 캐시 갱신 (방 이름이 바뀌었을 수도 있음)

    // 한 유저가 여러 방에 동시에 속해 있으면 방 이름을 함께 표시 (요구사항).
    final multiRoom = _roomNames.length > 1;
    stdout.writeln(formatMessage(m, multiRoomContext: multiRoom));
  }

  /// 서버로 메시지 전송. 인증 전이면 LOGIN 외에는 전송 거부.
  void _send(String type, [Map<String, dynamic>? body]) {
    final socket = _socket;
    if (socket == null) {
      stdout.writeln('[CLI] Not connected.');
      return;
    }
    if (!_authenticated && type != MsgType.login) {
      stdout.writeln('[CLI] Not authenticated.');
      return;
    }
    socket.add(jsonEncode(Envelope.make(type, body)));
  }
}

// =============================================================
// 명령어 파서.
// =============================================================

/// 사용자가 입력할 수 있는 명령의 종류.
enum CommandType {
  userPasswd,       // USER PASSWD <new-password>
  userName,         // USER NAME <new-name>
  createRoom,       // CREATE CHAT ROOM
  roomEnter,        // ROOM ENTER <uuid>
  sendMessage,      // SEND MESSAGE <text> <uuid>
  exitRoom,         // EXIT <uuid>
  roomInfo,         // CHAT ROOM INFO <uuid>
  changeRoomName,   // CHAT ROOM CH NAME (방장 전용, 인터랙티브 입력)
  setPrintMode,     // SET CH --chat-print-mode=Normal|Json
  listRooms,        // LIST / ROOMS (내 방 목록)
  help,             // HELP / ? (도움말)
}

/// 파싱된 명령. [type] 으로 분기하고 [args] 에서 파라미터를 꺼낸다.
class ParsedCommand {
  final CommandType type;
  final Map<String, Object?> args;
  ParsedCommand(this.type, this.args);
}

/// "prefix" 로 시작하는 입력에서 prefix 를 제거한 나머지 trim 된 문자열을 돌려준다.
String _afterPrefix(String input, String prefix) =>
    input.substring(prefix.length).trim();

/// 입력 문자열을 [ParsedCommand] 로 변환.
/// 매칭 실패 시 null 반환.
///
/// 키워드 비교는 case-insensitive (toUpperCase 비교), 인자는 원본 보존.
ParsedCommand? parseCommand(String input) {
  final upper = input.toUpperCase();

  // ----- 파라미터 1개 짜리 prefix 명령들 -----
  // (prefix, builder) 쌍 — 첫 매칭된 패턴으로 처리한다.
  if (upper.startsWith('USER PASSWD ')) {
    return ParsedCommand(
      CommandType.userPasswd,
      {'newPassword': _afterPrefix(input, 'USER PASSWD ')},
    );
  }
  if (upper.startsWith('USER NAME ')) {
    return ParsedCommand(
      CommandType.userName,
      {'newName': _afterPrefix(input, 'USER NAME ')},
    );
  }
  if (upper.startsWith('ROOM ENTER ')) {
    return ParsedCommand(
      CommandType.roomEnter,
      {'roomId': _afterPrefix(input, 'ROOM ENTER ')},
    );
  }
  if (upper.startsWith('EXIT ')) {
    // 단독 'EXIT' (인자 없음) 은 클라이언트 종료로 run() 에서 별도 처리됨.
    return ParsedCommand(
      CommandType.exitRoom,
      {'roomId': _afterPrefix(input, 'EXIT ')},
    );
  }
  if (upper.startsWith('CHAT ROOM INFO ')) {
    return ParsedCommand(
      CommandType.roomInfo,
      {'roomId': _afterPrefix(input, 'CHAT ROOM INFO ')},
    );
  }
  if (upper.startsWith('SET CH --CHAT-PRINT-MODE=')) {
    return ParsedCommand(
      CommandType.setPrintMode,
      {'mode': _afterPrefix(input, 'SET CH --chat-print-mode=')},
    );
  }

  // ----- SEND MESSAGE <text> <uuid> -----
  // 메시지에 공백이 있을 수 있으므로 마지막 공백 기준으로 분리한다.
  //   "SEND MESSAGE hello world abc-uuid" → message="hello world", roomId="abc-uuid"
  if (upper.startsWith('SEND MESSAGE ')) {
    final rest = _afterPrefix(input, 'SEND MESSAGE ');
    final lastSpace = rest.lastIndexOf(' ');
    if (lastSpace < 0) return null; // roomId 가 없으면 파싱 실패
    final message = rest.substring(0, lastSpace).trim();
    final roomId = rest.substring(lastSpace + 1).trim();
    return ParsedCommand(
      CommandType.sendMessage,
      {'message': message, 'roomId': roomId},
    );
  }

  // ----- 인자 없는 단일 키워드 명령들 -----
  switch (upper) {
    case 'CREATE CHAT ROOM':
      return ParsedCommand(CommandType.createRoom, {});
    case 'CHAT ROOM CH NAME':
      return ParsedCommand(CommandType.changeRoomName, {});
    case 'LIST':
    case 'ROOMS':
    case 'MY ROOMS':
      return ParsedCommand(CommandType.listRooms, {});
    case 'HELP':
    case '?':
      return ParsedCommand(CommandType.help, {});
  }

  return null; // 어느 패턴에도 매칭되지 않음
}
