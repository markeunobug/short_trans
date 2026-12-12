import 'dart:typed_data';

import 'trace_data.dart';

const traceTriggers = {
  1: '手动',
  2: '载波出现',
  4: '锁定',
  8: '失锁',
  16: 'CRC 错误',
  32: '正确帧',
  64: '同步字',
  128: '同步搜索超时',
};

enum TracePacketEnd {
  good(8, 'CRC 通过'),
  crc(9, 'CRC 错误'),
  header(10, '包头错误'),
  length(11, '长度错误'),
  timeout(12, '帧超时'),
  lockLost(6, '失锁');

  const TracePacketEnd(this.flag, this.label);
  final int flag;
  final String label;
}

class TraceByte {
  const TraceByte(
    this.first,
    this.last,
    this.value,
    this.field, {
    this.inferred = false,
  });
  final int first, last, value;
  final String field;
  final bool inferred;

  String get hex => value.toRadixString(16).padLeft(2, '0').toUpperCase();
  String get bits => value.toRadixString(2).padLeft(8, '0');
}

class TracePacket {
  const TracePacket({
    this.sync,
    required this.last,
    required this.bytes,
    this.end,
    this.alignmentLost = false,
  });
  final int? sync;
  final int last;
  final List<TraceByte> bytes;
  final TracePacketEnd? end;
  final bool alignmentLost;

  int get first => bytes.isEmpty ? sync ?? last : bytes.first.first;
}

class TracePackets {
  TracePackets(TraceCapture capture)
    : mask = capture.header.getUint8(34),
      postTriggerMs = capture.header.getUint16(36, Endian.little),
      packets = _decode(capture.records, capture.mode);

  final int mask, postTriggerMs;
  final List<TracePacket> packets;

  String get triggerLabel {
    final names = traceTriggers.entries
        .where((entry) => (mask & entry.key) != 0)
        .map((entry) => entry.value);
    return mask == 0 ? '未记录' : names.join(' / ');
  }

  TracePacket? atTrigger(TraceCapture capture) {
    final index = capture.triggerIndex;
    final records = capture.records;
    if (index >= records.length ||
        records[index].flag(19) && (mask & 128) != 0) {
      return null;
    }
    for (final packet in packets) {
      if (packet.first <= index && index <= packet.last) return packet;
      final sync = packet.sync;
      if (sync == null || sync < index || (mask & 6) == 0) continue;
      // A new acquisition or an intervening loss ends this trigger's context.
      for (var i = index + 1; i <= sync; i++) {
        final current = records[i];
        final previous = records[i - 1];
        if (current.flag(6) ||
            current.flag(13) ||
            current.flag(19) ||
            ((mask & 2) != 0 &&
                capture.mode == 1 &&
                current.flag(1) &&
                !previous.flag(1)) ||
            (current.flag(2) && !previous.flag(2) && (mask & 4) != 0)) {
          return null;
        }
      }
      return packet;
    }
    return null;
  }

  static bool _single(TraceRecord r) =>
      r.bitCount == 1 && r.flag(3) && !r.flag(17);

  static TraceByte _byte(
    List<TraceRecord> records,
    List<int> symbols,
    int offset,
    String field, {
    bool inferred = false,
  }) {
    var value = 0;
    for (var i = offset; i < offset + 8; i++) {
      value = (value << 1) | (records[symbols[i]].flag(4) ? 1 : 0);
    }
    return TraceByte(
      symbols[offset],
      symbols[offset + 7],
      value,
      field,
      inferred: inferred,
    );
  }

  static List<TracePacket> _decode(List<TraceRecord> records, int mode) {
    final packets = <TracePacket>[];
    final symbols = <int>[];
    var bytes = <TraceByte>[];
    int? sync;
    var bodyOffset = 0;
    var alignmentLost = false;

    void finish(int last, [TracePacketEnd? end]) {
      if (sync != null || bytes.isNotEmpty || end != null) {
        packets.add(
          TracePacket(
            sync: sync,
            last: last,
            bytes: bytes,
            end: end,
            alignmentLost: alignmentLost,
          ),
        );
      }
      sync = null;
      symbols.clear();
      bytes = <TraceByte>[];
      bodyOffset = 0;
      alignmentLost = false;
    }

    for (var i = 0; i < records.length; i++) {
      final r = records[i];
      if (sync == null && r.flag(5)) symbols.clear();
      if (r.flag(7)) {
        if (sync != null) finish(i - 1);
        if (mode == 1 && _single(r)) {
          symbols.add(i);
          final count = symbols.length;
          if (count >= 16) {
            final high = _byte(records, symbols, count - 16, '同步字高字节');
            final low = _byte(records, symbols, count - 8, '同步字低字节');
            final diff = ((high.value << 8) | low.value) ^ 0x06b7;
            // The long-frame correlator accepts one incorrect sync bit.
            if ((diff & (diff - 1)) == 0) bytes.addAll([high, low]);
          }
          if (bytes.isEmpty && count >= 8) {
            final short = _byte(records, symbols, count - 8, '同步字');
            if (short.value == 0xd2) bytes.add(short);
          }
        }
        bodyOffset = bytes.length;
        sync = i;
        symbols.clear();
        continue;
      }

      final end = TracePacketEnd.values
          .where((value) => r.flag(value.flag))
          .firstOrNull;
      if (end != TracePacketEnd.lockLost && _single(r)) {
        symbols.add(i);
        if (sync != null && !alignmentLost && symbols.length == 8) {
          final index = bytes.length - bodyOffset;
          final field = switch (index) {
            0 => '版本 / 类型',
            1 => '序号',
            2 => '载荷长度',
            3 => '包头 CRC8',
            _ => _bodyField(bytes, bodyOffset, index),
          };
          bytes.add(_byte(records, symbols, 0, field));
          symbols.clear();
        }
      } else if (r.bitCount > 0 || r.flag(17) || r.flag(3)) {
        symbols.clear();
        if (sync != null && end != TracePacketEnd.lockLost) {
          alignmentLost = true;
        }
      }

      if (end == TracePacketEnd.good || end == TracePacketEnd.crc) {
        if ((sync == null || alignmentLost) && _single(r)) {
          // The CRC event fixes the trailing byte boundary. The minimum
          // body is six bytes, while older groups may precede the frame.
          const maxBodyBytes = 4 + 4 + 64 + 2;
          final count = symbols.length;
          for (
            var back = (count ~/ 8).clamp(0, maxBodyBytes);
            back >= 1;
            back--
          ) {
            bytes.add(
              _byte(records, symbols, count - back * 8, switch (back) {
                1 => 'CRC16 低字节',
                2 => 'CRC16 高字节',
                _ => '尾部倒数第 $back 字节',
              }, inferred: back > 6),
            );
          }
        }
        finish(i, end);
      } else if (end != null) {
        if (sync != null ||
            end == TracePacketEnd.header ||
            end == TracePacketEnd.length) {
          finish(i, end);
        } else {
          symbols.clear();
        }
      } else if (r.flag(13) || r.flag(19)) {
        symbols.clear();
      }
    }
    if (sync != null) finish(records.length - 1);
    return packets;
  }

  static String _bodyField(List<TraceByte> bytes, int offset, int index) {
    final versionType = bytes[offset].value;
    final length = bytes[offset + 2].value;
    final timestampBytes = switch (versionType) {
      0x20 => 3,
      0x21 => 4,
      _ => 0,
    };
    final bodyIndex = index - 4;
    if (bodyIndex < timestampBytes) return '时间戳[$bodyIndex]';
    final payloadIndex = bodyIndex - timestampBytes;
    if (payloadIndex < length) return '载荷[$payloadIndex]';
    if (payloadIndex == length) return 'CRC16 高字节';
    if (payloadIndex == length + 1) return 'CRC16 低字节';
    return '帧后字节';
  }
}
