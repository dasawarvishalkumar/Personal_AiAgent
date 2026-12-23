import 'package:flutter/material.dart';

import '../../core/api_client.dart';
import '../../core/reminders.dart';

/// Open + done tasks. Local notifications fire reminders; this list is the
/// backend mirror vyuan also sees in its context.
class TasksScreen extends StatefulWidget {
  const TasksScreen({super.key});

  @override
  State<TasksScreen> createState() => _TasksScreenState();
}

class _TasksScreenState extends State<TasksScreen> {
  final _api = ApiClient();
  List<Map<String, dynamic>> _tasks = [];
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final tasks = await _api.listTasks();
      setState(() {
        _tasks = tasks;
        _error = null;
      });
    } catch (e) {
      setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final open = _tasks.where((t) => t['status'] == 'open').toList();
    final done = _tasks.where((t) => t['status'] == 'done').toList();
    return Scaffold(
      appBar: AppBar(title: const Text('Tasks')),
      body: _error != null
          ? Center(child: Text(_error!))
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(
                children: [
                  if (open.isEmpty && done.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(40),
                      child: Center(
                        child: Text('No tasks — say "remind me to…" in chat'),
                      ),
                    ),
                  for (final t in open) _tile(t),
                  if (done.isNotEmpty)
                    const Padding(
                      padding: EdgeInsets.all(12),
                      child: Text('Done'),
                    ),
                  for (final t in done) _tile(t),
                ],
              ),
            ),
      floatingActionButton: FloatingActionButton(
        tooltip: 'New task',
        onPressed: _addDialog,
        child: const Icon(Icons.add),
      ),
    );
  }

  Widget _tile(Map<String, dynamic> t) {
    final isOpen = t['status'] == 'open';
    final due = t['due_at'] != null
        ? DateTime.parse(t['due_at'] as String).toLocal()
        : null;
    return CheckboxListTile(
      value: !isOpen,
      title: Text(
        t['title'] as String,
        style: isOpen ? null : const TextStyle(decoration: TextDecoration.lineThrough),
      ),
      subtitle: due == null ? null : Text('due ${_dueFmt(due)}'),
      secondary: IconButton(
        icon: const Icon(Icons.delete_outline),
        onPressed: () async {
          await _api.deleteTask(t['id'] as String);
          _load();
        },
      ),
      onChanged: (_) async {
        await _api.updateTask(
          t['id'] as String,
          {'status': isOpen ? 'done' : 'open'},
        );
        _load();
      },
    );
  }

  String _dueFmt(DateTime d) =>
      '${d.day}/${d.month} ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  Future<void> _addDialog() async {
    final ctrl = TextEditingController();
    int? quickHours;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setD) => AlertDialog(
          title: const Text('New task'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: ctrl,
                autofocus: true,
                decoration: const InputDecoration(hintText: 'Task title'),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                children: [
                  for (final (label, h) in [('+1h', 1), ('tonight', 0), ('tomorrow', 24)])
                    ChoiceChip(
                      label: Text(label),
                      selected: quickHours == h,
                      onSelected: (v) => setD(() => quickHours = v ? h : null),
                    ),
                ],
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Add'),
            ),
          ],
        ),
      ),
    );
    if (ok == true && ctrl.text.trim().isNotEmpty) {
      DateTime? due;
      if (quickHours == 0) {
        final n = DateTime.now();
        due = DateTime(n.year, n.month, n.day, 18);
        if (due.isBefore(n)) due = due.add(const Duration(days: 1));
      } else if (quickHours != null) {
        due = DateTime.now().add(Duration(hours: quickHours!));
      }
      try {
        await _api.createTask(ctrl.text.trim(), due);
        if (due != null) {
          await ReminderService.schedule(ctrl.text.trim(), due);
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text('$e')));
        }
      }
      _load();
    }
  }
}
