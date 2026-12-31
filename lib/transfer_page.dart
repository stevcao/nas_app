import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'nas_api.dart';
import 'transfers.dart';
import 'transfer_folders.dart';

class TransferPage extends StatelessWidget {
  const TransferPage({super.key, required this.queue});
  final Transfers queue;

  Future<void> _action(
    BuildContext context,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              e is PlatformException ? e.message ?? '无法访问目录' : showError(e),
            ),
          ),
        );
      }
    }
  }

  Future<void> _resolve(BuildContext context, Json task) async {
    final (node, etag) = await queue.conflictTarget(task);
    if (!context.mounted) return;
    final accept = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('替换 NAS 文件？'),
        content: Text('将本地内容上传为「${node.name}」的新版本。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('替换此版本'),
          ),
        ],
      ),
    );
    if (accept == true && !queue.closed) await queue.replace(task, node, etag);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: queue,
    builder: (context, _) => ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text('传输', style: Theme.of(context).textTheme.headlineMedium),
        if (!queue.ready && queue.notice == null)
          const LinearProgressIndicator(),
        if (queue.notice != null) Text(queue.notice!),
        Card(
          child: ListTile(
            leading: const Icon(Icons.drive_folder_upload_outlined),
            title: const Text('下载目录'),
            subtitle: Text(queue.destination?['label'] ?? '选择保存 NAS 文件的位置'),
            trailing: const Icon(Icons.edit_outlined),
            onTap: queue.ready
                ? () => _action(context, () async {
                    await queue.chooseDestination();
                  })
                : null,
          ),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: Text(
                '自动上传',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            TextButton(
              onPressed: queue.ready && queue.rules.isNotEmpty
                  ? () => _action(context, queue.scan)
                  : null,
              child: const Text('立即扫描'),
            ),
          ],
        ),
        if (queue.rules.isEmpty) const Text('进入 NAS 目标目录，点上传菜单，选择「添加自动上传目录」。'),
        for (final rule in queue.rules)
          Card(
            child: SwitchListTile(
              title: Text(rule['source']['label']),
              subtitle: Text(
                '上传至 ${rule['remote']}${rule['error'] == null ? '' : '\n${rule['error']}'}',
              ),
              value: rule['enabled'] == true,
              onChanged: (_) => _action(context, () => queue.toggleRule(rule)),
            ),
          ),
        const SizedBox(height: 20),
        Text('传输队列', style: Theme.of(context).textTheme.titleLarge),
        if (queue.tasks.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 12),
            child: Text('暂无传输任务'),
          ),
        for (final t in queue.tasks.reversed) _task(context, t),
      ],
    ),
  );

  Widget _task(BuildContext context, Json t) {
    final state = t['state'];
    final active = queue.active == t['id'];
    final finished = state == 'done' || state == 'skipped';
    final label = switch (state) {
      'done' => '已完成',
      'skipped' => '已跳过',
      'paused' => '已暂停',
      'error' => '需要处理',
      'conflict' => 'NAS 文件冲突',
      _ =>
        active
            ? '传输中'
            : t['after'] != null
            ? '等待重连'
            : '等待中',
    };
    final size = t['size'] as int, offset = t['offset'] as int;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(t['kind'] == 'upload' ? Icons.upload : Icons.download),
                const SizedBox(width: 8),
                Expanded(child: Text((t['parts'] as List).join('/'))),
                Text(label),
              ],
            ),
            if (!finished) ...[
              const SizedBox(height: 8),
              LinearProgressIndicator(
                value: size > 0
                    ? (offset / size).clamp(0, 1)
                    : active
                    ? null
                    : 0,
              ),
              Text(
                '${(offset / 1048576).toStringAsFixed(1)} / ${(size / 1048576).toStringAsFixed(1)} MiB',
              ),
              if (t['error'] != null) Text(t['error']),
              Wrap(
                children: [
                  if (state == 'conflict')
                    TextButton(
                      onPressed: () =>
                          _action(context, () => _resolve(context, t)),
                      child: const Text('处理冲突'),
                    ),
                  if (state != 'conflict')
                    TextButton(
                      onPressed: () => _action(context, () => queue.toggle(t)),
                      child: Text(
                        state == 'queued'
                            ? '暂停'
                            : state == 'paused'
                            ? '继续'
                            : '重试',
                      ),
                    ),
                  if (!active && state != 'queued')
                    TextButton(
                      onPressed: () => _action(context, () => queue.skip(t)),
                      child: const Text('跳过'),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
