import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:short_trans_host/offline_trial_view.dart';

void main() {
  test('matches the RX modulation acknowledgement with its pending field', () {
    expect(offlineReplyMatches('OK MOD FSK', 'OK MOD FSK pending=0'), isTrue);
    expect(offlineReplyMatches('OK MOD FSK', 'OK MOD OOK pending=0'), isFalse);
    expect(offlineReplyMatches('OK TRIAL START', 'OK TRIAL START'), isTrue);
    expect(offlineReplyMatches('OK LOG READ 3 ', 'OK LOG READ 30 -'), isFalse);
  });

  testWidgets('shows Flash probe failure without suggesting another stop', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: OfflineTrialView(
            txConnected: true,
            rxConnected: true,
            available: true,
            connections: const SizedBox.shrink(),
            onBusy: (_) {},
            request: (_, command, _) async {
              expect(command, 'LOG STATUS');
              return 'OK LOG STATUS mode=error armed=0 next=0 saved=0 pending=0 '
                  'lost=0 errors=1 id=FFFFFF stage=probe_id detail=unexpected_id '
                  'sr1=00 sr2=00';
            },
          ),
        ),
      ),
    );
    await tester.ensureVisible(find.text('读取 RX 日志'));
    await tester.tap(find.text('读取 RX 日志'));
    await tester.pumpAndSettle();
    expect(find.textContaining('阶段 probe_id'), findsWidgets);
    expect(find.textContaining('先停止 RX 记录'), findsNothing);
  });

  test('payload patterns repeat while full frame numbers stay distinct', () {
    const eight = '0000000700000008';
    const zero = '0000000700000000';
    final a = OfflineRecord(0, '$eight${'00' * 24}', null);
    final b = OfflineRecord(1, '$zero${'00' * 24}', null);
    expect(a.sequence, 8);
    expect(b.sequence, 0);
    expect(a.matchesPattern && b.matchesPattern, isTrue);
    expect(
      OfflineRecord(2, '$eight${'ff' * 24}', null).matchesPattern,
      isFalse,
    );
  });

  testWidgets('runs V3 and recovers it from mixed Flash logs after reconnect', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final commands = <String>[];
    var started = false;
    var armed = false;
    Future<String> request(bool tx, String command, String prefix) async {
      commands.add(command);
      switch (command) {
        case 'TRIAL STATUS':
          return started
              ? 'OK TRIAL STATUS trial=8 sent=2 exact=1 active=0 error=0 version=3'
              : 'OK TRIAL STATUS trial=7 sent=1 exact=1 active=0 error=0 version=2';
        case 'LOG STATUS':
          return 'OK LOG STATUS mode=ready next=${started ? 3 : 2} '
              'capacity=65536 pending=0 armed=${armed ? 1 : 0} short_max=7';
        case 'MOD FSK':
          return 'OK MOD FSK';
        case 'ASK STATUS':
          return 'OK ASK STATUS mode=FSK pending=0 error=0';
        case 'LOG START3 8':
          armed = true;
          return 'OK LOG START3 mode=3';
        case 'TRIAL START3 8 2 1000 60000':
          started = true;
          return 'OK TRIAL START3 version=3';
        case 'LOG STOP':
          armed = false;
          return 'OK LOG STOP';
        case 'LOG READ 0 3':
          return 'OK LOG READ 0 0,0,0000000800000000${'00' * 24} '
              '0,0,00070000 0,0,00080000';
      }
      throw StateError('Unexpected command $command');
    }

    Widget view() => MaterialApp(
      home: Scaffold(
        body: OfflineTrialView(
          txConnected: true,
          rxConnected: true,
          available: true,
          connections: const SizedBox.shrink(),
          onBusy: (_) {},
          request: request,
        ),
      ),
    );

    await tester.pumpWidget(view());
    await tester.tap(find.byType(DropdownButton<int>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('V3 短帧 · 4 字节').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '发送帧数'), '2');
    await tester.tap(find.text('开启 RX 记录并启动 TX'));
    await tester.pumpAndSettle();
    expect(
      commands,
      containsAllInOrder(['LOG START3 8', 'TRIAL START3 8 2 1000 60000']),
    );
    await tester.tap(find.text('停止 RX'));
    await tester.pumpAndSettle();

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(view());
    await tester.tap(find.text('刷新 TX'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('读取 RX 日志'));
    await tester.pumpAndSettle();
    expect(find.textContaining('50.000%'), findsOneWidget);
    expect(find.text('未正确收到的帧号（从 0 开始） · 1'), findsOneWidget);
  });

  testWidgets('checks append capacity and reads only the new slot range', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var capacity = 11;
    var started = false;
    var armed = false;
    var switched = false;
    var modeReads = 0;
    var rejectTx = true;
    final commands = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: OfflineTrialView(
            txConnected: true,
            rxConnected: true,
            available: true,
            connections: const SizedBox.shrink(),
            onBusy: (_) {},
            request: (_, command, _) async {
              commands.add(command);
              switch (command) {
                case 'TRIAL STATUS':
                  return 'OK TRIAL STATUS trial=${started ? 8 : 6} '
                      'target=2 sent=2 exact=1 active=0 error=0';
                case 'LOG STATUS':
                  return 'OK LOG STATUS mode=ready next=${started ? 12 : 10} '
                      'capacity=$capacity pending=0 armed=${armed ? 1 : 0} '
                      'v2_max=7 v2_trial=${started ? 8 : 0} v2_first=10';
                case 'ASK STATUS':
                  modeReads++;
                  final ready = switched && modeReads > 2;
                  return 'OK ASK STATUS mode=${ready ? 'FSK' : 'OOK'} '
                      'pending=${switched && !ready ? 1 : 0} error=0';
                case 'MOD FSK':
                  switched = true;
                  return 'OK MOD FSK pending=1';
                case 'LOG START 8':
                  armed = true;
                  return 'OK LOG START';
                case 'TRIAL START 8 2 1000 60000':
                  if (rejectTx) return 'ERR TRIAL BUSY';
                  started = true;
                  throw TimeoutException('lost TX start acknowledgement');
                case 'LOG STOP':
                  armed = false;
                  return 'OK LOG STOP';
                case 'LOG READ 10 2':
                  return 'OK LOG READ 10 0,0,0000000800000000${'00' * 24} '
                      '0,0,0000000800000001${'FF' * 24}';
              }
              throw StateError('Unexpected command $command');
            },
          ),
        ),
      ),
    );
    final trialInput = find.widgetWithText(TextField, '试验编号');
    await tester.enterText(trialInput, '7');
    await tester.enterText(find.widgetWithText(TextField, '发送帧数'), '2');
    final start = find.text('开启 RX 记录并启动 TX');
    await tester.tap(start);
    await tester.pumpAndSettle();
    expect(commands, ['TRIAL STATUS', 'LOG STATUS']);
    expect(find.textContaining('RX Flash 剩余 1 个槽位'), findsOneWidget);
    expect(tester.widget<TextField>(trialInput).controller!.text, '7');

    capacity = 12;
    await tester.tap(start);
    await tester.pump();
    expect(commands, isNot(contains('LOG START 8')));
    expect(commands, isNot(contains('TRIAL START 8 2 1000 60000')));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();
    expect(armed, isFalse);
    expect(
      commands,
      containsAllInOrder([
        'MOD FSK',
        'ASK STATUS',
        'ASK STATUS',
        'LOG START 8',
        'TRIAL START 8 2 1000 60000',
        'LOG STOP',
      ]),
    );
    rejectTx = false;
    await tester.tap(start);
    await tester.pumpAndSettle();
    expect(started, isTrue);
    expect(armed, isTrue);
    expect(tester.widget<TextField>(trialInput).controller!.text, '9');
    await tester.tap(find.text('停止 RX'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('读取 RX 日志'));
    await tester.pumpAndSettle();
    expect(commands.where((command) => command.startsWith('LOG READ')), [
      'LOG READ 10 2',
    ]);
    expect(commands, isNot(contains('LOG ERASE CONFIRM')));
    expect(find.text('已读取 2 / 2 个槽位'), findsOneWidget);
    expect(find.textContaining('100.000%'), findsOneWidget);
  });

  testWidgets('counts unique exact frames and gates rate on persisted TX total', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var exact = false;
    var knownRange = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: OfflineTrialView(
            txConnected: true,
            rxConnected: true,
            available: true,
            connections: const SizedBox.shrink(),
            onBusy: (_) {},
            request: (tx, command, prefix) async {
              if (command == 'TRIAL STATUS') {
                return 'OK TRIAL STATUS trial=7 target=3 sent=3 saved=3 upper=3 '
                    'exact=${exact ? 1 : 0} active=0 error=0 version=2';
              }
              if (command == 'LOG STATUS') {
                return 'OK LOG STATUS mode=ready next=4 pending=0 armed=0 '
                    'saved=3 lost=0 errors=0 v2_max=8 '
                    'v2_trial=${knownRange ? 7 : 0} v2_first=0';
              }
              final first = '0,0,0000000700000000${'00' * 24}';
              final second = '1,1000,0000000700000001${'FF' * 24}';
              if (command == 'LOG READ 0 3') {
                return 'OK LOG READ 0 $first $first $second';
              }
              expect(command, 'LOG READ 3 1');
              return 'OK LOG READ 3 -';
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text('刷新 TX'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('读取 RX 日志'));
    await tester.pumpAndSettle();
    expect(find.textContaining('缺少本轮 V2 起始槽位'), findsOneWidget);
    expect(find.textContaining('未正确收到的帧号'), findsNothing);
    exact = true;
    await tester.tap(find.text('刷新 TX'));
    await tester.pumpAndSettle();
    expect(find.textContaining('66.667%'), findsNothing);
    knownRange = true;
    await tester.tap(find.text('读取 RX 日志'));
    await tester.pumpAndSettle();
    expect(find.textContaining('66.667%'), findsOneWidget);
    expect(find.text('未正确收到的帧号（从 0 开始） · 2'), findsOneWidget);
    expect(find.textContaining('重复 1'), findsOneWidget);
    expect(find.textContaining('Flash 无效槽位 1'), findsOneWidget);
  });
}
