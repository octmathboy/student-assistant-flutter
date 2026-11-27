cat > lib/main.dart << 'EOF'
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

const String groqKey = String.fromEnvironment('GROQ_API_KEY');
const String groqModel = 'llama-3.3-70b-versatile';
const List<String> days = [
  'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'
];

String two(int n) => n.toString().padLeft(2, '0');
String fmtDate(DateTime d) => '${d.year}-${two(d.month)}-${two(d.day)}';
String newId() => DateTime.now().microsecondsSinceEpoch.toString();
String fileName(String path) => path.split(Platform.pathSeparator).last;

// ---------------------------------------------------------------- models
class ClassSession {
  String id, title, start, end, room, building, group;
  int day;
  ClassSession({
    required this.id,
    required this.title,
    required this.day,
    required this.start,
    required this.end,
    this.room = '',
    this.building = '',
    this.group = '',
  });
  Map<String, dynamic> toJson() => {
        'id': id, 'title': title, 'day': day, 'start': start, 'end': end,
        'room': room, 'building': building, 'group': group,
      };
  factory ClassSession.fromJson(Map<String, dynamic> j) => ClassSession(
        id: j['id'], title: j['title'], day: j['day'], start: j['start'],
        end: j['end'], room: j['room'] ?? '', building: j['building'] ?? '',
        group: j['group'] ?? '',
      );
}

class TaskItem {
  String id, title, due;
  bool done;
  TaskItem({required this.id, required this.title, required this.due, this.done = false});
  Map<String, dynamic> toJson() => {'id': id, 'title': title, 'due': due, 'done': done};
  factory TaskItem.fromJson(Map<String, dynamic> j) => TaskItem(
      id: j['id'], title: j['title'], due: j['due'], done: j['done'] ?? false);
}

class Expense {
  String id, category, note, date;
  double amount;
  Expense({required this.id, required this.category, required this.note,
      required this.date, required this.amount});
  Map<String, dynamic> toJson() => {
        'id': id, 'category': category, 'note': note, 'date': date, 'amount': amount,
      };
  factory Expense.fromJson(Map<String, dynamic> j) => Expense(
        id: j['id'], category: j['category'], note: j['note'] ?? '',
        date: j['date'], amount: (j['amount'] as num).toDouble(),
      );
}

// ---------------------------------------------------------------- state
class AppState extends ChangeNotifier {
  late SharedPreferences prefs;
  late Directory root;
  List<ClassSession> classes = [];
  List<TaskItem> tasks = [];
  List<Expense> expenses = [];
  List<String> categories = [];
  List<String> subjects = [];
  Map<String, String> driveLinks = {};
  double startingBalance = 0;

  List<Map<String, dynamic>> _list(String k) =>
      (jsonDecode(prefs.getString(k) ?? '[]') as List).cast<Map<String, dynamic>>();

  Future<void> init() async {
    prefs = await SharedPreferences.getInstance();
    final docs = await getApplicationDocumentsDirectory();
    root = Directory('${docs.path}/subjects');
    await root.create(recursive: true);
    classes = _list('classes').map(ClassSession.fromJson).toList();
    tasks = _list('tasks').map(TaskItem.fromJson).toList();
    expenses = _list('expenses').map(Expense.fromJson).toList();
    categories = prefs.getStringList('categories') ??
        ['Food', 'Transport', 'Books', 'Other'];
    startingBalance = prefs.getDouble('balance') ?? 0;
    driveLinks = Map<String, String>.from(jsonDecode(prefs.getString('drive') ?? '{}'));
    refreshSubjects();
  }

  Future<void> save() async {
    await prefs.setString('classes', jsonEncode(classes.map((e) => e.toJson()).toList()));
    await prefs.setString('tasks', jsonEncode(tasks.map((e) => e.toJson()).toList()));
    await prefs.setString('expenses', jsonEncode(expenses.map((e) => e.toJson()).toList()));
    await prefs.setStringList('categories', categories);
    await prefs.setDouble('balance', startingBalance);
    await prefs.setString('drive', jsonEncode(driveLinks));
    notifyListeners();
  }

  double get remaining =>
      startingBalance - expenses.fold<double>(0, (s, e) => s + e.amount);

  // ---- subjects / PDFs
  String _safe(String s) => s.trim().replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');

  void refreshSubjects() {
    subjects = root
        .listSync()
        .whereType<Directory>()
        .map((d) => fileName(d.path))
        .toList()
      ..sort();
    notifyListeners();
  }

  Future<void> addSubject(String name) async {
    if (_safe(name).isEmpty) return;
    await Directory('${root.path}/${_safe(name)}').create(recursive: true);
    refreshSubjects();
  }

  Future<void> deleteSubject(String s) async {
    final d = Directory('${root.path}/$s');
    if (d.existsSync()) await d.delete(recursive: true);
    driveLinks.removeWhere((k, _) => k.startsWith(d.path));
    refreshSubjects();
    await save();
  }

  List<File> files(String subject) {
    final d = Directory('${root.path}/$subject');
    if (!d.existsSync()) return [];
    return d.listSync().whereType<File>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
  }

  Future<int> addPdfs(String subject) async {
    final r = await FilePicker.platform.pickFiles(
        type: FileType.custom, allowedExtensions: ['pdf'], allowMultiple: true);
    if (r == null) return 0;
    final dir = Directory('${root.path}/$subject');
    await dir.create(recursive: true);
    var n = 0;
    for (final f in r.files) {
      if (f.path == null) continue;
      await File(f.path!).copy('${dir.path}/${_safe(f.name)}');
      n++;
    }
    notifyListeners();
    return n;
  }

  Future<void> deleteFile(File f) async {
    if (f.existsSync()) await f.delete();
    driveLinks.remove(f.path);
    await save();
  }

  // ---- context for the AI
  String contextText() {
    final now = DateTime.now();
    final b = StringBuffer()
      ..writeln('Today: ${fmtDate(now)} (${days[now.weekday - 1]})')
      ..writeln('\nWEEKLY SCHEDULE:');
    final cs = [...classes]..sort((a, b) =>
        a.day != b.day ? a.day.compareTo(b.day) : a.start.compareTo(b.start));
    if (cs.isEmpty) b.writeln('(none)');
    for (final c in cs) {
      b.writeln('- ${days[c.day]} ${c.start}-${c.end}: ${c.title}, '
          'room ${c.room}, building ${c.building}, group ${c.group}');
    }
    b.writeln('\nTASKS:');
    if (tasks.isEmpty) b.writeln('(none)');
    for (final t in tasks) {
      b.writeln('- [${t.done ? 'x' : ' '}] ${t.title} (due ${t.due})');
    }
    b.writeln('\nEXPENSES (remaining balance: ${remaining.toStringAsFixed(2)}):');
    final es = [...expenses]..sort((a, b) => b.date.compareTo(a.date));
    for (final e in es.take(20)) {
      b.writeln('- ${e.date} ${e.category}: ${e.amount.toStringAsFixed(2)} ${e.note}');
    }
    b.writeln('\nSUBJECT FOLDERS / PDFs:');
    for (final s in subjects) {
      b.writeln('- $s: ${files(s).map((f) => fileName(f.path)).join(', ')}');
    }
    return b.toString();
  }
}

final AppState app = AppState();

// ---------------------------------------------------------------- helpers
Future<String?> promptText(BuildContext ctx, String title,
    {String hint = '', String initial = '', bool number = false}) {
  final c = TextEditingController(text: initial);
  return showDialog<String>(
    context: ctx,
    builder: (d) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: c,
        autofocus: true,
        keyboardType: number
            ? const TextInputType.numberWithOptions(decimal: true)
            : TextInputType.text,
        decoration: InputDecoration(hintText: hint),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(d), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(d, c.text.trim()), child: const Text('OK')),
      ],
    ),
  );
}

Future<bool> confirm(BuildContext ctx, String msg) async {
  final r = await showDialog<bool>(
    context: ctx,
    builder: (d) => AlertDialog(
      content: Text(msg),
      actions: [
        TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Delete')),
      ],
    ),
  );
  return r ?? false;
}

void snack(BuildContext ctx, String m) =>
    ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text(m)));

Future<void> openDrive(BuildContext ctx, String? link) async {
  final uri = Uri.parse(link ?? 'https://drive.google.com/drive/my-drive');
  try {
    final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!ok && ctx.mounted) snack(ctx, 'Could not open Google Drive');
  } catch (_) {
    if (ctx.mounted) snack(ctx, 'Could not open Google Drive');
  }
}

Future<String> askGroq(List<Map<String, String>> history) async {
  if (groqKey.isEmpty) {
    return 'GROQ_API_KEY is missing. Build with --dart-define=GROQ_API_KEY=your_key';
  }
  final recent =
      history.length > 12 ? history.sublist(history.length - 12) : history;
  try {
    final res = await http
        .post(
          Uri.parse('https://api.groq.com/openai/v1/chat/completions'),
          headers: {
            'Authorization': 'Bearer $groqKey',
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'model': groqModel,
            'temperature': 0.5,
            'messages': [
              {
                'role': 'system',
                'content': 'You are Student AI Assistant, a concise, friendly helper '
                    'for a university student. Use the student\'s data below to give '
                    'personalised answers about schedule, tasks, spending and study '
                    'materials.\n\n${app.contextText()}',
              },
              ...recent,
            ],
          }),
        )
        .timeout(const Duration(seconds: 45));
    if (res.statusCode != 200) return 'Error ${res.statusCode}: ${res.body}';
    final data = jsonDecode(utf8.decode(res.bodyBytes));
    return (data['choices'][0]['message']['content'] as String).trim();
  } catch (e) {
    return 'Network error: $e';
  }
}

// ---------------------------------------------------------------- app
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await app.init();
  runApp(const StudentApp());
}

class StudentApp extends StatelessWidget {
  const StudentApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Student AI Assistant',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: Colors.indigo),
        home: const HomeShell(),
      );
}

class HomeShell extends StatefulWidget {
  const HomeShell({super.key});
  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int index = 0;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) => Scaffold(
          body: IndexedStack(index: index, children: const [
            ScheduleScreen(), TasksScreen(), FilesScreen(), ExpensesScreen(), AiScreen(),
          ]),
          bottomNavigationBar: NavigationBar(
            selectedIndex: index,
            onDestinationSelected: (i) => setState(() => index = i),
            destinations: const [
              NavigationDestination(icon: Icon(Icons.calendar_month), label: 'Schedule'),
              NavigationDestination(icon: Icon(Icons.checklist), label: 'Tasks'),
              NavigationDestination(icon: Icon(Icons.folder), label: 'Files'),
              NavigationDestination(icon: Icon(Icons.account_balance_wallet), label: 'Expenses'),
              NavigationDestination(icon: Icon(Icons.smart_toy), label: 'AI'),
            ],
          ),
        ),
      );
}

// ---------------------------------------------------------------- schedule
Future<void> classDialog(BuildContext ctx, [ClassSession? c]) async {
  final title = TextEditingController(text: c?.title);
  final room = TextEditingController(text: c?.room);
  final building = TextEditingController(text: c?.building);
  final group = TextEditingController(text: c?.group);
  int day = c?.day ?? DateTime.now().weekday - 1;
  String start = c?.start ?? '08:00';
  String end = c?.end ?? '09:30';
  await showDialog(
    context: ctx,
    builder: (_) => StatefulBuilder(builder: (ctx2, setS) {
      Future<void> pick(bool isStart) async {
        final cur = (isStart ? start : end).split(':');
        final t = await showTimePicker(
            context: ctx2,
            initialTime: TimeOfDay(hour: int.parse(cur[0]), minute: int.parse(cur[1])));
        if (t != null) {
          setS(() {
            final s = '${two(t.hour)}:${two(t.minute)}';
            if (isStart) {
              start = s;
            } else {
              end = s;
            }
          });
        }
      }

      return AlertDialog(
        title: Text(c == null ? 'Add class' : 'Edit class'),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: title, decoration: const InputDecoration(labelText: 'Subject / class')),
            DropdownButtonFormField<int>(
              value: day,
              decoration: const InputDecoration(labelText: 'Day'),
              items: [for (var i = 0; i < 7; i++) DropdownMenuItem(value: i, child: Text(days[i]))],
              onChanged: (v) => setS(() => day = v!),
            ),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(child: OutlinedButton(onPressed: () => pick(true), child: Text('Start $start'))),
              const SizedBox(width: 8),
              Expanded(child: OutlinedButton(onPressed: () => pick(false), child: Text('End $end'))),
            ]),
            TextField(controller: room, decoration: const InputDecoration(labelText: 'Room number')),
            TextField(controller: building, decoration: const InputDecoration(labelText: 'Building / place')),
            TextField(controller: group, decoration: const InputDecoration(labelText: 'Group')),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx2), child: const Text('Cancel')),
          FilledButton(
            onPressed: () async {
              if (title.text.trim().isEmpty) return;
              if (c == null) {
                app.classes.add(ClassSession(
                  id: newId(), title: title.text.trim(), day: day, start: start,
                  end: end, room: room.text.trim(), building: building.text.trim(),
                  group: group.text.trim(),
                ));
              } else {
                c.title = title.text.trim();
                c.day = day;
                c.start = start;
                c.end = end;
                c.room = room.text.trim();
                c.building = building.text.trim();
                c.group = group.text.trim();
              }
              await app.save();
              if (ctx2.mounted) Navigator.pop(ctx2);
            },
            child: const Text('Save'),
          ),
        ],
      );
    }),
  );
}

class ScheduleScreen extends StatelessWidget {
  const ScheduleScreen({super.key});
  @override
  Widget build(BuildContext context) {
    final items = [...app.classes]..sort((a, b) =>
        a.day != b.day ? a.day.compareTo(b.day) : a.start.compareTo(b.start));
    String v(String s) => s.isEmpty ? '-' : s;
    return Scaffold(
      appBar: AppBar(title: const Text('Weekly Schedule')),
      floatingActionButton: FloatingActionButton(
          onPressed: () => classDialog(context), child: const Icon(Icons.add)),
      body: items.isEmpty
          ? const Center(child: Text('No classes yet. Tap + to add one.'))
          : ListView(padding: const EdgeInsets.all(12), children: [
              for (var d = 0; d < 7; d++) ...[
                if (items.any((c) => c.day == d))
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 12, 4, 4),
                    child: Text(days[d], style: Theme.of(context).textTheme.titleMedium),
                  ),
                for (final c in items.where((c) => c.day == d))
                  Card(
                    child: ListTile(
                      isThreeLine: true,
                      title: Text(c.title),
                      subtitle: Text('${c.start} - ${c.end}\n'
                          'Room ${v(c.room)} | ${v(c.building)}\nGroup: ${v(c.group)}'),
                      onTap: () => classDialog(context, c),
                      trailing: IconButton(
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () async {
                          if (await confirm(context, 'Delete "${c.title}"?')) {
                            app.classes.remove(c);
                            await app.save();
                          }
                        },
                      ),
                    ),
                  ),
              ]
            ]),
    );
  }
}

// ---------------------------------------------------------------- tasks
Future<void> taskDialog(BuildContext ctx, [TaskItem? t]) async {
  final title = TextEditingController(text: t?.title);
  String due = t?.due ?? fmtDate(DateTime.now());
  await showDialog(
    context: ctx,
    builder: (_) => StatefulBuilder(
      builder: (ctx2, setS) => AlertDialog(
        title: Text(t == null ? 'Add task' : 'Edit task'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: title, decoration: const InputDecoration(labelText: 'Task')),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            icon: const Icon(Icons.event),
            label: Text('Due: $due'),
            onPressed: () async {
              final p = await showDatePicker(
                context: ctx2,
                initialDate: DateTime.tryParse(due) ?? DateTime.now(),
                firstDate: DateTime(2020),
                lastDate: DateTime(2100),
              );
              if (p != null) setS(() => due = fmtDate(p));
            },
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx2), child: const Text('Cancel')),
          FilledButton(
            onPressed: () async {
              if (title.text.trim().isEmpty) return;
              if (t == null) {
                app.tasks.add(TaskItem(id: newId(), title: title.text.trim(), due: due));
              } else {
                t.title = title.text.trim();
                t.due = due;
              }
              await app.save();
              if (ctx2.mounted) Navigator.pop(ctx2);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    ),
  );
}

class TasksScreen extends StatelessWidget {
  const TasksScreen({super.key});
  @override
  Widget build(BuildContext context) {
    final items = [...app.tasks]..sort((a, b) {
        if (a.done != b.done) return a.done ? 1 : -1;
        return a.due.compareTo(b.due);
      });
    return Scaffold(
      appBar: AppBar(title: const Text('Tasks')),
      floatingActionButton: FloatingActionButton(
          onPressed: () => taskDialog(context), child: const Icon(Icons.add)),
      body: items.isEmpty
          ? const Center(child: Text('No tasks yet. Tap + to add one.'))
          : ListView(children: [
              for (final t in items)
                ListTile(
                  leading: Checkbox(
                    value: t.done,
                    onChanged: (v) async {
                      t.done = v ?? false;
                      await app.save();
                    },
                  ),
                  title: Text(t.title,
                      style: TextStyle(
                          decoration: t.done ? TextDecoration.lineThrough : null)),
                  subtitle: Text('Due ${t.due}'),
                  onTap: () => taskDialog(context, t),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () async {
                      app.tasks.remove(t);
                      await app.save();
                    },
                  ),
                ),
            ]),
    );
  }
}

// ---------------------------------------------------------------- files
class FilesScreen extends StatelessWidget {
  const FilesScreen({super.key});
  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Subjects & PDFs'), actions: [
          IconButton(
            tooltip: 'Open Google Drive',
            icon: const Icon(Icons.add_to_drive),
            onPressed: () => openDrive(context, null),
          ),
        ]),
        floatingActionButton: FloatingActionButton.extended(
          icon: const Icon(Icons.create_new_folder),
          label: const Text('Subject'),
          onPressed: () async {
            final n = await promptText(context, 'New subject folder', hint: 'e.g. Algebra');
            if (n != null && n.isNotEmpty) await app.addSubject(n);
          },
        ),
        body: app.subjects.isEmpty
            ? const Center(child: Text('Create a subject folder to store PDFs offline.'))
            : ListView(children: [
                for (final s in app.subjects)
                  ListTile(
                    leading: const Icon(Icons.folder, size: 32),
                    title: Text(s),
                    subtitle: Text('${app.files(s).length} PDF(s)'),
                    onTap: () => Navigator.push(context,
                        MaterialPageRoute(builder: (_) => SubjectPage(subject: s))),
                    trailing: IconButton(
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () async {
                        if (await confirm(context, 'Delete "$s" and all its PDFs?')) {
                          await app.deleteSubject(s);
                        }
                      },
                    ),
                  ),
              ]),
      );
}

class SubjectPage extends StatelessWidget {
  final String subject;
  const SubjectPage({super.key, required this.subject});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          final files = app.files(subject);
          return Scaffold(
            appBar: AppBar(title: Text(subject), actions: [
              IconButton(
                tooltip: 'Open Google Drive',
                icon: const Icon(Icons.add_to_drive),
                onPressed: () => openDrive(context, null),
              ),
            ]),
            floatingActionButton: FloatingActionButton.extended(
              icon: const Icon(Icons.upload_file),
              label: const Text('Add PDF'),
              onPressed: () async {
                final n = await app.addPdfs(subject);
                if (context.mounted && n > 0) snack(context, '$n PDF(s) saved offline');
              },
            ),
            body: files.isEmpty
                ? const Center(child: Text('No PDFs yet. Tap "Add PDF".'))
                : ListView(children: [
                    for (final f in files)
                      ListTile(
                        leading: const Icon(Icons.picture_as_pdf, color: Colors.red),
                        title: Text(fileName(f.path)),
                        subtitle: Text(app.driveLinks[f.path] != null
                            ? 'Drive link attached - tap to open in Drive'
                            : 'Stored offline - tap to open Google Drive'),
                        onTap: () => openDrive(context, app.driveLinks[f.path]),
                        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                          IconButton(
                            tooltip: 'Attach Drive link',
                            icon: const Icon(Icons.link),
                            onPressed: () async {
                              final l = await promptText(context, 'Google Drive link',
                                  hint: 'https://drive.google.com/...',
                                  initial: app.driveLinks[f.path] ?? '');
                              if (l == null) return;
                              if (l.isEmpty) {
                                app.driveLinks.remove(f.path);
                              } else {
                                app.driveLinks[f.path] = l;
                              }
                              await app.save();
                            },
                          ),
                          IconButton(
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () async {
                              if (await confirm(context, 'Delete ${fileName(f.path)}?')) {
                                await app.deleteFile(f);
                              }
                            },
                          ),
                        ]),
                      ),
                  ]),
          );
        },
      );
}

// ---------------------------------------------------------------- expenses
Future<void> expenseDialog(BuildContext ctx) async {
  final amount = TextEditingController();
  final note = TextEditingController();
  String cat = app.categories.first;
  DateTime date = DateTime.now();
  await showDialog(
    context: ctx,
    builder: (_) => StatefulBuilder(
      builder: (ctx2, setS) => AlertDialog(
        title: const Text('Add expense'),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
              controller: amount,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: 'Amount'),
            ),
            DropdownButtonFormField<String>(
              value: cat,
              decoration: const InputDecoration(labelText: 'Category'),
              items: [for (final c in app.categories) DropdownMenuItem(value: c, child: Text(c))],
              onChanged: (v) => setS(() => cat = v!),
            ),
            TextField(controller: note, decoration: const InputDecoration(labelText: 'Note (optional)')),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              icon: const Icon(Icons.event),
              label: Text(fmtDate(date)),
              onPressed: () async {
                final p = await showDatePicker(
                  context: ctx2,
                  initialDate: date,
                  firstDate: DateTime(2020),
                  lastDate: DateTime(2100),
                );
                if (p != null) setS(() => date = p);
              },
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx2), child: const Text('Cancel')),
          FilledButton(
            onPressed: () async {
              final a = double.tryParse(amount.text.replaceAll(',', '.'));
              if (a == null || a <= 0) return;
              app.expenses.add(Expense(
                  id: newId(), category: cat, note: note.text.trim(),
                  date: fmtDate(date), amount: a));
              await app.save();
              if (ctx2.mounted) Navigator.pop(ctx2);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    ),
  );
}

class ExpensesScreen extends StatelessWidget {
  const ExpensesScreen({super.key});
  @override
  Widget build(BuildContext context) {
    final items = [...app.expenses]..sort((a, b) => b.date.compareTo(a.date));
    final low = app.remaining < 0;
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Expenses'), actions: [
        IconButton(
          tooltip: 'Set starting balance',
          icon: const Icon(Icons.edit),
          onPressed: () async {
            final v = await promptText(context, 'Starting balance',
                hint: 'e.g. 15000', number: true,
                initial: app.startingBalance.toStringAsFixed(2));
            final n = double.tryParse((v ?? '').replaceAll(',', '.'));
            if (n != null) {
              app.startingBalance = n;
              await app.save();
            }
          },
        ),
      ]),
      floatingActionButton: FloatingActionButton(
          onPressed: () => expenseDialog(context), child: const Icon(Icons.add)),
      body: ListView(padding: const EdgeInsets.all(12), children: [
        // Top card: ONLY the remaining balance
        Card(
          color: low ? scheme.errorContainer : scheme.primaryContainer,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
            child: Column(children: [
              const Text('Remaining balance'),
              const SizedBox(height: 8),
              Text(app.remaining.toStringAsFixed(2),
                  style: Theme.of(context)
                      .textTheme
                      .displaySmall
                      ?.copyWith(fontWeight: FontWeight.bold)),
            ]),
          ),
        ),
        const SizedBox(height: 8),
        Wrap(spacing: 8, children: [
          for (final c in app.categories)
            InputChip(
              label: Text(c),
              onDeleted: app.categories.length > 1
                  ? () async {
                      app.categories.remove(c);
                      await app.save();
                    }
                  : null,
            ),
          ActionChip(
            avatar: const Icon(Icons.add, size: 18),
            label: const Text('Category'),
            onPressed: () async {
              final n = await promptText(context, 'New category');
              if (n != null && n.isNotEmpty && !app.categories.contains(n)) {
                app.categories.add(n);
                await app.save();
              }
            },
          ),
        ]),
        const Divider(height: 24),
        if (items.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: Text('No expenses yet. Tap + to add one.')),
          ),
        for (final e in items)
          ListTile(
            title: Text('${e.category}  -  ${e.amount.toStringAsFixed(2)}'),
            subtitle: Text('${e.date}${e.note.isEmpty ? '' : '  |  ${e.note}'}'),
            trailing: IconButton(
              icon: const Icon(Icons.delete_outline),
              onPressed: () async {
                app.expenses.remove(e);
                await app.save();
              },
            ),
          ),
        const SizedBox(height: 80),
      ]),
    );
  }
}

// ---------------------------------------------------------------- AI
class AiScreen extends StatefulWidget {
  const AiScreen({super.key});
  @override
  State<AiScreen> createState() => _AiScreenState();
}

class _AiScreenState extends State<AiScreen> {
  final input = TextEditingController();
  final scroll = ScrollController();
  final List<Map<String, String>> msgs = [];
  bool busy = false;

  void _down() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (scroll.hasClients) {
          scroll.animateTo(scroll.position.maxScrollExtent,
              duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
        }
      });

  Future<void> send() async {
    final text = input.text.trim();
    if (text.isEmpty || busy) return;
    setState(() {
      msgs.add({'role': 'user', 'content': text});
      busy = true;
      input.clear();
    });
    _down();
    final reply = await askGroq(msgs);
    if (!mounted) return;
    setState(() {
      msgs.add({'role': 'assistant', 'content': reply});
      busy = false;
    });
    _down();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('AI Assistant'), actions: [
        IconButton(
          tooltip: 'Clear chat',
          icon: const Icon(Icons.delete_sweep),
          onPressed: () => setState(msgs.clear),
        ),
      ]),
      body: Column(children: [
        Expanded(
          child: msgs.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      'Ask me about your schedule, tasks, spending or study plan.\n'
                      'I can see your data automatically.',
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              : ListView.builder(
                  controller: scroll,
                  padding: const EdgeInsets.all(12),
                  itemCount: msgs.length,
                  itemBuilder: (_, i) {
                    final m = msgs[i];
                    final user = m['role'] == 'user';
                    return Align(
                      alignment: user ? Alignment.centerRight : Alignment.centerLeft,
                      child: Container(
                        margin: const EdgeInsets.symmetric(vertical: 4),
                        padding: const EdgeInsets.all(12),
                        constraints: BoxConstraints(
                            maxWidth: MediaQuery.of(context).size.width * 0.82),
                        decoration: BoxDecoration(
                          color: user ? scheme.primaryContainer : scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: SelectableText(m['content']!),
                      ),
                    );
                  },
                ),
        ),
        if (busy) const LinearProgressIndicator(),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
            child: Row(children: [
              Expanded(
                child: TextField(
                  controller: input,
                  minLines: 1,
                  maxLines: 4,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => send(),
                  decoration: const InputDecoration(
                    hintText: 'Ask something...',
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filled(onPressed: send, icon: const Icon(Icons.send)),
            ]),
          ),
        ),
      ]),
    );
  }
}
EOF
