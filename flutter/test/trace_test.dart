import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:short_trans_host/trace_data.dart';
import 'package:short_trans_host/trace_controller.dart';
import 'package:short_trans_host/trace_packet.dart';
import 'package:short_trans_host/trace_view.dart';

Uint8List fixture({
  int mode = 1,
  int count = 512,
  bool wrap = false,
  int firmware = 19,
}) {
  final b = Uint8List(64 + 48 * count);
  b.setAll(0, ascii.encode('DTR1'));
  final d = ByteData.sublistView(b);
  b[4] = 1;
  b[5] = firmware;
  b[6] = mode;
  b[7] = 12;
  b[8] = 64;
  b[9] = 32;
  d.setUint16(10, 200, Endian.little);
  d.setUint32(12, 400, Endian.little);
  d.setUint32(16, 600, Endian.little);
  d.setUint32(20, 48000, Endian.little);
  d.setUint16(24, 48, Endian.little);
  d.setUint16(26, 48, Endian.little);
  d.setUint16(28, count, Endian.little);
  d.setUint16(30, count - 1, Endian.little);
  d.setUint16(32, 1, Endian.little);
  b[34] = 16;
  b[38] = 6;
  for (var i = 0; i < count; i++) {
    final at = 64 + i * 48;
    final high = (i ~/ 10).isOdd;
    final e0 = mode == 2
        ? (high ? 1200 : 100)
        : (high ? 150 : 900) + (60 * math.sin(i / 2)).round();
    final e1 = mode == 2 ? 0 : (high ? 900 : 150) + (30 * math.cos(i)).round();
    d.setUint32(at, (wrap ? 0xfffffff0 : 0) + i * 48, Endian.little);
    d.setUint32(at + 4, e0, Endian.little);
    d.setUint32(at + 8, e1, Endian.little);
    d.setUint64(at + 12, 50, Endian.little);
    d.setUint64(at + 20, mode == 2 ? 600 : 400, Endian.little);
    d.setInt64(at + 28, mode == 2 ? e0 - 500 : e1 - e0, Endian.little);
    d.setUint32(
      at + 36,
      (high ? 17 : 0) | 4 | (i % 10 == 5 ? 8 : 0) | (i == count - 1 ? 512 : 0),
      Endian.little,
    );
    b[at + 40] = high ? 160 : 150;
    b[at + 41] = 5;
    b[at + 43] = i % 10 == 5 ? 1 : 0;
    b[at + 44] = 32;
    b[at + 45] = 64;
    b[at + 46] = 12;
    b[at + 47] = mode;
  }
  return b;
}

void main() {
  void mark(Uint8List raw, int index, int flags, [int count = 0]) {
    final at = 64 + index * 48;
    ByteData.sublistView(raw).setUint32(at + 36, flags, Endian.little);
    raw[at + 43] = count;
  }

  Uint8List packetFixture(int mode, int trigger, int mask) {
    final raw = fixture(mode: mode);
    for (var i = 0; i < 512; i++) {
      mark(raw, i, 0);
    }
    ByteData.sublistView(raw).setUint16(30, trigger, Endian.little);
    raw[34] = mask;
    return raw;
  }

  int symbols(Uint8List raw, int first, List<int> bytes, {int end = 0}) {
    var index = first;
    for (final value in bytes) {
      for (var bit = 7; bit >= 0; bit--) {
        final last = index == first + (bytes.length * 8 - 1) * 3;
        mark(raw, index, 8 | (((value >> bit) & 1) << 4) | (last ? end : 0), 1);
        index += 3;
      }
    }
    return index - 3;
  }

  test(
    'sync trigger decodes observed FSK header, payload and CRC MSB-first',
    () {
      final raw = packetFixture(1, 50, 64);
      symbols(raw, 5, [0x06, 0xb7], end: 1 << 7);
      symbols(raw, 53, [0x10, 0x2a, 1, 0x45, 0x83, 0xab, 0xcd], end: 1 << 8);
      final capture = TraceCapture.parse(raw);
      final decoded = TracePackets(capture);
      final packet = decoded.atTrigger(capture)!;
      expect(packet.end, TracePacketEnd.good);
      expect(packet.bytes.map((byte) => byte.hex), [
        '06',
        'B7',
        '10',
        '2A',
        '01',
        '45',
        '83',
        'AB',
        'CD',
      ]);
      expect(packet.bytes[6].field, '载荷[0]');
      expect(packet.bytes[6].bits, '10000011');
      expect(packet.bytes[2].first, 53);
    },
  );

  test('CRC trigger aligns a clipped tail without inventing header fields', () {
    final raw = packetFixture(1, 70, 16);
    symbols(raw, 1, [0x93, 0xab, 0xcd], end: 1 << 9);
    final capture = TraceCapture.parse(raw);
    final packet = TracePackets(capture).atTrigger(capture)!;
    expect(packet.sync, isNull);
    expect(packet.end, TracePacketEnd.crc);
    expect(packet.bytes.map((byte) => byte.field), [
      '尾部倒数第 3 字节',
      'CRC16 高字节',
      'CRC16 低字节',
    ]);
    expect(packet.bytes.last.last, 70);
  });

  test(
    'CRC trigger keeps earlier full byte groups and marks them inferred',
    () {
      final raw = packetFixture(1, 262, 16);
      mark(raw, 1, 8 | 16, 1); // Partial byte at the start of the trace.
      symbols(raw, 73, [
        0x12,
        0x34,
        0x01,
        0x02,
        0x03,
        0x04,
        0xd6,
        0xff,
      ], end: 1 << 9);
      final capture = TraceCapture.parse(raw);
      final bytes = TracePackets(capture).atTrigger(capture)!.bytes;
      expect(bytes.map((byte) => byte.hex), [
        '12',
        '34',
        '01',
        '02',
        '03',
        '04',
        'D6',
        'FF',
      ]);
      expect(bytes.where((byte) => byte.inferred).map((byte) => byte.hex), [
        '12',
        '34',
      ]);
      expect(bytes.first.first, 73);
      expect(bytes.last.field, 'CRC16 低字节');
    },
  );

  test('OOK replay anchors the body and loss discards an incomplete byte', () {
    final raw = packetFixture(2, 55, 8);
    mark(raw, 5, (1 << 17) | (1 << 7) | 8, 16);
    symbols(raw, 8, [0x10, 0xff]);
    mark(raw, 32, (1 << 17) | 8, 2);
    mark(raw, 55, 1 << 6);
    final capture = TraceCapture.parse(raw);
    final packet = TracePackets(capture).atTrigger(capture)!;
    expect(packet.end, TracePacketEnd.lockLost);
    expect(packet.alignmentLost, isTrue);
    expect(packet.bytes.single.hex, '10');
  });

  test('lock trigger cannot associate a frame from the next acquisition', () {
    final raw = packetFixture(1, 5, 4);
    mark(raw, 5, 1 << 2);
    mark(raw, 8, 1 << 6);
    mark(raw, 10, 1 << 7);
    final capture = TraceCapture.parse(raw);
    expect(TracePackets(capture).atTrigger(capture), isNull);
  });

  testWidgets('offline trigger and byte cursor use captured packet data', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final raw = packetFixture(2, 70, 16);
    symbols(raw, 1, [0x93, 0xab, 0xcd], end: 1 << 9);
    final controller = TraceController(
      command: (_) async => 'OK TRACE ACK',
      readBlock: (_, _, _) async => Uint8List(0),
      changed: () {},
    )..capture = TraceCapture.parse(raw);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TraceView(controller: controller, connected: false),
        ),
      ),
    );
    expect(find.textContaining('本次抓包 · CRC 错误'), findsOneWidget);
    final decisionPlot = find.byWidgetPredicate(
      (widget) =>
          widget is CustomPaint &&
          widget.painter is TracePlot &&
          (widget.painter! as TracePlot).bytes != null,
    );
    final topLeft = tester.getTopLeft(decisionPlot);
    final width = tester.getSize(decisionPlot).width;
    await tester.tapAt(topLeft + Offset(70 + (width - 90) * 60 / 511, 154));
    await tester.pumpAndSettle();
    expect(find.textContaining('CRC16 低字节 · 0xCD · 11001101'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test(
    'trace header accepts additive tuning firmware while keeping 0x13 captures',
    () {
      expect(
        TraceCapture.parse(fixture(count: 1, firmware: 19)).records,
        hasLength(1),
      );
      expect(
        TraceCapture.parse(fixture(count: 1, firmware: 20)).records,
        hasLength(1),
      );
    },
  );
  test('CRC known vector, signed 33-bit domain and sample rollover', () {
    expect(traceCrc16(ascii.encode('123456789')), 0x29b1);
    final b = fixture(count: 2, wrap: true);
    ByteData.sublistView(b).setUint64(64 + 12, 0x1ffffffff, Endian.little);
    ByteData.sublistView(b).setInt64(64 + 28, -4294967295, Endian.little);
    final c = TraceCapture.parse(b);
    expect(c.records.first.noise, 8589934591);
    expect(c.records.first.soft, -4294967295);
    expect(c.timeMs(c.records.first), -1);
    expect(c.offsetUnits, 200);
    expect(c.toCsv(), contains('fsk_offset_energy=51200'));
    expect(c.toCsv(), contains('-4294967295'));
  });
  test(
    'reject incompatible, truncated, mixed configuration and discontinuous records',
    () {
      for (final edit in <void Function(Uint8List)>[
        (b) => b[4] = 2,
        (b) => b[5] = 18,
        (b) => b[6] = 3,
        (b) => b[26] = 32,
        (b) => b[64 + 47] = 2,
        (b) => b[64 + 48] = 1,
        (b) => b[30] = 255,
      ]) {
        final b = fixture(count: 2);
        edit(b);
        expect(() => TraceCapture.parse(b), throwsFormatException);
      }
      expect(
        () => TraceCapture.parse(fixture(count: 2).sublist(0, 100)),
        throwsFormatException,
      );
      expect(() => decodeCobs([5, 1]), throwsFormatException);
      expect(() => TraceBlock.parse(Uint8List(12)), throwsFormatException);
    },
  );
  test('downloads all 1024 records including offsets above 0x7fff', () async {
    final raw = fixture(count: 1024, wrap: true);
    final status = TraceStatus.parse(
      'OK TRACE status=6 id=1 count=1024 trigger=1023 depth=1024',
    );
    var nextOffset = 0;
    final capture = await readFrozenTrace(
      status,
      readBlock: (id, offset, length) async {
        expect(id, 1);
        expect(offset, nextOffset);
        nextOffset += length;
        return Uint8List.sublistView(raw, offset, nextOffset);
      },
      readStatus: () async => status,
      canRetry: (_) => false,
    );
    expect(nextOffset, 49216);
    expect(capture.raw, raw);
    expect(capture.triggerIndex, 1023);
    expect(capture.timeMs(capture.records.first), -1023);
    expect(capture.timeMs(capture.records.last), 0);
    expect(
      () => TraceStatus.parse(
        'OK TRACE status=6 id=1 count=1024 trigger=1023 depth=512',
      ),
      throwsFormatException,
    );
    expect(
      () => TraceCapture.parse(fixture(count: 1025)),
      throwsFormatException,
    );
  });
  final wireFile = File(
    Platform.environment['TRACE_UART_FIXTURE'] ??
        '../_codex/trace/uart_capture.bin',
  );
  test(
    'RTL SPI capture -> native ARM framing -> fragmented Dart serial parser',
    () {
      final lines = <String>[], blocks = <TraceBlock>[];
      final decoder = TraceSerialDecoder(
        onLine: lines.add,
        onBlock: (b) => blocks.add(TraceBlock.parse(b)),
      );
      final wire = wireFile.readAsBytesSync();
      decoder.add(ascii.encode('OK PONG\r\n'));
      decoder.expectBlock();
      for (final b in wire) {
        decoder.add([b]);
      }
      decoder.clear();
      decoder.add(ascii.encode('OK TRACE ACK\r\n'));
      expect(lines, ['OK PONG', 'OK TRACE ACK']);
      expect(blocks.length, 3);
      final bytes = BytesBuilder();
      var offset = 0;
      for (final block in blocks) {
        expect(block.id, 1);
        expect(block.offset, offset);
        bytes.add(block.payload);
        offset += block.payload.length;
      }
      final capture = TraceCapture.parse(bytes.takeBytes());
      expect(capture.records.map((r) => r.energy0), [
        7,
        8,
        9,
        10,
        11,
        12,
        13,
        14,
      ]);
      expect(capture.triggerIndex, 5);
      expect(capture.records.first.noise, 4294967297);
      expect(capture.records.first.soft, -7);
      expect(capture.timeMs(capture.records.first), -5);
    },
    skip: !wireFile.existsSync(),
  );
  test('ASCII survives a stray zero and a timed-out TRACE block', () {
    final lines = <String>[];
    final decoder = TraceSerialDecoder(onLine: lines.add, onBlock: (_) {});
    decoder.add([0, ...ascii.encode('OK PONG\r\n')]);
    decoder.expectBlock();
    decoder.add([0, 4, 65]); // Incomplete COBS response.
    decoder.clear();
    decoder.add(ascii.encode('OK TRACE ACK\r\n'));
    expect(lines, ['OK PONG', 'OK TRACE ACK']);
  });
  test('controller retries individual blocks and verifies final id', () async {
    final raw = fixture(count: 2);
    var reads = 0;
    final ctl = TraceController(
      command: (cmd) async => cmd == 'TRACE STATUS'
          ? 'OK TRACE status=6 id=1 count=2 trigger=1 depth=512'
          : 'OK TRACE ACK',
      readBlock: (id, offset, length) async {
        if (++reads == 1) throw const FormatException('CRC');
        return raw.sublist(offset, offset + length);
      },
      changed: () {},
    );
    await ctl.start(16, 128);
    expect(ctl.capture?.records.length, 2);
    expect(reads, 2);
    expect(ctl.running, false);
    var statuses = 0;
    final changed = TraceController(
      command: (cmd) async => cmd == 'TRACE STATUS'
          ? 'OK TRACE status=6 id=${++statuses == 1 ? '1' : '2'} count=2 trigger=1 depth=512'
          : 'OK TRACE ACK',
      readBlock: (id, offset, length) async =>
          raw.sublist(offset, offset + length),
      changed: () {},
    );
    await changed.start(16, 128);
    expect(changed.capture, isNull);
    expect(changed.status, contains('编号变化'));
  });
  testWidgets('trace trigger selections survive view remounts', (tester) async {
    final controller = TraceController(
      command: (_) async => 'OK TRACE ACK',
      readBlock: (_, _, _) async => Uint8List(0),
      changed: () {},
    );
    Widget view() => MaterialApp(
      home: Scaffold(body: TraceView(controller: controller, connected: true)),
    );

    await tester.pumpWidget(view());
    await tester.tap(find.byType(DropdownButtonFormField<int>).at(0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('载波出现').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButtonFormField<int>).at(1));
    await tester.pumpAndSettle();
    await tester.tap(find.text('256').last);
    await tester.pumpAndSettle();

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(view());
    expect(controller.triggerMask, 2);
    expect(controller.postTriggerMs, 256);
    expect(find.text('载波出现'), findsOneWidget);
    expect(find.text('256'), findsOneWidget);
  });
  for (final mode in [1, 2]) {
    for (final width in [1360.0, 390.0]) {
      testWidgets('trace layout mode=$mode width=$width', (tester) async {
        tester.view.physicalSize = Size(width, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final font = File('C:/Windows/Fonts/msyh.ttc');
        if (font.existsSync()) {
          final loader = FontLoader('TraceTest')
            ..addFont(
              Future.value(ByteData.sublistView(font.readAsBytesSync())),
            );
          await loader.load();
        }
        final ctl = TraceController(
          command: (_) async => 'OK TRACE ACK',
          readBlock: (_, _, _) async => Uint8List(0),
          changed: () {},
        );
        ctl.capture = TraceCapture.parse(fixture(mode: mode));
        ctl.status = '仿真测试数据（非板上实测）';
        final key = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(fontFamily: 'TraceTest', useMaterial3: true),
            home: RepaintBoundary(
              key: key,
              child: Scaffold(
                appBar: AppBar(title: const Text('解调观测')),
                body: TraceView(controller: ctl, connected: true),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.runAsync(() async {
          final boundary =
              key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          final image = await boundary.toImage(pixelRatio: 1);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          final path = '../_codex/trace/ui_mode${mode}_${width.round()}.png';
          await File(path).writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
        await tester.drag(find.byType(ListView).first, const Offset(0, -750));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.runAsync(() async {
          final boundary =
              key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          final image = await boundary.toImage(pixelRatio: 1);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File(
            '../_codex/trace/ui_lower_${mode}_${width.round()}.png',
          ).writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      });
    }
  }
}
