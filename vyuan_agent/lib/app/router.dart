import 'package:go_router/go_router.dart';

import '../core/auth.dart';
import '../features/auth/pair_screen.dart';
import '../features/chat/chat_screen.dart';
import '../features/memory/memory_screen.dart';
import '../features/settings/settings_screen.dart';
import '../features/tasks/tasks_screen.dart';

final router = GoRouter(
  initialLocation: '/chat',
  redirect: (context, state) async {
    final paired = await AuthStore.token() != null;
    final onPair = state.matchedLocation == '/pair';
    if (!paired && !onPair) return '/pair';
    if (paired && onPair) return '/chat';
    return null;
  },
  routes: [
    GoRoute(path: '/pair', builder: (_, _) => const PairScreen()),
    GoRoute(path: '/chat', builder: (_, _) => const ChatScreen()),
    GoRoute(path: '/memory', builder: (_, _) => const MemoryScreen()),
    GoRoute(path: '/tasks', builder: (_, _) => const TasksScreen()),
    GoRoute(path: '/settings', builder: (_, _) => const SettingsScreen()),
  ],
);
