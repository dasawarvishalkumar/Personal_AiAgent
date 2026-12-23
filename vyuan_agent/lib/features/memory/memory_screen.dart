import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/api_client.dart';

/// Inspectable memory: pending proposals to approve/deny, approved facts
/// to edit/delete, and export to JSON.
class MemoryScreen extends StatefulWidget {
  const MemoryScreen({super.key});

  @override
  State<MemoryScreen> createState() => _MemoryScreenState();
}

class _MemoryScreenState extends State<MemoryScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  final _api = ApiClient();
  List<Map<String, dynamic>> _pending = [];
  List<Map<String, dynamic>> _approved = [];
  String? _error;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
    _load();
  }

  Future<void> _load() async {
    try {
      final pending = await _api.listMemories(status: 'pending');
      final approved = await _api.listMemories(status: 'approved');
      setState(() {
        _pending = pending;
        _approved = approved;
        _error = null;
      });
    } catch (e) {
      setState(() => _error = '$e');
    }
  }

  Future<void> _export() async {
    final data = await _api.exportMemories();
    await Clipboard.setData(
      ClipboardData(text: const JsonEncoder.withIndent('  ').convert(data)),
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Memories copied as JSON')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Memory'),
        bottom: TabBar(
          controller: _tabs,
          tabs: [
            Tab(text: 'Pending (${_pending.length})'),
            Tab(text: 'Saved (${_approved.length})'),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.download),
            tooltip: 'Export all memories',
            onPressed: _export,
          ),
        ],
      ),
      body: _error != null
          ? Center(child: Text(_error!))
          : TabBarView(
              controller: _tabs,
              children: [
                _list(_pending, pending: true),
                _list(_approved, pending: false),
              ],
            ),
      floatingActionButton: FloatingActionButton(
        tooltip: 'Add memory manually',
        child: const Icon(Icons.add),
        onPressed: () => _addDialog(),
      ),
    );
  }

  Widget _list(List<Map<String, dynamic>> items, {required bool pending}) {
    if (items.isEmpty) {
      return Center(
        child: Text(pending
            ? 'No proposals — say "remember that …" in chat'
            : 'Nothing saved yet'),
      );
    }
    return ListView.builder(
      itemCount: items.length,
      itemBuilder: (_, i) {
        final m = items[i];
        return Card(
          margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: ListTile(
            title: Text(m['content'] as String),
            subtitle: Text('${m['kind']} · ${m['source']}'),
            trailing: pending
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.check),
                        tooltip: 'Approve',
                        onPressed: () async {
                          await _api.updateMemory(
                              m['id'] as String, {'status': 'approved'});
                          _load();
                        },
                      ),
                      IconButton(
                        icon: const Icon(Icons.close),
                        tooltip: 'Discard',
                        onPressed: () async {
                          await _api.deleteMemory(m['id'] as String);
                          _load();
                        },
                      ),
                    ],
                  )
                : PopupMenuButton<String>(
                    onSelected: (v) async {
                      if (v == 'edit') {
                        _editDialog(m);
                      } else if (v == 'delete') {
                        await _api.deleteMemory(m['id'] as String);
                        _load();
                      }
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'edit', child: Text('Edit')),
                      PopupMenuItem(value: 'delete', child: Text('Delete')),
                    ],
                  ),
          ),
        );
      },
    );
  }

  Future<void> _addDialog() => _textDialog(
        title: 'Add memory',
        initial: '',
        onSave: (text) => _api.createMemory(text),
      );

  Future<void> _editDialog(Map<String, dynamic> m) => _textDialog(
        title: 'Edit memory',
        initial: m['content'] as String,
        onSave: (text) =>
            _api.updateMemory(m['id'] as String, {'content': text}),
      );

  Future<void> _textDialog({
    required String title,
    required String initial,
    required Future<dynamic> Function(String) onSave,
  }) async {
    final ctrl = TextEditingController(text: initial);
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: TextField(controller: ctrl, autofocus: true, maxLines: 3),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (ok == true && ctrl.text.trim().isNotEmpty) {
      try {
        await onSave(ctrl.text.trim());
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text('$e')));
        }
      }
      _load();
    }
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }
}
