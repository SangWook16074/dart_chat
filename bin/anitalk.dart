// =============================================================
// bin/anitalk.dart
//   - ANITALK 프로그램의 메인 엔트리포인트.
//   - 서버 모드(`ANITALK SERVER RUN`) 와 클라이언트 모드를 분기.
// =============================================================

import 'dart:async';
import 'dart:io';

import 'package:anitalk/client/anitalk_cli.dart';
import 'package:anitalk/server/anitalk_server.dart';
import 'package:anitalk/storage/user_store.dart';

/// 진입 함수.
///
/// 실행 방법:
///   dart run bin/anitalk.dart server        # 서버 실행
///   dart run bin/anitalk.dart               # 인터랙티브 메뉴 (서버/클라이언트 선택)
///
/// 또한 인자를 "ANITALK SERVER RUN" 형태로 줘도 서버가 실행된다.
Future<void> main(List<String> args) async {
  // 인자를 합쳐 대문자로 변환 → 명령어와 비교.
  final joined = args.join(' ').trim().toUpperCase();
  if (joined == 'SERVER' || joined == 'ANITALK SERVER RUN' || joined == 'SERVER RUN') {
    await _runServer();
    return;
  }

  // 인자 없으면 메뉴로 안내.
  stdout.writeln('=== ANITALK ===');
  stdout.writeln('1. ANITALK SERVER RUN (서버 실행)');
  stdout.writeln('2. 클라이언트로 접속');
  stdout.write('선택 (1/2) : ');
  final choice = stdin.readLineSync()?.trim();
  if (choice == '1') {
    await _runServer();
  } else {
    await _runClient();
  }
}

/// 서버 모드 실행.
///
/// 1) UserStore 로드 (없으면 ADMIN 시드 계정 자동 생성)
/// 2) WebSocket 서버 기동
/// 3) Ctrl+C 시 우아하게 종료
Future<void> _runServer() async {
  // 유저 정보 영속 파일 경로 (실행 디렉토리 기준).
  final dataPath = '${Directory.current.path}/.anitalk_users.json';
  final store = UserStore(dataPath);

  // 서버 인스턴스 생성 후 기동 (기본 ws://127.0.0.1:8765).
  final server = AnitalkServer(userStore: store);
  await server.start();

  // Ctrl+C (SIGINT) 시그널 받으면 서버 정리 후 종료.
  ProcessSignal.sigint.watch().listen((_) async {
    stdout.writeln('\n[ANITALK SERVER] Shutting down...');
    await server.stop();
    exit(0);
  });

  // 메인 isolate 가 종료되지 않도록 영원히 대기.
  await Completer<void>().future;
}

/// 클라이언트 모드 실행.
///
/// 1) 서버 URL 입력 받기 (기본값 사용 가능)
/// 2) WebSocket 연결
/// 3) 로그인 (실패 시 재시도 가능)
/// 4) 명령어 입력 루프 진입
Future<void> _runClient() async {
  // 서버 URL 입력 — 엔터만 누르면 기본값.
  stdout.write('Server URL [ws://127.0.0.1:8765] : ');
  final input = stdin.readLineSync()?.trim() ?? '';
  final url = input.isEmpty ? 'ws://127.0.0.1:8765' : input;

  // CLI 인스턴스 생성 후 서버에 연결.
  final cli = AnitalkCli(serverUrl: url);
  try {
    await cli.connect();
  } catch (e) {
    stderr.writeln('[CLI] Failed to connect: $e');
    exit(1);
  }

  // 로그인 시도 (실패 시 사용자가 'n' 누를 때까지 재시도).
  final ok = await cli.loginWithRetry();
  if (!ok) {
    await cli.disconnect();
    stdout.writeln('[CLI] 종료합니다.');
    return;
  }

  // 명령어 루프 시작 → 사용자가 QUIT/EXIT 입력 시 종료.
  await cli.run();
  await cli.disconnect();
}
