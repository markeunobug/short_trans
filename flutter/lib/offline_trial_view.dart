import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

typedef OfflineRequest =
    Future<String> Function(bool tx, String command, String replyPrefix);

bool offlineReplyMatches(String prefix, String line) =>
    line.startsWith('ERR ') ||
    (prefix.endsWith(' ')
        ? line.startsWith(prefix)
        : line == prefix || line.startsWith('$prefix '));

Map<String, String> _fields(String reply) => {
  for (final match in RegExp(r'(\w+)=([^ ]+)').allMatches(reply.trim()))
    match[1]!: match[2]!,
};

class _DeviceRejected implements Exception {
  const _DeviceRejected(this.message);
  final String message;
  @override
  String toString() => message;
}

class OfflineRecord {
  const OfflineRecord(this.slot, this.payload, this.timestampMs);

  final int slot;
  final String payload;
  final int? timestampMs;

  bool get isShort => payload.length == 8;
  int get trial => int.parse(payload.substring(0, isShort ? 4 : 8), radix: 16);
  int get sequence => int.parse(
    isShort ? payload.substring(4) : payload.substring(8, 16),
    radix: 16,
  );

  bool get matchesPattern {
    if (isShort) {
      return true; // The FPGA validates the entire short frame with CRC16.
    }
    for (var i = 0; i < 24; i++) {
      final expected = switch (sequence % 8) {
        0 => 0,
        1 => 255,
        2 => i.isEven ? 0xaa : 0x55,
        3 => i.isEven ? 0x55 : 0xaa,
        4 => i,
        5 => 255 - i,
        6 => 1 << (i % 8),
        _ => (i * 73 + 41) & 255,
      };
      final offset = 16 + 2 * i;
      if (int.parse(payload.substring(offset, offset + 2), radix: 16) !=
          expected) {
        return false;
      }
    }
    return true;
  }
}

class OfflineTrialView extends StatefulWidget {
  const OfflineTrialView({
    super.key,
    required this.txConnected,
    required this.rxConnected,
    required this.available,
    required this.connections,
    required this.request,
    required this.onBusy,
  });

  final bool txConnected;
  final bool rxConnected;
  final bool available;
  final Widget connections;
  final OfflineRequest request;
  final ValueChanged<bool> onBusy;

  @override
  State<OfflineTrialView> createState() => _OfflineTrialViewState();
}

class _OfflineTrialViewState extends State<OfflineTrialView> {
  final _trial = TextEditingController(
    text: (DateTime.now().millisecondsSinceEpoch ~/ 1000).toString(),
  );
  final _shortId = TextEditingController(text: '1');
  final _frames = TextEditingController(text: '1000');
  final _gap = TextEditingController(text: '1000');
  final _delay = TextEditingController(text: '60');
  Map<String, String>? _tx;
  Map<String, String>? _rx;
  final _records = <OfflineRecord>[];
  (String, bool, int)? _startedTrial;
  bool _shortMode = false;
  int _firstSlot = 0;
  int _cursor = 0;
  int? _limit;
  int _holes = 0;
  bool _busy = false;
  bool _downloading = false;
  bool _cancel = false;
  String _message = '';

  bool get _txReady => !_busy && widget.available && widget.txConnected;
  bool get _rxReady => !_busy && widget.available && widget.rxConnected;
  bool get _complete => _limit != null && _cursor == _limit;
  int get _loadedSlots => _cursor - _firstSlot;

  @override
  void dispose() {
    _cancel = true;
    _trial.dispose();
    _shortId.dispose();
    _frames.dispose();
    _gap.dispose();
    _delay.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _message = '';
    });
    widget.onBusy(true);
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _message = '操作失败 · $error');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _downloading = false;
        });
        widget.onBusy(false);
      }
    }
  }

  Future<String> _request(bool tx, String command, String prefix) async {
    final target = tx ? 'TX' : 'RX';
    try {
      final result = await widget.request(tx, command, prefix);
      if (result.startsWith('ERR')) {
        throw _DeviceRejected('$target $command · $result');
      }
      return result;
    } on TimeoutException {
      throw StateError('$target $command 等待应答超时，请先刷新两端状态');
    }
  }

  Future<void> _status(bool tx) async {
    final prefix = tx ? 'TRIAL STATUS' : 'LOG STATUS';
    final fields = _fields(await _request(tx, prefix, 'OK $prefix '));
    if (!mounted) return;
    setState(() {
      if (tx) {
        if (_tx != null &&
            (_tx!['trial'] != fields['trial'] ||
                _tx!['version'] != fields['version'])) {
          _resetDownload();
        }
        _tx = fields;
      } else {
        _rx = fields;
      }
    });
  }

  int _input(TextEditingController input, String label, int min, int max) {
    final value = int.tryParse(input.text.trim());
    if (value == null || value < min || value > max) {
      throw FormatException('$label应为 $min 到 $max 之间的整数');
    }
    return value;
  }

  void _resetDownload() {
    _limit = null;
    _firstSlot = 0;
    _cursor = 0;
    _holes = 0;
    _records.clear();
  }

  String get _flashDiagnostics {
    final rx = _rx;
    if (rx == null) return '尚未读取 RX 状态';
    return [
      if (rx['id'] != null) 'JEDEC ID ${rx['id']}',
      if (rx['stage'] case final stage? when stage != 'none') '阶段 $stage',
      if (rx['detail'] case final detail? when detail != 'none') '原因 $detail',
      if (rx['sr1'] != null && rx['sr2'] != null)
        'SR1=${rx['sr1']} SR2=${rx['sr2']}',
    ].join(' · ');
  }

  void _requireRxReady() {
    switch (_rx?['mode']) {
      case 'ready':
        return;
      case 'error':
        final diagnostics = _flashDiagnostics;
        throw StateError(
          diagnostics.isEmpty ? 'RX Flash 异常' : 'RX Flash 异常 · $diagnostics',
        );
      case 'scan':
        throw StateError('RX 正在扫描 Flash，稍后刷新状态');
      case 'erase':
        throw StateError('RX 正在擦除旧日志，稍后刷新状态');
      default:
        throw StateError('RX 返回了未知的 Flash 状态');
    }
  }

  Future<void> _ensureRxFsk() async {
    var submitted = false;
    for (var attempt = 0; attempt <= 50; attempt++) {
      final status = _fields(
        await _request(false, 'ASK STATUS', 'OK ASK STATUS '),
      );
      if (!['FSK', 'OOK'].contains(status['mode']) ||
          !['0', '1'].contains(status['pending']) ||
          status['error'] != '0') {
        throw StateError('RX 调制状态异常 · $status');
      }
      if (status['pending'] == '0') {
        if (status['mode'] == 'FSK') return;
        if (!submitted) {
          await _request(false, 'MOD FSK', 'OK MOD FSK');
          submitted = true;
          continue;
        }
      }
      if (attempt < 50) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    throw StateError('RX 未确认已切到 FSK');
  }

  Future<Never> _rollbackRx(Object cause) async {
    try {
      await _request(false, 'LOG STOP', 'OK LOG STOP');
      await _status(false);
      if (_rx?['armed'] != '0') throw StateError('RX 仍报告记录中');
    } catch (error) {
      throw StateError('$cause · RX 停止状态未确认 · $error');
    }
    throw StateError('$cause · RX 记录已停止');
  }

  Future<void> _start() async {
    final short = _shortMode;
    final trialField = short ? _shortId : _trial;
    final maxTrial = short ? 0xffff : 0xffffffff;
    var trial = _input(trialField, '试验编号', 1, maxTrial);
    final count = _input(_frames, '发送帧数', 1, 30000);
    final gap = _input(_gap, '额外帧间隔', 0, 60000);
    final delay = _input(_delay, '启动延时', 0, 3600);
    await _status(true);
    if (_tx?['active'] == '1') throw StateError('TX 已有试验正在运行');
    if (short && _tx?['version'] == null) {
      throw StateError('当前 TX 固件不支持 V3 短帧');
    }
    await _status(false);
    _requireRxReady();
    final version = short ? 3 : 2;
    final lastId = int.tryParse(_rx?[short ? 'short_max' : 'v2_max'] ?? '');
    if (lastId == null || lastId < 0 || lastId > maxTrial) {
      throw StateError('RX 固件缺少有效的 V$version 最大试验编号');
    }
    trial = math.max(trial, lastId + 1);
    if (_tx?['trial'] == '$trial') trial++;
    if (trial > maxTrial) {
      throw StateError('V$version 试验编号已用完，请先导出并清空 RX 日志');
    }
    if (_rx?['armed'] != '0' || _rx?['pending'] != '0') {
      throw StateError('先停止 RX 记录，等待待写队列清空');
    }
    final firstSlot = int.parse(_rx!['next']!);
    final free = int.parse(_rx!['capacity']!) - firstSlot;
    if (free < count) {
      throw StateError('RX Flash 剩余 $free 个槽位，本轮计划发送 $count 帧。请先导出并清空 RX 日志');
    }
    await _ensureRxFsk();
    await _request(
      false,
      short ? 'LOG START3 $trial' : 'LOG START $trial',
      short ? 'OK LOG START3 mode=3' : 'OK LOG START',
    );
    final start = short ? 'TRIAL START3' : 'TRIAL START';
    try {
      await _request(
        true,
        '$start $trial $count $gap ${delay * 1000}',
        short ? 'OK TRIAL START3 version=3' : 'OK TRIAL START',
      );
    } on _DeviceRejected catch (error) {
      await _rollbackRx(error);
    } catch (error) {
      try {
        await _status(true);
      } catch (statusError) {
        throw StateError('$error · TX 启动状态未确认，RX 保持记录 · $statusError');
      }
      if (_tx?['trial'] != '$trial' ||
          (_tx?['version'] ?? '2') != '$version' ||
          _tx?['target'] != '$count') {
        await _rollbackRx(error);
      }
    }
    if (!mounted) return;
    _startedTrial = ('$trial', short, firstSlot);
    trialField.text = (trial == maxTrial ? 1 : trial + 1).toString();
    setState(_resetDownload);
    await _status(true);
    await _status(false);
    if (mounted) {
      setState(() => _message = '试验已启动。保持两块板供电，即可断开电脑。');
    }
  }

  int? _v2FirstSlot(int limit) {
    if (_tx?['trial'] == null ||
        _tx?['trial'] == '0' ||
        _rx?['v2_trial'] != _tx?['trial']) {
      return null;
    }
    final start = int.tryParse(_rx?['v2_first'] ?? '');
    return start != null && start >= 0 && start <= limit ? start : null;
  }

  Future<void> _download() async {
    await _status(false);
    if (!mounted) return;
    _requireRxReady();
    if (_rx?['pending'] != '0' || _rx?['armed'] != '0') {
      throw StateError('先停止 RX 记录，等待待写队列清空');
    }
    final limit = int.parse(_rx!['next']!);
    final isShort = _tx?['version'] == '3';
    var firstSlot = isShort ? 0 : (_v2FirstSlot(limit) ?? 0);
    if (_startedTrial case (
      final trial,
      true,
      final start,
    ) when isShort && trial == _tx?['trial'] && start <= limit) {
      firstSlot = start;
    }
    setState(() {
      if (_limit != limit || _firstSlot != firstSlot || _complete) {
        _resetDownload();
        _firstSlot = firstSlot;
        _cursor = firstSlot;
      }
      _limit = limit;
      _downloading = true;
      _cancel = false;
    });
    while (!_cancel && mounted && _cursor < limit) {
      final offset = _cursor;
      final count = math.min(3, limit - offset);
      final reply = await _request(
        false,
        'LOG READ $offset $count',
        'OK LOG READ $offset ',
      );
      final tokens = reply.trim().split(' ');
      if (tokens.length != 4 + count || tokens[3] != '$offset') {
        throw const FormatException('RX 日志批次不完整');
      }
      final records = <OfflineRecord>[];
      var holes = 0;
      for (var i = 0; i < count; i++) {
        if (tokens[i + 4] == '-') {
          holes++;
          continue;
        }
        final parts = tokens[i + 4].split(',');
        if (parts.length != 3 ||
            (parts[0] != '0' && parts[0] != '1') ||
            !RegExp(
              r'^(?:[0-9A-Fa-f]{8}|[0-9A-Fa-f]{64})$',
            ).hasMatch(parts[2])) {
          throw FormatException('RX 日志槽位 ${offset + i} 格式错误');
        }
        final time = parts[0] == '1' ? int.parse(parts[1]) : null;
        records.add(OfflineRecord(offset + i, parts[2], time));
      }
      if (!mounted) return;
      _records.addAll(records);
      _cursor += count;
      _holes += holes;
      if (_loadedSlots % 60 == 0 || _cursor == limit) setState(() {});
    }
    if (mounted) {
      setState(() => _message = _complete ? '日志读取完成' : '读取已暂停，可继续');
    }
  }

  Map<String, Object?> _summary() {
    final trial = int.tryParse(_tx?['trial'] ?? '0') ?? 0;
    final short = _tx?['version'] == '3';
    final exact =
        _tx?['exact'] == '1' && _tx?['active'] == '0' && _tx?['error'] == '0';
    final sent = exact ? int.tryParse(_tx?['sent'] ?? '') : null;
    final seen = <int>{};
    final correct = <int>{};
    var duplicates = 0;
    var bad = 0;
    var unexpected = 0;
    for (final record in _downloading ? const <OfflineRecord>[] : _records) {
      if (record.isShort != short ||
          record.trial != trial ||
          (sent != null && record.sequence >= sent)) {
        unexpected++;
        continue;
      }
      if (!seen.add(record.sequence)) duplicates++;
      if (record.matchesPattern) {
        correct.add(record.sequence);
      } else {
        bad++;
      }
    }
    final verifiedRange =
        short || (_limit != null && _v2FirstSlot(_limit!) == _firstSlot);
    final comparable =
        _complete && !_downloading && sent != null && verifiedRange;
    final missingRanges = <List<int>>[];
    if (comparable) {
      var first = 0;
      while (first < sent) {
        if (correct.contains(first)) {
          first++;
          continue;
        }
        var last = first;
        while (last + 1 < sent && !correct.contains(last + 1)) {
          last++;
        }
        missingRanges.add([first, last]);
        first = last + 1;
      }
    }
    return {
      'trial_id': trial == 0 ? null : trial,
      'frame_version': trial == 0 ? null : (short ? 3 : 2),
      'sent_exact': sent,
      'loaded_slots': _loadedSlots,
      'first_slot': _limit == null ? null : _firstSlot,
      'end_slot_exclusive': _limit,
      'download_complete': _complete,
      'verified_trial_range': verifiedRange,
      'holes': _holes,
      'correct_unique': trial == 0 || _downloading || !verifiedRange
          ? null
          : correct.length,
      'duplicates': trial == 0 || _downloading ? null : duplicates,
      'incorrect_payload': trial == 0 || _downloading ? null : bad,
      'other_or_out_of_range': trial == 0 || _downloading ? null : unexpected,
      'missing_correct': comparable ? sent - correct.length : null,
      'missing_correct_sequence_ranges': comparable ? missingRanges : null,
      'correct_rate': comparable && sent > 0 ? correct.length / sent : null,
    };
  }

  Future<void> _export() async {
    final directory = await Directory(
      'exports/offline',
    ).create(recursive: true);
    final trial = _tx?['trial'] ?? 'unmatched';
    final file = File(
      '${directory.path}/trial_${trial}_${DateTime.now().millisecondsSinceEpoch}.json',
    );
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'format': 'short_trans_offline_v1',
        'summary': _summary(),
        'tx': _tx,
        'rx': _rx,
        'records': [
          for (final record in _records)
            {
              'slot': record.slot,
              'frame_version': record.isShort ? 3 : 2,
              'payload_hex': record.payload,
              'timestamp_ms': record.timestampMs,
            },
        ],
      }),
      flush: true,
    );
    if (mounted) setState(() => _message = '已导出 ${file.absolute.path}');
  }

  Future<void> _erase() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空 RX Flash 日志'),
        content: const Text('已存接收记录会永久删除。请确认已经导出旧试验。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_rxReady) return;
    await _run(() async {
      await _request(false, 'LOG ERASE CONFIRM', 'OK LOG ERASE');
      if (!mounted) return;
      setState(() {
        _startedTrial = null;
        _resetDownload();
      });
      await _status(false);
      if (mounted) setState(() => _message = '擦除已开始，请刷新 RX 状态确认完成');
    });
  }

  Widget _inputField(TextEditingController controller, String label) =>
      SizedBox(
        width: 165,
        child: TextField(
          controller: controller,
          enabled: !_busy,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            labelText: label,
            border: const OutlineInputBorder(),
          ),
        ),
      );

  Widget _section(String title, List<Widget> children) => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          ...children,
        ],
      ),
    ),
  );

  Widget _actions(List<Widget> buttons) =>
      Wrap(spacing: 8, runSpacing: 8, children: buttons);

  @override
  Widget build(BuildContext context) {
    final summary = _summary();
    final rate = summary['correct_rate'] as double?;
    final sent = summary['sent_exact'];
    final missing =
        summary['missing_correct_sequence_ranges'] as List<List<int>>?;
    final slots = _limit == null ? null : _limit! - _firstSlot;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        widget.connections,
        _section('下水前配置', [
          const Text('短试验可连续追加。长测前可先导出并清空 RX 日志。启动会替换 TX 上一次试验的计数，两块板需保持供电。'),
          const SizedBox(height: 12),
          _actions([
            DropdownButton<int>(
              value: _shortMode ? 3 : 2,
              items: const [
                DropdownMenuItem(value: 2, child: Text('V2 兼容 · 32 字节')),
                DropdownMenuItem(value: 3, child: Text('V3 短帧 · 4 字节')),
              ],
              onChanged: _busy
                  ? null
                  : (version) => setState(() => _shortMode = version == 3),
            ),
            _inputField(_shortMode ? _shortId : _trial, '试验编号'),
            _inputField(_frames, '发送帧数'),
            _inputField(_gap, '额外帧间隔（ms）'),
            _inputField(_delay, '启动延时（s）'),
          ]),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _txReady && _rxReady ? () => _run(_start) : null,
            icon: const Icon(Icons.play_arrow),
            label: const Text('开启 RX 记录并启动 TX'),
          ),
        ]),
        _section('回收后读取', [
          Text(
            _tx == null
                ? 'TX · 尚未读取状态'
                : 'TX · V${_tx!['version'] ?? '2'} · 试验 ${_tx!['trial']} · ${_tx!['active'] == '1' ? '运行中' : '已停止'} · '
                      '${sent == null ? '持久化发送范围 ${_tx!['saved']}–${_tx!['upper']} 帧' : '实际发送 $sent 帧'}'
                      '${_tx!['error'] != '1' ? '' : switch (_tx!['tx_error']) {
                              'dma' => ' · DMA 异常',
                              'timeout' => ' · 帧完成超时',
                              'start' => ' · 发射启动异常',
                              _ => ' · 计数写入异常',
                            }}',
          ),
          Text(
            _rx == null
                ? 'RX · 尚未读取状态'
                : 'RX · ${switch (_rx!['mode']) {
                        'ready' => '就绪',
                        'scan' => '扫描中',
                        'erase' => '擦除中',
                        _ => 'Flash 异常',
                      }} · '
                      '${_rx!['armed'] == '1' ? '记录中' : '已停止记录'} · 已存 ${_rx!['saved']} 帧 · '
                      '待写 ${_rx!['pending']} · 漏存 ${_rx!['lost']} · 写入异常 ${_rx!['errors']}',
          ),
          if (_rx?['mode'] == 'ready' && _rx?['capacity'] != null)
            Text('RX Flash 已占用 ${_rx!['next']} / ${_rx!['capacity']} 个槽位'),
          if (_rx?['mode'] == 'error' && _flashDiagnostics.isNotEmpty)
            SelectableText(_flashDiagnostics),
          const SizedBox(height: 12),
          _actions([
            OutlinedButton(
              onPressed: _txReady ? () => _run(() => _status(true)) : null,
              child: const Text('刷新 TX'),
            ),
            OutlinedButton(
              onPressed: _rxReady ? () => _run(() => _status(false)) : null,
              child: const Text('刷新 RX'),
            ),
            OutlinedButton(
              onPressed: _txReady
                  ? () => _run(() async {
                      await _request(true, 'TRIAL STOP', 'OK TRIAL STOP');
                      await _status(true);
                      if (mounted && _tx?['active'] == '1') {
                        setState(() => _message = 'TX 正在发完当前帧，请稍后刷新 TX 再停止 RX');
                      }
                    })
                  : null,
              child: const Text('停止 TX'),
            ),
            OutlinedButton(
              onPressed: _rxReady
                  ? () => _run(() async {
                      await _request(false, 'LOG STOP', 'OK LOG STOP');
                      await _status(false);
                    })
                  : null,
              child: const Text('停止 RX'),
            ),
            FilledButton(
              onPressed: _rxReady ? () => _run(_download) : null,
              child: Text(
                _loadedSlots > 0 && !_complete ? '续读 RX 日志' : '读取 RX 日志',
              ),
            ),
            OutlinedButton(
              onPressed: _downloading
                  ? () => setState(() => _cancel = true)
                  : null,
              child: const Text('暂停读取'),
            ),
            OutlinedButton(
              onPressed: _rxReady ? _erase : null,
              child: const Text('清空 RX 日志'),
            ),
          ]),
          if (slots != null) ...[
            const SizedBox(height: 12),
            LinearProgressIndicator(
              value: slots == 0 ? 1 : _loadedSlots / slots,
            ),
            Text('已读取 $_loadedSlots / $slots 个槽位'),
          ],
        ]),
        _section('试验结果', [
          Text(
            rate == null
                ? (_complete && summary['verified_trial_range'] == false
                      ? '正确接收率 · 缺少本轮 V2 起始槽位，原始日志可导出'
                      : '正确接收率 · 等待完整 RX 日志及确切 TX 帧数')
                : '正确接收率 · ${(100 * rate).toStringAsFixed(3)}%',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          Text(
            '正确帧 ${summary['correct_unique'] ?? '—'} · 未正确收到 ${summary['missing_correct'] ?? '—'} · '
            '重复 ${summary['duplicates'] ?? '—'} · 内容不符 ${summary['incorrect_payload'] ?? '—'} · '
            '其他试验或越界 ${summary['other_or_out_of_range'] ?? '—'} · Flash 无效槽位 $_holes',
          ),
          if (missing != null && missing.isNotEmpty)
            SelectableText(
              '未正确收到的帧号（从 0 开始） · '
              '${missing.take(20).map((range) => range.first == range.last ? '${range.first}' : '${range.first}–${range.last}').join('、')}'
              '${missing.length > 20 ? ' … 完整列表见 JSON 导出' : ''}',
            ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: _busy || !_complete ? null : () => _run(_export),
            icon: const Icon(Icons.save_alt),
            label: const Text('导出原始记录和统计（JSON）'),
          ),
        ]),
        if (_message.isNotEmpty) SelectableText(_message),
      ],
    );
  }
}
