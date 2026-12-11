import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_contacts/flutter_contacts.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart' as ph;
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

const String kVersion = String.fromEnvironment('APP_VERSION', defaultValue: 'dev');

final ValueNotifier<ThemeMode> themeNotifier = ValueNotifier(ThemeMode.light);

SharedPreferences? prefs;

bool prefsBool(String key, bool fallback) {
  try {
    return prefs?.getBool(key) ?? fallback;
  } catch (_) {
    return fallback;
  }
}

int prefsInt(String key, int fallback) {
  try {
    return prefs?.getInt(key) ?? fallback;
  } catch (_) {
    return fallback;
  }
}

Future<void> prefsSetBool(String key, bool value) async {
  try {
    await prefs?.setBool(key, value);
  } catch (_) {}
}

Future<void> prefsSetInt(String key, int value) async {
  try {
    await prefs?.setInt(key, value);
  } catch (_) {}
}

/// بيكتب أي خطأ في ملف على الجهاز عشان نعرف سببه لو التطبيق قفل.
Future<void> logError(String message, StackTrace? stack) async {
  try {
    final dir = await getApplicationDocumentsDirectory();
    final file = File('${dir.path}/crash.log');
    final stamp = DateTime.now().toIso8601String();
    await file.writeAsString(
      '[$stamp] version $kVersion\n$message\n${stack ?? ''}\n\n',
      mode: FileMode.append,
      flush: true,
    );
  } catch (_) {}
}

Future<String> readErrorLog() async {
  try {
    final dir = await getApplicationDocumentsDirectory();
    final file = File('${dir.path}/crash.log');
    if (!await file.exists()) return '';
    final text = await file.readAsString();
    return text.length > 4000 ? text.substring(text.length - 4000) : text;
  } catch (_) {
    return '';
  }
}

// ---------------------------------------------------------------- ألوان

const Color kInk = Color(0xFF0F172A);
const Color kBlue = Color(0xFF1D4ED8);
const Color kBlueLight = Color(0xFF93C5FD);
const Color kField = Color(0xFFF1F5F9);
const Color kMuted = Color(0xFF6B7280);
const Color kRed = Color(0xFFB91C1C);
const Color kDarkBg = Color(0xFF0B1220);
const Color kDarkSurface = Color(0xFF111827);
const Color kDarkField = Color(0xFF1F2937);

ThemeData buildTheme(bool dark) {
  final scheme = ColorScheme.fromSeed(
    seedColor: kBlue,
    brightness: dark ? Brightness.dark : Brightness.light,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: dark ? kDarkBg : Colors.white,
    appBarTheme: AppBarTheme(
      backgroundColor: dark ? kDarkSurface : kInk,
      foregroundColor: Colors.white,
      elevation: 0,
      centerTitle: false,
      titleTextStyle: const TextStyle(
        color: Colors.white,
        fontSize: 17,
        fontWeight: FontWeight.bold,
      ),
    ),
    listTileTheme: ListTileThemeData(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12),
    ),
    visualDensity: VisualDensity.compact,
  );
}

// ---------------------------------------------------------------- موديل

class CRow {
  final String contactId;
  final String name;
  final String number;
  final String accountLabel;
  final String accountType;
  final String accountName;
  final Uint8List? photo;

  const CRow({
    required this.contactId,
    required this.name,
    required this.number,
    required this.accountLabel,
    required this.accountType,
    required this.accountName,
    this.photo,
  });

  String get key => '$contactId|$number';
}

class Entry {
  final String? header;
  final CRow? row;
  const Entry.header(this.header) : row = null;
  const Entry.row(this.row) : header = null;
}

String simLabel(String name) {
  final raw = name.trim();
  if (raw.isEmpty) return 'شريحة';
  final lower = raw.toLowerCase();
  final digitsOnly = RegExp(r'^[0-9]+$').hasMatch(raw);
  // ICCID (long number) is what some phones store as the SIM account name.
  if (digitsOnly && raw.length >= 8) return 'شريحة';
  final num = RegExp(r'[0-9]+').firstMatch(raw);
  if (lower.contains('sim') || lower.contains('شريحة')) {
    if (num != null) return 'شريحة ${num.group(0)}';
    return 'شريحة';
  }
  if (digitsOnly) return 'شريحة $raw';
  return 'شريحة · $raw';
}

String accountLabelOf(String type, String name) {
  final t = type.toLowerCase();
  if (t.contains('sim')) return simLabel(name);
  if (t == 'com.google') return name.isEmpty ? 'Google' : 'Google · $name';
  if (t.contains('whatsapp')) return 'WhatsApp';
  if (t.contains('local') || t.contains('device') || t.contains('phone')) {
    return 'الجهاز';
  }
  if (t.contains('exchange') || t.contains('outlook') || t.contains('eas')) {
    return name.isEmpty ? 'Exchange' : 'Exchange · $name';
  }
  return name.isEmpty ? type : name;
}

String? duplicateKey(String number) {
  final digits = number.replaceAll(RegExp(r'[^0-9]'), '');
  if (digits.length >= 9) return digits.substring(digits.length - 9);
  if (digits.length >= 7) return digits;
  return null;
}

List<CRow> buildRowsFromJson(List<dynamic> raw) {
  final rows = <CRow>[];
  for (final item in raw) {
    final map = item as Map;
    final id = (map['id'] as String?) ?? '';
    if (id.isEmpty) continue;
    final name = ((map['displayName'] as String?) ?? '').trim();
    final accounts = ((map['metadata'] as Map?)?['accounts'] as List?) ?? const [];
    String label = 'الجهاز';
    String type = '';
    String accName = '';
    if (accounts.isNotEmpty) {
      final a = accounts.first as Map;
      type = (a['type'] as String?) ?? '';
      accName = (a['name'] as String?) ?? '';
      label = accountLabelOf(type, accName);
    }
    final phones = (map['phones'] as List?) ?? const [];
    Uint8List? photo;
    final photoMap = map['photo'] as Map?;
    if (photoMap != null) {
      final thumb = photoMap['thumbnail'] as String?;
      if (thumb != null && thumb.isNotEmpty) {
        try {
          photo = base64Decode(thumb);
        } catch (_) {}
      }
    }
    if (phones.isEmpty) {
      rows.add(CRow(
        contactId: id,
        name: name.isEmpty ? 'بدون اسم' : name,
        number: '',
        accountLabel: label,
        accountType: type,
        accountName: accName,
        photo: photo,
      ));
      continue;
    }
    for (final p in phones) {
      final number = ((p as Map)['number'] as String?) ?? '';
      rows.add(CRow(
        contactId: id,
        name: name.isEmpty ? 'بدون اسم' : name,
        number: number,
        accountLabel: label,
        accountType: type,
        accountName: accName,
        photo: photo,
      ));
    }
  }
  rows.sort((a, b) {
    final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
    if (byName != 0) return byName;
    return a.number.compareTo(b.number);
  });
  return rows;
}

String groupLetter(String name) {
  if (name.trim().isEmpty) return '#';
  final first = name.trim().characters.first;
  const map = {
    'أ': 'ا',
    'إ': 'ا',
    'آ': 'ا',
    'ٱ': 'ا',
    'ة': 'ه',
    'ى': 'ي',
    'ئ': 'ي',
    'ؤ': 'و',
  };
  final normalized = map[first] ?? first;
  return RegExp(r'[A-Za-z\u0600-\u06FF]').hasMatch(normalized) ? normalized : '#';
}

// ---------------------------------------------------------------- تحديث

class UpdateInfo {
  final String version;
  final String apkUrl;
  const UpdateInfo(this.version, this.apkUrl);
}

bool _isNewer(String latest, String current) {
  final a = latest.split('.').where((e) => e.isNotEmpty).map(int.tryParse).toList();
  final b = current.split('.').where((e) => e.isNotEmpty).map(int.tryParse).toList();
  for (var i = 0; i < 4; i++) {
    final x = i < a.length ? (a[i] ?? 0) : 0;
    final y = i < b.length ? (b[i] ?? 0) : 0;
    if (x != y) return x > y;
  }
  return false;
}

// ---------------------------------------------------------------- الشرائح

class SimInfo {
  final int slot;
  final String displayName;
  final String carrier;
  final String? iccId;
  final String? number;

  const SimInfo({
    required this.slot,
    this.displayName = '',
    this.carrier = '',
    this.iccId,
    this.number,
  });
}

const MethodChannel kSimChannel = MethodChannel('a2r/sim_info');

String _clean(dynamic value) => ((value as String?) ?? '').trim();

Future<List<SimInfo>> loadSims() async {
  try {
    final status = await ph.Permission.phone.request();
    if (!status.isGranted && !status.isLimited) return const [];
  } catch (_) {
    return const [];
  }
  try {
    final list = await kSimChannel.invokeMethod<List>('list');
    if (list == null) return const [];
    final sims = <SimInfo>[];
    for (final item in list) {
      if (item is! Map) continue;
      final icc = _clean(item['iccId']);
      sims.add(SimInfo(
        slot: (item['slot'] as num?)?.toInt() ?? sims.length,
        displayName: _clean(item['displayName']),
        carrier: _clean(item['carrierName']),
        iccId: icc.isEmpty ? null : icc,
        number: _clean(item['number']),
      ));
    }
    sims.sort((a, b) => a.slot.compareTo(b.slot));
    return sims;
  } catch (_) {
    return const [];
  }
}

/// رقم الشريحة (slot) زي «SIM 1» و«SIM 2»، وبيتضاف الاسم لو المستخدم سمّى الشريحة.
String simTitle(SimInfo sim, int index) {
  final slot = sim.slot >= 0 ? sim.slot + 1 : index + 1;
  final custom = sim.displayName;
  if (custom.isNotEmpty && custom.toLowerCase() != sim.carrier.toLowerCase()) {
    return 'SIM $slot · $custom';
  }
  return 'SIM $slot';
}


Future<UpdateInfo?> checkForUpdate(String current) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final request = await client.getUrl(Uri.parse(
        'https://api.github.com/repos/mra2r2/A2R-Contacts/releases/latest'));
    request.headers.set('User-Agent', 'A2R-Contacts');
    request.headers.set('Accept', 'application/vnd.github+json');
    final response = await request.close();
    if (response.statusCode != 200) return null;
    final body = await response.transform(utf8.decoder).join();
    final map = jsonDecode(body) as Map<String, dynamic>;
    final tag = (map['tag_name'] as String? ?? '').trim();
    if (tag.isEmpty) return null;
    final assets = (map['assets'] as List?) ?? const [];
    String? apk;
    for (final asset in assets) {
      final item = asset as Map;
      final name = (item['name'] as String? ?? '');
      if (name.toLowerCase().endsWith('.apk')) {
        apk = item['browser_download_url'] as String?;
        break;
      }
    }
    if (apk == null) return null;
    final latest = tag.replaceAll(RegExp(r'[^0-9.]'), '');
    if (_isNewer(latest, current)) return UpdateInfo(tag, apk);
    return null;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

// ---------------------------------------------------------------- التطبيق

void main() {
  WidgetsFlutterBinding.ensureInitialized();

  FlutterError.onError = (details) {
    logError(details.exceptionAsString(), details.stack);
    FlutterError.presentError(details);
  };

  WidgetsBinding.instance.platformDispatcher.onError = (error, stack) {
    logError(error.toString(), stack);
    return true;
  };

  ErrorWidget.builder = (details) => Material(
        color: const Color(0xFF111827),
        child: Directionality(
          textDirection: TextDirection.rtl,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'حصل خطأ في الشاشة: ${details.exceptionAsString()}',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
            ),
          ),
        ),
      );

  runZonedGuarded(() async {
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (e, s) {
      logError('prefs: $e', s);
    }
    themeNotifier.value =
        prefsBool('dark', false) ? ThemeMode.dark : ThemeMode.light;
    runApp(const A2RApp());
  }, (error, stack) {
    logError(error.toString(), stack);
    runApp(const A2RApp());
  });
}

class A2RApp extends StatelessWidget {
  const A2RApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: themeNotifier,
      builder: (context, mode, _) {
        return MaterialApp(
          title: 'A2R Contacts',
          debugShowCheckedModeBanner: false,
          theme: buildTheme(false),
          darkTheme: buildTheme(true),
          themeMode: mode,
          builder: (context, child) {
            return Directionality(
              textDirection: TextDirection.rtl,
              child: child ?? const SizedBox.shrink(),
            );
          },
          home: const HomePage(),
        );
      },
    );
  }
}

// ---------------------------------------------------------------- الرئيسية

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  List<CRow> _all = [];
  List<CRow> _shown = [];
  List<Entry> _entries = [];
  final Set<String> _selected = {};
  Map<String, int> _duplicates = {};
  final TextEditingController _searchCtrl = TextEditingController();
  String? _accountFilter;
  bool _dupOnly = false;
  int _sortMode = 0;
  bool _loading = false;
  bool _loadedOnce = false;
  String _status = '';
  List<CRow> _lastDeleted = [];
  UpdateInfo? _update;
  String? _lastBackup;
  bool _busy = false;
  List<SimInfo> _sims = const [];
  bool _simNeedsPermission = false;
  bool _moving = false;
  int _moveDone = 0;
  int _moveTotal = 0;

  bool get _dark => themeNotifier.value == ThemeMode.dark;

  @override
  void initState() {
    super.initState();
    _sortMode = prefsInt('sort', 0);
    _searchCtrl.addListener(_applyFilter);
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<bool> _ensurePermission() async {
    final status =
        await FlutterContacts.permissions.request(PermissionType.readWrite);
    return status == PermissionStatus.granted;
  }

  Future<void> _start() async {
    if (_loadedOnce) {
      await _load(showSpinner: false);
      return;
    }
    unawaited(_checkUpdate());
    final ok = await _ensurePermission();
    if (!ok) {
      if (!mounted) return;
      setState(() => _status = 'من غير إذن جهات الاتصال مش هينفع نعرض حاجة.');
      return;
    }
    await _load();
  }

  Future<void> _checkUpdate() async {
    final info = await checkForUpdate(kVersion);
    if (!mounted || info == null) return;
    setState(() => _update = info);
  }

  Future<void> _load({bool showSpinner = true}) async {
    if (_loading) return;
    setState(() {
      _loading = true;
      if (showSpinner) _status = 'بيقرا الأسماء...';
    });
    try {
      final contacts = await FlutterContacts.getAll(properties: {
        ContactProperty.name,
        ContactProperty.phone,
        ContactProperty.photoThumbnail,
      });
      final raw = contacts.map((c) => c.toJson()).toList();
      var rows = await compute(buildRowsFromJson, raw);
      final hasSim =
          rows.any((r) => r.accountType.toLowerCase().contains('sim'));
      if (hasSim) {
        if (_sims.isEmpty) _sims = await loadSims();
        _simNeedsPermission = _sims.isEmpty;
        if (_sims.isNotEmpty) rows = rows.map(_withSimLabel).toList();
      }
      if (!mounted) return;
      final counts = <String, int>{};
      for (final row in rows) {
        final key = duplicateKey(row.number);
        if (key == null) continue;
        counts[key] = (counts[key] ?? 0) + 1;
      }
      final keys = rows.map((r) => r.key).toSet();
      setState(() {
        _all = rows;
        _duplicates = counts;
        _selected.retainAll(keys);
        _loadedOnce = true;
        _loading = false;
        if (rows.isEmpty) {
          _status = 'مفيش جهات اتصال على الجهاز.';
        } else {
          _status = _simNeedsPermission
              ? 'الأسماء اللي على الشريحة ظاهرة، ومحتاج إذن الهاتف عشان يعرف رقم الشريحة'
              : 'اضغط على أي اسم للخيارات · علّم من المربع عشان تحدد';
        }
        _applyFilter();
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _status = 'حصل خطأ في قراءة جهات الاتصال: $e';
      });
    }
  }

  void _applyFilter() {
    final query = _searchCtrl.text.trim();
    var list = _all;
    if (_accountFilter != null) {
      list = list.where((r) => r.accountLabel == _accountFilter).toList();
    }
    if (_dupOnly) {
      list = list
          .where((r) => (_duplicates[duplicateKey(r.number)] ?? 0) > 1)
          .toList();
    }
    if (query.isNotEmpty) {
      final lower = query.toLowerCase();
      final digits = query.replaceAll(RegExp(r'[^0-9]'), '');
      list = list.where((r) {
        if (r.name.toLowerCase().contains(lower)) return true;
        if (digits.length >= 7) {
          final key = duplicateKey(r.number);
          return key != null &&
              key.contains(digits.substring(digits.length >= 9 ? digits.length - 9 : 0));
        }
        if (digits.isEmpty) return false;
        return r.number.replaceAll(RegExp(r'[^0-9]'), '').contains(digits);
      }).toList();
    }
    if (_sortMode == 2) {
      list = [...list]..sort((a, b) {
          final byAcc = a.accountLabel.compareTo(b.accountLabel);
          if (byAcc != 0) return byAcc;
          return a.name.compareTo(b.name);
        });
    }
    final entries = <Entry>[];
    if (_sortMode == 0) {
      for (final row in list) {
        entries.add(Entry.row(row));
      }
    } else {
      String last = '';
      for (final row in list) {
        final label =
            _sortMode == 2 ? row.accountLabel : groupLetter(_title(row));
        if (label != last) {
          entries.add(Entry.header(label));
          last = label;
        }
        entries.add(Entry.row(row));
      }
    }
    setState(() {
      _shown = list;
      _entries = entries;
    });
  }

  void _toggle(CRow row) {
    setState(() {
      if (!_selected.remove(row.key)) _selected.add(row.key);
    });
  }

  void _toggleAllFiltered() {
    final allSelected =
        _shown.isNotEmpty && _shown.every((r) => _selected.contains(r.key));
    setState(() {
      if (allSelected) {
        for (final row in _shown) {
          _selected.remove(row.key);
        }
      } else {
        for (final row in _shown) {
          _selected.add(row.key);
        }
      }
    });
  }

  List<CRow> get _selectedRows =>
      _all.where((r) => _selected.contains(r.key)).toList();

  // -------------------------------------------------------- النسخ الاحتياطي

  String _vcard(List<CRow> rows) {
    String esc(String v) => v
        .replaceAll('\\', '\\\\')
        .replaceAll(';', '\\;')
        .replaceAll(',', '\\,')
        .replaceAll('\n', '\\n');
    final buffer = StringBuffer();
    for (final row in rows) {
      buffer.writeln('BEGIN:VCARD');
      buffer.writeln('VERSION:3.0');
      buffer.writeln('N:${esc(_unnamed(row) ? '' : row.name)};;;;');
      buffer.writeln(
          'FN:${esc(_unnamed(row) ? row.number : row.name)}');
      if (row.number.isNotEmpty) {
        buffer.writeln('TEL;TYPE=CELL:${esc(row.number)}');
      }
      buffer.writeln('NOTE:${esc('الحساب: ${row.accountLabel}')}');
      buffer.writeln('END:VCARD');
    }
    return buffer.toString();
  }

  Future<String?> _saveBackup(List<CRow> rows) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final stamp = DateTime.now()
          .toIso8601String()
          .replaceAll(':', '')
          .replaceAll('-', '')
          .split('.')
          .first;
      final file = File('${dir.path}/A2R-Contacts-$stamp.vcf');
      await file.writeAsString(_vcard(rows), encoding: utf8);
      return file.path;
    } catch (e) {
      return null;
    }
  }

  Future<void> _shareBackup(String path) async {
    try {
      await Share.shareXFiles([XFile(path)], text: 'نسخة جهات الاتصال');
    } catch (_) {}
  }

  // -------------------------------------------------------- الحذف والتراجع

  Future<void> _confirmDelete() async {
    final rows = _selectedRows;
    if (rows.isEmpty) {
      setState(() => _status = 'علّم على الأرقام الأول.');
      return;
    }
    final contacts = rows.map((r) => r.contactId).toSet().length;
    final extra = contacts < rows.length
        ? ' أي رقم تاني على نفس الجهة هيتحذف معاها.'
        : '';
    final dark = _dark;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('حذف ${rows.length} رقم'),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'هيتحذف ${rows.length} رقم من $contacts جهة اتصال.$extra\n'
                'هتتعمل نسخة vCard قبل الحذف، وتقدر ترجعهم بزرار تراجع.',
                style: TextStyle(
                  fontSize: 12,
                  color: dark ? const Color(0xFF9CA3AF) : kMuted,
                ),
              ),
              const SizedBox(height: 10),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: rows.length,
                  itemBuilder: (context, index) {
                    final row = rows[index];
                    return Container(
                      margin: const EdgeInsets.only(bottom: 6),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        color: dark ? kDarkBg : const Color(0xFFF8FAFC),
                        border: Border.all(
                            color: dark
                                ? const Color(0xFF1F2937)
                                : const Color(0xFFE8EDF5)),
                      ),
                      child: Text(
                        _describe(row),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: dark ? Colors.white : const Color(0xFF111827),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('إلغاء'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('احذف', style: TextStyle(color: kRed)),
          ),
        ],
      ),
    );
    if (ok == true) await _doDelete(rows);
  }

  Future<void> _doDelete(List<CRow> rows) async {
    setState(() {
      _busy = true;
      _status = 'بيعمل نسخة وبيمسح...';
    });
    final backup = await _saveBackup(rows);
    if (backup == null) {
      setState(() {
        _busy = false;
        _status = 'مفيش حاجة اتمسحت: مش قادر أعمل النسخة الاحتياطية.';
      });
      return;
    }
    try {
      final ids = rows.map((r) => r.contactId).toSet().toList();
      await FlutterContacts.deleteAll(ids);
      if (!mounted) return;
      setState(() {
        _lastDeleted = rows;
        _lastBackup = backup;
        _selected.clear();
        _busy = false;
        _status = 'اتحذف ${ids.length} جهة اتصال · النسخة: $backup';
      });
      await _load(showSpinner: false);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = 'حصل خطأ في الحذف: $e';
      });
    }
  }

  Future<void> _undoDelete() async {
    final rows = _lastDeleted;
    if (rows.isEmpty) return;
    setState(() {
      _busy = true;
      _status = 'بيرجع الأسماء...';
    });
    var restored = 0;
    var failed = 0;
    final grouped = <String, List<CRow>>{};
    for (final row in rows) {
      grouped.putIfAbsent(row.contactId, () => []).add(row);
    }
    for (final group in grouped.values) {
      final first = group.first;
      final contact = Contact(
        name: Name(first: first.name),
        phones: [
          for (final row in group)
            if (row.number.isNotEmpty) Phone(number: row.number),
        ],
      );
      try {
        Account? account;
        if (first.accountType.isNotEmpty) {
          account = Account(
            id: '',
            name: first.accountName,
            type: first.accountType,
          );
        }
        await FlutterContacts.create(contact, account: account);
        restored++;
      } catch (_) {
        failed++;
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _lastDeleted = [];
      _status = 'رجع $restored جهة اتصال${failed > 0 ? ' · فشل $failed' : ''}';
    });
    await _load(showSpinner: false);
  }

  Future<void> _deleteDuplicates() async {
    final groups = <String, List<CRow>>{};
    for (final row in _all) {
      final key = duplicateKey(row.number);
      if (key == null) continue;
      groups.putIfAbsent(key, () => []).add(row);
    }
    final victims = <CRow>[];
    final seenContacts = <String>{};
    for (final group in groups.values) {
      if (group.length < 2) continue;
      group.sort((a, b) => _rank(a.accountType).compareTo(_rank(b.accountType)));
      for (final row in group.skip(1)) {
        if (seenContacts.add(row.contactId)) victims.add(row);
      }
    }
    if (victims.isEmpty) {
      setState(() => _status = 'مفيش أرقام مكررة.');
      return;
    }
    final dark = _dark;
    final pairs = <List<CRow>>[];
    for (final group in groups.values) {
      if (group.length < 2) continue;
      final keep = group.first;
      for (final victim in group.skip(1)) {
        if (victims.contains(victim)) pairs.add([victim, keep]);
      }
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('حذف ${victims.length} مكرر'),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'كل واحدة هتتحذف وجنبها اللي هيفضل. مش هيتحذف حاجة قبل ما تدوس احذف.',
                style: TextStyle(
                  fontSize: 12,
                  color: dark ? const Color(0xFF9CA3AF) : kMuted,
                ),
              ),
              const SizedBox(height: 10),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: pairs.length,
                  itemBuilder: (context, index) => _duplicateCard(pairs[index]),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('إلغاء'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text('احذف ${victims.length}',
                style: const TextStyle(color: kRed)),
          ),
        ],
      ),
    );
    if (ok == true) await _doDelete(victims);
  }

  Widget _duplicateCard(List<CRow> pair) {
    final dark = _dark;
    final victim = pair[0];
    final keep = pair[1];
    Widget line(String label, CRow row, Color color) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label,
              style: TextStyle(
                  fontSize: 10.5, fontWeight: FontWeight.w700, color: color)),
          const SizedBox(height: 2),
          Text(
            _describe(row),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              color: dark ? Colors.white : const Color(0xFF111827),
            ),
          ),
        ],
      );
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        color: dark ? kDarkBg : const Color(0xFFF8FAFC),
        border: Border.all(
            color: dark ? const Color(0xFF1F2937) : const Color(0xFFE8EDF5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          line('هيتشال', victim, dark ? const Color(0xFFFCA5A5) : kRed),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Divider(
                height: 1,
                color: dark ? const Color(0xFF1F2937) : const Color(0xFFE8EDF5)),
          ),
          line('هيفضل', keep, dark ? const Color(0xFF86EFAC) : const Color(0xFF15803D)),
        ],
      ),
    );
  }

  int _rank(String type) {
    final t = type.toLowerCase();
    if (t.contains('sim')) return 2;
    if (t == 'com.google') return 0;
    if (t.isEmpty) return 1;
    return 1;
  }

  // -------------------------------------------------------- خيارات السطر

  Future<Contact?> _fetchFull(String id) async {
    return FlutterContacts.get(
      id,
      properties: {
        ContactProperty.name,
        ContactProperty.phone,
        ContactProperty.photoFullRes,
      },
    );
  }

  Future<void> _showActions(CRow row) async {
    final items = <String>[
      'اتصال',
      'رسالة',
      'واتساب',
      'نسخ الرقم',
      'تعديل الاسم',
      'صورة',
      'نقل لحساب تاني',
    ];
    final which = await showDialog<int>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text('${_title(row)}\n${row.number} · ${row.accountLabel}'),
        children: [
          for (var i = 0; i < items.length; i++)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, i),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(items[i]),
              ),
            ),
        ],
      ),
    );
    if (which == null) return;
    switch (which) {
      case 0:
        await _call(row.number);
      case 1:
        await _sms(row.number);
      case 2:
        await _whatsapp(row.number);
      case 3:
        await _copy(row.number);
      case 4:
        await _rename(row);
      case 5:
        await _photo(row);
      case 6:
        await _move(row);
    }
  }

  Future<void> _call(String number) async {
    if (number.isEmpty) return;
    final status = await ph.Permission.phone.request();
    if (status.isGranted) {
      try {
        final intent = AndroidIntent(
          action: 'android.intent.action.CALL',
          data: 'tel:$number',
        );
        await intent.launch();
        return;
      } catch (_) {}
    }
    await _dial(number);
  }

  Future<void> _dial(String number) async {
    final uri = Uri.parse('tel:$number');
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      setState(() => _status = 'مش لاقي تطبيق اتصال على الجهاز.');
    }
  }

  Future<void> _sms(String number) async {
    if (number.isEmpty) return;
    final uri = Uri.parse('sms:$number');
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      setState(() => _status = 'مش لاقي تطبيق رسايل.');
    }
  }

  Future<void> _whatsapp(String number) async {
    if (number.isEmpty) return;
    final uri = Uri.parse('https://wa.me/${_international(number)}');
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      setState(() => _status = 'واتساب مش متسطب.');
    }
  }

  String _international(String number) {
    final trimmed = number.trim();
    final digits = trimmed.replaceAll(RegExp(r'[^0-9]'), '');
    if (trimmed.startsWith('+')) return digits;
    if (digits.startsWith('00')) return digits.substring(2);
    if (digits.startsWith('0')) return '20${digits.substring(1)}';
    return digits;
  }

  Future<void> _copy(String number) async {
    await Clipboard.setData(ClipboardData(text: number));
    setState(() => _status = 'اتنسخ الرقم: $number');
  }

  Future<void> _rename(CRow row) async {
    final controller = TextEditingController(
      text: row.name == 'بدون اسم' ? '' : row.name,
    );
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('تعديل الاسم'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('هيتغير على: ${row.accountLabel}',
                style: const TextStyle(fontSize: 12, color: kMuted)),
            const SizedBox(height: 8),
            TextField(controller: controller, autofocus: true),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('إلغاء'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('حفظ'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    setState(() => _status = 'بيعدل الاسم...');
    try {
      final contact = await _fetchFull(row.contactId);
      if (contact == null) throw 'الجهة مش موجودة';
      await FlutterContacts.update(contact.copyWith(name: Name(first: name)));
      setState(() => _status = 'اتغير الاسم لـ $name');
      await _load(showSpinner: false);
    } catch (e) {
      setState(() => _status = 'مش عارف يعدل الاسم: $e');
    }
  }

  Future<void> _moveSelected() async {
    final rows = _selectedRows;
    if (rows.isEmpty) {
      setState(() => _status = 'علّم على الأسماء الأول.');
      return;
    }
    setState(() => _status = 'بيجيب الحسابات...');
    List<Account> accounts = [];
    try {
      accounts = await FlutterContacts.accounts.getAll();
    } catch (_) {}
    if (!mounted) return;
    final options = accounts
        .where((a) => !a.type.toLowerCase().contains('sim'))
        .where((a) => !rows.every(
            (r) => r.accountLabel == accountLabelOf(a.type, a.name)))
        .toList();
    setState(() => _status = '');
    if (options.isEmpty) {
      setState(() => _status = 'مفيش حساب تاني ينفع النقل عليه.');
      return;
    }
    final contacts = rows.map((r) => r.contactId).toSet().toList();
    final picked = await showDialog<Account>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text('نقل ${rows.length} رقم'),
        children: [
          for (final account in options)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, account),
              child: Text(
                  'نقل إلى ${accountLabelOf(account.type, account.name)}'),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    final target = accountLabelOf(picked.type, picked.name);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('تأكيد النقل'),
        content: Text(
            'هيتنقل ${rows.length} رقم من ${contacts.length} جهة اتصال إلى «$target».\n'
            'هتتعمل نسخة vCard قبل النقل، والاسم والصورة والأرقام هيفضلوا زي ما هما.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('إلغاء'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('انقل'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() {
      _busy = true;
      _moving = true;
      _moveDone = 0;
      _moveTotal = contacts.length;
      _status = 'بيعمل نسخة وبينقل...';
    });
    final backup = await _saveBackup(rows);
    if (backup == null) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _moving = false;
        _status = 'مفيش حاجة اتنقلت: مش قادر أعمل النسخة الاحتياطية.';
      });
      return;
    }
    var done = 0;
    var failed = 0;
    for (final id in contacts) {
      final row = rows.firstWhere((r) => r.contactId == id);
      try {
        final contact = await _fetchFull(id);
        if (contact == null) throw 'الجهة مش موجودة';
        final phones = contact.phones.isNotEmpty
            ? contact.phones
            : (row.number.isEmpty
                ? <Phone>[]
                : [Phone(number: row.number)]);
        await FlutterContacts.create(
          Contact(
            name: contact.name ?? Name(first: _title(row)),
            phones: phones,
            photo: contact.photo,
          ),
          account: picked,
        );
        await FlutterContacts.delete(id);
        done++;
      } catch (_) {
        failed++;
      }
      if (!mounted) return;
      setState(() {
        _moveDone = done + failed;
        _status = 'بينقل $_moveDone من ${contacts.length}';
      });
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _moving = false;
      _selected.clear();
      _status = 'اتنقل $done جهة اتصال على «$target»'
          '${failed > 0 ? ' · فشل $failed' : ''} · النسخة: $backup';
    });
    await _load(showSpinner: false);
  }

  Future<void> _photo(CRow row) async {
    final source = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text('صورة لـ ${_title(row)}'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 'gallery'),
            child: const Text('من المعرض'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 'camera'),
            child: const Text('من الكاميرا'),
          ),
        ],
      ),
    );
    if (source == null) return;
    try {
      final picked = await ImagePicker().pickImage(
        source: source == 'camera' ? ImageSource.camera : ImageSource.gallery,
        maxWidth: 720,
        maxHeight: 720,
        imageQuality: 90,
      );
      if (picked == null) return;
      setState(() => _status = 'بيحط الصورة...');
      final bytes = await picked.readAsBytes();
      final contact = await _fetchFull(row.contactId);
      if (contact == null) throw 'الجهة مش موجودة';
      await FlutterContacts.update(
        contact.copyWith(photo: Photo(fullSize: Uint8List.fromList(bytes))),
      );
      setState(() => _status = 'اتحطت الصورة على ${_title(row)}');
      await _load(showSpinner: false);
    } catch (e) {
      setState(() => _status = 'مش عارف يحط الصورة: $e');
    }
  }

  Future<void> _move(CRow row) async {
    setState(() => _status = 'بيجيب الحسابات...');
    List<Account> accounts = [];
    try {
      accounts = await FlutterContacts.accounts.getAll();
    } catch (_) {}
    final options = accounts
        .where((a) => !a.type.toLowerCase().contains('sim'))
        .where((a) => accountLabelOf(a.type, a.name) != row.accountLabel)
        .toList();
    if (!mounted) return;
    setState(() => _status = '');
    if (options.isEmpty) {
      setState(() => _status = 'مفيش حساب تاني ينفع النقل عليه.');
      return;
    }
    final picked = await showDialog<Account>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(_describe(row)),
        children: [
          for (final account in options)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, account),
              child: Text('نقل إلى ${accountLabelOf(account.type, account.name)}'),
            ),
        ],
      ),
    );
    if (picked == null) return;
    setState(() => _status = 'بينقل...');
    try {
      final backup = await _saveBackup([row]);
      if (backup == null) throw 'مش قادر أعمل النسخة الاحتياطية';
      final contact = await _fetchFull(row.contactId);
      if (contact == null) throw 'الجهة مش موجودة';
      final moved = Contact(
        name: contact.name ?? Name(first: _title(row)),
        phones: contact.phones.isEmpty
            ? [Phone(number: row.number)]
            : contact.phones,
        photo: contact.photo,
      );
      await FlutterContacts.create(moved, account: picked);
      await FlutterContacts.delete(row.contactId);
      setState(() => _status =
          'اتنقل على ${accountLabelOf(picked.type, picked.name)} · النسخة: $backup');
      await _load(showSpinner: false);
    } catch (e) {
      setState(() => _status = 'مش عارف ينقل: $e');
    }
  }

  Future<void> _backupAll() async {
    if (_all.isEmpty) {
      setState(() => _status = 'مفيش أسماء تعملها نسخة.');
      return;
    }
    setState(() => _status = 'بيعمل نسخة...');
    final path = await _saveBackup(_all);
    if (path == null) {
      setState(() => _status = 'مش قادر يعمل النسخة.');
      return;
    }
    setState(() => _status = 'النسخة: $path (${_all.length} اسم)');
    await _shareBackup(path);
  }

  Future<void> _showSort() async {
    final which = await showDialog<int>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('الترتيب'),
        children: [
          for (var i = 0; i < 3; i++)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, i),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(
                  const ['بالاسم', 'بالاسم مع تجميع بالحروف', 'بالحساب'][i],
                  style: TextStyle(
                    fontWeight:
                        _sortMode == i ? FontWeight.bold : FontWeight.normal,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
    if (which == null) return;
    setState(() => _sortMode = which);
    await prefsSetInt('sort', which);
    _applyFilter();
  }

  Future<void> _toggleDark() async {
    final dark = !_dark;
    themeNotifier.value = dark ? ThemeMode.dark : ThemeMode.light;
    await prefsSetBool('dark', dark);
  }

  Future<void> _showMenu() async {
    final which = await showDialog<int>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text('A2R Contacts $kVersion'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 0),
            child: const Text('نسخة احتياطية لكل الأسماء'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 1),
            child: const Text('ترتيب وتجميع'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 2),
            child: const Text('حذف المكرر كله'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 3),
            child: Text(_dark ? 'وضع نهاري' : 'وضع ليلي'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 4),
            child: const Text('سجل الأخطاء'),
          ),
        ],
      ),
    );
    switch (which) {
      case 0:
        await _backupAll();
      case 1:
        await _showSort();
      case 2:
        await _deleteDuplicates();
      case 3:
        await _toggleDark();
      case 4:
        await _showErrorLog();
    }
  }

  Future<void> _showErrorLog() async {
    final log = await readErrorLog();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('سجل الأخطاء'),
        content: SingleChildScrollView(
          child: Text(log.isEmpty ? 'مفيش أخطاء مسجلة.' : log,
              style: const TextStyle(fontSize: 11)),
        ),
        actions: [
          if (log.isNotEmpty)
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: log));
              },
              child: const Text('انسخ'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('تم'),
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------- الواجهة

  List<String> get _accountChips {
    final counts = <String, int>{};
    for (final row in _all) {
      counts[row.accountLabel] = (counts[row.accountLabel] ?? 0) + 1;
    }
    return counts.entries.map((e) => '${e.key} (${e.value})').toList();
  }

  Widget _chip(String label, bool active, VoidCallback onTap) {
    final dark = _dark;
    return Padding(
      padding: const EdgeInsets.only(left: 6),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: active
                ? (dark ? const Color(0xFF1E3A8A) : const Color(0xFFE8EFFD))
                : (dark ? kDarkField : kField),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: active ? (dark ? kBlueLight : kBlue) : kMuted,
            ),
          ),
        ),
      ),
    );
  }

  static const List<Color> _avatarColors = [
    Color(0xFF1D4ED8),
    Color(0xFF0F766E),
    Color(0xFFB45309),
    Color(0xFF7C3AED),
    Color(0xFFBE123C),
    Color(0xFF0369A1),
    Color(0xFF4D7C0F),
  ];

  Color _avatarColor(String name) {
    if (name.isEmpty) return _avatarColors.first;
    var hash = 0;
    for (final unit in name.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    return _avatarColors[hash % _avatarColors.length];
  }

  Color _accountColor(String type) {
    final t = type.toLowerCase();
    if (t.contains('sim')) return const Color(0xFFB45309);
    if (t == 'com.google') return const Color(0xFF1D4ED8);
    if (t.contains('whatsapp')) return const Color(0xFF15803D);
    if (t.isEmpty || t.contains('local') || t.contains('device')) {
      return const Color(0xFF475569);
    }
    return const Color(0xFF7C3AED);
  }

  Widget _avatar(CRow row) {
    final dark = _dark;
    if (row.photo != null && row.photo!.isNotEmpty) {
      return CircleAvatar(radius: 21, backgroundImage: MemoryImage(row.photo!));
    }
    final letter = _unnamed(row)
        ? '#'
        : row.name.trim().characters.first;
    final color = _avatarColor(_title(row));
    return CircleAvatar(
      radius: 21,
      backgroundColor: color.withValues(alpha: dark ? 0.32 : 0.14),
      child: Text(
        letter,
        style: TextStyle(
          fontSize: 16,
          fontWeight: FontWeight.bold,
          color: dark ? Color.lerp(color, Colors.white, 0.45) : color,
        ),
      ),
    );
  }

  Widget _accountChip(CRow row) {
    final dark = _dark;
    final base = _accountColor(row.accountType);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: base.withValues(alpha: dark ? 0.24 : 0.10),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        row.accountLabel,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: dark ? Color.lerp(base, Colors.white, 0.55) : base,
        ),
      ),
    );
  }

  String _simLabelOf(CRow row) {
    if (_sims.isEmpty) return row.accountLabel;
    final account = row.accountName.trim();
    for (var i = 0; i < _sims.length; i++) {
      final icc = _sims[i].iccId;
      if (icc != null && account.isNotEmpty && account.contains(icc)) {
        return simTitle(_sims[i], i);
      }
    }
    final match = RegExp(r'[0-9]+').firstMatch(account);
    final wanted = match == null ? null : int.tryParse(match.group(0)!);
    if (wanted != null) {
      for (var i = 0; i < _sims.length; i++) {
        final slot = _sims[i].slot >= 0 ? _sims[i].slot + 1 : i + 1;
        if (slot == wanted) return simTitle(_sims[i], i);
      }
    }
    if (_sims.length == 1) return simTitle(_sims[0], 0);
    return row.accountLabel;
  }

  CRow _withSimLabel(CRow row) {
    if (!row.accountType.toLowerCase().contains('sim')) return row;
    final label = _simLabelOf(row);
    if (label == row.accountLabel) return row;
    return CRow(
      contactId: row.contactId,
      name: row.name,
      number: row.number,
      accountLabel: label,
      accountType: row.accountType,
      accountName: row.accountName,
      photo: row.photo,
    );
  }

  bool _unnamed(CRow row) {
    final name = row.name.trim();
    return name.isEmpty || name == 'بدون اسم';
  }

  String _title(CRow row) {
    if (!_unnamed(row)) return row.name;
    return row.number.isNotEmpty ? row.number : 'بدون اسم';
  }

  String _describe(CRow row) {
    final number = row.number.isEmpty ? 'بدون رقم' : row.number;
    if (_unnamed(row)) return 'بدون اسم · $number · ${row.accountLabel}';
    return '${row.name} · ${row.accountLabel} · $number';
  }

  Widget _buildEntry(Entry entry) {
    final dark = _dark;
    if (entry.header != null) {
      return Container(
        width: double.infinity,
        color: dark ? kDarkBg : const Color(0xFFF8FAFC),
        padding: const EdgeInsets.fromLTRB(20, 10, 20, 4),
        child: Text(
          entry.header!,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.bold,
            color: dark ? kBlueLight : kBlue,
          ),
        ),
      );
    }
    final row = entry.row!;
    final selected = _selected.contains(row.key);
    final isDuplicate = (_duplicates[duplicateKey(row.number)] ?? 0) > 1;
    final borderColor = selected
        ? (dark ? kBlueLight : kBlue)
        : (dark ? const Color(0xFF1F2937) : const Color(0xFFE8EDF5));
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 3, 10, 3),
      child: Material(
        color: selected
            ? (dark ? const Color(0xFF16233F) : const Color(0xFFF5F8FF))
            : (dark ? kDarkSurface : Colors.white),
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () => _showActions(row),
          onLongPress: () => _toggle(row),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: borderColor, width: selected ? 1.4 : 1),
            ),
            padding: const EdgeInsets.fromLTRB(10, 9, 4, 9),
            child: Row(
              children: [
                _avatar(row),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _title(row),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                                color: dark
                                    ? Colors.white
                                    : const Color(0xFF111827),
                              ),
                            ),
                          ),
                          if (isDuplicate)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: dark
                                    ? const Color(0xFF4C1D1D)
                                    : const Color(0xFFFEE2E2),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                'مكرر',
                                style: TextStyle(
                                  fontSize: 10,
                                  color: dark
                                      ? const Color(0xFFFCA5A5)
                                      : kRed,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (!_unnamed(row) && row.number.isNotEmpty)
                            Text(
                              row.number,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: dark
                                    ? const Color(0xFF9CA3AF)
                                    : kMuted,
                              ),
                            ),
                          _accountChip(row),
                          if (_unnamed(row) && row.number.isNotEmpty)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: dark
                                    ? const Color(0xFF3F2D12)
                                    : const Color(0xFFFFF7ED),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                'بدون اسم',
                                style: TextStyle(
                                  fontSize: 10,
                                  color: dark
                                      ? const Color(0xFFFCD34D)
                                      : const Color(0xFF92400E),
                                ),
                              ),
                            ),
                          if (_unnamed(row))
                            InkWell(
                              borderRadius: BorderRadius.circular(8),
                              onTap: _busy ? null : () => _rename(row),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 4, vertical: 2),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.edit,
                                        size: 12,
                                        color: dark ? kBlueLight : kBlue),
                                    const SizedBox(width: 3),
                                    Text(
                                      'سمّيه',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: dark ? kBlueLight : kBlue,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                Checkbox(
                  value: selected,
                  onChanged: (_) => _toggle(row),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final dark = _dark;
    final accountChips = _accountChips;
    final duplicateRows = _all
        .where((r) => (_duplicates[duplicateKey(r.number)] ?? 0) > 1)
        .length;
    return Scaffold(
      appBar: AppBar(
        title: const Text('A2R Contacts'),
        actions: [
          TextButton(
            onPressed: () async {
              await Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const AddPage()),
              );
              await _load(showSpinner: false);
            },
            child: Text(
              'إضافة +',
              style: TextStyle(color: kBlueLight, fontSize: 14),
            ),
          ),
          IconButton(
            onPressed: _showMenu,
            icon: const Icon(Icons.more_vert, color: kBlueLight),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 0),
            child: TextField(
              controller: _searchCtrl,
              decoration: InputDecoration(
                hintText: 'ابحث باسم أو رقم',
                filled: true,
                fillColor: dark ? kDarkField : kField,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide.none,
                ),
                isDense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              ),
              style: const TextStyle(fontSize: 14),
            ),
          ),
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              children: [
                _chip('الكل (${_all.length})',
                    _accountFilter == null && !_dupOnly, () {
                  setState(() {
                    _accountFilter = null;
                    _dupOnly = false;
                  });
                  _applyFilter();
                }),
                for (final label in accountChips)
                  _chip(
                    label,
                    _accountFilter == label.split(' (').first && !_dupOnly,
                    () {
                      setState(() {
                        _accountFilter = label.split(' (').first;
                        _dupOnly = false;
                      });
                      _applyFilter();
                    },
                  ),
                if (duplicateRows > 0)
                  _chip('المكرر ($duplicateRows)', _dupOnly, () {
                    setState(() {
                      _dupOnly = true;
                      _accountFilter = null;
                    });
                    _applyFilter();
                  }),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 2, 8, 2),
            child: Row(
              children: [
                Text(
                  '${_all.length} اسم',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: dark ? Colors.white : const Color(0xFF111827),
                  ),
                ),
                if (_shown.length != _all.length) ...[
                  const SizedBox(width: 6),
                  Text(
                    '· ${_shown.length} ظاهر',
                    style: const TextStyle(fontSize: 11, color: kMuted),
                  ),
                ],
                const Spacer(),
                TextButton(
                  onPressed: _toggleAllFiltered,
                  child: Text(
                    _shown.isNotEmpty &&
                            _shown.every((r) => _selected.contains(r.key))
                        ? 'إلغاء التحديد'
                        : 'تحديد الكل',
                    style: TextStyle(
                      fontSize: 12,
                      color: dark ? kBlueLight : kBlue,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_update != null)
            Container(
              color: dark ? const Color(0xFF1E3A8A) : const Color(0xFFE8EFFD),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'فيه نسخة جديدة ${_update!.version}',
                      style: TextStyle(
                        fontSize: 12,
                        color: dark ? kBlueLight : kBlue,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () async {
                      final uri = Uri.parse(_update!.apkUrl);
                      await launchUrl(uri, mode: LaunchMode.externalApplication);
                    },
                    child: const Text('نزّل التحديث', style: TextStyle(fontSize: 12)),
                  ),
                  InkWell(
                    onTap: () => setState(() => _update = null),
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(Icons.close, size: 16),
                    ),
                  ),
                ],
              ),
            ),
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Align(
              alignment: Alignment.centerRight,
              child: Text(
                _status,
                style: const TextStyle(fontSize: 12, color: kMuted),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: () async {
                await _load(showSpinner: false);
                await _checkUpdate();
              },
              child: ListView.builder(
                itemCount: _entries.length,
                itemBuilder: (context, index) => _buildEntry(_entries[index]),
              ),
            ),
          ),
          if (_selected.isNotEmpty)
            Container(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
              decoration: BoxDecoration(
                color: dark ? kDarkSurface : const Color(0xFFF8FAFC),
                border: Border(
                  top: BorderSide(
                    color: dark
                        ? const Color(0xFF1F2937)
                        : const Color(0xFFE8EDF5),
                  ),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          _moving
                              ? 'بينقل $_moveDone من $_moveTotal'
                              : '${_selected.length} محدد',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color:
                                dark ? Colors.white : const Color(0xFF111827),
                          ),
                        ),
                      ),
                      if (!_moving)
                        TextButton(
                          onPressed: () => setState(() => _selected.clear()),
                          child: const Text('إلغاء'),
                        ),
                    ],
                  ),
                  if (_moving) ...[
                    const SizedBox(height: 6),
                    LinearProgressIndicator(
                      value: _moveTotal == 0 ? null : _moveDone / _moveTotal,
                      minHeight: 3,
                    ),
                    const SizedBox(height: 4),
                  ],
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _busy || _moving ? null : _moveSelected,
                          icon: const Icon(Icons.drive_file_move_outline,
                              size: 18),
                          label: const Text('نقل لحساب'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: FilledButton.tonal(
                          onPressed: _busy || _moving ? null : _confirmDelete,
                          style: FilledButton.styleFrom(
                            backgroundColor: dark
                                ? const Color(0xFF4C1D1D)
                                : const Color(0xFFFEE2E2),
                            foregroundColor:
                                dark ? const Color(0xFFFCA5A5) : kRed,
                          ),
                          child: Text('حذف (${_selected.length})'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          if (_lastDeleted.isNotEmpty)
            Container(
              color: dark ? const Color(0xFF3F2D12) : const Color(0xFFFFF7ED),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'اتحذف ${_lastDeleted.length}',
                      style: TextStyle(
                        fontSize: 13,
                        color: dark ? const Color(0xFFFCD34D) : const Color(0xFF92400E),
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: _undoDelete,
                    child: const Text('تراجع'),
                  ),
                  if (_lastBackup != null)
                    TextButton(
                      onPressed: () => _shareBackup(_lastBackup!),
                      child: const Text('مشاركة النسخة'),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------- إضافة

class AddPage extends StatefulWidget {
  const AddPage({super.key});

  @override
  State<AddPage> createState() => _AddPageState();
}

class _AddPageState extends State<AddPage> {
  final TextEditingController _input = TextEditingController();
  final TextEditingController _nameCtrl = TextEditingController();
  final List<TextEditingController> _phones = [TextEditingController()];
  List<Account> _accounts = [];
  Account? _account;
  bool _bulk = false;
  bool _twoLineMode = false;
  bool _busy = false;
  String _status = '';
  int _done = 0;
  int _total = 0;

  @override
  void initState() {
    super.initState();
    _loadAccounts();
  }

  @override
  void dispose() {
    _input.dispose();
    _nameCtrl.dispose();
    for (final controller in _phones) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _loadAccounts() async {
    setState(() => _status = 'بيجيب الحسابات...');
    try {
      final list = await FlutterContacts.accounts.getAll();
      final writable = list
          .where((a) => !a.type.toLowerCase().contains('sim'))
          .toList()
        ..sort((a, b) => accountLabelOf(a.type, a.name)
            .compareTo(accountLabelOf(b.type, b.name)));
      if (!mounted) return;
      setState(() {
        _accounts = writable;
        _account = writable.isEmpty ? null : writable.first;
        _status = writable.isEmpty ? 'مفيش حساب ينفع نضيف عليه.' : '';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _status = 'حصل خطأ في قراءة الحسابات: $e');
    }
  }

  void _addPhoneField() {
    setState(() => _phones.add(TextEditingController()));
  }

  void _removePhoneField(int index) {
    if (_phones.length <= 1) return;
    final removed = _phones.removeAt(index);
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) => removed.dispose());
  }

  Future<void> _saveOne() async {
    if (_busy) return;
    if (_account == null) {
      setState(() => _status = 'مفيش حساب ينفع نضيف عليه.');
      return;
    }
    final name = _nameCtrl.text.trim();
    final numbers = _phones
        .map((c) => c.text.trim())
        .where((n) => n.isNotEmpty)
        .toList();
    if (name.isEmpty && numbers.isEmpty) {
      setState(() => _status = 'اكتب الاسم أو الرقم الأول.');
      return;
    }
    final title = name.isEmpty ? numbers.first : name;
    setState(() {
      _busy = true;
      _status = 'بيحفظ...';
    });
    try {
      await FlutterContacts.create(
        Contact(
          name: Name(first: title),
          phones: [for (final number in numbers) Phone(number: number)],
        ),
        account: _account,
      );
      if (!mounted) return;
      final extras = <TextEditingController>[];
      setState(() {
        _busy = false;
        _status = 'اتحفظ $title على ${accountLabelOf(_account!.type, _account!.name)}';
        _nameCtrl.clear();
        for (final controller in _phones) {
          controller.clear();
        }
        while (_phones.length > 1) {
          extras.add(_phones.removeLast());
        }
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        for (final controller in extras) {
          controller.dispose();
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = 'مش عارف يحفظ: $e';
      });
    }
  }

  bool _isNumberLine(String line) {
    var digits = 0;
    for (final rune in line.runes) {
      final ch = String.fromCharCode(rune);
      if (RegExp(r'[0-9]').hasMatch(ch)) {
        digits++;
      } else if ('+-() '.contains(ch)) {
        continue;
      } else {
        return false;
      }
    }
    return digits >= 3;
  }

  List<Map<String, String>> _parse(String text) {
    final lines = text.split('\n');
    final out = <Map<String, String>>[];
    if (_twoLineMode) {
      String? pending;
      for (final raw in lines) {
        final line = raw.trim();
        if (line.isEmpty) continue;
        if (_isNumberLine(line)) {
          out.add({'name': pending ?? line, 'number': line});
          pending = null;
        } else {
          if (pending != null) out.add({'name': pending, 'number': ''});
          pending = line;
        }
      }
      if (pending != null) out.add({'name': pending, 'number': ''});
      out.removeWhere((item) => item['number']!.isEmpty);
      return out;
    }
    final pattern = RegExp(r'([+]?[0-9][0-9\s\-()]{2,})\s*$');
    for (final raw in lines) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      final match = pattern.firstMatch(line);
      if (match == null) continue;
      final number = match.group(1)!.trim();
      if (number.replaceAll(RegExp(r'[^0-9]'), '').length < 3) continue;
      var name = line.substring(0, match.start).trim();
      name = name.replaceAll(RegExp(r'[,;:\-،()\s]+$'), '');
      if (name.isEmpty) name = number;
      out.add({'name': name, 'number': number});
    }
    return out;
  }

  Future<void> _add() async {
    if (_busy) return;
    if (_account == null) {
      setState(() => _status = 'مفيش حساب ينفع نضيف عليه.');
      return;
    }
    final items = _parse(_input.text);
    if (items.isEmpty) {
      setState(() => _status = _twoLineMode
          ? 'مفيش سطور مفهومة. اكتب الاسم في سطر والرقم في السطر اللي بعده.'
          : 'مفيش سطور مفهومة. اكتب كل سطر: الاسم, الرقم');
      return;
    }
    setState(() {
      _busy = true;
      _total = items.length;
      _done = 0;
      _status = 'بيضيف 0 من ${items.length}';
    });
    var failed = 0;
    for (final item in items) {
      try {
        await FlutterContacts.create(
          Contact(
            name: Name(first: item['name']!),
            phones: [Phone(number: item['number']!)],
          ),
          account: _account,
        );
        _done++;
      } catch (_) {
        failed++;
      }
      if (mounted) {
        setState(() => _status = 'بيضيف $_done من ${items.length}');
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = 'تم إضافة $_done على ${accountLabelOf(_account!.type, _account!.name)}'
          '${failed > 0 ? ' · فشل $failed' : ''}';
      if (_done > 0) _input.clear();
    });
  }

  Widget _modeTab(String label, bool active, VoidCallback onTap) {
    final dark = themeNotifier.value == ThemeMode.dark;
    return Expanded(
      child: InkWell(
        onTap: onTap,
        child: Container(
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(vertical: 8),
          decoration: BoxDecoration(
            color: active
                ? (dark ? const Color(0xFF1E3A8A) : const Color(0xFFE8EFFD))
                : Colors.transparent,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              color: active ? (dark ? kBlueLight : kBlue) : kMuted,
            ),
          ),
        ),
      ),
    );
  }

  InputDecoration _fieldDecoration(String hint, bool dark) {
    return InputDecoration(
      hintText: hint,
      filled: true,
      fillColor: dark ? kDarkField : kField,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide.none,
      ),
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
    );
  }

  @override
  Widget build(BuildContext context) {
    final dark = themeNotifier.value == ThemeMode.dark;
    return Scaffold(
      appBar: AppBar(title: const Text('إضافة أسماء')),
      body: ListView(
        padding: const EdgeInsets.all(14),
        children: [
          const Text('الحساب اللي هيتضاف عليه',
              style: TextStyle(fontSize: 13, color: kMuted)),
          const SizedBox(height: 6),
          DropdownButtonFormField<Account>(
            initialValue: _account,
            decoration: InputDecoration(
              filled: true,
              fillColor: dark ? kDarkField : kField,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide.none,
              ),
              isDense: true,
            ),
            items: [
              for (final account in _accounts)
                DropdownMenuItem(
                  value: account,
                  child: Text(accountLabelOf(account.type, account.name)),
                ),
            ],
            onChanged: (value) => setState(() => _account = value),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              _modeTab('جهة واحدة', !_bulk,
                  () => setState(() => _bulk = false)),
              _modeTab('لصق قائمة', _bulk, () => setState(() => _bulk = true)),
            ],
          ),
          const SizedBox(height: 10),
          if (!_bulk) ...[
            TextField(
              controller: _nameCtrl,
              textInputAction: TextInputAction.next,
              decoration: _fieldDecoration('الاسم', dark),
              style: const TextStyle(fontSize: 14),
            ),
            const SizedBox(height: 10),
            for (var i = 0; i < _phones.length; i++) ...[
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _phones[i],
                      keyboardType: TextInputType.phone,
                      textInputAction: TextInputAction.next,
                      decoration: _fieldDecoration('الرقم', dark),
                      style: const TextStyle(fontSize: 14),
                    ),
                  ),
                  if (_phones.length > 1)
                    IconButton(
                      onPressed: () => _removePhoneField(i),
                      icon: const Icon(Icons.close, size: 18),
                      color: kMuted,
                      tooltip: 'شيل الرقم',
                    ),
                ],
              ),
              const SizedBox(height: 10),
            ],
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: _busy ? null : _addPhoneField,
                icon: const Icon(Icons.add, size: 18),
                label: const Text('رقم تاني'),
              ),
            ),
            const SizedBox(height: 4),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _busy ? null : _saveOne,
                child: const Text('حفظ'),
              ),
            ),
          ] else ...[
            Row(
              children: [
                _modeTab('اسم, رقم في سطر', !_twoLineMode,
                    () => setState(() => _twoLineMode = false)),
                _modeTab('اسم في سطر ورقم بعده', _twoLineMode,
                    () => setState(() => _twoLineMode = true)),
              ],
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _input,
              maxLines: 8,
              minLines: 6,
              decoration: InputDecoration(
                hintText: _twoLineMode
                    ? 'محمد احمد\n01022263850\nسارة علي\n01234567890'
                    : 'محمد احمد, 01022263850',
                filled: true,
                fillColor: dark ? kDarkField : kField,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide.none,
                ),
              ),
              style: const TextStyle(fontSize: 14),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _busy ? null : _add,
                child: const Text('إضافة الكل'),
              ),
            ),
          ],
          if (_busy) ...[
            const SizedBox(height: 10),
            LinearProgressIndicator(
              value: _total == 0 ? null : _done / _total,
              minHeight: 3,
            ),
          ],
          const SizedBox(height: 10),
          Text(_status, style: const TextStyle(fontSize: 13)),
        ],
      ),
    );
  }
}
