import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'trace_data.dart';

class TraceStatus {
  TraceStatus(this.flags, this.id, this.count, this.depth);
  final int flags, id, count, depth;
  bool get ready => flags & 4 != 0;
  bool get armed => flags & 1 != 0;
  bool get triggered => flags & 2 != 0;
  bool get interrupted => flags & 8 != 0;
  factory TraceStatus.parse(String line) {
    if (!line.startsWith('OK TRACE status=')) throw FormatException(line);
    final fields = <String, int>{};
    for (final m in RegExp(r'(\w+)=(\d+)').allMatches(line)) {
      fields[m[1]!] = int.parse(m[2]!);
    }
    final flags = fields['status'], id = fields['id'], count = fields['count'];
    final depth = fields['depth'];
    if (flags == null ||
        id == null ||
        count == null ||
        depth == null ||
        flags > 15 ||
        id > 65535 ||
        (depth != TraceCapture.legacyDepth && depth != TraceCapture.maxDepth) ||
        count > depth) {
      throw const FormatException('Invalid TRACE status');
    }
    return TraceStatus(flags, id, count, depth);
  }
}

Future<TraceCapture> readFrozenTrace(
  TraceStatus status, {
  required Future<Uint8List> Function(int, int, int) readBlock,
  required Future<TraceStatus> Function() readStatus,
  required bool Function(Object) canRetry,
  void Function(double)? onProgress,
}) async {
  final total =
      TraceCapture.headerBytes + status.count * TraceCapture.recordBytes;
  final data = BytesBuilder(copy: false);
  for (var offset = 0; offset < total;) {
    final length = math.min(192, total - offset);
    for (var attempt = 0; ; attempt++) {
      try {
        final bytes = await readBlock(status.id, offset, length);
        if (bytes.length != length) {
          throw const FormatException('Wrong block length');
        }
        data.add(bytes);
        break;
      } catch (e) {
        if (attempt == 2 || !canRetry(e)) rethrow;
      }
    }
    offset += length;
    onProgress?.call(offset / total);
  }
  final finalStatus = await readStatus();
  if (!finalStatus.ready ||
      finalStatus.id != status.id ||
      finalStatus.count != status.count ||
      finalStatus.depth != status.depth) {
    throw StateError('采集编号变化，已拒绝混合数据');
  }
  final parsed = TraceCapture.parse(data.takeBytes());
  if (parsed.id != status.id || parsed.records.length != status.count) {
    throw StateError('采集头与状态不匹配');
  }
  return parsed;
}

class TraceController {
  TraceController({
    required this.command,
    required this.readBlock,
    required this.changed,
  });
  final Future<String> Function(String) command;
  final Future<Uint8List> Function(int, int, int) readBlock;
  final void Function() changed;
  TraceCapture? capture;
  int triggerMask = 1;
  int postTriggerMs = 128;
  bool running = false, waiting = false;
  bool manualRequested = false, stopRequested = false;
  double progress = 0;
  String status = '尚未采集';
  void update(String value) {
    status = value;
    changed();
  }

  Future<String> checked(String cmd) async {
    final line = await command(cmd);
    if (line.startsWith('ERR')) throw StateError(line);
    return line;
  }

  Future<void> start(int triggerMask, int post) async {
    if (running) return;
    running = true;
    waiting = true;
    manualRequested = false;
    stopRequested = false;
    progress = 0;
    capture = null;
    update('准备采集');
    var didArm = false;
    try {
      await checked('TRACE ARM $triggerMask $post');
      didArm = true;
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      TraceStatus s;
      while (true) {
        if (stopRequested || DateTime.now().isAfter(deadline)) {
          await checked('TRACE STOP');
        } else if (manualRequested) {
          manualRequested = false;
          await checked('TRACE TRIGGER');
        }
        s = TraceStatus.parse(await checked('TRACE STATUS'));
        if (s.ready) break;
        if (!s.armed) throw StateError('采集未启动：检查 ADC、扫频状态及固件');
        update((s.flags & 2) != 0 ? '已触发，记录后续数据' : '等待触发');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      waiting = false;
      stopRequested = false;
      final parsed = await readFrozenTrace(
        s,
        readBlock: (id, offset, length) {
          if (stopRequested) throw StateError('已取消下载；板端记录仍保留');
          return readBlock(id, offset, length);
        },
        readStatus: () async =>
            TraceStatus.parse(await checked('TRACE STATUS')),
        canRetry: (_) => !stopRequested,
        onProgress: (value) {
          progress = value;
          update('读取记录 ${(progress * 100).round()}%');
        },
      );
      capture = parsed;
      update(parsed.interrupted ? '采集中断：仅显示中断前记录' : '采集完成');
    } catch (e) {
      if (didArm && waiting) {
        try {
          await command('TRACE STOP');
        } catch (_) {
          /* original error retained */
        }
      }
      update('采集失败：$e');
    } finally {
      running = false;
      waiting = false;
      changed();
    }
  }
}
