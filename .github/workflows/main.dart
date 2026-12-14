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
const String kAppId = String.fromEnvironment('APP_ID', defaultValue: 'com.a2r.names');

String mbText(int bytes) {
  if (bytes <= 0) return '0 كيلو';
  final mb = bytes / (1024 * 1024);
  if (mb >= 1) return '${mb.toStringAsFixed(1)} ميجا';
  return '${(bytes / 1024).toStringAsFixed(0)} كيلو';
}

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

  /// كل الأماكن اللي الجهة متسجلة عليها (زي «Google + SIM 1»)، من غير التطبيقات.
  final String places;

  const CRow({
    required this.contactId,
    required this.name,
    required this.number,
    required this.accountLabel,
    required this.accountType,
    required this.accountName,
    this.photo,
    this.places = '',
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
  if (lower.contains('sdn') || lower.contains('fdn')) {
    return num != null ? 'أرقام خدمة · شريحة ${num.group(0)}' : 'أرقام خدمة · شريحة';
  }
  if (lower.contains('sim') || lower.contains('شريحة')) {
    if (num != null) return 'شريحة ${num.group(0)}';
    return 'شريحة';
  }
  if (digitsOnly) return 'شريحة $raw';
  return 'شريحة · $raw';
}

/// نوع الحساب ده تبع تطبيق (واتساب، تليجرام...) مش مكان تخزين حقيقي.
bool isAppAccountType(String type) {
  final t = type.toLowerCase();
  if (t.isEmpty || t == 'com.google' || t.contains('sim')) return false;
  const hints = [
    'whatsapp', 'telegram', 'truecaller', 'tachyon', 'viber', 'signal',
    'facebook', 'imo', 'botim', 'skype', 'duo', 'line', 'wechat',
    'linkedin', 'zoom', 'messenger', 'snapchat', 'instagram', 'kik',
    'hike', 'threema',
  ];
  return hints.any(t.contains);
}

bool isSimType(String type) {
  // fix4: sim/usim/csim + icc + ruim (vivo/سامسونج/شاومي/أوبو بيسموها بأشكال مختلفة).
  final t = type.toLowerCase();
  return t.contains('sim') || t.contains('icc') || t.contains('ruim');
}

bool isExchangeType(String type) {
  final t = type.toLowerCase();
  return t.contains('exchange') || t.contains('outlook') || t.contains('eas');
}

bool isLocalType(String type) {
  final t = type.toLowerCase();
  if (t.isEmpty) return true;
  if (isAppAccountType(t) || isSimType(t)) return false;
  return t.contains('local') || t.contains('device') || t.contains('phone');
}

/// الأماكن المسموح ننقل/ننسخ عليها: Google والجهاز وExchange بس (والشرايح لوحدها).
bool isTargetType(String type) {
  if (isAppAccountType(type) || isSimType(type)) return false;
  return type == 'com.google' || isLocalType(type) || isExchangeType(type);
}

String accountLabelOf(String type, String name) {
  final t = type.toLowerCase();
  if (t == kSimRowType) return name.isEmpty ? 'شريحة' : name;
  if (t.contains('sim')) return simLabel(name);
  if (t == 'com.google') return name.isEmpty ? 'Google' : 'Google · $name';
  if (t.contains('whatsapp')) return 'WhatsApp';
  if (t.contains('telegram')) return 'Telegram';
  if (t.contains('truecaller')) return 'Truecaller';
  if (t.contains('tachyon') || t.contains('duo')) return 'Google Meet';
  if (t.contains('viber')) return 'Viber';
  if (t.contains('signal')) return 'Signal';
  if (t.contains('facebook') || t.contains('messenger')) return 'Facebook';
  if (t.contains('imo')) return 'imo';
  if (t.contains('botim')) return 'BOTIM';
  if (t.contains('skype')) return 'Skype';
  if (t.contains('local') || t.contains('device') || t.contains('phone') || t.isEmpty) {
    return 'الجهاز';
  }
  if (t.contains('exchange') || t.contains('outlook') || t.contains('eas')) {
    return name.isEmpty ? 'Exchange' : 'Exchange · $name';
  }
  return name.isEmpty ? type : name;
}

/// بيجمع أماكن الجهة في سطر واحد «Google + SIM 1» (من غير التطبيقات زي واتساب).
String placesLabelOf(List<(String, String)> accounts) {
  final labels = <String>[];
  for (final (type, name) in accounts) {
    if (isAppAccountType(type)) continue;
    final t = type.toLowerCase();
    final label = t == 'com.google'
        ? 'Google'
        : (isSimType(t) ? simLabel(name) : accountLabelOf(type, name));
    if (!labels.contains(label)) labels.add(label);
  }
  return labels.join(' + ');
}

/// ترتيب الحسابات لما الجهة تكون على أكتر من حساب: Google ثم الجهاز ثم Exchange ثم الشريحة ثم التطبيقات.
int accountPriority(String type) {
  if (type == 'com.google') return 0;
  if (isLocalType(type)) return 1;
  if (isExchangeType(type)) return 2;
  if (isSimType(type)) return 3;
  if (isAppAccountType(type)) return 5;
  return 4;
}

/// بيحوّل الأرقام العربي/الفارسي (٠١٢ / ۰۱۲) لأرقام إنجليزي.
String normalizeDigits(String text) {
  final out = StringBuffer();
  for (final unit in text.runes) {
    if (unit >= 0x0660 && unit <= 0x0669) {
      out.writeCharCode(0x30 + unit - 0x0660);
    } else if (unit >= 0x06F0 && unit <= 0x06F9) {
      out.writeCharCode(0x30 + unit - 0x06F0);
    } else {
      out.writeCharCode(unit);
    }
  }
  return out.toString();
}

/// نوع السطور اللي اتقرت من الشريحة مباشرة (id = sim:<subId>:<record>).
const String kSimRowType = 'a2r.sim';

bool isSimRowId(String id) => id.startsWith('sim:');

int simRowSub(String id) => int.tryParse(id.split(':').elementAt(1)) ?? -1;

int simRowRecord(String id) {
  final parts = id.split(':');
  return parts.length > 2 ? (int.tryParse(parts[2]) ?? -1) : -1;
}

String? duplicateKey(String number) {
  // fix4: الأرقام العربي (٠١٠…) تتحول الأول، عشان «٠١٠…» و«010…» و«+20 10…» يبقوا رقم واحد.
  final digits = normalizeDigits(number).replaceAll(RegExp(r'[^0-9]'), '');
  if (digits.length < 7) return null;
  var normalized = digits;
  if (normalized.startsWith('00')) normalized = normalized.substring(2);
  // 20xxxxxxxxx (مصر بدون الصفر) = 0xxxxxxxxxx
  if (normalized.startsWith('20') && normalized.length >= 11) {
    normalized = '0${normalized.substring(2)}';
  }
  return normalized;
}

/// fix4: مفتاح للاسم: أرقام إنجليزي، أ/إ/آ = ا، ة = ه، ى = ي، من غير مسافات زيادة.
String nameKey(String name) {
  var t = normalizeDigits(name).trim().toLowerCase();
  t = t
      .replaceAll(RegExp('[أإآ]'), 'ا')
      .replaceAll('ة', 'ه')
      .replaceAll('ى', 'ي')
      .replaceAll(RegExp(r'\s+'), ' ');
  return t;
}

/// fix4: سطر جاي من نسخة النظام للشريحة (مش من الشريحة نفسها) ولازم يتشال لما الشريحة اتقرت مباشرة.
bool isSimMirrorRow(CRow r, Set<String> directLabels, Set<String> simNames,
    {bool allDirect = false}) {
  if (r.accountType == kSimRowType) return false;
  if (isSimType(r.accountType)) {
    final n = r.accountName.toLowerCase();
    if (n.contains('sdn') || n.contains('fdn')) return false;
    return allDirect || directLabels.contains(r.accountLabel);
  }
  // نسخة من غير أي حساب نقدر نشوفه ومن غير رقم، واسمها هو بالظبط اسم على الشريحة.
  if (r.number.trim().isEmpty && r.places.isEmpty && isLocalType(r.accountType)) {
    final k = nameKey(r.name);
    return k.isNotEmpty && simNames.contains(k);
  }
  return false;
}

/// نسخة واحدة في مراجعة المكرر: جهة على حساب واحد (RawContact) أو سطر على الشريحة.
class DupCopy {
  final String id; // rawId، أو sim:… للشريحة، أو contactId في وضع «كل الأماكن»
  final String contactId;
  final String name;
  final List<String> numbers; // الأرقام زي ما هي
  final String place;

  const DupCopy({
    required this.id,
    required this.contactId,
    required this.name,
    required this.numbers,
    required this.place,
  });

  bool get unnamed => name.trim().isEmpty || name == 'بدون اسم';

  Set<String> get keys => {
        for (final n in numbers)
          if (duplicateKey(n) != null) duplicateKey(n)!,
      };
}

/// ترتيب «أحسن نسخة»: الاسم الأطول والأكمل الأول، وبعدين اللي فيها أرقام أكتر، واللي من غير اسم في الآخر.
int compareDupCopies(DupCopy a, DupCopy b) {
  if (a.unnamed != b.unnamed) return a.unnamed ? 1 : -1;
  final la = a.name.trim().runes.length;
  final lb = b.name.trim().runes.length;
  if (la != lb) return lb.compareTo(la);
  final na = a.keys.length;
  final nb = b.keys.length;
  if (na != nb) return nb.compareTo(na);
  return a.id.compareTo(b.id);
}

/// بيجمع المكرر: نفس الرقم المطبّع على أكتر من نسخة. كل نسخة بتظهر مرة واحدة بس في المجموعة
/// (حتى لو الرقم متسجل عليها مرتين)، والأحسن (الاسم الأطول) أول واحدة.
List<List<DupCopy>> dupGroupsOf(List<DupCopy> copies) {
  final byNumber = <String, Map<String, DupCopy>>{};
  for (final c in copies) {
    for (final k in c.keys) {
      byNumber.putIfAbsent(k, () => <String, DupCopy>{})[c.id] = c;
    }
  }
  final groups = <List<DupCopy>>[];
  final seen = <String>{};
  for (final entry in byNumber.entries) {
    if (entry.value.length < 2) continue;
    final sorted = entry.value.values.toList()..sort(compareDupCopies);
    // نفس النسخ بالظبط (جهة فيها رقمين مكررين) تظهر في مجموعة واحدة بس.
    final sig = sorted.map((c) => c.id).join(',');
    if (!seen.add(sig)) continue;
    groups.add(sorted);
  }
  groups.sort((a, b) => a.first.name.compareTo(b.first.name));
  return groups;
}

/// fix5: كل رقم موجود في كام نسخة (مختلفة). نفس الحساب اللي مراجعة المكرر بتعمله.
Map<String, int> dupCountsOf(List<DupCopy> copies) {
  final perKey = <String, Set<String>>{};
  for (final c in copies) {
    for (final k in c.keys) {
      perKey.putIfAbsent(k, () => <String>{}).add(c.id);
    }
  }
  return {
    for (final e in perKey.entries)
      if (e.value.length > 1) e.key: e.value.length,
  };
}

/// اللي هيتشال: أي نسخة مش مختارة، بس لو كل أرقامها موجودة في نسخة هتفضل في نفس القايمة.
Set<String> dupVictimsOf(
  List<DupCopy> copies,
  List<List<DupCopy>> groups,
  Map<int, String> keepByGroup,
) {
  final protected = <String>{};
  final candidates = <String>{};
  for (var i = 0; i < groups.length; i++) {
    final group = groups[i];
    final keep = keepByGroup[i] ?? group.first.id;
    protected.add(keep);
    for (final c in group) {
      if (c.id != keep) candidates.add(c.id);
    }
  }
  candidates.removeAll(protected);
  final byId = {for (final c in copies) c.id: c};
  var changed = true;
  while (changed) {
    changed = false;
    final survivors = <String, Set<String>>{};
    for (final c in copies) {
      if (candidates.contains(c.id)) continue;
      for (final k in c.keys) {
        survivors.putIfAbsent(k, () => <String>{}).add(c.id);
      }
    }
    for (final id in [...candidates]) {
      final keys = byId[id]?.keys ?? const <String>{};
      final safe = keys.isNotEmpty && keys.every((k) => (survivors[k] ?? const {}).isNotEmpty);
      if (!safe) {
        candidates.remove(id);
        changed = true;
      }
    }
  }
  return candidates;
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
    String places = '';
    String type = '';
    String accName = '';
    if (accounts.isNotEmpty) {
      final sortedAccounts = [...accounts]..sort((x, y) =>
          accountPriority(((x as Map)['type'] as String?) ?? '')
              .compareTo(accountPriority(((y as Map)['type'] as String?) ?? '')));
      final a = sortedAccounts.first as Map;
      type = (a['type'] as String?) ?? '';
      accName = (a['name'] as String?) ?? '';
      label = accountLabelOf(type, accName);
      places = placesLabelOf([
        for (final x in sortedAccounts)
          (((x as Map)['type'] as String?) ?? '', (x['name'] as String?) ?? ''),
      ]);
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
        places: places,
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
        places: places,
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

bool _nameEmpty(Name? name) {
  if (name == null) return true;
  final parts = [
    name.prefix, name.first, name.middle, name.last, name.suffix, name.nickname,
  ];
  return parts.every((p) => (p ?? '').trim().isEmpty);
}

String nameText(Name? name) {
  if (_nameEmpty(name)) return '';
  return [name!.prefix, name.first, name.middle, name.last, name.suffix]
      .map((p) => (p ?? '').trim())
      .where((p) => p.isNotEmpty)
      .join(' ');
}

const String kAccountExtra = 'X-A2R-ACCOUNT';

/// نسخة نضيفة من جهة الاتصال تنفع للإضافة: من غير ids، والاسم الفاضي يفضل فاضي،
/// ومن غير ملاحظة «الحساب:» القديمة.
Contact cleanContact(Contact c) {
  return Contact(
    name: _nameEmpty(c.name) ? null : c.name,
    photo: c.photo,
    phones: c.phones,
    emails: c.emails,
    addresses: c.addresses,
    organizations: c.organizations,
    websites: c.websites,
    socialMedias: c.socialMedias,
    events: c.events,
    relations: c.relations,
    notes: c.notes
        .where((n) => !n.note.trim().startsWith('الحساب:') && n.note.trim().isNotEmpty)
        .toList(),
  );
}

/// بيقرا ملف vCard بمكتبة flutter_contacts (بتفك QUOTED-PRINTABLE والـ charset
/// فالأسماء العربي بتفضل سليمة). كل جهة = عنصر واحد، ومعاها الحساب لو مكتوب.
List<Map<String, dynamic>> parseVcards(String text) {
  final out = <Map<String, dynamic>>[];
  List<Contact> contacts;
  try {
    contacts = FlutterContacts.vCard.import(text);
  } catch (_) {
    contacts = const [];
  }
  for (final c in contacts) {
    var account = '';
    for (final extra in c.extras) {
      if (extra.name.toUpperCase() == kAccountExtra) account = extra.value;
    }
    var note = '';
    for (final n in c.notes) {
      if (n.note.trim().startsWith('الحساب:')) note = n.note.trim();
    }
    final numbers = c.phones
        .map((p) => p.number.trim())
        .where((n) => n.isNotEmpty)
        .toList();
    var name = nameText(c.name);
    if (name.isEmpty) {
      final display = (c.displayName ?? '').trim();
      // vCard قديم: FN فيها الرقم لما الجهة من غير اسم.
      if (display.isNotEmpty && !numbers.contains(display)) name = display;
    }
    out.add({
      'name': name,
      'numbers': numbers,
      'note': note,
      'account': account,
      'contact': name.isNotEmpty && _nameEmpty(c.name)
          ? cleanContact(c).copyWith(name: Name(first: name))
          : cleanContact(c),
    });
  }
  return out;
}

// ---------------------------------------------------------------- تحديث

class UpdateInfo {
  final String version;
  final String apkUrl;
  final int size; // updresume: حجم الـAPK من GitHub (0 لو مش معروف)
  const UpdateInfo(this.version, this.apkUrl, [this.size = 0]);
}

String cleanVersion(String v) => v.replaceAll(RegExp(r'[^0-9.]'), '');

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
  final int subId;
  final String displayName;
  final String carrier;
  final String? iccId;
  final String? number;

  const SimInfo({
    required this.slot,
    this.subId = -1,
    this.displayName = '',
    this.carrier = '',
    this.iccId,
    this.number,
  });
}

const MethodChannel kSimChannel = MethodChannel('a2r/sim_info');
const MethodChannel kFileChannel = MethodChannel('a2r/files');

const MethodChannel kContactsChannel = MethodChannel('a2r/contacts');

class SimAdnInfo {
  final bool supported;
  final bool legacy;
  final List<Map<String, dynamic>> files;
  final String error;
  const SimAdnInfo(this.supported, this.files,
      {this.legacy = false, this.error = ''});
  bool get usable => (supported || legacy) && files.isNotEmpty;
}

Map<String, dynamic> _asMap(dynamic value) {
  if (value is Map) return Map<String, dynamic>.from(value);
  return {'ok': false, 'code': 'error', 'message': 'رد غير متوقع: $value'};
}

/// بيجيب مساحات الشريحة اللي تقبل كتابة أسماء (ADN). أندرويد 12+ بالـ SimPhonebook،
/// وأقدم من كده بالطريقة القديمة (icc).
Future<SimAdnInfo> simAdnInfo() async {
  try {
    final map = _asMap(await kSimChannel.invokeMethod('simAdn'));
    if (map['ok'] == false) {
      final msg = '${map['message']}';
      unawaited(logError('simAdn: $msg', null));
      return SimAdnInfo(false, const [], error: msg);
    }
    final supported = map['supported'] == true;
    final legacy = map['legacy'] == true;
    final files = <Map<String, dynamic>>[];
    final raw = map['files'];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) files.add(Map<String, dynamic>.from(item));
      }
    }
    files.sort((a, b) => ((a['slot'] as num?)?.toInt() ?? 0)
        .compareTo((b['slot'] as num?)?.toInt() ?? 0));
    return SimAdnInfo(supported, files, legacy: legacy);
  } catch (e, s) {
    unawaited(logError('simAdn: $e', s));
    return SimAdnInfo(false, const [], error: '$e');
  }
}

/// بيقرا الأسماء اللي على الشريحة مباشرة.
Future<Map<String, dynamic>> simReadRecords(int subscriptionId) async {
  try {
    return _asMap(await kSimChannel
        .invokeMethod('simRead', {'subscriptionId': subscriptionId}));
  } catch (e) {
    return {'ok': false, 'code': 'error', 'message': '$e'};
  }
}

/// بيكتب اسم ورقم على الشريحة. النتيجة فيها ok و code
/// (ok / full / invalid / invalid_number / rejected / permission / error) و message
/// وshortened لو الاسم اتقص عشان مساحة الشريحة.
/// تقدير الأسماء بعد ما تتقص على قد الشريحة (exact = الشريحة قالت طولها).
class SimFit {
  final bool exact;
  final List<String> fitted;
  const SimFit(this.exact, this.fitted);
}

Future<SimFit> simFitNames(int subscriptionId, List<String> names) async {
  try {
    final map = _asMap(await kSimChannel.invokeMethod('simFit', {
      'subscriptionId': subscriptionId,
      'names': names,
    }));
    final list = (map['fitted'] as List?)?.map((e) => '$e').toList();
    if (map['ok'] == true && list != null && list.length == names.length) {
      return SimFit(map['exact'] == true, list);
    }
  } catch (e, s) {
    unawaited(logError('simFit: $e', s));
  }
  return SimFit(false, names.map(estimateSimFit).toList());
}

/// تقدير احتياطي من غير الشريحة: 14 بايت (عربي ≈ 2 بايت للحرف + 1).
String estimateSimFit(String name, {int max = 14}) {
  var out = name.trim();
  int len(String v) =>
      v.runes.any((r) => r > 0x7F) ? v.runes.length * 2 + 1 : v.runes.length;
  while (out.isNotEmpty && len(out) > max) {
    final r = out.runes.toList()..removeLast();
    out = String.fromCharCodes(r).trimRight();
  }
  return out;
}

/// الاسم اللي هيتكتب في النسخة الجديدة: «بالإنجليزي» بيحوّل العربي بس، والإنجليزي زي ما هو.
String copyNameFor(String original, bool english, Map<String, String> ov) {
  final name = original.trim();
  if (!english || !hasArabic(name)) return name;
  return toEnglishName(name, overrides: ov);
}

Future<Map<String, dynamic>> simCopyRecord(
    int subscriptionId, String name, String number) async {
  try {
    return _asMap(await kSimChannel.invokeMethod('simCopy', {
      'subscriptionId': subscriptionId,
      'name': name,
      'number': number,
    }));
  } catch (e) {
    return {'ok': false, 'code': 'error', 'message': '$e'};
  }
}

/// fix5: الجهات اللي الموبايل مش بيسمح تتمسح غير من تطبيق الأسماء بتاعه (بتتعرض في نتيجة العملية).
final List<String> kManualOpen = [];

/// fix5: الطرق اللي اتجربت في المسح (النوع بس، من غير أسامي ولا أرقام).
final List<String> kSimRoutes = [];

Future<Map<String, dynamic>> simDeleteRecord(
    int subscriptionId, int record, String name, String number) async {
  try {
    final res = _asMap(await kSimChannel.invokeMethod('simDelete', {
      'subscriptionId': subscriptionId,
      'record': record,
      'name': name,
      'number': number,
    }));
    final steps = [for (final x in (res['steps'] as List? ?? const [])) '$x'];
    if (res['route'] != null) kSimRoutes.add('${res['route']}');
    if (res['ok'] != true) {
      unawaited(logError(
          'simDelete sub=$subscriptionId: ${res['code']} · ${steps.join(' → ')}', null));
    }
    final cid = '${res['contactId'] ?? ''}';
    if (res['ok'] != true && res['code'] == 'manual' && cid.isNotEmpty) {
      if (!kManualOpen.contains(cid)) kManualOpen.add(cid);
    }
    return res;
  } catch (e) {
    return {'ok': false, 'code': 'error', 'message': '$e'};
  }
}

Future<Map<String, dynamic>> simUpdateRecord(int subscriptionId, int record,
    String name, String number, String newName, String newNumber) async {
  try {
    return _asMap(await kSimChannel.invokeMethod('simUpdate', {
      'subscriptionId': subscriptionId,
      'record': record,
      'name': name,
      'number': number,
      'newName': newName,
      'newNumber': newNumber,
    }));
  } catch (e) {
    return {'ok': false, 'code': 'error', 'message': '$e'};
  }
}

/// سبب الفشل بالعربي.
String simReason(String code) {
  switch (code) {
    case 'full':
      return 'الشريحة مليانة';
    case 'invalid_number':
      return 'الرقم مش مقبول على الشريحة';
    case 'invalid':
      return 'الشريحة رفضت الاسم أو الرقم';
    case 'rejected':
      return 'الشريحة رفضت الكتابة';
    case 'permission':
      return 'محتاج إذن جهات الاتصال';
    case 'not_found':
      return 'الجهة مش موجودة';
    case 'verify_failed':
      return 'النسخة الجديدة طلعت ناقصة';
    case 'manual':
      return 'الموبايل مش بيسمح بالمسح من هنا';
    default:
      return 'خطأ';
  }
}

/// بينسخ/بينقل جهة اتصال لحساب (type و name فاضيين = الجهاز).
/// النقل بيمسح نسخ الحسابات القديمة بس، مش الجهة كلها ولا نسخ التطبيقات.
Future<Map<String, dynamic>> copyContactTo(
    String contactId, String type, String name, bool move,
    {bool newestOnly = false, String? newName}) async {
  try {
    return _asMap(await kContactsChannel.invokeMethod('copyContact', {
      'contactId': contactId,
      'type': type,
      'name': name,
      'move': move,
      'newestOnly': newestOnly,
      if (newName != null && newName.trim().isNotEmpty) 'newName': newName.trim(),
    }));
  } catch (e) {
    return {'ok': false, 'code': 'error', 'message': '$e'};
  }
}

/// مكان تخزين ينفع ننقل/ننسخ عليه: حساب (Google/الجهاز/Exchange) أو شريحة.
class Target {
  final bool sim;
  final String type;
  final String name;
  final int subId;
  final int slot;
  final String label;
  final int count;

  const Target.account(this.type, this.name, this.label, {this.count = 0})
      : sim = false,
        subId = -1,
        slot = -1;

  const Target.simCard(this.subId, this.slot, this.label, {this.count = 0})
      : sim = true,
        type = kSimRowType,
        name = '';

  String get key => sim ? 'sim:$subId' : '$type|$name';

  bool get isLocal => !sim && isLocalType(type);

  Account? get account =>
      (!sim && type.isNotEmpty && name.isNotEmpty)
          ? Account(id: '', name: name, type: type)
          : null;

  @override
  bool operator ==(Object other) => other is Target && other.key == key;

  @override
  int get hashCode => key.hashCode;
}

/// الحسابات المسموحة بس (Google والجهاز وExchange)، من الحسابات اللي فعلاً عليها أسماء
/// + حسابات الجهاز، ومعاهم الشرايح لو sims = true.
Future<List<Target>> loadTargets({bool sims = false}) async {
  final found = <String, Target>{};
  try {
    final raw = await kContactsChannel.invokeMethod<List>('rawAccounts');
    for (final item in raw ?? const []) {
      if (item is! Map) continue;
      final type = (item['type'] as String?) ?? '';
      final name = (item['name'] as String?) ?? '';
      if (!isTargetType(type)) continue;
      found['$type|$name'] = Target.account(type, name, accountLabelOf(type, name),
          count: (item['count'] as num?)?.toInt() ?? 0);
    }
  } catch (e, s) {
    unawaited(logError('rawAccounts: $e', s));
  }
  try {
    for (final a in await FlutterContacts.accounts.getAll()) {
      if (!isTargetType(a.type)) continue;
      found.putIfAbsent('${a.type}|${a.name}',
          () => Target.account(a.type, a.name, accountLabelOf(a.type, a.name)));
    }
  } catch (_) {}
  if (!found.values.any((t) => t.isLocal)) {
    found['|'] = const Target.account('', '', 'الجهاز');
  }
  final list = found.values.toList()
    ..sort((a, b) {
      final byPriority =
          accountPriority(a.type).compareTo(accountPriority(b.type));
      if (byPriority != 0) return byPriority;
      return a.label.compareTo(b.label);
    });
  if (sims) {
    final info = await simAdnInfo();
    if (info.usable) {
      for (final file in info.files) {
        final slot = (file['slot'] as num?)?.toInt() ?? 0;
        list.add(Target.simCard(
          (file['subscriptionId'] as num?)?.toInt() ?? -1,
          slot,
          'SIM ${slot + 1}',
        ));
      }
    }
  }
  return list;
}

/// اختيار مكان: حساب/شريحة واحدة، أو «كل الأماكن».
class PlaceChoice {
  final Target? target;
  final bool all;
  const PlaceChoice(Target this.target) : all = false;
  const PlaceChoice.all()
      : target = null,
        all = true;
}

/// المكان الافتراضي للإضافة: الحساب الافتراضي للجهاز لو مسموح، وإلا Google، وإلا الجهاز.
Future<Target?> defaultTarget(List<Target> targets) async {
  final accounts = targets.where((t) => !t.sim).toList();
  if (accounts.isEmpty) return null;
  try {
    final def = await FlutterContacts.accounts.getDefault();
    if (def != null) {
      for (final t in accounts) {
        if (t.type == def.type && t.name == def.name) return t;
      }
    }
  } catch (_) {}
  for (final t in accounts) {
    if (t.type == 'com.google') return t;
  }
  return accounts.first;
}

/// بيضيف جهة اتصال في المكان المختار. الجهاز (من غير اسم حساب) بيتعمل في الحساب
/// الافتراضي الأول وبعدين يتنقل للجهاز.
Future<String> createInTarget(Contact contact, Target target) async {
  final account = target.account;
  if (account != null) {
    return FlutterContacts.create(contact, account: account);
  }
  final id = await FlutterContacts.create(contact);
  final res = await copyContactTo(id, target.type, target.name, true,
      newestOnly: true);
  if (res['ok'] != true) {
    unawaited(logError('createInTarget ${target.label}: ${res['code']} ${res['message']}', null));
  }
  return id;
}

/// بيفتح شاشة اختيار ملف ويرجع محتواه (vCard).
Future<String?> pickVcfFile() async {
  try {
    return await kFileChannel.invokeMethod<String>('pickVcf');
  } catch (_) {
    return null;
  }
}

/// بيفتح شاشة «حفظ في» ويكتب الملف في المكان اللي يختاره المستخدم.
Future<String?> saveVcfFile(String name, String text) async {
  try {
    return await kFileChannel.invokeMethod<String>('saveVcf', {
      'name': name,
      'text': text,
    });
  } catch (_) {
    return null;
  }
}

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
        subId: (item['subscriptionId'] as num?)?.toInt() ?? -1,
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
/// fix5: حساب الشريحة اللي الموبايل عامله (USIM Account / SIM Account) تبع أنهي شريحة.
/// vivo بيسميه USIM<subId> (USIM2 = subscriptionId 2 حتى لو هي SIM 1)، فالرقم بيتطابق مع subId الأول،
/// ولو مفيش شريحة بالـ subId ده بيتطابق مع رقم الخانة. بيرجع رقم الشريحة في القائمة أو -1.
int simIndexForAccountName(String account, List<SimInfo> sims) {
  final raw = account.trim();
  final lower = raw.toLowerCase();
  if (lower.contains('sdn') || lower.contains('fdn')) return -1;
  if (lower.isNotEmpty) {
    for (var i = 0; i < sims.length; i++) {
      final d = sims[i].displayName.trim().toLowerCase();
      final c = sims[i].carrier.trim().toLowerCase();
      if ((d.isNotEmpty && d == lower) || (c.isNotEmpty && c == lower)) return i;
    }
    for (var i = 0; i < sims.length; i++) {
      final icc = sims[i].iccId;
      if (icc != null && icc.isNotEmpty && raw.contains(icc)) return i;
    }
  }
  final match = RegExp(r'[0-9]+').firstMatch(raw);
  final wanted = match == null ? null : int.tryParse(match.group(0)!);
  if (wanted != null && raw.length < 8) {
    for (var i = 0; i < sims.length; i++) {
      if (sims[i].subId >= 0 && sims[i].subId == wanted) return i;
    }
    for (var i = 0; i < sims.length; i++) {
      final slot = sims[i].slot >= 0 ? sims[i].slot + 1 : i + 1;
      if (slot == wanted) return i;
    }
  }
  if (sims.length == 1) return 0;
  return -1;
}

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
    var apkSize = 0;
    for (final asset in assets) {
      final item = asset as Map;
      final name = (item['name'] as String? ?? '');
      if (name.toLowerCase().endsWith('.apk')) {
        apk = item['browser_download_url'] as String?;
        apkSize = (item['size'] as num?)?.toInt() ?? 0;
        break;
      }
    }
    if (apk == null) return null;
    final latest = cleanVersion(tag);
    if (_isNewer(latest, current)) return UpdateInfo(tag, apk, apkSize);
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
    showAppError(error);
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
    // منعيدش تشغيل التطبيق: بنسجل الخطأ ونوريه بس.
    logError(error.toString(), stack);
    showAppError(error);
  });
}

final GlobalKey<ScaffoldMessengerState> kMessenger =
    GlobalKey<ScaffoldMessengerState>();

void showAppError(Object error) {
  try {
    kMessenger.currentState?.showSnackBar(SnackBar(
      content: Text('حصل خطأ واتسجل في «سجل الأخطاء»: $error',
          maxLines: 3, overflow: TextOverflow.ellipsis),
    ));
  } catch (_) {}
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
          scaffoldMessengerKey: kMessenger,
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
  String _undoWhat = 'اتحذف';
  UpdateInfo? _update;
  String? _lastBackup;
  bool _busy = false;
  List<SimInfo> _sims = const [];
  bool _simNeedsPermission = false;
  bool _phoneAsked = false;
  List<CRow>? _simRows;
  // fix4: اسم الشريحة زي ما بيظهر ← subscriptionId، عشان نمسح نسخ الشريحة عن طريق الشريحة.
  final Map<String, int> _simSubByLabel = {};
  // fix4: آخر قراية لكل شريحة (للتقرير).
  final List<String> _simReadNotes = [];
  bool _simDirty = true;
  bool _simDirectOk = false;
  List<Map<String, dynamic>> _undoPlan = [];
  bool _moving = false;
  int _moveDone = 0;
  int _moveTotal = 0;
  String _progressLabel = 'بينقل';
  bool _downloading = false;
  bool _downloadReady = false;
  // updresume: حالة ملف التحديث اللي في «التنزيلات» (بيفضل بعد قفل التطبيق)
  bool _downloadPartial = false;
  String _updUri = '';
  String _updPath = '';
  String _updName = '';
  String _updEtag = '';
  String? _readyCachePath;
  double? _downloadProgress;
  int _downloadReceived = 0;
  int _downloadTotal = 0;
  String? _updateError;
  // v fix3: شريط التراجع بيظهر بعد العملية بس، وبيختفي لوحده.
  bool _undoVisible = false;
  Timer? _undoTimer;
  bool _reloadPending = false;

  bool get _dark => themeNotifier.value == ThemeMode.dark;
  bool get _working => _busy || _moving;

  @override
  void initState() {
    super.initState();
    _sortMode = prefsInt('sort', 0);
    _searchCtrl.addListener(_applyFilter);
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  @override
  void dispose() {
    _undoTimer?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  // -------------------------------------------------------- fix3: تقدم/نتيجة/تراجع

  /// أي عملية من الشاشة الرئيسية بتعدي من هنا: مفيش عمليتين مع بعض، شريط التراجع
  /// القديم بيختفي، ولو حصل خطأ مش متوقع الشاشة مبتفضلش مقفولة.
  Future<void> _guard(Future<void> Function() work) async {
    if (_working) {
      _toast('استنى العملية اللي شغالة تخلص.');
      return;
    }
    _hideUndo();
    try {
      await work();
    } catch (e, s) {
      unawaited(logError('action: $e', s));
      if (mounted) {
        setState(() {
          _busy = false;
          _moving = false;
          _status = 'حصل خطأ: $e';
        });
        await _resultDialog('حصل خطأ', ['$e']);
      }
    } finally {
      if (mounted && _working) {
        setState(() {
          _busy = false;
          _moving = false;
          _progressLabel = 'بينقل';
        });
      }
    }
  }

  /// بيبدأ مؤشر التقدم (من غير عدد)، وبيستنى فريم عشان يبان قبل الشغل التقيل.
  Future<void> _work(String label) async {
    if (!mounted) return;
    setState(() {
      _busy = true;
      _status = label;
    });
    await WidgetsBinding.instance.endOfFrame;
  }

  /// بيوقف المؤشر قبل نافذة أو صفحة بتستنى قرارك.
  void _idle([String status = '']) {
    if (!mounted) return;
    setState(() {
      _busy = false;
      _moving = false;
      _status = status;
    });
  }

  void _steps(String label, int total) {
    kManualOpen.clear();
    kSimRoutes.clear();
    if (!mounted) return;
    setState(() {
      _busy = true;
      _moving = true;
      _progressLabel = label;
      _moveDone = 0;
      _moveTotal = total;
    });
  }

  void _step(int done) {
    if (!mounted) return;
    setState(() => _moveDone = done);
  }

  void _toast(String message) {
    if (!mounted || message.trim().isEmpty) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(
      content: Text(message, maxLines: 3, overflow: TextOverflow.ellipsis),
      duration: const Duration(seconds: 4),
    ));
  }

  void _showUndo() {
    _undoTimer?.cancel();
    if (!mounted || _undoPlan.isEmpty) return;
    setState(() => _undoVisible = true);
    _undoTimer = Timer(const Duration(seconds: 15), _hideUndo);
  }

  void _hideUndo() {
    _undoTimer?.cancel();
    _undoTimer = null;
    if (mounted && _undoVisible) setState(() => _undoVisible = false);
  }

  /// نص التراجع: الصيغة فيها {n} مكان العدد (ونسخ قديمة من غيرها العدد في الآخر).
  String get _undoText => _undoWhat.contains('{n}')
      ? _undoWhat.replaceAll('{n}', '$_undoCount')
      : '$_undoWhat $_undoCount';

  Future<void> _undoFromMenu() async {
    if (_undoPlan.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('تراجع عن آخر عملية'),
        content: Text('آخر عملية: $_undoText.\nهترجع زي ما كانت قبلها.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('إلغاء'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('رجّعها'),
          ),
        ],
      ),
    );
    if (ok == true) await _undoDelete();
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
    // updresume: تقدم التنزيل جاي من الكود الأصلي (اللي بينزّل في التنزيلات)
    kContactsChannel.setMethodCallHandler((call) async {
      if (call.method == 'updProgress' && mounted && _downloading) {
        final m = _asMap(call.arguments);
        final got = (m['got'] as num?)?.toInt() ?? 0;
        final total = (m['total'] as num?)?.toInt() ?? 0;
        setState(() {
          _downloadReceived = got;
          if (total > 0) _downloadTotal = total;
          _downloadProgress =
              _downloadTotal > 0 ? (got / _downloadTotal).clamp(0.0, 1.0) : null;
        });
      }
      return null;
    });
    unawaited(_checkUpdate());
    unawaited(_loadUndo());
    final ok = await _ensurePermission();
    if (!ok) {
      if (!mounted) return;
      setState(() => _status = 'من غير إذن جهات الاتصال مش هينفع نعرض حاجة.');
      return;
    }
    await _load();
  }

  int get _updPct => _downloadTotal > 0
      ? ((_downloadReceived * 100) ~/ _downloadTotal).clamp(0, 100)
      : 0;

  String _updFinalName(String version) =>
      'A2R-Contacts-${cleanVersion(version)}.apk';

  Future<Map<String, dynamic>> _updNative(
      String method, Map<String, dynamic> args) async {
    try {
      return _asMap(await kContactsChannel.invokeMethod(method, args));
    } catch (e) {
      return {'ok': false, 'code': 'error', 'message': '$e'};
    }
  }

  Future<void> _saveUpdState(String version, String url, bool done) async {
    try {
      await prefs?.setString('upd_version', version);
      await prefs?.setString('upd_url', url);
      await prefs?.setInt('upd_total', _downloadTotal);
      await prefs?.setInt('upd_got', _downloadReceived);
      await prefs?.setString('upd_uri', _updUri);
      await prefs?.setString('upd_path', _updPath);
      await prefs?.setString('upd_name', _updName);
      await prefs?.setString('upd_etag', _updEtag);
      await prefs?.setBool('upd_done', done);
    } catch (_) {}
  }

  Future<void> _clearUpdState() async {
    _updUri = '';
    _updPath = '';
    _updName = '';
    _updEtag = '';
    _readyCachePath = null;
    _downloadPartial = false;
    try {
      for (final k in [
        'upd_version', 'upd_url', 'upd_total', 'upd_got', 'upd_uri',
        'upd_path', 'upd_name', 'upd_etag', 'upd_done',
      ]) {
        await prefs?.remove(k);
      }
    } catch (_) {}
  }

  /// updresume: عند فتح التطبيق — فيه تحديث نازل كامل/ناقص في التنزيلات من مرة فاتت؟
  Future<bool> _restoreUpdate() async {
    final version = prefs?.getString('upd_version') ?? '';
    final url = prefs?.getString('upd_url') ?? '';
    if (version.isEmpty || url.isEmpty) return false;
    if (!_isNewer(cleanVersion(version), kVersion)) {
      // اتثبّت خلاص أو بقى قديم: نمسح الملف والحالة
      await _updNative('updDelete', {
        'uri': prefs?.getString('upd_uri') ?? '',
        'path': prefs?.getString('upd_path') ?? '',
      });
      await _clearUpdState();
      return false;
    }
    _updUri = prefs?.getString('upd_uri') ?? '';
    _updPath = prefs?.getString('upd_path') ?? '';
    _updName = prefs?.getString('upd_name') ?? '';
    _updEtag = prefs?.getString('upd_etag') ?? '';
    final total = prefs?.getInt('upd_total') ?? 0;
    final done = prefs?.getBool('upd_done') ?? false;
    final info = await _updNative('updInfo', {'uri': _updUri, 'path': _updPath});
    var size = (info['size'] as num?)?.toInt() ?? -1;
    final sdk = (info['sdk'] as num?)?.toInt() ?? 0;
    if (size < 0) {
      // صلاحية التخزين اتشالت (أندرويد 6-9): النسبة من الحالة المحفوظة، والاستكمال بيطلبها تاني
      if (sdk >= 23 && sdk <= 28 && info['canWrite'] != true) {
        size = prefs?.getInt('upd_got') ?? 0;
      } else {
        await _clearUpdState(); // الملف اتمسح بإيد المستخدم
        return false;
      }
    }
    if (total > 0 && size > total) {
      await _updNative('updDelete', {'uri': _updUri, 'path': _updPath});
      await _clearUpdState();
      return false;
    }
    if (!mounted) return false;
    setState(() {
      _update = UpdateInfo(version, url, total);
      _downloadReceived = size;
      _downloadTotal = total;
      _downloadProgress = total > 0 ? (size / total).clamp(0.0, 1.0) : null;
    });
    if (done || (total > 0 && size == total)) {
      // كامل: نسخة كاش + فحص الحجم/النسخة/التوقيع قبل ما نقول «تثبيت»
      final cp = await _updNative('updCopy', {
        'uri': _updUri,
        'path': _updPath,
        'name': _updFinalName(version),
      });
      final cachePath = cp['cachePath'] as String? ?? '';
      if (cp['ok'] == true &&
          cachePath.isNotEmpty &&
          await _verifyApk(cachePath, quiet: true)) {
        if (!mounted) return true;
        setState(() {
          _downloadReady = true;
          _downloadPartial = false;
          _downloadProgress = 1;
          _readyCachePath = cachePath;
        });
        return true;
      }
      await _updNative('updDelete', {'uri': _updUri, 'path': _updPath});
      await _clearUpdState();
      if (mounted) setState(() => _update = null);
      return false;
    }
    if (!mounted) return true;
    setState(() {
      _downloadReady = false;
      _downloadPartial = true;
    });
    return true;
  }

  Future<void> _downloadUpdate() async {
    final info = _update;
    if (info == null || _downloading) return;
    if (_downloadReady) {
      await _installDownloaded();
      return;
    }
    // أندرويد 6-9: الكتابة في التنزيلات محتاجة صلاحية التخزين (10+ MediaStore من غير صلاحية)
    final probe = await _updNative('updInfo', {'uri': _updUri, 'path': _updPath});
    final sdk = (probe['sdk'] as num?)?.toInt() ?? 0;
    if (sdk >= 23 && sdk <= 28 && probe['canWrite'] != true) {
      final st = await ph.Permission.storage.request();
      if (!st.isGranted) {
        if (!mounted) return;
        setState(() => _updateError =
            'لازم تسمح بالتخزين علشان التحديث يتحفظ في التنزيلات ويكمل بعدين.');
        return;
      }
    }
    final savedVersion = prefs?.getString('upd_version') ?? '';
    final reuse = savedVersion == info.version && (_updUri.isNotEmpty || _updPath.isNotEmpty);
    if (!reuse && savedVersion.isNotEmpty) {
      // نسخة أحدث بتبدّل القديمة: نمسح ملفها من التنزيلات الأول
      await _updNative('updDelete', {
        'uri': prefs?.getString('upd_uri') ?? '',
        'path': prefs?.getString('upd_path') ?? '',
      });
      await _clearUpdState();
      _downloadReceived = 0;
    }
    if (!mounted) return;
    setState(() {
      _downloading = true;
      _downloadReady = false;
      _downloadPartial = false;
      _downloadProgress =
          _downloadTotal > 0 ? (_downloadReceived / _downloadTotal).clamp(0.0, 1.0) : 0;
      if (info.size > 0) _downloadTotal = info.size;
      _updateError = null;
    });
    final name = _updFinalName(info.version);
    final res = await _updNative('updDownload', {
      'url': info.apkUrl,
      'name': name,
      'partName': '$name.part',
      'uri': reuse ? _updUri : '',
      'path': reuse ? _updPath : '',
      'total': info.size,
      'etag': reuse ? _updEtag : '',
    });
    _updUri = res['uri'] as String? ?? _updUri;
    _updPath = res['path'] as String? ?? _updPath;
    _updName = res['name'] as String? ?? _updName;
    _updEtag = res['etag'] as String? ?? _updEtag;
    _downloadReceived = (res['size'] as num?)?.toInt() ?? _downloadReceived;
    final resTotal = (res['total'] as num?)?.toInt() ?? 0;
    if (resTotal > 0) _downloadTotal = resTotal;
    if (res['ok'] == true) {
      await _saveUpdState(info.version, info.apkUrl, true);
      _readyCachePath = res['cachePath'] as String?;
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _downloadProgress = 1;
        _downloadReady = true;
        _downloadPartial = false;
      });
      final cp = _readyCachePath;
      if (cp != null && cp.isNotEmpty) await _installApk(cp);
      return;
    }
    // وقف/اتلغى: اللي نزل بيفضل في التنزيلات والحالة بتتحفظ للاستكمال
    if (_updUri.isNotEmpty || _updPath.isNotEmpty) {
      await _saveUpdState(info.version, info.apkUrl, false);
    }
    if (!mounted) return;
    setState(() {
      _downloading = false;
      _downloadPartial = _downloadReceived > 0;
      _downloadProgress =
          _downloadTotal > 0 ? (_downloadReceived / _downloadTotal).clamp(0.0, 1.0) : null;
      _updateError = res['code'] == 'cancel'
          ? null
          : (_downloadPartial
              ? 'التنزيل وقف عند $_updPct% — دوس «استكمال التحميل» وهنكمّل من مكان ما وقف.'
              : 'مش قادر ينزل التحديث: ${res['message'] ?? ''}');
    });
  }

  /// قبل التسطيب: نتأكد إن الملف APK لنفس التطبيق، أحدث، وبنفس التوقيع.
  Future<bool> _verifyApk(String path, {bool quiet = false}) async {
    Map<String, dynamic> res;
    try {
      res = _asMap(await kContactsChannel.invokeMethod('verifyApk', {'path': path}));
    } catch (e) {
      res = {'ok': false, 'code': 'error', 'message': '$e'};
    }
    if (res['ok'] == true) return true;
    unawaited(logError('verifyApk: ${res['code']} ${res['message']}', null));
    try {
      final file = File(path);
      if (file.existsSync()) file.deleteSync();
    } catch (_) {}
    if (quiet || !mounted) return false;
    setState(() {
      _downloadReady = false;
      _updateError = 'الملف مش هيتسطب: ${res['message']}';
    });
    return false;
  }

  Future<void> _installApk(String path) async {
    if (!await _verifyApk(path)) {
      // الملف الكامل اللي في التنزيلات طلع مش صالح: نمسحه علشان ميعرضش «تثبيت» تاني
      if (_downloadReady || path == _readyCachePath) {
        await _updNative('updDelete', {'uri': _updUri, 'path': _updPath});
        await _clearUpdState();
        if (mounted) setState(() => _downloadReady = false);
      }
      return;
    }
    try {
      final allowed =
          await kContactsChannel.invokeMethod<bool>('canInstall') ?? true;
      if (!allowed) {
        if (!mounted) return;
        setState(() => _updateError =
            'اسمح للتطبيق إنه يسطّب من الشاشة اللي هتفتح، وبعدين دوس «تثبيت» تاني.');
        await kContactsChannel.invokeMethod('openInstallSettings');
        return;
      }
    } catch (_) {}
    try {
      final name = path.split('/').last;
      await AndroidIntent(
        action: 'action_view',
        data: 'content://$kAppId.fileprovider/apk/$name',
        type: 'application/vnd.android.package-archive',
        flags: const [1, 268435456],
      ).launch();
      if (!mounted) return;
      setState(() => _updateError = null);
    } catch (e) {
      if (!mounted) return;
      setState(() => _updateError =
          'التحديث اتنزل، بس التسطيب محتاج تسمح للتطبيق إنه يسطّب. دوس «تثبيت» تاني ووافق.');
    }
  }

  Future<void> _installDownloaded() async {
    final info = _update;
    if (info == null) return;
    var path = _readyCachePath;
    if (path == null || path.isEmpty || !File(path).existsSync()) {
      // الأصل في التنزيلات: نعمل نسخة كاش للفحص/التثبيت
      final cp = await _updNative('updCopy', {
        'uri': _updUri,
        'path': _updPath,
        'name': _updFinalName(info.version),
      });
      path = cp['cachePath'] as String? ?? '';
      if (cp['ok'] != true || path.isEmpty) {
        if (!mounted) return;
        setState(() {
          _downloadReady = false;
          _updateError = 'الملف مش موجود في التنزيلات، نزّله تاني.';
        });
        return;
      }
      _readyCachePath = path;
    }
    await _installApk(path);
  }

  Future<void> _openUpdatePage() async {
    final info = _update;
    if (info == null) return;
    try {
      await launchUrl(Uri.parse(info.apkUrl),
          mode: LaunchMode.externalApplication);
    } catch (_) {}
  }

  Future<void> _checkUpdate() async {
    if (_downloading) return;
    await _restoreUpdate(); // اللي نزل قبل كده الأول (حتى لو مفيش نت)
    final info = await checkForUpdate(kVersion);
    if (!mounted || info == null) return;
    final cur = _update;
    if (cur == null) {
      setState(() => _update = info);
    } else if (_isNewer(cleanVersion(info.version), cleanVersion(cur.version))) {
      // في أحدث من اللي نازل: يتعرض هو، والقديم بيتمسح وقت ما التنزيل يبدأ
      setState(() {
        _update = info;
        _downloadReady = false;
        _downloadPartial = false;
        _downloadReceived = 0;
        _downloadTotal = info.size;
        _downloadProgress = null;
        _updateError = null;
      });
    } else if (info.size > 0 && _downloadTotal <= 0) {
      setState(() => _downloadTotal = info.size);
    }
  }

  Future<void> _load({bool showSpinner = true}) async {
    // fix3: لو في قراية شغالة، نقرا تاني بعدها عشان التغيير الجديد يبان (كان بيتساب).
    if (_loading) {
      _reloadPending = true;
      return;
    }
    _reloadPending = false;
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
      // إذن الهاتف بيتطلب مرة واحدة في كل تشغيل، حتى لو مفيش أسماء شريحة ظاهرة.
      if (!_phoneAsked) {
        _phoneAsked = true;
        _sims = await loadSims();
      }
      _simNeedsPermission = _sims.isEmpty;
      if (_simDirty || _simRows == null) await _readSimRows();
      final simRows = _simRows ?? const <CRow>[];
      if (_sims.isNotEmpty) rows = rows.map(_withSimLabel).toList();
      if (simRows.isNotEmpty) {
        // الأسماء اتقرت من الشريحة نفسها، فنشيل نسخة النظام عشان متتكررش
        // (أرقام الخدمة SDN بتفضل لأنها مش من ضمن الأسماء).
        // fix4: لكل شريحة لوحدها، ونسخ الشريحة اللي ظاهرة من غير حساب ولا رقم
        // (حصل على vivo) بتتعرف من الاسم وتتشال برضو.
        final direct = simRows.map((r) => r.accountLabel).toSet();
        final simNames = simRows.map((r) => nameKey(r.name)).toSet();
        rows = rows
            .where((r) =>
                !isSimMirrorRow(r, direct, simNames, allDirect: _simDirectOk))
            .toList();
      }
      if (simRows.isNotEmpty) {
        rows = [...rows, ...simRows]..sort((a, b) {
            final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
            if (byName != 0) return byName;
            return a.number.compareTo(b.number);
          });
      }
      if (!mounted) return;
      // fix5: «المكرر» وعلامة «مكرر» بيتحسبوا بنفس طريقة مراجعة المكرر في «كل الأماكن»
      // (نسخة نسخة، من غير التطبيقات)، عشان ميبقاش الزرار بيقول 16 والمراجعة تقول مفيش.
      Map<String, int> counts;
      try {
        counts = dupCountsOf(await _copiesEverywhere());
      } catch (e, s) {
        unawaited(logError('dupCounts: $e', s));
        counts = <String, int>{};
        for (final row in rows) {
          if (isAppAccountType(row.accountType)) continue;
          final key = duplicateKey(row.number);
          if (key == null) continue;
          counts[key] = (counts[key] ?? 0) + 1;
        }
      }
      if (!mounted) return;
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
          if (showSpinner || _status.isEmpty) {
            _status = _simNeedsPermission
                ? 'الأسماء اللي على الشريحة ظاهرة، ومحتاج إذن الهاتف عشان يعرف رقم الشريحة'
                : 'اضغط على أي اسم للخيارات · علّم من المربع عشان تحدد';
          }
        }
        _applyFilter();
      });
      if (_reloadPending) unawaited(_load(showSpinner: false));
    } catch (e, s) {
      unawaited(logError('load: $e', s));
      if (!mounted) return;
      setState(() {
        _loading = false;
        _status = 'حصل خطأ في قراءة جهات الاتصال: $e';
      });
      if (_reloadPending) unawaited(_load(showSpinner: false));
    }
  }

  /// بيقرا الأسماء من كل شريحة لوحدها (SIM 1 و SIM 2 كل واحدة باسمها).
  Future<void> _readSimRows() async {
    final rows = <CRow>[];
    var allOk = true;
    _simSubByLabel.clear();
    _simReadNotes.clear();
    final info = await simAdnInfo();
    if (!info.usable) {
      _simRows = rows;
      _simDirectOk = false;
      _simDirty = false;
      return;
    }
    for (final file in info.files) {
      final subId = (file['subscriptionId'] as num?)?.toInt() ?? -1;
      final slot = (file['slot'] as num?)?.toInt() ?? 0;
      var label = 'SIM ${slot + 1}';
      for (var i = 0; i < _sims.length; i++) {
        if (_sims[i].slot == slot) label = simTitle(_sims[i], i);
      }
      _simSubByLabel[label] = subId;
      _simSubByLabel['SIM ${slot + 1}'] = subId;
      final res = await simReadRecords(subId);
      _simReadNotes.add('$label: ${res['ok'] == true ? 'اتقرت' : 'فشلت'}'
          ' · ${(res['records'] as List?)?.length ?? 0} اسم'
          '${res['via'] == 'mirror' ? ' · من نسخة الموبايل للشريحة' : res['via'] != null ? ' · ${res['via']}' : ''}'
          '${'${res['message'] ?? ''}'.isNotEmpty ? ' · ${res['message']}' : ''}');
      if (res['ok'] != true) {
        allOk = false;
        unawaited(logError(
            'simRead SIM ${slot + 1}: ${res['code']} ${res['message']}', null));
        continue;
      }
      final records = (res['records'] as List?) ?? const [];
      var index = 0;
      for (final item in records) {
        if (item is! Map) continue;
        final number = ((item['number'] as String?) ?? '').trim();
        final name = ((item['name'] as String?) ?? '').trim();
        if (number.isEmpty && name.isEmpty) continue;
        final record = (item['record'] as num?)?.toInt() ?? -1;
        index++;
        rows.add(CRow(
          contactId: 'sim:$subId:$record:$index',
          name: name.isEmpty ? 'بدون اسم' : name,
          number: number,
          accountLabel: label,
          accountType: kSimRowType,
          accountName: label,
        ));
      }
    }
    _simRows = rows;
    _simDirectOk = allOk;
    _simDirty = false;
  }

  /// fix5: سطر مكرر = رقمه موجود في أكتر من نسخة (مش تطبيقات). سطور التطبيقات لوحدها مش بتتعلم.
  bool _isDupRow(CRow r) {
    if (isAppAccountType(r.accountType)) return false;
    final k = duplicateKey(r.number);
    return k != null && (_duplicates[k] ?? 0) > 1;
  }

  void _applyFilter() {
    final query = _searchCtrl.text.trim();
    var list = _all;
    if (_accountFilter != null) {
      list = list.where((r) => r.accountLabel == _accountFilter).toList();
    }
    if (_dupOnly) {
      list = list
          .where((r) => _isDupRow(r))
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
    _hideUndo();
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

  /// بيجيب جهات الاتصال كاملة (كل البيانات والصورة) عشان النسخة الاحتياطية.
  Future<List<Contact>> _fullContacts(Iterable<String> ids) async {
    final wanted = ids.where((id) => !isSimRowId(id)).toSet();
    if (wanted.isEmpty) return [];
    if (wanted.length > 25) {
      final all =
          await FlutterContacts.getAll(properties: ContactProperties.all);
      return all.where((c) => wanted.contains(c.id)).toList();
    }
    final out = <Contact>[];
    for (final id in wanted) {
      final c = await FlutterContacts.get(id, properties: ContactProperties.all);
      if (c != null) out.add(c);
    }
    return out;
  }

  String _primaryAccountKey(Contact c) {
    final accounts = [...?c.metadata?.accounts]
      ..sort((a, b) => accountPriority(a.type).compareTo(accountPriority(b.type)));
    if (accounts.isEmpty) return '';
    return '${accounts.first.type}|${accounts.first.name}';
  }

  /// vCard كامل: جهة واحدة لكل جهة اتصال (مش لكل رقم)، بالصورة وكل البيانات،
  /// ومعاها الحساب في X-A2R-ACCOUNT عشان الاسترجاع يرجعها مكانها.
  Future<String> _vcard(List<CRow> rows) async {
    final contacts = await _fullContacts(rows.map((r) => r.contactId));
    final out = <Contact>[];
    for (final c in contacts) {
      final copy = cleanContact(c);
      final key = _primaryAccountKey(c);
      if (key.isNotEmpty) {
        copy.extras = [VCardExtra(name: kAccountExtra, value: key)];
      }
      out.add(copy);
    }
    for (final row in rows.where((r) => isSimRowId(r.contactId))) {
      final c = Contact(
        name: _unnamed(row) ? null : Name(first: row.name),
        phones: [if (row.number.isNotEmpty) Phone(number: row.number)],
      );
      c.extras = [VCardExtra(name: kAccountExtra, value: '$kSimRowType|${row.accountLabel}')];
      out.add(c);
    }
    return FlutterContacts.vCard.exportAll(out);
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
      await file.writeAsString(await _vcard(rows), encoding: utf8);
      return file.path;
    } catch (e, s) {
      unawaited(logError('backup: $e', s));
      return null;
    }
  }

  Future<void> _shareBackup(String path) async {
    try {
      await Share.shareXFiles([XFile(path)], text: 'نسخة جهات الاتصال');
    } catch (_) {}
  }

  Future<void> _restoreBackup() async {
    await _work('بيدور على نسخة احتياطية...');
    var files = <File>[];
    try {
      final dir = await getApplicationDocumentsDirectory();
      files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.toLowerCase().endsWith('.vcf'))
          .toList()
        ..sort((a, b) => b.path.compareTo(a.path));
    } catch (_) {}
    if (!mounted) return;
    if (files.isEmpty) {
      _idle('مفيش نسخة احتياطية محفوظة على الجهاز.');
      _toast(_status);
      return;
    }
    final latest = files.first;
    final fileName = latest.path.split('/').last;
    String text;
    try {
      text = await latest.readAsString();
    } catch (e) {
      _idle('مش قادر يقرا النسخة: $e');
      _toast(_status);
      return;
    }
    await _importVcards(text, 'النسخة: $fileName');
  }

  Future<void> _openNamesFile() async {
    setState(() => _status = 'بيفتح ملف الأسماء...');
    final text = await pickVcfFile();
    if (!mounted) return;
    if (text == null || text.trim().isEmpty) {
      setState(() => _status = 'مفيش ملف اتفتح.');
      return;
    }
    await _work('بيقرا الملف...');
    final entries = parseVcards(text);
    if (entries.isEmpty) {
      _idle('الملف مش فيه أسماء مفهومة.');
      _toast(_status);
      return;
    }
    final existing = <String>{};
    for (final row in _all) {
      final key = duplicateKey(row.number);
      if (key != null) existing.add(key);
    }
    _idle();
    final picked = await Navigator.push<List<Map<String, dynamic>>>(
      context,
      MaterialPageRoute(
        builder: (_) => NamesFilePage(
          entries: entries,
          existing: existing,
          dark: _dark,
        ),
      ),
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    await _addEntries(picked, 'الملف');
  }

  Future<void> _importVcards(String text, String sourceName) async {
    await _work('بيقرا $sourceName...');
    final entries = parseVcards(text);
    if (entries.isEmpty) {
      _idle('$sourceName مفيهاش أسماء.');
      _toast(_status);
      return;
    }
    final existing = <String>{};
    for (final row in _all) {
      final key = duplicateKey(row.number);
      if (key != null) existing.add(key);
    }
    final pending = <Map<String, dynamic>>[];
    var skipped = 0;
    for (final entry in entries) {
      final all = (entry['numbers'] as List).cast<String>();
      final name = (entry['name'] as String).trim();
      final numbers = all.where((n) {
        final key = duplicateKey(n);
        return key == null || !existing.contains(key);
      }).toList();
      if (all.isEmpty && name.isEmpty) {
        skipped++;
        continue;
      }
      if (all.isNotEmpty && numbers.isEmpty) {
        skipped++;
        continue;
      }
      for (final number in numbers) {
        final key = duplicateKey(number);
        if (key != null) existing.add(key);
      }
      pending.add({
        ...entry,
        'name': name,
        'numbers': numbers,
      });
    }
    if (!mounted) return;
    _idle();
    if (pending.isEmpty) {
      _idle('كل اللي في $sourceName موجود عندك بالفعل.');
      _toast(_status);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('استرجاع أسماء'),
        content: Text(
            '$sourceName: فيها ${entries.length} اسم. هيتضاف ${pending.length} اسم'
            '${skipped > 0 ? '، و$skipped موجودين عندك أصلاً' : ''}.\n'
            'الأسماء الموجودة مش هتتكرر.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('إلغاء'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('ضيفهم'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _addEntries(pending, sourceName);
  }

  Future<void> _addEntries(
      List<Map<String, dynamic>> pending, String sourceName) async {
    if (pending.isEmpty) return;
    var targets = <Target>[];
    Target? fallback;
    try {
      targets = await loadTargets();
      fallback = await defaultTarget(targets);
    } catch (_) {}
    if (!mounted) return;

    _steps('بيضيف', pending.length);
    await WidgetsBinding.instance.endOfFrame;
    var done = 0;
    var failed = 0;
    final reasons = <String>{};
    for (final item in pending) {
      final name = ((item['name'] as String?) ?? '').trim();
      final numbers = ((item['numbers'] as List?) ?? const []).cast<String>();
      final note = ((item['note'] as String?) ?? '').trim();
      final account = ((item['account'] as String?) ?? '').trim();
      Target? target;
      if (account.isNotEmpty) {
        final type = account.split('|').first;
        for (final t in targets) {
          if (t.key == account) target = t;
        }
        if (target == null && isLocalType(type) && type != kSimRowType) {
          for (final t in targets) {
            if (t.isLocal) target = t;
          }
        }
      }
      final marker = note.indexOf('الحساب:');
      if (target == null && marker >= 0) {
        final label = note.substring(marker + 'الحساب:'.length).trim();
        for (final t in targets) {
          if (t.label == label) target = t;
        }
      }
      target ??= fallback;
      final wanted = numbers.map(duplicateKey).toSet();
      var contact = item['contact'] as Contact?;
      if (contact != null) {
        // الأرقام اللي موجودة عندك أصلاً متتضافش تاني.
        contact = contact.copyWith(
          phones: contact.phones
              .where((p) => wanted.contains(duplicateKey(p.number)))
              .toList(),
        );
      } else {
        contact = Contact(
          name: name.isEmpty ? null : Name(first: name),
          phones: [for (final number in numbers) Phone(number: number)],
        );
      }
      try {
        if (target == null) {
          await FlutterContacts.create(contact);
        } else {
          await createInTarget(contact, target);
        }
        done++;
      } catch (e, s) {
        failed++;
        reasons.add('$e');
        unawaited(logError('add from $sourceName: $e', s));
      }
      if (!mounted) return;
      _step(done + failed);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _moving = false;
      _status = 'اتضاف $done اسم من $sourceName'
          '${failed > 0 ? ' · فشل $failed' : ''}';
    });
    if (failed == 0) _toast(_status);
    if (failed > 0) {
      await _resultDialog(
        'حصلت مشكلة في الإضافة',
        ['اتضاف $done', 'فشل $failed', 'السبب: ${reasons.take(3).join(' / ')}'],
      );
    }
    await _load(showSpinner: false);
  }

  /// نافذة نتيجة واضحة: اتعمل كام، فشل كام، وليه.
  Future<void> _resultDialog(String title, List<String> lines) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final line in lines.where((l) => l.trim().isNotEmpty))
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(line, style: const TextStyle(fontSize: 13)),
                ),
            ],
          ),
        ),
        actions: [
          if (kManualOpen.isNotEmpty)
            TextButton(
              onPressed: () {
                Navigator.pop(context);
                unawaited(_openManualQueue());
              },
              child: Text(kManualOpen.length == 1
                  ? 'افتحها في تطبيق الأسماء'
                  : 'افتحهم في تطبيق الأسماء (${kManualOpen.length})'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('تمام'),
          ),
        ],
      ),
    );
  }

  /// fix5: يفتح الجهات اللي الموبايل رفض مسحها واحدة واحدة في تطبيق الأسماء بتاع الموبايل.
  Future<void> _openManualQueue() async {
    final queue = List<String>.from(kManualOpen);
    kManualOpen.clear();
    for (var i = 0; i < queue.length; i++) {
      var opened = false;
      try {
        opened = await kContactsChannel
                .invokeMethod<bool>('openContact', {'contactId': queue[i]}) ==
            true;
      } catch (_) {}
      if (!opened) {
        _toast('مقدرتش أفتح تطبيق الأسماء');
        break;
      }
      if (i == queue.length - 1 || !mounted) break;
      final next = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('امسحها من تطبيق الأسماء'),
          content: Text('لما تخلص ارجع هنا. فاضل ${queue.length - i - 1}.'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('كفاية')),
            TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text('اللي بعده (${i + 2} من ${queue.length})')),
          ],
        ),
      );
      if (next != true) break;
    }
    _simDirty = true;
    await _load(showSpinner: false);
  }

  Future<void> _saveNamesFile() async {
    if (_all.isEmpty) {
      setState(() => _status = 'مفيش أسماء تحفظها.');
      return;
    }
    final contacts = _all.map((r) => r.contactId).toSet().length;
    final stamp = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '')
        .replaceAll('-', '')
        .split('.')
        .first;
    await _work('بيجهز ملف الأسماء ($contacts جهة)...');
    final text = await _vcard(_all);
    _idle();
    final uri = await saveVcfFile('A2R-Contacts-$stamp.vcf', text);
    if (!mounted) return;
    _idle(uri == null
        ? 'مفيش ملف اتحفظ.'
        : 'اتحفظ ملف فيه $contacts جهة اتصال');
    _toast(_status);
  }

  // -------------------------------------------------------- الحذف والتراجع

  /// الجهات اللي متعلّم منها جزء من أرقامها بس.
  Set<String> _partialContacts(List<CRow> rows) {
    final picked = <String, int>{};
    for (final row in rows) {
      if (isSimRowId(row.contactId)) continue;
      picked[row.contactId] = (picked[row.contactId] ?? 0) + 1;
    }
    final out = <String>{};
    for (final entry in picked.entries) {
      final total = _all.where((r) => r.contactId == entry.key).length;
      if (entry.value < total) out.add(entry.key);
    }
    return out;
  }

  Future<void> _confirmDelete() async {
    final rows = _selectedRows;
    if (rows.isEmpty) {
      setState(() => _status = 'علّم على الأرقام الأول.');
      return;
    }
    final contacts = rows.map((r) => r.contactId).toSet().length;
    final partial = _partialContacts(rows);
    final extra = partial.isNotEmpty
        ? ' في ${partial.length} جهة متعلّم منها رقم من كذا رقم: «احذف المعلّم بس» '
            'هيشيل الأرقام دي بس والجهة تفضل بباقي أرقامها.'
        : '';
    final dark = _dark;
    final choice = await showDialog<int>(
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
            onPressed: () => Navigator.pop(context, 0),
            child: const Text('إلغاء'),
          ),
          if (partial.isNotEmpty)
            TextButton(
              onPressed: () => Navigator.pop(context, 2),
              child: const Text('احذف الجهة كلها',
                  style: TextStyle(color: kRed)),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context, 1),
            child: Text(partial.isNotEmpty ? 'احذف المعلّم بس' : 'احذف',
                style: const TextStyle(color: kRed)),
          ),
        ],
      ),
    );
    if (choice == 1) await _doDelete(rows, numbersOnly: true);
    if (choice == 2) await _doDelete(rows);
  }

  Future<File> _undoFile() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/undo.json');
  }

  Future<void> _saveUndo() async {
    // fix3: الشريط بيظهر بعد العملية بس (مش مع كل فتح للتطبيق) وبيختفي بعد 15 ثانية.
    if (_undoPlan.isEmpty) {
      _hideUndo();
    } else {
      _showUndo();
    }
    try {
      final file = await _undoFile();
      if (_undoPlan.isEmpty) {
        if (file.existsSync()) file.deleteSync();
        return;
      }
      await file.writeAsString(jsonEncode({
        'count': _undoCount,
        'what': _undoWhat,
        'backup': _lastBackup,
        'plan': _undoPlan,
      }));
    } catch (e, s) {
      unawaited(logError('undo save: $e', s));
    }
  }

  int _undoCount = 0;

  Future<void> _loadUndo() async {
    try {
      final file = await _undoFile();
      if (!file.existsSync()) return;
      final map = jsonDecode(await file.readAsString()) as Map;
      final plan = ((map['plan'] as List?) ?? const [])
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(m))
          .toList();
      if (plan.isEmpty || !mounted) return;
      setState(() {
        _undoPlan = plan;
        _undoCount = (map['count'] as num?)?.toInt() ?? plan.length;
        _undoWhat = (map['what'] as String?) ?? 'اتحذف';
        _lastBackup = map['backup'] as String?;
      });
    } catch (_) {}
  }

  Future<void> _doDelete(List<CRow> rows, {bool numbersOnly = false}) async {
    await _work('بيعمل نسخة احتياطية قبل الحذف...');
    final backup = await _saveBackup(rows);
    if (backup == null) {
      setState(() {
        _busy = false;
        _status = 'مفيش حاجة اتمسحت: مش قادر أعمل النسخة الاحتياطية.';
      });
      return;
    }
    final plan = <Map<String, dynamic>>[];
    final reasons = <String>{};
    var failed = 0;
    var deletedContacts = 0;
    var deletedNumbers = 0;
    var touchedSim = false;
    final partial = numbersOnly ? _partialContacts(rows) : <String>{};
    final byContact = <String, List<CRow>>{};
    for (final row in rows) {
      byContact.putIfAbsent(row.contactId, () => []).add(row);
    }
    final fullIds = <String>[];
    var step = 0;
    _steps('بيحذف', byContact.length);
    for (final entry in byContact.entries) {
      final id = entry.key;
      if (isSimRowId(id) || partial.contains(id)) _step(++step);
      if (isSimRowId(id)) {
        touchedSim = true;
        for (final row in entry.value) {
          final name = _unnamed(row) ? '' : row.name;
          final res = await simDeleteRecord(
              simRowSub(id), simRowRecord(id), name, row.number);
          if (res['ok'] == true) {
            deletedNumbers++;
            plan.add({
              'kind': 'sim',
              'subId': simRowSub(id),
              'name': name,
              'number': row.number,
            });
          } else {
            failed++;
            reasons.add('${simReason('${res['code']}')}: ${res['message']}');
            unawaited(logError('simDelete: ${res['code']} ${res['message']}', null));
          }
        }
        continue;
      }
      if (partial.contains(id)) {
        for (final row in entry.value) {
          Map<String, dynamic> res;
          try {
            res = _asMap(await kContactsChannel.invokeMethod(
                'deletePhone', {'contactId': id, 'number': row.number}));
          } catch (e) {
            res = {'ok': false, 'code': 'error', 'message': '$e'};
          }
          if (res['ok'] == true) {
            deletedNumbers++;
            plan.add({'kind': 'phones', 'rows': res['rows']});
          } else {
            failed++;
            reasons.add('${res['message']}');
            unawaited(logError('deletePhone: ${res['code']} ${res['message']}', null));
          }
        }
        continue;
      }
      fullIds.add(id);
    }
    if (fullIds.isNotEmpty) {
      // fix3: على دفعات صغيرة عشان التقدم يبان، وفشل دفعة ميوقفش الباقي.
      final full = <String, Contact>{
        for (final c in await _fullContacts(fullIds))
          if (c.id != null) c.id!: c,
      };
      // fix4: المسح بيتأكد إن الجهة اتمسحت فعلًا (قبل كده كان بيقول «اتحذف» حتى لو أندرويد
      // متمسحش حاجة، زي نسخ الشريحة على vivo). اللي يفضل بنحاول نمسحه من الشريحة نفسها.
      for (var k = 0; k < fullIds.length; k += 5) {
        final chunk = fullIds.sublist(k, (k + 5).clamp(0, fullIds.length));
        Map<String, dynamic> res;
        try {
          res = _asMap(await kContactsChannel
              .invokeMethod('deleteContacts', {'ids': chunk}));
        } catch (e, s) {
          res = {'ok': false, 'message': '$e', 'deleted': [], 'remaining': []};
          unawaited(logError('delete: $e', s));
        }
        final gone = {for (final d in (res['deleted'] as List? ?? const [])) '$d'};
        for (final id in gone) {
          final c = full[id];
          if (c == null) continue;
          plan.add({
            'kind': 'full',
            'contact': c.toJson(),
            'account': _primaryAccountKey(c),
          });
        }
        deletedContacts += gone.length;
        final remaining = (res['remaining'] as List? ?? const []).whereType<Map>();
        final handled = <String>{...gone};
        for (final r in remaining) {
          final id = '${r['id']}';
          handled.add(id);
          final types = [for (final t in (r['types'] as List? ?? const [])) '$t'];
          final simOk = await _deleteViaSim(byContact[id] ?? const [], plan);
          if (simOk) {
            deletedContacts++;
            touchedSim = true;
            continue;
          }
          failed++;
          if (types.isEmpty && !kManualOpen.contains(id)) kManualOpen.add(id);
          final why = types.isEmpty
              ? 'نسخة الموبايل للشريحة، والموبايل مش بيسمح تتمسح من هنا'
              : 'حساب ${types.map((t) => t.isEmpty ? 'الجهاز' : t).toSet().join('/')} رفض المسح';
          reasons.add(why);
          unawaited(logError(
              'delete $id: still there · types=${types.join(',')} · visible=${r['visible']}',
              null));
        }
        // لو القناة نفسها فشلت.
        for (final id in chunk) {
          if (handled.contains(id)) continue;
          failed++;
          reasons.add('${res['message']}');
        }
        step += chunk.length;
        _step(step);
      }
    }
    if (!mounted) return;
    setState(() {
      if (plan.isNotEmpty) {
        _undoPlan = plan;
        _undoCount = deletedContacts + deletedNumbers;
        _undoWhat = 'اتحذف {n}';
        _lastBackup = backup;
      }
      _selected.clear();
      _busy = false;
      _moving = false;
      if (touchedSim) _simDirty = true;
      _status = 'اتحذف'
          '${deletedContacts > 0 ? ' $deletedContacts جهة اتصال' : ''}'
          '${deletedNumbers > 0 ? ' $deletedNumbers رقم' : ''}'
          '${failed > 0 ? ' · فشل $failed' : ''}';
    });
    if (plan.isNotEmpty) await _saveUndo();
    if (failed == 0) _toast(_status);
    if (failed > 0) {
      await _resultDialog('الحذف مكملش كله', [
        'اتحذف ${deletedContacts + deletedNumbers}',
        'فشل $failed',
        'السبب: ${reasons.take(3).join(' / ')}',
        if (kManualOpen.isNotEmpty)
          'الموبايل ده مش بيسمح يتمسحوا غير من تطبيق الأسماء بتاعه. افتحهم وامسحهم من هناك.',
        '${kSimRoutes.contains('mirror_sync') ? 'ملحوظة: نسخ الشريحة اتشالت من الموبايل، ولو الشريحة نفسها لسه فيها ممكن ترجع بعد إعادة التشغيل.' : ''}',
      ]);
    } else if (kSimRoutes.contains('mirror_sync')) {
      await _resultDialog('اتحذف', [_status, '${kSimRoutes.contains('mirror_sync') ? 'ملحوظة: نسخ الشريحة اتشالت من الموبايل، ولو الشريحة نفسها لسه فيها ممكن ترجع بعد إعادة التشغيل.' : ''}']);
    }
    await _load(showSpinner: false);
  }

  /// fix4: بيمسح نسخة الشريحة اللي الموبايل عاملها عن طريق الشريحة نفسها (الاسم + الرقم).
  /// بيدوّر على الاسم في أسماء الشريحة اللي اتقرت، ولو ملقاش بيجرب كل شريحة.
  Future<bool> _deleteViaSim(List<CRow> rows, List<Map<String, dynamic>> plan) async {
    if (rows.isEmpty) return false;
    final simRows = _simRows ?? const <CRow>[];
    var any = false;
    for (final row in rows) {
      final key = nameKey(row.name);
      final matches = simRows.where((s) =>
          nameKey(s.name) == key &&
          (row.number.isEmpty ||
              duplicateKey(s.number) == duplicateKey(row.number))).toList();
      final tries = matches.isNotEmpty
          ? matches
          : [
              if (row.number.isNotEmpty)
                for (final sub in {
                  ..._simSubByLabel.values,
                  for (final x in _sims)
                    if (x.subId >= 0) x.subId,
                })
                  CRow(
                    contactId: 'sim:$sub:-1:0',
                    name: row.name,
                    number: row.number,
                    accountLabel: 'SIM',
                    accountType: kSimRowType,
                    accountName: 'SIM',
                  ),
            ];
      for (final s in tries) {
        final name = _unnamed(s) ? '' : s.name;
        final res = await simDeleteRecord(
            simRowSub(s.contactId), simRowRecord(s.contactId), name, s.number);
        if (res['ok'] == true) {
          any = true;
          plan.add({
            'kind': 'sim',
            'subId': simRowSub(s.contactId),
            'name': name,
            'number': s.number,
          });
          break;
        }
      }
    }
    if (any) _simDirty = true;
    return any;
  }

  Future<void> _undoDelete() async {
    final plan = _undoPlan;
    if (plan.isEmpty) return;
    _hideUndo();
    _steps('بيرجّع', plan.length);
    await WidgetsBinding.instance.endOfFrame;
    var restored = 0;
    var failed = 0;
    final reasons = <String>{};
    var targets = <Target>[];
    Target? fallback;
    try {
      targets = await loadTargets();
      fallback = await defaultTarget(targets);
    } catch (_) {}
    for (final item in plan) {
      try {
        switch (item['kind']) {
          case 'full':
            final contact = cleanContact(
                Contact.fromJson(Map<String, dynamic>.from(item['contact'] as Map)));
            final key = (item['account'] as String?) ?? '';
            final type = key.split('|').first;
            Target? target;
            for (final t in targets) {
              if (t.key == key) target = t;
            }
            if (target == null && key.isNotEmpty && isLocalType(type)) {
              for (final t in targets) {
                if (t.isLocal) target = t;
              }
            }
            target ??= fallback;
            if (target == null) {
              await FlutterContacts.create(contact);
            } else {
              await createInTarget(contact, target);
            }
          case 'phones':
            final res = _asMap(await kContactsChannel
                .invokeMethod('addPhones', {'rows': item['rows']}));
            if (res['ok'] != true) throw '${res['message']}';
          case 'raw':
            final res = _asMap(await kContactsChannel
                .invokeMethod('restoreRaws', {'items': item['items']}));
            if (res['ok'] != true) throw '${res['message']}';
          case 'names':
            final res = _asMap(await kContactsChannel
                .invokeMethod('restoreNames', {'items': item['items']}));
            if (res['ok'] != true) throw '${res['message']}';
          case 'simname':
            final res = await simUpdateRecord(
              (item['subId'] as num?)?.toInt() ?? -1,
              (item['record'] as num?)?.toInt() ?? -1,
              (item['newName'] as String?) ?? '',
              (item['number'] as String?) ?? '',
              (item['oldName'] as String?) ?? '',
              (item['number'] as String?) ?? '',
            );
            if (res['ok'] != true) {
              throw '${simReason('${res['code']}')}: ${res['message']}';
            }
            _simDirty = true;
          case 'sim':
            final res = await simCopyRecord(
              (item['subId'] as num?)?.toInt() ?? -1,
              (item['name'] as String?) ?? '',
              (item['number'] as String?) ?? '',
            );
            if (res['ok'] != true) {
              throw '${simReason('${res['code']}')}: ${res['message']}';
            }
            _simDirty = true;
        }
        restored++;
      } catch (e, s) {
        failed++;
        reasons.add('$e');
        unawaited(logError('undo: $e', s));
      }
      _step(restored + failed);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _moving = false;
      _undoPlan = [];
      _undoCount = 0;
      _status = 'اترجعت آخر عملية${failed > 0 ? ' · فشل $failed' : ''}';
    });
    await _saveUndo();
    if (failed == 0) _toast(_status);
    if (failed > 0) {
      await _resultDialog('التراجع مكملش كله', [
        'رجع $restored',
        'فشل $failed',
        'السبب: ${reasons.take(3).join(' / ')}',
        if (_lastBackup != null) 'النسخة لسه موجودة: $_lastBackup',
      ]);
    }
    await _load(showSpinner: false);
  }

  /// اختيار مكان واحد (حساب Google معيّن / الجهاز / Exchange / SIM 1 / SIM 2)،
  /// وممكن «كل الأماكن». حسابات التطبيقات (واتساب وغيره) مش بتظهر أبدًا.
  Future<PlaceChoice?> _pickPlace(String title, {String? allLabel}) async {
    await _work('بيجهز الأماكن...');
    var targets = <Target>[];
    try {
      targets = await loadTargets(sims: true);
    } catch (e, s) {
      unawaited(logError('pickPlace: $e', s));
    }
    if (!mounted) return null;
    _idle();
    final simRows = _simRows ?? const <CRow>[];
    int countOf(Target t) => t.sim
        ? simRows.where((r) => simRowSub(r.contactId) == t.subId).length
        : t.count;
    return showDialog<PlaceChoice>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(title),
        children: [
          for (final t in targets)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, PlaceChoice(t)),
              child: Row(
                children: [
                  Icon(t.sim ? Icons.sim_card_outlined : Icons.folder_outlined,
                      size: 18, color: kBlue),
                  const SizedBox(width: 8),
                  Expanded(child: Text(t.label)),
                  if (countOf(t) > 0)
                    Text('${countOf(t)}',
                        style: const TextStyle(fontSize: 12, color: kMuted)),
                ],
              ),
            ),
          if (allLabel != null)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, const PlaceChoice.all()),
              child: Row(
                children: [
                  const Icon(Icons.layers_outlined, size: 18, color: kMuted),
                  const SizedBox(width: 8),
                  Expanded(child: Text(allLabel)),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// النسخ اللي في المكان ده بس (كل نسخة = RawContact على الحساب، أو سطر شريحة).
  Future<List<DupCopy>> _copiesIn(PlaceChoice choice) async {
    if (choice.all) return _copiesEverywhere();
    final t = choice.target!;
    if (t.sim) {
      return [
        for (final r in _simRows ?? const <CRow>[])
          if (simRowSub(r.contactId) == t.subId)
            DupCopy(
              id: r.contactId,
              contactId: r.contactId,
              name: r.name,
              numbers: [r.number],
              place: t.label,
            ),
      ];
    }
    final res = _asMap(await kContactsChannel
        .invokeMethod('rawInAccount', {'type': t.type, 'name': t.name}));
    if (res['ok'] != true) throw '${res['message']}';
    return [
      for (final m in (res['raws'] as List? ?? const []).whereType<Map>())
        DupCopy(
          id: '${m['rawId']}',
          contactId: '${m['contactId']}',
          name: (m['name'] as String?) ?? '',
          numbers: [
            for (final n in (m['phones'] as List? ?? const []))
              if ('$n'.trim().isNotEmpty) '$n',
          ],
          place: t.label,
        ),
    ];
  }

  /// fix4: كل النسخ في كل الأماكن نسخة نسخة (مش جهة جهة): نسخة Google لوحدها، ونسخة الشريحة لوحدها…
  /// عشان نفس الرقم على الشريحة وعلى Google يبان مكرر، والمسح يشيل النسخة اللي اخترتها من مكانها بس.
  final Map<String, Map<String, dynamic>> _dupMeta = {};

  int? _subForLabel(String label) {
    final known = _simSubByLabel[label];
    if (known != null) return known;
    for (var i = 0; i < _sims.length; i++) {
      if (simTitle(_sims[i], i) == label && _sims[i].subId >= 0) {
        return _sims[i].subId;
      }
    }
    if (_sims.length == 1 && _sims[0].subId >= 0) return _sims[0].subId;
    return null;
  }

  Future<List<DupCopy>> _copiesEverywhere() async {
    _dupMeta.clear();
    if (_simDirty || _simRows == null) await _readSimRows();
    final simRows = _simRows ?? const <CRow>[];
    final direct = simRows.map((r) => r.accountLabel).toSet();
    final out = <DupCopy>[];
    final res = _asMap(await kContactsChannel.invokeMethod('allRaws'));
    if (res['ok'] != true) throw '${res['message']}';
    for (final m in (res['raws'] as List? ?? const []).whereType<Map>()) {
      final type = '${m['type'] ?? ''}';
      final accName = '${m['accName'] ?? ''}';
      if (isAppAccountType(type)) continue;
      final phones = [
        for (final n in (m['phones'] as List? ?? const []))
          if ('$n'.trim().isNotEmpty) '$n',
      ];
      final probe = _withSimLabel(CRow(
        contactId: '${m['contactId']}',
        name: '${m['name'] ?? ''}',
        number: phones.isEmpty ? '' : phones.first,
        accountLabel: accountLabelOf(type, accName),
        accountType: type,
        accountName: accName,
      ));
      final sim = isSimType(type);
      if (sim) {
        final n = accName.toLowerCase();
        if (n.contains('sdn') || n.contains('fdn')) continue;
        // الشريحة دي اتقرت مباشرة: سطورها هي اللي بتمثلها.
        if (direct.contains(probe.accountLabel)) continue;
      }
      final id = sim ? 'mirror:${m['rawId']}' : 'raw:${m['rawId']}';
      _dupMeta[id] = {
        'rawId': '${m['rawId']}',
        'type': type,
        'accName': accName,
        'label': probe.accountLabel,
      };
      out.add(DupCopy(
        id: id,
        contactId: '${m['contactId']}',
        name: '${m['name'] ?? ''}',
        numbers: phones,
        place: probe.accountLabel,
      ));
    }
    for (final r in simRows) {
      out.add(DupCopy(
        id: r.contactId,
        contactId: r.contactId,
        name: r.name,
        numbers: [r.number],
        place: r.accountLabel,
      ));
    }
    return out;
  }

  /// fix4: مسح نسخ من أماكن مختلفة: نسخ الحسابات بالـ rawId من حسابها بس، وسطور الشريحة
  /// ونسخ الموبايل للشريحة عن طريق الشريحة. النسخة اللي هتفضل وحساباتها التانية مش بتتلمس.
  Future<void> _deleteMixedCopies(Set<String> ids, List<DupCopy> copies) async {
    final byId = {for (final c in copies) c.id: c};
    final contactIds = {for (final id in ids) byId[id]?.contactId ?? ''};
    final rows = _all.where((r) => contactIds.contains(r.contactId)).toList();
    await _work('بيعمل نسخة احتياطية قبل الحذف...');
    final backup = await _saveBackup(rows);
    if (backup == null) {
      _idle('مفيش حاجة اتمسحت: مش قادر أعمل النسخة الاحتياطية.');
      return;
    }
    final list = ids.toList();
    _steps('بيحذف المكرر', list.length);
    final plan = <Map<String, dynamic>>[];
    final reasons = <String>{};
    var deleted = 0;
    var done = 0;
    var touchedSim = false;
    for (final id in list) {
      final copy = byId[id];
      try {
        if (copy == null) throw 'النسخة مش موجودة';
        if (isSimRowId(id)) {
          touchedSim = true;
          final name = copy.unnamed ? '' : copy.name;
          final number = copy.numbers.isEmpty ? '' : copy.numbers.first;
          final res = await simDeleteRecord(
              simRowSub(id), simRowRecord(id), name, number);
          if (res['ok'] != true) {
            throw '${simReason('${res['code']}')}: ${res['message']}';
          }
          plan.add({'kind': 'sim', 'subId': simRowSub(id), 'name': name, 'number': number});
          deleted++;
        } else {
          final meta = _dupMeta[id] ?? const <String, dynamic>{};
          final rawId = int.tryParse('${meta['rawId']}') ?? -1;
          if (id.startsWith('mirror:')) {
            // نسخة الموبايل للشريحة: لازم تتمسح من الشريحة، وإلا الموبايل بيرجّعها.
            touchedSim = true;
            final sub = _subForLabel('${meta['label']}');
            var ok = false;
            for (final number in copy.numbers) {
              final res = await simDeleteRecord(sub ?? -1, -1, copy.name, number);
              if (res['ok'] == true) {
                ok = true;
                plan.add({'kind': 'sim', 'subId': sub ?? -1, 'name': copy.name, 'number': number});
              }
            }
            if (!ok) throw 'الشريحة مسحتش «${copy.name}»';
            try {
              await kContactsChannel.invokeMethod('deleteRaws', {
                'type': meta['type'], 'name': meta['accName'], 'rawIds': [rawId],
              });
            } catch (_) {}
            deleted++;
          } else {
            final res = _asMap(await kContactsChannel.invokeMethod('deleteRaws', {
              'type': meta['type'],
              'name': meta['accName'],
              'rawIds': [rawId],
            }));
            final items = (res['items'] as List?) ?? const [];
            if (items.isNotEmpty) plan.add({'kind': 'raw', 'items': items});
            final n = (res['deleted'] as num?)?.toInt() ?? 0;
            if (n == 0) throw '${res['message']}';
            deleted += n;
          }
        }
      } catch (e) {
        reasons.add('$e');
        unawaited(logError('dedupe delete $id: $e', null));
      }
      done++;
      _step(done);
    }
    if (touchedSim) _simDirty = true;
    if (!mounted) return;
    final failed = list.length - deleted;
    setState(() {
      _busy = false;
      _moving = false;
      if (plan.isNotEmpty) {
        _undoPlan = plan;
        _undoCount = deleted;
        _undoWhat = 'اتحذف {n} نسخة مكررة';
        _lastBackup = backup;
      }
      _status = 'اتحذف $deleted نسخة مكررة'
          '${failed > 0 ? ' · فشل $failed' : ''}';
    });
    if (plan.isNotEmpty) await _saveUndo();
    if (failed > 0) {
      await _resultDialog('الحذف مكملش كله', [
        'اتحذف $deleted من ${list.length}',
        'السبب: ${reasons.take(3).join(' / ')}',
        if (kManualOpen.isNotEmpty)
          'الموبايل ده مش بيسمح يتمسحوا غير من تطبيق الأسماء بتاعه. افتحهم وامسحهم من هناك.',
      ]);
    } else if (kSimRoutes.contains('mirror_sync')) {
      await _resultDialog('اتحذف', [_status, '${kSimRoutes.contains('mirror_sync') ? 'ملحوظة: نسخ الشريحة اتشالت من الموبايل، ولو الشريحة نفسها لسه فيها ممكن ترجع بعد إعادة التشغيل.' : ''}']);
    } else {
      _toast(_status);
    }
    await _load(showSpinner: false);
  }

  Future<void> _reviewEverywhere(List<DupCopy> copies) async {
    final groups = dupGroupsOf(copies);
    if (groups.isEmpty) return;
    final victims = await Navigator.push<Set<String>>(
      context,
      MaterialPageRoute(
        builder: (_) => DedupePage(
            copies: copies, groups: groups, dark: _dark, place: 'كل الأماكن'),
      ),
    );
    if (victims == null || victims.isEmpty || !mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('حذف ${victims.length} نسخة'),
        content: const Text(
            'كل نسخة هتتمسح من مكانها بس. النسخة اللي اخترت إنها تفضل مش هتتلمس.\n'
            'هتتعمل نسخة vCard قبل الحذف، وتقدر ترجعهم بـ «تراجع».'),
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
    if (ok == true) await _deleteMixedCopies(victims, copies);
  }

  Future<void> _reviewDuplicates() async {
    final choice = await _pickPlace('المكرر في أنهي مكان؟',
        allLabel: 'كل الأماكن مع بعض');
    if (choice == null || !mounted) return;
    final place = choice.all ? 'كل الأماكن' : choice.target!.label;
    await _work('بيدور على المكرر في «$place»...');
    List<DupCopy> copies;
    try {
      copies = await _copiesIn(choice);
    } catch (e, s) {
      unawaited(logError('dupes: $e', s));
      if (!mounted) return;
      _idle('مش قادر يقرا «$place»: $e');
      await _resultDialog('مراجعة المكرر', ['مش قادر يقرا «$place»', '$e']);
      return;
    }
    final groups = dupGroupsOf(copies);
    if (!mounted) return;
    if (groups.isEmpty) {
      if (choice.all) {
        _idle('مفيش أرقام مكررة في «$place».');
        _toast(_status);
        return;
      }
      // fix4: مفيش جوه المكان ده، بس ممكن يكون فيه بين الأماكن (زي الشريحة وGoogle).
      var cross = 0;
      List<DupCopy> everywhere = const [];
      try {
        everywhere = await _copiesEverywhere();
        final mine = copies.map((c) => c.id).toSet();
        cross = dupGroupsOf(everywhere)
            .where((g) => g.any((c) => mine.contains(c.id) ||
                c.place == place))
            .length;
      } catch (e, s) {
        unawaited(logError('dupes cross: $e', s));
      }
      _idle('مفيش أرقام مكررة جوه «$place».');
      if (!mounted) return;
      if (cross == 0) {
        _toast(_status);
        return;
      }
      final show = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('مراجعة المكرر'),
          content: Text('مفيش مكرر جوه «$place»، بس فيه $cross رقم متكرر '
              'بينه وبين أماكن تانية (زي الشريحة وGoogle).'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('خلاص'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('اعرضهم'),
            ),
          ],
        ),
      );
      if (show != true || !mounted) return;
      await _reviewEverywhere(everywhere);
      return;
    }
    _idle();
    final victims = await Navigator.push<Set<String>>(
      context,
      MaterialPageRoute(
        builder: (_) => DedupePage(
            copies: copies, groups: groups, dark: _dark, place: place),
      ),
    );
    if (victims == null || victims.isEmpty || !mounted) return;
    final count = victims.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('حذف $count نسخة'),
        content: Text(
            'هيتحذف $count نسخة مكررة من «$place» بس.\n'
            'النسخة اللي اخترت إنها تفضل مش هتتلمس'
            '${choice.all ? '' : '، والأماكن التانية مش هتتلمس'}.\n'
            'هتتعمل نسخة vCard قبل الحذف، وتقدر ترجعهم بـ «تراجع».'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('إلغاء'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text('احذف $count', style: const TextStyle(color: kRed)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (choice.all) {
      await _deleteMixedCopies(victims, copies);
      return;
    }
    if (choice.target!.sim) {
      await _doDelete(_all.where((r) => victims.contains(r.contactId)).toList());
      return;
    }
    await _deleteRawCopies(choice.target!, victims, copies);
  }

  /// بيمسح نسخ حساب واحد بس (RawContacts)، بعد نسخة vCard، ومعاه تراجع بيرجعها لنفس الحساب.
  Future<void> _deleteRawCopies(
      Target target, Set<String> rawIds, List<DupCopy> copies) async {
    final contactIds = {
      for (final c in copies)
        if (rawIds.contains(c.id)) c.contactId,
    };
    final rows = _all.where((r) => contactIds.contains(r.contactId)).toList();
    await _work('بيعمل نسخة احتياطية قبل الحذف...');
    final backup = await _saveBackup(rows);
    if (backup == null) {
      _idle('مفيش حاجة اتمسحت: مش قادر أعمل النسخة الاحتياطية.');
      return;
    }
    // fix3: على دفعات عشان شريط التقدم يتحرك، وكل دفعة ليها تراجع.
    final ids = rawIds.toList();
    _steps('بيحذف من «${target.label}»', ids.length);
    final plan = <Map<String, dynamic>>[];
    final reasons = <String>{};
    var deleted = 0;
    for (var k = 0; k < ids.length; k += 15) {
      final chunk = ids.sublist(k, (k + 15).clamp(0, ids.length));
      Map<String, dynamic> res;
      try {
        res = _asMap(await kContactsChannel.invokeMethod('deleteRaws', {
          'type': target.type,
          'name': target.name,
          'rawIds': chunk,
        }));
      } catch (e) {
        res = {'ok': false, 'message': '$e', 'deleted': 0, 'items': []};
      }
      deleted += (res['deleted'] as num?)?.toInt() ?? 0;
      final items = (res['items'] as List?) ?? const [];
      if (items.isNotEmpty) plan.add({'kind': 'raw', 'items': items});
      if (res['ok'] != true) {
        reasons.add('${res['message']}');
        unawaited(logError('deleteRaws: ${res['message']}', null));
      }
      _step((k + chunk.length).clamp(0, ids.length));
    }
    if (!mounted) return;
    final failed = ids.length - deleted;
    setState(() {
      _busy = false;
      _moving = false;
      if (plan.isNotEmpty) {
        _undoPlan = plan;
        _undoCount = deleted;
        _undoWhat = 'اتحذف {n} نسخة من «${target.label}»';
        _lastBackup = backup;
      }
      _status = 'اتحذف $deleted نسخة مكررة من «${target.label}»'
          '${failed > 0 ? ' · فشل $failed' : ''}';
    });
    if (plan.isNotEmpty) await _saveUndo();
    if (failed > 0) {
      await _resultDialog('الحذف مكملش كله', [
        'اتحذف $deleted من ${ids.length}',
        'السبب: ${reasons.take(3).join(' / ')}',
      ]);
    } else {
      _toast(_status);
    }
    await _load(showSpinner: false);
  }

  // -------------------------------------------------------- fix3: الأسماء في النسخ/النقل

  /// «زي ما هي» = false، «بالإنجليزي» = true، إلغاء = null.
  Future<bool?> _askNameStyle({required bool move, required String body}) {
    return showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(move ? 'تنقل الأسماء إزاي؟' : 'تنسخ الأسماء إزاي؟'),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('إلغاء'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('زي ما هي'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('بالإنجليزي'),
          ),
        ],
      ),
    );
  }

  void _learnFrom(List<CopyItem> items, Map<String, String> ov) {
    for (final i in items) {
      if (!hasArabic(i.original) || i.name.trim() == i.auto.trim()) continue;
      if (i.name.trim().isEmpty) continue;
      ov.addAll(learnCorrections(i.original, i.auto, i.name.trim()));
    }
  }

  /// أسماء الشريحة: بالإنجليزي → معاينة دايمًا؛ زي ما هي → معاينة لو في اسم هيتقص بس.
  /// بيرجع (الأرقام اللي هتتنسخ، والاسم لكل واحد) أو null لو اتلغى.
  Future<(List<CRow>, Map<String, String>)?> _simNames(
      List<CRow> rows, int subId, String label,
      {required bool english, required bool move}) async {
    await _work('بيجهز الأسماء...');
    final ov =
        english ? await loadTranslitOverrides() : <String, String>{};
    final items = <CopyItem>[];
    for (final r in rows) {
      final original = _unnamed(r) ? '' : r.name.trim();
      items.add(CopyItem(
        key: r.key,
        original: original,
        auto: copyNameFor(original, english, ov),
        places: '${r.number} · ${r.accountLabel}',
      ));
    }
    final fit = await simFitNames(subId, [for (final i in items) i.auto]);
    for (var k = 0; k < items.length; k++) {
      items[k].fitted = fit.fitted[k];
    }
    if (!mounted) return null;
    _idle();
    final needPreview = english || items.any((i) => i.willShorten);
    if (needPreview) {
      final ok = await Navigator.push<bool>(
        context,
        MaterialPageRoute(
          builder: (_) => CopyPreviewPage(
            items: items,
            title: '${move ? 'نقل' : 'نسخ'} على $label',
            action: move ? 'انقل' : 'انسخ',
            simSubId: subId,
            exactFit: fit.exact,
            english: english,
          ),
        ),
      );
      if (ok != true || !mounted) return null;
      if (english) {
        _learnFrom(items, ov);
        await saveTranslitOverrides(ov);
      }
    }
    final picked = {for (final i in items) if (i.selected) i.key: i.name.trim()};
    return (rows.where((r) => picked.containsKey(r.key)).toList(), picked);
  }

  // -------------------------------------------------------- تحويل للإنجليزي

  ConvItem _simConvItem(CRow r, Map<String, String> ov, String place) => ConvItem(
        key: r.contactId,
        contactId: r.contactId,
        arabic: r.name,
        auto: toEnglishName(r.name, overrides: ov),
        places: place,
        rawIds: const [],
        simRow: r,
      );

  /// نسخ الجهات على الأماكن المسموحة (Google/الجهاز/Exchange) — من غير تطبيقات.
  Future<Map<String, List<String>>> _rawsFor(Iterable<String> contactIds) async {
    final ids = contactIds.where((id) => !isSimRowId(id)).toList();
    final out = <String, List<String>>{};
    if (ids.isEmpty) return out;
    final res = _asMap(await kContactsChannel
        .invokeMethod('rawsForContacts', {'contactIds': ids}));
    for (final m in (res['raws'] as List? ?? const []).whereType<Map>()) {
      out.putIfAbsent('${m['contactId']}', () => []).add('${m['rawId']}');
    }
    return out;
  }

  Future<void> _convertSelected() async {
    final rows = _selectedRows.where((r) => hasArabic(r.name)).toList();
    if (rows.isEmpty) {
      setState(() => _status = 'مفيش أسماء عربي في اللي معلّم عليه.');
      return;
    }
    await _work('بيجهز التحويل...');
    final ov = await loadTranslitOverrides();
    final items = <ConvItem>[];
    try {
      final raws = await _rawsFor(rows.map((r) => r.contactId));
      final seen = <String>{};
      for (final r in rows) {
        if (!seen.add(r.contactId)) continue;
        if (isSimRowId(r.contactId)) {
          items.add(_simConvItem(r, ov, r.accountLabel));
          continue;
        }
        final ids = raws[r.contactId] ?? const <String>[];
        if (ids.isEmpty) continue; // موجودة في تطبيق بس
        items.add(ConvItem(
          key: r.contactId,
          contactId: r.contactId,
          arabic: r.name,
          auto: toEnglishName(r.name, overrides: ov),
          places: r.places.isNotEmpty ? r.places : r.accountLabel,
          rawIds: ids,
        ));
      }
    } catch (e, s) {
      unawaited(logError('convert: $e', s));
    }
    await _openConvert(items, 'المعلّم عليهم', ov);
  }

  Future<void> _convertPlace() async {
    final choice = await _pickPlace('تحويل الأسامي في أنهي مكان؟',
        allLabel: 'كل الأماكن');
    if (choice == null || !mounted) return;
    final place = choice.all ? 'كل الأماكن' : choice.target!.label;
    await _work('بيجهز أسامي «$place»...');
    final ov = await loadTranslitOverrides();
    final items = <ConvItem>[];
    try {
      if (choice.all) {
        final byContact = <String, CRow>{};
        for (final r in _all) {
          if (hasArabic(r.name)) byContact.putIfAbsent(r.contactId, () => r);
        }
        final raws = await _rawsFor(byContact.keys);
        for (final r in byContact.values) {
          if (isSimRowId(r.contactId)) {
            items.add(_simConvItem(r, ov, r.accountLabel));
            continue;
          }
          final ids = raws[r.contactId] ?? const <String>[];
          if (ids.isEmpty) continue;
          items.add(ConvItem(
            key: r.contactId,
            contactId: r.contactId,
            arabic: r.name,
            auto: toEnglishName(r.name, overrides: ov),
            places: r.places.isNotEmpty ? r.places : r.accountLabel,
            rawIds: ids,
          ));
        }
      } else if (choice.target!.sim) {
        for (final r in _simRows ?? const <CRow>[]) {
          if (simRowSub(r.contactId) == choice.target!.subId && hasArabic(r.name)) {
            items.add(_simConvItem(r, ov, choice.target!.label));
          }
        }
      } else {
        for (final c in await _copiesIn(choice)) {
          if (!hasArabic(c.name)) continue;
          items.add(ConvItem(
            key: c.id,
            contactId: c.contactId,
            arabic: c.name,
            auto: toEnglishName(c.name, overrides: ov),
            places: place,
            rawIds: [c.id],
          ));
        }
      }
    } catch (e, s) {
      unawaited(logError('convert place: $e', s));
      if (!mounted) return;
      _idle('مش قادر يقرا «$place»: $e');
      await _resultDialog('التحويل للإنجليزي', ['مش قادر يقرا «$place»', '$e']);
      return;
    }
    items.sort((a, b) => a.arabic.compareTo(b.arabic));
    await _openConvert(items, place, ov);
  }

  Future<void> _openConvert(
      List<ConvItem> items, String place, Map<String, String> ov) async {
    if (!mounted) return;
    if (items.isEmpty) {
      _idle('مفيش أسماء عربي تتحول في «$place».');
      _toast(_status);
      return;
    }
    _idle();
    final ok = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => ConvertPage(items: items, place: place, dark: _dark),
      ),
    );
    if (ok != true || !mounted) return;
    await _applyConversion(items.where((i) => i.selected).toList(), ov);
  }

  Future<void> _applyConversion(
      List<ConvItem> picked, Map<String, String> ov) async {
    final items = picked
        .where((i) => i.english.trim().isNotEmpty && i.english.trim() != i.arabic.trim())
        .toList();
    if (items.isEmpty) return;
    // نحفظ تصحيحات أحمد عشان التحويل الجاي يستخدمها.
    var learned = false;
    for (final i in items) {
      final m = learnCorrections(i.arabic, i.auto, i.english);
      if (m.isNotEmpty) {
        ov.addAll(m);
        learned = true;
      }
    }
    if (learned) await saveTranslitOverrides(ov);
    final ids = {for (final i in items) i.contactId};
    final rows = _all.where((r) => ids.contains(r.contactId)).toList();
    await _work('بيعمل نسخة احتياطية قبل التحويل...');
    final backup = await _saveBackup(rows);
    if (backup == null) {
      _idle('مفيش حاجة اتغيرت: مش قادر أعمل النسخة الاحتياطية.');
      return;
    }
    if (!mounted) return;
    setState(() {
      _moving = true;
      _progressLabel = 'بيحوّل للإنجليزي';
      _moveDone = 0;
      _moveTotal = items.length;
    });
    final plan = <Map<String, dynamic>>[];
    var done = 0;
    var failed = 0;
    var touchedSim = false;
    final reasons = <String>{};
    final rawItems = items.where((i) => i.simRow == null).toList();
    for (var k = 0; k < rawItems.length; k += 40) {
      final chunk = rawItems.sublist(k, (k + 40).clamp(0, rawItems.length));
      Map<String, dynamic> res;
      try {
        res = _asMap(await kContactsChannel.invokeMethod('renameRaws', {
          'items': [
            for (final i in chunk)
              for (final id in i.rawIds) {'rawId': id, 'name': i.english.trim()},
          ],
        }));
      } catch (e) {
        res = {'ok': false, 'message': '$e', 'done': []};
      }
      final doneRaws = (res['done'] as List?) ?? const [];
      if (doneRaws.isNotEmpty) plan.add({'kind': 'names', 'items': doneRaws});
      final okIds = {for (final d in doneRaws.whereType<Map>()) '${d['rawId']}'};
      for (final i in chunk) {
        if (i.rawIds.any(okIds.contains)) {
          done++;
        } else {
          failed++;
        }
      }
      if (res['ok'] != true) {
        reasons.add('${res['message']}');
        unawaited(logError('renameRaws: ${res['message']}', null));
      }
      if (!mounted) return;
      setState(() => _moveDone = done + failed);
    }
    for (final i in items.where((i) => i.simRow != null)) {
      final r = i.simRow!;
      touchedSim = true;
      final res = await simUpdateRecord(simRowSub(r.contactId),
          simRowRecord(r.contactId), r.name, r.number, i.english.trim(), r.number);
      if (res['ok'] == true) {
        done++;
        plan.add({
          'kind': 'simname',
          'subId': simRowSub(r.contactId),
          'record': simRowRecord(r.contactId),
          'newName': '${res['name'] ?? i.english.trim()}',
          'oldName': r.name,
          'number': r.number,
        });
      } else {
        failed++;
        reasons.add('${simReason('${res['code']}')}: ${res['message']}');
      }
      if (!mounted) return;
      setState(() => _moveDone = done + failed);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _moving = false;
      _progressLabel = 'بينقل';
      _selected.clear();
      if (touchedSim) _simDirty = true;
      if (plan.isNotEmpty) {
        _undoPlan = plan;
        _undoCount = done;
        _undoWhat = 'اتحوّل {n} اسم للإنجليزي';
        _lastBackup = backup;
      }
      _status = 'اتحوّل $done اسم للإنجليزي${failed > 0 ? ' · فشل $failed' : ''}';
    });
    if (plan.isNotEmpty) await _saveUndo();
    if (failed == 0) _toast(_status);
    if (failed > 0) {
      await _resultDialog('التحويل مكملش كله', [
        'اتحوّل $done',
        'فشل $failed',
        'السبب: ${reasons.take(3).join(' / ')}',
      ]);
    }
    await _load(showSpinner: false);
  }

  // -------------------------------------------------------- خيارات السطر

  Future<Contact?> _fetchFull(String id) async {
    if (isSimRowId(id)) return null;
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
    final edit = await Navigator.push<ContactEdit>(
      context,
      MaterialPageRoute(
        builder: (_) => EditContactPage(
          row: row,
          dark: _dark,
          loadFull: _fetchFull,
          onCall: _call,
          onSms: _sms,
          onWhatsapp: _whatsapp,
          onCopy: _copy,
        ),
      ),
    );
    if (edit == null || !mounted) return;
    await _applyEdit(row, edit);
  }

  Future<void> _applyEdit(CRow row, ContactEdit edit) async {
    setState(() {
      _busy = true;
      _status = 'بيحفظ التعديلات...';
    });
    try {
      final name = edit.name.trim();
      final target = edit.moveTo;
      if (isSimRowId(row.contactId)) {
        await _applySimEdit(row, edit);
        return;
      }
      final contact = await _fetchFull(row.contactId);
      if (contact == null) throw 'الجهة مش موجودة';
      final phones = <Phone>[];
      for (var i = 0; i < edit.numbers.length; i++) {
        final number = edit.numbers[i].trim();
        if (number.isEmpty) continue;
        final label = i < contact.phones.length
            ? contact.phones[i].label
            : const Label(PhoneLabel.mobile);
        phones.add(Phone(number: number, label: label));
      }
      Photo? photo = contact.photo;
      if (edit.removePhoto) photo = null;
      if (edit.photoBytes != null) {
        photo = Photo(thumbnail: edit.photoBytes, fullSize: edit.photoBytes);
      }
      // التعديل بيتحفظ على الجهة نفسها الأول.
      await FlutterContacts.update(
        contact.copyWith(
          name: name.isEmpty
              ? (contact.name ?? (_unnamed(row) ? null : Name(first: _title(row))))
              : Name(first: name),
          phones: phones,
          photo: photo,
          clearPhoto: edit.removePhoto && edit.photoBytes == null,
        ),
      );
      if (target != null && target.label != row.accountLabel && !target.sim) {
        final backup = await _saveBackup([row]);
        if (backup == null) throw 'مش قادر أعمل النسخة الاحتياطية';
        final res =
            await copyContactTo(row.contactId, target.type, target.name, true);
        if (res['ok'] != true) {
          unawaited(logError('move ${target.label}: ${res['code']} ${res['message']}', null));
          throw '${simReason('${res['code']}')}: ${res['message']}';
        }
        if (!mounted) return;
        setState(() {
          _busy = false;
          _status = 'اتحفظ واتنقل على «${target.label}»';
        });
      } else {
        if (!mounted) return;
        setState(() {
          _busy = false;
          _status = 'اتحفظت التعديلات';
        });
      }
      _toast(_status);
      await _load(showSpinner: false);
    } catch (e, s) {
      unawaited(logError('edit: $e', s));
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = 'مش عارف يحفظ: $e';
      });
      await _resultDialog('التعديل متحفظش', ['$e']);
    }
  }

  /// تعديل اسم على الشريحة، أو نقله من الشريحة لحساب.
  Future<void> _applySimEdit(CRow row, ContactEdit edit) async {
    final subId = simRowSub(row.contactId);
    final record = simRowRecord(row.contactId);
    final oldName = _unnamed(row) ? '' : row.name;
    final numbers = edit.numbers.where((n) => n.trim().isNotEmpty).toList();
    final target = edit.moveTo;
    if (target != null && !target.sim) {
      final backup = await _saveBackup([row]);
      if (backup == null) throw 'مش قادر أعمل النسخة الاحتياطية';
      await createInTarget(
        Contact(
          name: edit.name.trim().isEmpty ? null : Name(first: edit.name.trim()),
          phones: [for (final n in numbers) Phone(number: n.trim())],
          photo: edit.photoBytes == null
              ? null
              : Photo(thumbnail: edit.photoBytes, fullSize: edit.photoBytes),
        ),
        target,
      );
      final res = await simDeleteRecord(subId, record, oldName, row.number);
      _simDirty = true;
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = res['ok'] == true
            ? 'اتنقل على «${target.label}»'
            : 'اتنسخ على «${target.label}» بس متمسحش من الشريحة: ${res['message']}';
      });
      _toast(_status);
      await _load(showSpinner: false);
      return;
    }
    final newNumber = numbers.isEmpty ? row.number : numbers.first.trim();
    final res = await simUpdateRecord(
        subId, record, oldName, row.number, edit.name.trim(), newNumber);
    _simDirty = true;
    if (res['ok'] != true) {
      unawaited(logError('simUpdate: ${res['code']} ${res['message']}', null));
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = res['ok'] == true
          ? (res['shortened'] == true
              ? 'اتحفظ على الشريحة، واتقص الاسم عشان مساحة الشريحة'
              : 'اتحفظت التعديلات')
          : 'مش عارف يحفظ على الشريحة: ${simReason('${res['code']}')} · ${res['message']}';
    });
    _toast(_status);
    await _load(showSpinner: false);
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
    await _work('بيعدل الاسم...');
    if (isSimRowId(row.contactId)) {
      final res = await simUpdateRecord(simRowSub(row.contactId),
          simRowRecord(row.contactId), '', row.number, name, row.number);
      _simDirty = true;
      if (res['ok'] != true) {
        unawaited(logError('simUpdate: ${res['code']} ${res['message']}', null));
      }
      _idle(res['ok'] == true
          ? 'اتغير الاسم لـ ${res['name'] ?? name}'
          : 'مش عارف يعدل الاسم: ${simReason('${res['code']}')} · ${res['message']}');
      _toast(_status);
      await _load(showSpinner: false);
      return;
    }
    try {
      final contact = await _fetchFull(row.contactId);
      if (contact == null) throw 'الجهة مش موجودة';
      await FlutterContacts.update(contact.copyWith(name: Name(first: name)));
      _idle('اتغير الاسم لـ $name');
      _toast(_status);
      await _load(showSpinner: false);
    } catch (e) {
      _idle('مش عارف يعدل الاسم: $e');
      _toast(_status);
    }
  }

  /// صف شريحة واحدة في نافذة اختيار الشريحة.
  /// العدد اللي ظاهر هو الأسماء اللي اتقرت فعلاً من الشريحة (مش أرقام سعة النظام).
  Widget _simChoiceRow({
    required Map<String, dynamic> file,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final slot = ((file['slot'] as num?)?.toInt() ?? 0) + 1;
    final subId = (file['subscriptionId'] as num?)?.toInt() ?? -1;
    final onSim = (_simRows ?? const <CRow>[])
        .where((r) => r.contactId.startsWith('sim:$subId:'))
        .length;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Material(
        color: selected
            ? scheme.primary.withValues(alpha: 0.12)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(10),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
            child: Row(
              children: [
                Icon(
                  selected
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  size: 20,
                  color: selected ? scheme.primary : scheme.outline,
                ),
                const SizedBox(width: 10),
                Text(
                  'SIM $slot',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                if (_simDirectOk) ...[
                  const SizedBox(width: 8),
                  Text(
                    'عليها $onSim اسم',
                    style: TextStyle(fontSize: 12, color: scheme.outline),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _copyToSim() async {
    final rows =
        _selectedRows.where((r) => r.number.trim().isNotEmpty).toList();
    if (rows.isEmpty) {
      setState(() => _status = 'علّم على أرقام فيها أرقام الأول.');
      return;
    }
    await _work('بيشوف الشريحة...');
    final info = await simAdnInfo();
    if (!mounted) return;
    _idle();
    if (!info.usable) {
      await _resultDialog('النسخ على الشريحة', [
        info.supported || info.legacy
            ? 'مفيش شريحة متاحة للكتابة على الجهاز.'
            : 'مش قادر يوصل للشريحة.',
        if (_sims.isEmpty) 'لو رفضت إذن الهاتف، اسمح بيه من إعدادات التطبيق وجرب تاني.',
        if (info.error.isNotEmpty) 'السبب: ${info.error}',
      ]);
      return;
    }
    final total = rows.length;
    final picked = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) {
        var pick = 0;
        return StatefulBuilder(
          builder: (context, setDialog) {
            final target = info.files[pick];
            final slot = ((target['slot'] as num?)?.toInt() ?? 0) + 1;
            final scheme = Theme.of(context).colorScheme;
            return AlertDialog(
              title: Text(info.files.length > 1
                  ? 'تنسخ $total رقم على الشريحة إزاي؟'
                  : 'تنسخ $total رقم على SIM $slot إزاي؟'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (info.files.length > 1)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Text(
                          'اختار الشريحة اللي هتنسخ عليها:',
                          style: TextStyle(fontSize: 13, color: scheme.outline),
                        ),
                      ),
                    for (var i = 0; i < info.files.length; i++)
                      _simChoiceRow(
                        file: info.files[i],
                        selected: i == pick,
                        onTap: () => setDialog(() => pick = i),
                      ),
                    const SizedBox(height: 10),
                    Text(
                      'هينسخ اسم ورقم بس، من غير صورة ولا أرقام زيادة.',
                      style: TextStyle(fontSize: 12.5, color: scheme.outline),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        'لو الشريحة مليانة هوقف وأقولك اتنسخ كام وفاضل كام.',
                        style: TextStyle(fontSize: 12.5, color: scheme.outline),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '«بالإنجليزي» بيكتب النسخة اللي على الشريحة بس بالإنجليزي (والأصل زي ما هو)، وهتراجع الأسماء الأول.',
                        style: TextStyle(fontSize: 12.5, color: scheme.outline),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('إلغاء'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(
                      context, {...target, 'english': false}),
                  child: const Text('زي ما هي'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(
                      context, {...target, 'english': true}),
                  child: const Text('بالإنجليزي'),
                ),
              ],
            );
          },
        );
      },
    );
    if (picked == null || !mounted) return;
    final slot = ((picked['slot'] as num?)?.toInt() ?? 0) + 1;
    final subscriptionId = (picked['subscriptionId'] as num?)?.toInt() ?? -1;
    final english = picked['english'] == true;
    final prepared = await _simNames(rows, subscriptionId, 'SIM $slot',
        english: english, move: false);
    if (prepared == null || !mounted) return;
    await _runSimCopy(prepared.$1, subscriptionId, 'SIM $slot',
        english: english, names: prepared.$2);
  }

  /// بينسخ (أو بينقل) الأرقام على الشريحة واحد واحد، والتقدم ظاهر،
  /// وفي الآخر نافذة فيها اتعمل كام وفشل كام وليه.
  Future<void> _runSimCopy(List<CRow> rows, int subscriptionId, String label,
      {bool move = false, bool english = false, Map<String, String>? names}) async {
    if (rows.isEmpty) return;
    final overrides = english && names == null
        ? await loadTranslitOverrides()
        : const <String, String>{};
    String? backup;
    if (move) {
      await _work('بيعمل نسخة احتياطية قبل النقل...');
      backup = await _saveBackup(rows);
      if (backup == null) {
        if (!mounted) return;
        _idle('مفيش حاجة اتنقلت: مش قادر أعمل النسخة الاحتياطية.');
        return;
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = true;
      _moving = true;
      _progressLabel = '${move ? 'بينقل' : 'بينسخ'}${english ? ' بالإنجليزي' : ''} على $label';
      _moveDone = 0;
      _moveTotal = rows.length;
      _status = move ? 'بينقل على الشريحة...' : 'بينسخ على الشريحة...';
    });
    var done = 0;
    var failed = 0;
    var shortened = 0;
    var streak = 0;
    var stop = '';
    final reasons = <String, int>{};
    final copied = <CRow>[];
    for (final row in rows) {
      var name = _unnamed(row) ? '' : row.name.trim();
      final chosen = names?[row.key];
      if (chosen != null) {
        name = chosen;
      } else if (english && name.isNotEmpty) {
        name = copyNameFor(name, true, overrides);
      }
      final res = await simCopyRecord(subscriptionId, name, row.number.trim());
      final code = '${res['code']}';
      if (res['ok'] == true) {
        done++;
        streak = 0;
        copied.add(row);
        if (res['shortened'] == true) shortened++;
      } else {
        final message = '${res['message'] ?? ''}'.trim();
        final reason = message.isEmpty
            ? simReason(code)
            : '${simReason(code)} ($message)';
        reasons[reason] = (reasons[reason] ?? 0) + 1;
        unawaited(logError(
            'SIM copy $label: $code $message · ${row.number}', null));
        if (code == 'full') {
          stop = 'full';
          break;
        }
        failed++;
        if (code == 'rejected' || code == 'error') {
          streak++;
          // 3 رفض ورا بعض معناها إن الشريحة مش بتقبل زيادة، فبنوقف.
          if (streak >= 3) {
            stop = 'refused';
            break;
          }
        } else {
          streak = 0;
        }
      }
      if (!mounted) return;
      setState(() => _moveDone = done + failed);
    }
    var removed = 0;
    var removeFailed = 0;
    if (move && copied.isNotEmpty) {
      final byContact = <String, List<CRow>>{};
      for (final row in copied) {
        byContact.putIfAbsent(row.contactId, () => []).add(row);
      }
      for (final entry in byContact.entries) {
        final id = entry.key;
        try {
          if (isSimRowId(id)) {
            for (final row in entry.value) {
              final res = await simDeleteRecord(simRowSub(id), simRowRecord(id),
                  _unnamed(row) ? '' : row.name, row.number);
              if (res['ok'] == true) {
                removed++;
              } else {
                removeFailed++;
              }
            }
            continue;
          }
          final all = _all.where((r) => r.contactId == id).length;
          if (entry.value.length >= all) {
            await FlutterContacts.delete(id);
            removed += entry.value.length;
          } else {
            for (final row in entry.value) {
              final res = _asMap(await kContactsChannel.invokeMethod(
                  'deletePhone', {'contactId': id, 'number': row.number}));
              if (res['ok'] == true) {
                removed++;
              } else {
                removeFailed++;
              }
            }
          }
        } catch (e, s) {
          removeFailed += entry.value.length;
          unawaited(logError('SIM move delete: $e', s));
        }
      }
    }
    _simDirty = true;
    if (!mounted) return;
    final rest = rows.length - done - failed;
    final verb = move ? 'اتنقل' : 'اتنسخ';
    setState(() {
      _busy = false;
      _moving = false;
      _progressLabel = 'بينقل';
      if (move) _selected.clear();
      if (stop == 'full') {
        _status = 'الشريحة مليانة: $verb $done رقم، وفاضل $rest مكانهم مش موجود'
            '${failed > 0 ? ' · فشل $failed' : ''}';
      } else if (stop == 'refused') {
        _status = 'الشريحة وقفت بعد $done رقم وفاضل $rest';
      } else {
        _status = '$verb $done رقم على $label'
            '${failed > 0 ? ' · فشل $failed' : ''}';
      }
    });
    final ok = failed == 0 && stop.isEmpty && removeFailed == 0;
    await _resultDialog(ok ? 'تم' : 'حصلت مشكلة', [
      '$verb $done رقم على $label',
      if (english)
        move
            ? 'الأسماء اتكتبت بالإنجليزي على $label'
            : 'الأسماء اتكتبت بالإنجليزي على $label، والأصل زي ما هو',
      if (shortened > 0) 'اتقص اسم $shortened عشان مساحة الشريحة',
      if (failed > 0) 'فشل $failed',
      if (stop == 'full') 'الشريحة مليانة فوقفنا، وفاضل $rest متنسخوش',
      if (stop == 'refused') 'الشريحة رفضت 3 مرات ورا بعض فوقفنا، وفاضل $rest',
      for (final entry in reasons.entries.take(4))
        'السبب: ${entry.key}${entry.value > 1 ? ' ×${entry.value}' : ''}',
      if (move && removed > 0) 'اتمسح $removed من مكانه القديم',
      if (move && removeFailed > 0)
        '$removeFailed رقم اتنسخ بس متمسحش من مكانه القديم',
      if (backup != null) 'اتعملت نسخة احتياطية قبل النقل',
    ]);
    await _load(showSpinner: false);
  }

  /// نسخ أو نقل المحدد لحساب (Google / الجهاز / Exchange) أو لشريحة.
  /// النقل بيمسح النسخة القديمة بس من حسابها، ومبيلمسش نسخ التطبيقات.
  Future<void> _transfer({required bool move}) async {
    final rows = _selectedRows;
    if (rows.isEmpty) {
      setState(() => _status = 'علّم على الأسماء الأول.');
      return;
    }
    await _work('بيجيب الحسابات...');
    List<Target> targets = [];
    try {
      targets = await loadTargets(sims: true);
    } catch (e, s) {
      unawaited(logError('targets: $e', s));
    }
    if (!mounted) return;
    _idle();
    final hasNumbers = rows.any((r) => r.number.trim().isNotEmpty);
    final options = targets
        .where((t) => !rows.every((r) => r.accountLabel == t.label ||
            (t.sim && r.contactId.startsWith('sim:${t.subId}:'))))
        .where((t) => !t.sim || hasNumbers)
        .toList();
    setState(() => _status = '');
    if (options.isEmpty) {
      setState(() => _status = 'مفيش حساب تاني ينفع النقل عليه.');
      return;
    }
    final verb = move ? 'نقل' : 'نسخ';
    final contacts = rows.map((r) => r.contactId).toSet().toList();
    final picked = await showDialog<Target>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text('$verb ${rows.length} رقم'),
        children: [
          for (final target in options)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, target),
              child: Text('$verb إلى ${target.label}'),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    if (picked.sim) {
      final withNumbers =
          rows.where((r) => r.number.trim().isNotEmpty).toList();
      final english = await _askNameStyle(
        move: move,
        body: '${move ? 'هيتنقل' : 'هيتنسخ'} ${withNumbers.length} رقم على ${picked.label} (اسم ورقم بس).\n'
            '«بالإنجليزي» بيكتب النسخة اللي على الشريحة بس بالإنجليزي، وهتراجع الأسماء الأول.',
      );
      if (english == null || !mounted) return;
      final prepared = await _simNames(withNumbers, picked.subId, picked.label,
          english: english, move: move);
      if (prepared == null || !mounted) return;
      await _runSimCopy(prepared.$1, picked.subId, picked.label,
          move: move, english: english, names: prepared.$2);
      return;
    }
    final target = picked.label;
    final english = await _askNameStyle(
      move: move,
      body: move
          ? 'هيتنقل ${rows.length} رقم من ${contacts.length} جهة اتصال إلى «$target».\n'
              'هتتعمل نسخة احتياطية قبل النقل، والصورة والأرقام هيتنقلوا زي ما هما.'
          : 'هيتنسخ ${rows.length} رقم من ${contacts.length} جهة اتصال على «$target».\n'
              'الأصل هيفضل مكانه زي ما هو، والصورة والأرقام هيتنسخوا.',
    );
    if (english == null || !mounted) return;
    // «بالإنجليزي»: معاينة إجباري قبل الكتابة، والاسم الجديد للنسخة الجديدة بس.
    final newNames = <String, String>{};
    if (english) {
      await _work('بيجهز الأسماء...');
      final ov = await loadTranslitOverrides();
      final items = <CopyItem>[];
      final seen = <String>{};
      for (final r in rows) {
        if (!seen.add(r.contactId)) continue;
        final original = _unnamed(r) ? '' : r.name.trim();
        items.add(CopyItem(
          key: r.contactId,
          original: original,
          auto: copyNameFor(original, true, ov),
          places: r.places.isNotEmpty ? r.places : r.accountLabel,
        ));
      }
      if (!mounted) return;
      _idle();
      final ok = await Navigator.push<bool>(
        context,
        MaterialPageRoute(
          builder: (_) => CopyPreviewPage(
            items: items,
            title: '${move ? 'نقل' : 'نسخ'} على $target',
            action: move ? 'انقل' : 'انسخ',
            english: true,
          ),
        ),
      );
      if (ok != true || !mounted) return;
      _learnFrom(items, ov);
      await saveTranslitOverrides(ov);
      contacts
        ..clear()
        ..addAll([for (final i in items) if (i.selected) i.key]);
      for (final i in items) {
        if (i.selected && i.name.trim().isNotEmpty && i.name.trim() != i.original) {
          newNames[i.key] = i.name.trim();
        }
      }
      if (contacts.isEmpty) return;
    }

    setState(() {
      _busy = true;
      _moving = true;
      _moveDone = 0;
      _moveTotal = contacts.length;
      _progressLabel = move ? 'بينقل' : 'بينسخ';
      _status = move ? 'بيعمل نسخة وبينقل...' : 'بينسخ...';
    });
    String? backup;
    if (move) {
      backup = await _saveBackup(rows);
      if (backup == null) {
        if (!mounted) return;
        setState(() {
          _busy = false;
          _moving = false;
          _status = 'مفيش حاجة اتنقلت: مش قادر أعمل النسخة الاحتياطية.';
        });
        return;
      }
    }
    var done = 0;
    var failed = 0;
    var appOnly = 0;
    var touchedSim = false;
    final reasons = <String, int>{};
    for (final id in contacts) {
      try {
        if (isSimRowId(id)) {
          touchedSim = true;
          final simRows = rows.where((r) => r.contactId == id).toList();
          final first = simRows.first;
          final wanted = newNames[id] ?? (_unnamed(first) ? null : first.name);
          await createInTarget(
            Contact(
              name: wanted == null ? null : Name(first: wanted),
              phones: [
                for (final r in simRows)
                  if (r.number.isNotEmpty) Phone(number: r.number),
              ],
            ),
            picked,
          );
          if (move) {
            final res = await simDeleteRecord(simRowSub(id), simRowRecord(id),
                _unnamed(first) ? '' : first.name, first.number);
            if (res['ok'] != true) {
              throw 'اتنسخ بس متمسحش من الشريحة: ${res['message']}';
            }
          }
          done++;
        } else {
          final res = await copyContactTo(id, picked.type, picked.name, move,
              newName: newNames[id]);
          if (res['ok'] == true) {
            done++;
            if (move && res['appOnly'] == true) appOnly++;
          } else {
            throw '${simReason('${res['code']}')}: ${res['message']}';
          }
        }
      } catch (e, s) {
        failed++;
        reasons['$e'] = (reasons['$e'] ?? 0) + 1;
        unawaited(logError('$verb to $target: $e', s));
      }
      if (!mounted) return;
      setState(() {
        _moveDone = done + failed;
        _status = '${move ? 'بينقل' : 'بينسخ'} $_moveDone من ${contacts.length}';
      });
    }
    if (touchedSim) _simDirty = true;
    if (!mounted) return;
    final past = move ? 'اتنقل' : 'اتنسخ';
    setState(() {
      _busy = false;
      _moving = false;
      _progressLabel = 'بينقل';
      _selected.clear();
      _status = '$past $done جهة اتصال على «$target»'
          '${english ? ' بالإنجليزي' : ''}'
          '${failed > 0 ? ' · فشل $failed' : ''}';
    });
    if (failed == 0 && appOnly == 0) _toast(_status);
    if (failed > 0 || appOnly > 0) {
      await _resultDialog(failed > 0 ? 'حصلت مشكلة' : 'تم', [
        '$past $done جهة اتصال على «$target»',
        if (failed > 0) 'فشل $failed',
        for (final entry in reasons.entries.take(4))
          'السبب: ${entry.key}${entry.value > 1 ? ' ×${entry.value}' : ''}',
        if (appOnly > 0)
          '$appOnly جهة كانت في تطبيق بس (زي واتساب): اتنسخت، ومتمسحتش من التطبيق',
      ]);
    }
    await _load(showSpinner: false);
  }

  Future<void> _showMenu() async {
    _hideUndo();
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
            child: const Text('استرجاع من النسخة الاحتياطية'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 6),
            child: const Text('فتح ملف أسماء (vCard)'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 7),
            child: const Text('حفظ كل الأسماء في ملف (vCard)'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 2),
            child: const Text('مراجعة المكرر'),
          ),
          if (_undoPlan.isNotEmpty)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, 9),
              child: Text('تراجع عن آخر عملية ($_undoText)',
                  maxLines: 2, overflow: TextOverflow.ellipsis),
            ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 8),
            child: const Text('تحويل كل الأسامي للإنجليزي'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 3),
            child: const Text('ترتيب وتجميع'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 4),
            child: Text(_dark ? 'وضع نهاري' : 'وضع ليلي'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 5),
            child: const Text('سجل الأخطاء'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 10),
            child: const Text('تقرير الحسابات والشرايح'),
          ),
        ],
      ),
    );
    switch (which) {
      case 0:
        await _guard(_backupAll);
      case 1:
        await _guard(_restoreBackup);
      case 2:
        await _guard(_reviewDuplicates);
      case 3:
        await _showSort();
      case 4:
        await _toggleDark();
      case 5:
        await _showErrorLog();
      case 6:
        await _guard(_openNamesFile);
      case 7:
        await _guard(_saveNamesFile);
      case 8:
        await _guard(_convertPlace);
      case 9:
        await _guard(_undoFromMenu);
      case 10:
        await _guard(_accountsReport);
    }
  }

  /// fix4: تقرير يتصور ويتبعت: كل حساب زي ما أندرويد شايفه (النوع والاسم وعدد النسخ وكام فيها رقم)،
  /// وكل شريحة اتقرت إزاي. مفيش أسماء ولا أرقام في التقرير.
  Future<void> _accountsReport() async {
    await _work('بيجهز تقرير الحسابات...');
    Map<String, dynamic> res;
    try {
      res = _asMap(await kContactsChannel.invokeMethod('accountsReport'));
    } catch (e) {
      res = {'ok': false, 'message': '$e'};
    }
    final lines = <String>[];
    if (res['ok'] != true) {
      lines.add('مش قادر يعمل التقرير: ${res['message']}');
    } else {
      lines.add('${res['maker'] ?? ''} · Android SDK ${res['sdk'] ?? ''}');
      lines.add('جهات ظاهرة: ${res['contacts']} · من غير نسخة معروفة: ${res['orphans']}');
      lines.add('');
      lines.add('الحسابات (النوع | الاسم | نسخ | فيها رقم | ممسوحة):');
      for (final a in (res['accounts'] as List? ?? const []).whereType<Map>()) {
        final type = '${a['type']}'.isEmpty ? '(بدون نوع)' : '${a['type']}';
        final name = _maskAccount('${a['name']}');
        final set = '${a['dataSet'] ?? ''}'.isEmpty ? '' : ' [${a['dataSet']}]';
        final mapped = a['mappedTo'] == null ? '' : ' → ${a['mappedTo']}';
        lines.add('• $type$set | $name | ${a['count']} | ${a['withPhones']} | ${a['deleted']}$mapped');
      }
      lines.add('');
      lines.add('الشرايح:');
      for (final m in (res['sims'] as List? ?? const []).whereType<Map>()) {
        if (m['error'] != null) {
          lines.add('• خطأ: ${m['error']}');
          continue;
        }
        final slot = ((m['slot'] as num?)?.toInt() ?? 0) + 1;
        lines.add('• SIM $slot (${m['displayName'] ?? ''} / ${m['carrier'] ?? ''}) sub=${m['subId']}'
            ' · SimPhonebook: ${m['inSimPhonebook'] == true ? '${m['efCount']}/${m['efMax']} حد الاسم ${m['nameMax']}' : 'مش ظاهرة'}'
            ' · قراية: ${m['readOk'] == true ? 'تمام' : 'فشلت'} ${m['records']} اسم'
            '${m['via'] != null ? ' (${m['via']})' : ''}'
            '${'${m['message'] ?? ''}'.isNotEmpty ? ' · ${m['message']}' : ''}'
            ' · المسح: ${m['deleteRoute'] ?? '-'}');
      }
      final o = res['orphanInfo'];
      if (o is Map) {
        lines.add('');
        lines.add('الجهات من غير نسخة: سطور بيانات ${o['dataRows'] ?? '-'}'
            ' · أرقام ${o['phoneRows'] ?? '-'} · نسخ بتشاور عليها ${o['rawRefs'] ?? '-'}'
            ' (معروفة ${o['rawRefsKnown'] ?? '-'})'
            '${o['error'] != null ? ' · خطأ ${o['error']}' : ''}');
        final cols = (o['simCols'] as List? ?? const []).join(', ');
        if (cols.isNotEmpty) lines.add('أعمدة: $cols');
      }
    }
    if (_simReadNotes.isNotEmpty) {
      lines.add('');
      lines.add('آخر قراية في الشاشة:');
      lines.addAll(_simReadNotes.map((n) => '• $n'));
    }
    final text = lines.join('\n');
    unawaited(logError('accountsReport:\n$text', null));
    _idle('');
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('تقرير الحسابات والشرايح'),
        content: SingleChildScrollView(
          child: SelectableText(text, style: const TextStyle(fontSize: 11)),
        ),
        actions: [
          TextButton(
            onPressed: () => Clipboard.setData(ClipboardData(text: text)),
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

  /// الإيميلات تتخبى في التقرير (أول حرفين بس)، وأسماء الشبكة/الشريحة تفضل زي ما هي.
  String _maskAccount(String name) {
    if (name.isEmpty) return '(بدون اسم)';
    final at = name.indexOf('@');
    if (at <= 0) return name;
    final head = name.substring(0, at.clamp(0, 2));
    return '$head…${name.substring(at)}';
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

  Future<void> _backupAll() async {
    if (_all.isEmpty) {
      setState(() => _status = 'مفيش أسماء تعملها نسخة.');
      return;
    }
    await _work('بيعمل نسخة احتياطية لكل الأسماء...');
    final path = await _saveBackup(_all);
    if (path == null) {
      _idle('مش قادر يعمل النسخة.');
      await _resultDialog('النسخة الاحتياطية', ['مش قادر يعمل النسخة، شوف «سجل الأخطاء».']);
      return;
    }
    _idle('اتعملت نسخة فيها ${_all.length} رقم، شاركها أو احفظها برا التطبيق.');
    _toast(_status);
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
        row.places.contains('+') ? row.places : row.accountLabel,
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
    // fix5: الرقم في اسم الحساب (USIM2) = subscriptionId على vivo، مش رقم الخانة.
    final i = simIndexForAccountName(row.accountName, _sims);
    if (i >= 0) return simTitle(_sims[i], i);
    return row.accountLabel;
  }

  CRow _withSimLabel(CRow row) {
    if (!isSimType(row.accountType) || row.accountType == kSimRowType) return row;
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
      places: row.places,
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
    final isDuplicate = _isDupRow(row);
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
          onTap: () => _guard(() => _showActions(row)),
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
                              onTap: _working ? null : () => _guard(() => _rename(row)),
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
        .where((r) => _isDupRow(r))
        .length;
    return Scaffold(
      appBar: AppBar(
        title: const Text('A2R Contacts'),
        actions: [
          TextButton(
            onPressed: () async {
              await Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => AddPage(
                    existing: _all
                        .map((r) => duplicateKey(r.number))
                        .whereType<String>()
                        .toSet(),
                  ),
                ),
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
      body: Stack(
        children: [
      Column(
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
            UpdateBanner(
              version: _update!.version,
              dark: dark,
              downloading: _downloading,
              ready: _downloadReady,
              partial: _downloadPartial,
              progress: _downloadProgress,
              receivedBytes: _downloadReceived,
              totalBytes: _downloadTotal,
              error: _updateError,
              onDownload: _downloadUpdate,
              onCancel: () {
                unawaited(kContactsChannel.invokeMethod('updCancel'));
              },
              onInstall: _installDownloaded,
              onBrowser: _openUpdatePage,
              onClose: () => setState(() => _update = null),
            ),
          if (_loading && !_working) const LinearProgressIndicator(minHeight: 3),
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
                _simDirty = true;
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
                              ? '$_progressLabel $_moveDone من $_moveTotal'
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
                          onPressed: _working ? null : () => _guard(_copyToSim),
                          child: Text(
                            'نسخ على الشريحة',
                            style: TextStyle(
                              fontSize: 12,
                              color: dark ? kBlueLight : kBlue,
                            ),
                          ),
                        ),
                      if (!_moving)
                        TextButton(
                          onPressed: _working ? null : () => _guard(_convertSelected),
                          child: Text(
                            'للإنجليزي',
                            style: TextStyle(
                              fontSize: 12,
                              color: dark ? kBlueLight : kBlue,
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
                        child: OutlinedButton(
                          onPressed: _working
                              ? null
                              : () => _guard(() => _transfer(move: false)),
                          style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 6)),
                          child: const Text('نسخ لحساب',
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _working
                              ? null
                              : () => _guard(() => _transfer(move: true)),
                          style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 6)),
                          icon: const Icon(Icons.drive_file_move_outline,
                              size: 18),
                          label: const Text('نقل لحساب',
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: FilledButton.tonal(
                          onPressed: _working ? null : () => _guard(_confirmDelete),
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
          if (_undoPlan.isNotEmpty && _undoVisible && !_working)
            Container(
              color: dark ? const Color(0xFF3F2D12) : const Color(0xFFFFF7ED),
              padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _undoText,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: dark ? const Color(0xFFFCD34D) : const Color(0xFF92400E),
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () => _guard(_undoDelete),
                    child: const Text('تراجع'),
                  ),
                  if (_lastBackup != null)
                    TextButton(
                      onPressed: () => _shareBackup(_lastBackup!),
                      child: const Text('مشاركة النسخة'),
                    ),
                  IconButton(
                    tooltip: 'اقفل',
                    onPressed: _hideUndo,
                    icon: const Icon(Icons.close, size: 18),
                    color: dark ? const Color(0xFFFCD34D) : const Color(0xFF92400E),
                  ),
                ],
              ),
            ),
        ],
      ),
          if (_working) ...[
            // fix3: الشاشة بتتقفل خفيف أثناء الشغل، والتقدم ظاهر فوق مهما كان فيه تحديد أو لأ.
            const Positioned.fill(
              child: ModalBarrier(dismissible: false, color: Color(0x33000000)),
            ),
            Positioned(
              top: 10,
              left: 12,
              right: 12,
              child: _progressCard(dark),
            ),
          ],
        ],
      ),
    );
  }

  Widget _progressCard(bool dark) {
    final determinate = _moving && _moveTotal > 0;
    final label = _moving
        ? '$_progressLabel $_moveDone من $_moveTotal'
        : (_status.isEmpty ? 'لحظة...' : _status);
    return Material(
      elevation: 6,
      borderRadius: BorderRadius.circular(14),
      color: dark ? kDarkSurface : Colors.white,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2.4),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: dark ? Colors.white : const Color(0xFF111827),
                    ),
                  ),
                ),
                if (determinate)
                  Text(
                    '${(_moveDone * 100 / _moveTotal).clamp(0, 100).round()}%',
                    style: const TextStyle(fontSize: 12, color: kMuted),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: determinate
                    ? (_moveDone / _moveTotal).clamp(0.0, 1.0)
                    : null,
                minHeight: 6,
              ),
            ),
            const SizedBox(height: 6),
            const Text(
              'متقفلش التطبيق لحد ما يخلص',
              style: TextStyle(fontSize: 11, color: kMuted),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- محتوى ملف الأسماء

class NamesFilePage extends StatefulWidget {
  final List<Map<String, dynamic>> entries;
  final Set<String> existing;
  final bool dark;

  const NamesFilePage({
    super.key,
    required this.entries,
    required this.existing,
    required this.dark,
  });

  @override
  State<NamesFilePage> createState() => _NamesFilePageState();
}

class _NamesFilePageState extends State<NamesFilePage> {
  final TextEditingController _search = TextEditingController();
  final Set<int> _selected = {};

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  String _title(Map<String, dynamic> entry) {
    final name = (entry['name'] as String).trim();
    if (name.isNotEmpty) return name;
    final numbers = (entry['numbers'] as List).cast<String>();
    if (numbers.isNotEmpty) return numbers.first;
    return 'بدون اسم';
  }

  String _numbersText(Map<String, dynamic> entry) {
    final numbers = (entry['numbers'] as List).cast<String>();
    if (numbers.isEmpty) return 'بدون رقم';
    return numbers.join(' · ');
  }

  bool _alreadyHave(Map<String, dynamic> entry) {
    final numbers = (entry['numbers'] as List).cast<String>();
    if (numbers.isEmpty) return false;
    for (final number in numbers) {
      final key = duplicateKey(number);
      if (key == null) return false;
      if (!widget.existing.contains(key)) return false;
    }
    return true;
  }

  List<int> get _visible {
    final query = _search.text.trim().toLowerCase();
    final digits = query.replaceAll(RegExp(r'[^0-9]'), '');
    final out = <int>[];
    for (var i = 0; i < widget.entries.length; i++) {
      final entry = widget.entries[i];
      if (query.isEmpty) {
        out.add(i);
        continue;
      }
      final name = (entry['name'] as String).toLowerCase();
      final numbers = (entry['numbers'] as List).cast<String>();
      if (name.contains(query)) {
        out.add(i);
        continue;
      }
      if (digits.isNotEmpty) {
        for (final number in numbers) {
          if (number.replaceAll(RegExp(r'[^0-9]'), '').contains(digits)) {
            out.add(i);
            break;
          }
        }
      }
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final dark = widget.dark;
    final visible = _visible;
    final picked = widget.entries
        .asMap()
        .entries
        .where((item) => _selected.contains(item.key))
        .map((item) => item.value)
        .toList();
    return Scaffold(
      appBar: AppBar(title: Text('ملف الأسماء (${widget.entries.length})')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
            child: TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: 'ابحث باسم أو رقم في الملف',
                prefixIcon: const Icon(Icons.search, size: 18),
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
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 2, 14, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '${visible.length} من ${widget.entries.length}',
                    style: const TextStyle(fontSize: 11.5, color: kMuted),
                  ),
                ),
                Text(
                  'دوس على الاسم تختاره، وبعدين «ضيف المحدد»',
                  style: TextStyle(
                    fontSize: 10.5,
                    color: dark ? const Color(0xFF9CA3AF) : kMuted,
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: visible.isEmpty
                ? const Center(
                    child: Text('مفيش نتائج',
                        style: TextStyle(fontSize: 13, color: kMuted)),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(10, 4, 10, 10),
                    itemCount: visible.length,
                    itemBuilder: (context, index) =>
                        _entryCard(visible[index], dark),
                  ),
          ),
        ],
      ),
      bottomNavigationBar: Container(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
        decoration: BoxDecoration(
          color: dark ? kDarkSurface : const Color(0xFFF8FAFC),
          border: Border(
            top: BorderSide(
              color: dark ? const Color(0xFF1F2937) : const Color(0xFFE8EDF5),
            ),
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                '${picked.length} محدد',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: dark ? Colors.white : const Color(0xFF111827),
                ),
              ),
            ),
            FilledButton(
              onPressed:
                  picked.isEmpty ? null : () => Navigator.pop(context, picked),
              child: Text('ضيف المحدد (${picked.length})'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _entryCard(int index, bool dark) {
    final entry = widget.entries[index];
    final exists = _alreadyHave(entry);
    final selected = _selected.contains(index);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: selected
            ? (dark ? const Color(0xFF16233F) : const Color(0xFFF5F8FF))
            : (dark ? kDarkSurface : Colors.white),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: exists
              ? null
              : () => setState(() {
                    if (!_selected.remove(index)) _selected.add(index);
                  }),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: selected
                    ? (dark ? kBlueLight : kBlue)
                    : (dark
                        ? const Color(0xFF1F2937)
                        : const Color(0xFFE8EDF5)),
                width: selected ? 1.4 : 1,
              ),
            ),
            child: Row(
              children: [
                Icon(
                  exists
                      ? Icons.check_circle_outline
                      : (selected
                          ? Icons.check_circle
                          : Icons.radio_button_unchecked),
                  size: 18,
                  color: exists
                      ? kMuted
                      : (selected ? (dark ? kBlueLight : kBlue) : kMuted),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _title(entry),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: dark ? Colors.white : const Color(0xFF111827),
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _numbersText(entry),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: dark ? const Color(0xFF9CA3AF) : kMuted,
                        ),
                      ),
                    ],
                  ),
                ),
                if (exists)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: kMuted.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Text(
                      'موجود عندك',
                      style: TextStyle(fontSize: 10, color: kMuted),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- تعديل جهة الاتصال

class ContactEdit {
  final String name;
  final List<String> numbers;
  final Uint8List? photoBytes;
  final bool removePhoto;
  final Target? moveTo;

  const ContactEdit({
    required this.name,
    required this.numbers,
    this.photoBytes,
    this.removePhoto = false,
    this.moveTo,
  });
}

class EditContactPage extends StatefulWidget {
  final CRow row;
  final bool dark;
  final Future<Contact?> Function(String id) loadFull;
  final void Function(String number) onCall;
  final void Function(String number) onSms;
  final void Function(String number) onWhatsapp;
  final void Function(String number) onCopy;

  const EditContactPage({
    super.key,
    required this.row,
    required this.dark,
    required this.loadFull,
    required this.onCall,
    required this.onSms,
    required this.onWhatsapp,
    required this.onCopy,
  });

  @override
  State<EditContactPage> createState() => _EditContactPageState();
}

class _EditContactPageState extends State<EditContactPage> {
  final TextEditingController _name = TextEditingController();
  final List<TextEditingController> _numbers = [];
  List<Target> _accounts = const [];
  Target? _target;
  Uint8List? _photo;
  Uint8List? _newPhoto;
  bool _removePhoto = false;
  bool _loading = true;
  String _status = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _name.dispose();
    for (final controller in _numbers) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    var fullName = widget.row.name == 'بدون اسم' ? '' : widget.row.name;
    var numbers = <String>[if (widget.row.number.isNotEmpty) widget.row.number];
    Uint8List? photo;
    try {
      final contact = await widget.loadFull(widget.row.contactId);
      if (contact != null) {
        final parts = [
          contact.name?.first ?? '',
          contact.name?.middle ?? '',
          contact.name?.last ?? '',
        ].where((part) => part.trim().isNotEmpty).toList();
        if (parts.isNotEmpty) fullName = parts.join(' ');
        final phones = contact.phones
            .map((phone) => phone.number.trim())
            .where((number) => number.isNotEmpty)
            .toList();
        if (phones.isNotEmpty) numbers = phones;
        photo = contact.photo?.thumbnail ?? contact.photo?.fullSize;
      }
    } catch (e) {
      _status = 'مش قادر يقرا كل بيانات الجهة: $e';
    }
    if (!mounted) return;
    setState(() {
      _name.text = fullName;
      _numbers
        ..clear()
        ..addAll(
            (numbers.isEmpty ? [''] : numbers).map((n) => TextEditingController(text: n)));
      _photo = photo;
      _loading = false;
    });
    await _loadAccounts();
  }

  Future<void> _loadAccounts() async {
    try {
      final list = await loadTargets();
      Target? current;
      for (final account in list) {
        if (account.label == widget.row.accountLabel) {
          current = account;
          break;
        }
      }
      if (!mounted) return;
      setState(() {
        _accounts = list;
        _target = current;
      });
    } catch (_) {}
  }

  void _addNumber() {
    setState(() => _numbers.add(TextEditingController()));
  }

  void _removeNumber(int index) {
    if (_numbers.length <= 1) return;
    final removed = _numbers.removeAt(index);
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) => removed.dispose());
  }

  Future<void> _pickPhoto(ImageSource source) async {
    try {
      final picked = await ImagePicker().pickImage(
        source: source,
        maxWidth: 900,
        maxHeight: 900,
        imageQuality: 85,
      );
      if (picked == null) return;
      final bytes = await picked.readAsBytes();
      if (!mounted) return;
      setState(() {
        _newPhoto = bytes;
        _removePhoto = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _status = 'مش قادر يجيب الصورة: $e');
    }
  }

  Future<void> _photoSheet() async {
    final dark = widget.dark;
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: dark ? kDarkSurface : Colors.white,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('صورة من المعرض'),
              onTap: () => Navigator.pop(context, 'gallery'),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('صور من الكاميرا'),
              onTap: () => Navigator.pop(context, 'camera'),
            ),
            if (_newPhoto != null || _photo != null)
              ListTile(
                leading: const Icon(Icons.delete_outline, color: kRed),
                title: const Text('شيل الصورة',
                    style: TextStyle(color: kRed)),
                onTap: () => Navigator.pop(context, 'remove'),
              ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    if (choice == 'remove') {
      setState(() {
        _newPhoto = null;
        _photo = null;
        _removePhoto = true;
      });
      return;
    }
    await _pickPhoto(
        choice == 'camera' ? ImageSource.camera : ImageSource.gallery);
  }

  Future<void> _accountSheet() async {
    if (_accounts.isEmpty) {
      setState(() => _status = 'مفيش حساب تاني ينفع النقل عليه.');
      return;
    }
    final picked = await showDialog<Target>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('مكان التخزين'),
        children: [
          for (final account in _accounts)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, account),
              child: Row(
                children: [
                  Icon(
                    account.label ==
                            (_target == null
                                ? widget.row.accountLabel
                                : _target!.label)
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                    size: 18,
                    color: kBlue,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(account.label),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => _target = picked);
  }

  void _save() {
    final numbers = _numbers
        .map((c) => c.text.trim())
        .where((number) => number.isNotEmpty)
        .toList();
    if (_name.text.trim().isEmpty && numbers.isEmpty) {
      setState(() => _status = 'اكتب اسم أو رقم الأول.');
      return;
    }
    Navigator.pop(
      context,
      ContactEdit(
        name: _name.text.trim(),
        numbers: numbers,
        photoBytes: _newPhoto,
        removePhoto: _removePhoto,
        moveTo: _target,
      ),
    );
  }

  Widget _quickAction(IconData icon, String label, VoidCallback onTap) {
    final dark = widget.dark;
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            children: [
              Icon(icon, size: 20, color: dark ? kBlueLight : kBlue),
              const SizedBox(height: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  color: dark ? kBlueLight : kBlue,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final dark = widget.dark;
    final avatarBytes = _newPhoto ?? _photo;
    final letter = _name.text.trim().isEmpty
        ? '#'
        : _name.text.trim().characters.first;
    final number = _numbers.isEmpty ? widget.row.number : _numbers.first.text;
    return Scaffold(
      appBar: AppBar(title: const Text('تعديل جهة الاتصال')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 20),
              children: [
                Center(
                  child: Column(
                    children: [
                      InkWell(
                        borderRadius: BorderRadius.circular(60),
                        onTap: _photoSheet,
                        child: Stack(
                          children: [
                            CircleAvatar(
                              radius: 42,
                              backgroundColor: dark
                                  ? const Color(0xFF1F2937)
                                  : const Color(0xFFE8EFFD),
                              backgroundImage: avatarBytes == null
                                  ? null
                                  : MemoryImage(avatarBytes),
                              child: avatarBytes == null
                                  ? Text(
                                      letter,
                                      style: TextStyle(
                                        fontSize: 30,
                                        fontWeight: FontWeight.bold,
                                        color: dark ? kBlueLight : kBlue,
                                      ),
                                    )
                                  : null,
                            ),
                            Positioned(
                              bottom: 0,
                              right: 0,
                              child: Container(
                                padding: const EdgeInsets.all(5),
                                decoration: BoxDecoration(
                                  color: dark ? kBlueLight : kBlue,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: dark ? kDarkSurface : Colors.white,
                                    width: 2,
                                  ),
                                ),
                                child: const Icon(Icons.photo_camera,
                                    size: 14, color: Colors.white),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'دوس على الصورة عشان تغيّرها',
                        style: TextStyle(
                          fontSize: 11,
                          color: dark ? const Color(0xFF9CA3AF) : kMuted,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    _quickAction(Icons.call, 'اتصال',
                        () => widget.onCall(number)),
                    _quickAction(Icons.sms_outlined, 'رسالة',
                        () => widget.onSms(number)),
                    _quickAction(Icons.chat_outlined, 'واتساب',
                        () => widget.onWhatsapp(number)),
                    _quickAction(Icons.copy_all_outlined, 'نسخ',
                        () => widget.onCopy(number)),
                  ],
                ),
                const SizedBox(height: 14),
                Text('الاسم',
                    style: TextStyle(
                        fontSize: 12,
                        color: dark ? const Color(0xFF9CA3AF) : kMuted)),
                const SizedBox(height: 6),
                TextField(
                  controller: _name,
                  decoration: InputDecoration(
                    hintText: 'الاسم',
                    filled: true,
                    fillColor: dark ? kDarkField : kField,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide.none,
                    ),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 12),
                  ),
                  style: const TextStyle(fontSize: 14),
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: 14),
                Text('الأرقام',
                    style: TextStyle(
                        fontSize: 12,
                        color: dark ? const Color(0xFF9CA3AF) : kMuted)),
                const SizedBox(height: 6),
                for (var i = 0; i < _numbers.length; i++) ...[
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _numbers[i],
                          keyboardType: TextInputType.phone,
                          decoration: InputDecoration(
                            hintText: 'الرقم',
                            filled: true,
                            fillColor: dark ? kDarkField : kField,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(8),
                              borderSide: BorderSide.none,
                            ),
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 12),
                          ),
                          style: const TextStyle(fontSize: 14),
                        ),
                      ),
                      if (_numbers.length > 1)
                        IconButton(
                          onPressed: () => _removeNumber(i),
                          icon: const Icon(Icons.close, size: 18),
                          color: kMuted,
                          tooltip: 'شيل الرقم',
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                ],
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    onPressed: _addNumber,
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('رقم تاني'),
                  ),
                ),
                const SizedBox(height: 6),
                Text('مكان التخزين',
                    style: TextStyle(
                        fontSize: 12,
                        color: dark ? const Color(0xFF9CA3AF) : kMuted)),
                const SizedBox(height: 6),
                InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: _accountSheet,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 12),
                    decoration: BoxDecoration(
                      color: dark ? kDarkField : kField,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.folder_outlined,
                            size: 18, color: dark ? kBlueLight : kBlue),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _target == null
                                ? (widget.row.places.contains('+')
                                    ? 'متسجلة على: ${widget.row.places}'
                                    : widget.row.accountLabel)
                                : _target!.label,
                            style: const TextStyle(fontSize: 13.5),
                          ),
                        ),
                        Text('تغيير',
                            style: TextStyle(
                                fontSize: 12,
                                color: dark ? kBlueLight : kBlue)),
                      ],
                    ),
                  ),
                ),
                if (_status.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(_status,
                      style: const TextStyle(fontSize: 12, color: kRed)),
                ],
              ],
            ),
      bottomNavigationBar: Container(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
        decoration: BoxDecoration(
          color: dark ? kDarkSurface : const Color(0xFFF8FAFC),
          border: Border(
            top: BorderSide(
              color: dark ? const Color(0xFF1F2937) : const Color(0xFFE8EDF5),
            ),
          ),
        ),
        child: SizedBox(
          width: double.infinity,
          child: FilledButton(
            onPressed: _loading ? null : _save,
            child: const Text('حفظ'),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- التحديث

class UpdateBanner extends StatelessWidget {
  final String version;
  final bool dark;
  final bool downloading;
  final bool ready;
  final bool partial;
  final double? progress;
  final int receivedBytes;
  final int totalBytes;
  final String? error;
  final VoidCallback onDownload;
  final VoidCallback onCancel;
  final VoidCallback onInstall;
  final VoidCallback onBrowser;
  final VoidCallback onClose;

  const UpdateBanner({
    super.key,
    required this.version,
    required this.dark,
    required this.downloading,
    required this.ready,
    required this.partial,
    required this.progress,
    required this.receivedBytes,
    required this.totalBytes,
    required this.error,
    required this.onDownload,
    required this.onCancel,
    required this.onInstall,
    required this.onBrowser,
    required this.onClose,
  });

  @override
  Widget build(BuildContext context) {
    final background = dark ? const Color(0xFF1E3A8A) : const Color(0xFFE8EFFD);
    final foreground = dark ? kBlueLight : kBlue;
    final muted = dark ? const Color(0xFFC7D2FE) : const Color(0xFF1E40AF);
    final String title;
    if (downloading) {
      final percent =
          progress == null ? null : '${(progress! * 100).round()}%';
      title = percent == null
          ? 'بينزل التحديث $version…'
          : 'بينزل التحديث $version… $percent من الحجم';
    } else if (ready) {
      title = 'التحديث $version اتنزل';
    } else if (partial) {
      final percent =
          totalBytes > 0 ? '${((receivedBytes * 100) ~/ totalBytes).clamp(0, 100)}%' : '';
      title = 'التحديث $version نزل منه $percent وموجود في التنزيلات';
    } else {
      title = 'فيه نسخة جديدة $version';
    }
    final sizeLine = totalBytes > 0
        ? '${mbText(receivedBytes)} من ${mbText(totalBytes)}'
        : mbText(receivedBytes);
    return Container(
      color: background,
      padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                downloading
                    ? Icons.downloading
                    : (ready ? Icons.check_circle_outline : Icons.system_update),
                size: 16,
                color: foreground,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: foreground,
                  ),
                ),
              ),
              InkWell(
                onTap: downloading ? null : onClose,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    Icons.close,
                    size: 16,
                    color: downloading ? muted : foreground,
                  ),
                ),
              ),
            ],
          ),
          if (downloading) ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: progress,
                minHeight: 5,
                backgroundColor: dark
                    ? const Color(0xFF1E3A8A)
                    : const Color(0xFFCBD9F6),
              ),
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(
                  child: Text(
                    sizeLine,
                    style: TextStyle(fontSize: 11, color: muted),
                  ),
                ),
                TextButton(
                  onPressed: onCancel,
                  child: Text(
                    'إلغاء',
                    style: TextStyle(fontSize: 12, color: foreground),
                  ),
                ),
              ],
            ),
          ] else if (ready) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                FilledButton(
                  onPressed: onInstall,
                  style: FilledButton.styleFrom(
                    backgroundColor: foreground,
                    foregroundColor: Colors.white,
                    minimumSize: const Size(96, 36),
                  ),
                  child: const Text('تثبيت'),
                ),
                const SizedBox(width: 8),
                if (error != null)
                  TextButton(
                    onPressed: onBrowser,
                    child: Text(
                      'فتح في المتصفح',
                      style: TextStyle(fontSize: 12, color: foreground),
                    ),
                  ),
              ],
            ),
            if (error != null) ...[
              const SizedBox(height: 4),
              Text(
                error!,
                style: TextStyle(fontSize: 11, color: muted),
              ),
            ],
          ] else if (partial) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                FilledButton(
                  onPressed: onDownload,
                  style: FilledButton.styleFrom(
                    backgroundColor: foreground,
                    foregroundColor: Colors.white,
                    minimumSize: const Size(96, 36),
                  ),
                  child: Text(totalBytes > 0
                      ? 'استكمال التحميل ${((receivedBytes * 100) ~/ totalBytes).clamp(0, 100)}%'
                      : 'استكمال التحميل'),
                ),
                const SizedBox(width: 8),
                TextButton(
                  onPressed: onBrowser,
                  child: Text(
                    'فتح في المتصفح',
                    style: TextStyle(fontSize: 12, color: foreground),
                  ),
                ),
              ],
            ),
            if (error != null) ...[
              const SizedBox(height: 4),
              Text(
                error!,
                style: TextStyle(fontSize: 11, color: muted),
              ),
            ],
          ] else ...[
            if (error != null) ...[
              const SizedBox(height: 4),
              Text(error!, style: const TextStyle(fontSize: 11, color: kRed)),
            ],
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: onDownload,
                child: Text(
                  error == null ? 'تحديث' : 'حاول تاني',
                  style: TextStyle(fontSize: 12, color: foreground),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------- مراجعة المكرر

class DedupePage extends StatefulWidget {
  final List<DupCopy> copies;
  final List<List<DupCopy>> groups;
  final bool dark;
  final String place;

  const DedupePage({
    super.key,
    required this.copies,
    required this.groups,
    required this.dark,
    required this.place,
  });

  @override
  State<DedupePage> createState() => _DedupePageState();
}

class _DedupePageState extends State<DedupePage> {
  final Map<int, String> _keep = {};

  @override
  void initState() {
    super.initState();
    for (var i = 0; i < widget.groups.length; i++) {
      _keep[i] = widget.groups[i].first.id;
    }
  }

  Set<String> get _victims =>
      dupVictimsOf(widget.copies, widget.groups, _keep);

  @override
  Widget build(BuildContext context) {
    final dark = widget.dark;
    final victims = _victims;
    return Scaffold(
      appBar: AppBar(title: Text('مراجعة المكرر · ${widget.place}')),
      body: ListView.builder(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
        itemCount: widget.groups.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 10),
              child: Text(
                'المكرر جوه «${widget.place}» بس، والأماكن التانية متتلمسش. '
                'اختارنا الاسم الأطول عشان يفضل؛ دوس على أي نسخة لو عايز غيرها. '
                'أي نسخة فيها رقم مش موجود في نسخة تانية هنا مش هتتشال.',
                style: TextStyle(
                  fontSize: 12,
                  color: dark ? const Color(0xFF9CA3AF) : kMuted,
                ),
              ),
            );
          }
          return _groupCard(index - 1, dark, victims);
        },
      ),
      bottomNavigationBar: Container(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
        decoration: BoxDecoration(
          color: dark ? kDarkSurface : const Color(0xFFF8FAFC),
          border: Border(
            top: BorderSide(
              color: dark ? const Color(0xFF1F2937) : const Color(0xFFE8EDF5),
            ),
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                '${widget.groups.length} مجموعة · هيتحذف ${victims.length}',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: dark ? Colors.white : const Color(0xFF111827),
                ),
              ),
            ),
            FilledButton(
              onPressed: victims.isEmpty
                  ? null
                  : () => Navigator.pop(context, victims),
              style: FilledButton.styleFrom(
                backgroundColor: kRed,
                foregroundColor: Colors.white,
              ),
              child: Text('احذف ${victims.length}'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _groupCard(int index, bool dark, Set<String> victims) {
    final group = widget.groups[index];
    final keepKey = _keep[index] ?? group.first.id;
    final shared = group
        .map((c) => c.keys)
        .reduce((a, b) => a.intersection(b));
    final shownNumber = group.first.numbers.firstWhere(
        (n) => shared.contains(duplicateKey(n)),
        orElse: () => group.first.numbers.isEmpty ? '' : group.first.numbers.first);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        color: dark ? kDarkBg : const Color(0xFFF8FAFC),
        border: Border.all(
          color: dark ? const Color(0xFF1F2937) : const Color(0xFFE8EDF5),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'رقم مكرر · $shownNumber',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: dark ? kBlueLight : kBlue,
                  ),
                ),
              ),
              Text(
                '${group.length} نسخ',
                style: const TextStyle(fontSize: 10.5, color: kMuted),
              ),
            ],
          ),
          const SizedBox(height: 8),
          for (final row in group) _copyRow(row, keepKey, index, dark, victims),
        ],
      ),
    );
  }

  Widget _copyRow(
    DupCopy row,
    String keepKey,
    int index,
    bool dark,
    Set<String> victims,
  ) {
    final selected = row.id == keepKey;
    final willDelete = victims.contains(row.id);
    final green = dark ? const Color(0xFF86EFAC) : const Color(0xFF15803D);
    final red = dark ? const Color(0xFFFCA5A5) : kRed;
    final muted = dark ? const Color(0xFF9CA3AF) : kMuted;
    final label = selected ? 'هيفضل' : (willDelete ? 'هيتشال' : 'مش هيتشال');
    final labelColor = selected ? green : (willDelete ? red : muted);
    final title = row.unnamed
        ? (row.numbers.isEmpty ? 'بدون اسم' : row.numbers.first)
        : row.name;
    final extra = row.numbers.length > 1 ? ' · ${row.numbers.length} أرقام' : '';
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: selected
            ? (dark ? const Color(0xFF16233F) : Colors.white)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => setState(() => _keep[index] = row.id),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: selected
                    ? (dark ? kBlueLight : kBlue)
                    : (dark
                        ? const Color(0xFF1F2937)
                        : const Color(0xFFE8EDF5)),
                width: selected ? 1.4 : 1,
              ),
            ),
            child: Row(
              children: [
                Icon(
                  selected ? Icons.check_circle : Icons.radio_button_unchecked,
                  size: 18,
                  color: selected ? green : muted,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: dark ? Colors.white : const Color(0xFF111827),
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${row.place}$extra',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: muted),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: labelColor.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: labelColor,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}


// ---------------------------------------------------------------- معاينة التحويل للإنجليزي

class ConvItem {
  final String key;
  final String contactId;
  final String arabic;
  final String auto;
  final String places;
  final List<String> rawIds;
  final CRow? simRow;
  String english;
  bool selected = true;

  ConvItem({
    required this.key,
    required this.contactId,
    required this.arabic,
    required this.auto,
    required this.places,
    required this.rawIds,
    this.simRow,
  }) : english = auto;
}

class ConvertPage extends StatefulWidget {
  final List<ConvItem> items;
  final String place;
  final bool dark;
  const ConvertPage(
      {super.key, required this.items, required this.place, required this.dark});

  @override
  State<ConvertPage> createState() => _ConvertPageState();
}

class _ConvertPageState extends State<ConvertPage> {
  String _query = '';

  List<ConvItem> get _shown {
    if (_query.trim().isEmpty) return widget.items;
    final q = normArabicWord(_query.trim()).toLowerCase();
    return widget.items
        .where((i) =>
            normArabicWord(i.arabic).contains(q) ||
            i.english.toLowerCase().contains(q))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final dark = widget.dark;
    final shown = _shown;
    final count = widget.items.where((i) => i.selected).length;
    final muted = dark ? const Color(0xFF9CA3AF) : kMuted;
    return Scaffold(
      appBar: AppBar(title: Text('للإنجليزي · ${widget.place}')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
            child: Text(
              'راجع الأسامي وعدّل أي اسم قبل الحفظ؛ تعديلك بيتحفظ والتحويل الجاي بيستخدمه. '
              'نسخ التطبيقات (واتساب، تليجرام…) مش بتتغير لأن التطبيق هو اللي بيكتب أساميها.',
              style: TextStyle(fontSize: 12, color: muted),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    decoration: const InputDecoration(
                      isDense: true,
                      prefixIcon: Icon(Icons.search, size: 20),
                      hintText: 'دوّر',
                    ),
                    onChanged: (v) => setState(() => _query = v),
                  ),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    for (final i in shown) {
                      i.selected = true;
                    }
                  }),
                  child: const Text('علّم الكل'),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    for (final i in shown) {
                      i.selected = false;
                    }
                  }),
                  child: const Text('شيل الكل'),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
              itemCount: shown.length,
              itemBuilder: (context, index) {
                final item = shown[index];
                return Card(
                  key: ValueKey(item.key),
                  margin: const EdgeInsets.only(bottom: 6),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(4, 4, 10, 6),
                    child: Row(
                      children: [
                        Checkbox(
                          value: item.selected,
                          onChanged: (v) =>
                              setState(() => item.selected = v ?? false),
                        ),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(item.arabic,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 13.5, fontWeight: FontWeight.w600)),
                              Text(item.places,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 10.5, color: muted)),
                              TextFormField(
                                initialValue: item.english,
                                textDirection: TextDirection.ltr,
                                decoration: const InputDecoration(isDense: true),
                                onChanged: (v) => item.english = v,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
          child: Row(
            children: [
              Expanded(
                child: Text('$count من ${widget.items.length} معلّم',
                    style: const TextStyle(fontWeight: FontWeight.w700)),
              ),
              FilledButton(
                onPressed: count == 0 ? null : () => Navigator.pop(context, true),
                child: Text('حفظ $count'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- معاينة أسماء النسخ/النقل

class CopyItem {
  final String key;
  final String original;
  final String auto;
  final String places;
  String name;
  String fitted;
  bool selected = true;
  CopyItem({
    required this.key,
    required this.original,
    required this.auto,
    required this.places,
    String? fitted,
  })  : name = auto,
        fitted = fitted ?? auto;
  bool get willShorten =>
      name.trim().isNotEmpty && fitted.trim() != name.trim();
}

/// بتوري كل اسم هيتكتب إزاي في المكان الجديد (والتعديل على النسخة الجديدة بس).
class CopyPreviewPage extends StatefulWidget {
  final List<CopyItem> items;
  final String title;
  final String action;
  final int? simSubId;
  final bool exactFit;
  final bool english;
  const CopyPreviewPage({
    super.key,
    required this.items,
    required this.title,
    required this.action,
    this.simSubId,
    this.exactFit = false,
    this.english = false,
  });

  @override
  State<CopyPreviewPage> createState() => _CopyPreviewPageState();
}

class _CopyPreviewPageState extends State<CopyPreviewPage> {
  final Map<String, Timer> _timers = {};

  @override
  void dispose() {
    for (final t in _timers.values) {
      t.cancel();
    }
    super.dispose();
  }

  void _edited(CopyItem item, String value) {
    item.name = value;
    final sub = widget.simSubId;
    if (sub == null) {
      item.fitted = value;
      return;
    }
    _timers[item.key]?.cancel();
    _timers[item.key] = Timer(const Duration(milliseconds: 450), () async {
      final fit = await simFitNames(sub, [value]);
      if (!mounted || item.name != value) return;
      setState(() => item.fitted = fit.fitted.first);
    });
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.items;
    final count = items.where((i) => i.selected).length;
    final cut = items.where((i) => i.selected && i.willShorten).length;
    final scheme = Theme.of(context).colorScheme;
    final sim = widget.simSubId != null;
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
            child: Text(
              [
                'عدّل أي اسم قبل ${widget.action == 'انقل' ? 'النقل' : 'النسخ'}؛ التعديل على النسخة الجديدة بس.',
                if (widget.english) 'تصحيحاتك بتتحفظ والتحويل الجاي بيستخدمها.',
                if (sim)
                  'اللي باللون البرتقالي هيتقص على قد الشريحة. ده تقدير، والطول النهائي بتحدده الشريحة وقت الكتابة${widget.exactFit ? '' : ' (الشريحة مقالتش طولها)'}.',
                'اللي مش معلّم عليه مش هيت${widget.action == 'انقل' ? 'نقل' : 'نسخ'}.',
              ].join('\n'),
              style: TextStyle(fontSize: 12, color: scheme.outline),
            ),
          ),
          Row(
            children: [
              const SizedBox(width: 6),
              TextButton(
                onPressed: () => setState(() {
                  for (final i in items) {
                    i.selected = true;
                  }
                }),
                child: const Text('علّم الكل'),
              ),
              TextButton(
                onPressed: () => setState(() {
                  for (final i in items) {
                    i.selected = false;
                  }
                }),
                child: const Text('شيل الكل'),
              ),
              const Spacer(),
              if (cut > 0)
                Padding(
                  padding: const EdgeInsets.only(left: 12, right: 12),
                  child: Text('هيتقص $cut',
                      style: const TextStyle(
                          color: Color(0xFFEA580C), fontWeight: FontWeight.w700)),
                ),
            ],
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              itemCount: items.length,
              itemBuilder: (context, index) {
                final item = items[index];
                final orange = sim && item.willShorten;
                return Card(
                  key: ValueKey(item.key),
                  margin: const EdgeInsets.only(bottom: 6),
                  shape: orange
                      ? RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                          side: const BorderSide(color: Color(0xFFEA580C)))
                      : null,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(4, 4, 10, 6),
                    child: Row(
                      children: [
                        Checkbox(
                          value: item.selected,
                          onChanged: (v) =>
                              setState(() => item.selected = v ?? false),
                        ),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                  item.original.isEmpty ? 'بدون اسم' : item.original,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 13, fontWeight: FontWeight.w600)),
                              Text(item.places,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 10.5, color: scheme.outline)),
                              TextFormField(
                                initialValue: item.name,
                                textDirection: hasArabic(item.name)
                                    ? TextDirection.rtl
                                    : TextDirection.ltr,
                                decoration: InputDecoration(
                                  isDense: true,
                                  hintText: sim ? 'فاضي = هيتكتب الرقم' : 'من غير اسم',
                                ),
                                onChanged: (v) => setState(() => _edited(item, v)),
                              ),
                              if (orange)
                                Padding(
                                  padding: const EdgeInsets.only(top: 3),
                                  child: Text(
                                    'هيتقص: ${item.fitted.isEmpty ? 'هيتكتب الرقم بس' : item.fitted}',
                                    style: const TextStyle(
                                        fontSize: 12, color: Color(0xFFEA580C)),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
          child: Row(
            children: [
              Expanded(
                child: Text('$count من ${items.length} معلّم',
                    style: const TextStyle(fontWeight: FontWeight.w700)),
              ),
              FilledButton(
                onPressed: count == 0 ? null : () => Navigator.pop(context, true),
                child: Text('${widget.action} $count'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- إضافة

class AddPage extends StatefulWidget {
  final Set<String> existing;
  const AddPage({super.key, this.existing = const {}});

  @override
  State<AddPage> createState() => _AddPageState();
}

class _AddPageState extends State<AddPage> {
  final TextEditingController _input = TextEditingController();
  final TextEditingController _nameCtrl = TextEditingController();
  final List<TextEditingController> _phones = [TextEditingController()];
  List<Target> _accounts = [];
  Target? _account;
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
      final writable = await loadTargets();
      // الافتراضي: الحساب الافتراضي للجهاز أو Google، مش أول حساب في القايمة.
      final def = await defaultTarget(writable);
      if (!mounted) return;
      setState(() {
        _accounts = writable;
        _account = def;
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
      await createInTarget(
        Contact(
          name: Name(first: title),
          phones: [for (final number in numbers) Phone(number: number)],
        ),
        _account!,
      );
      if (!mounted) return;
      final extras = <TextEditingController>[];
      setState(() {
        _busy = false;
        _status = 'اتحفظ $title على ${_account!.label}';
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
    for (final rune in normalizeDigits(line).runes) {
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

  int _ignored = 0;

  /// كل سطر: الاسم والرقم، أو الرقم الأول وبعده الاسم. الأرقام العربي (٠١٢) مقبولة.
  List<Map<String, String>> _parse(String text) {
    final lines = normalizeDigits(text).split('\n');
    final out = <Map<String, String>>[];
    _ignored = 0;
    if (_twoLineMode) {
      String? pending;
      for (final raw in lines) {
        final line = raw.trim();
        if (line.isEmpty) continue;
        if (_isNumberLine(line)) {
          out.add({'name': pending ?? line, 'number': line});
          pending = null;
        } else {
          if (pending != null) _ignored++;
          pending = line;
        }
      }
      if (pending != null) _ignored++;
      return out;
    }
    final atEnd = RegExp(r'([+]?[0-9][0-9\s\-()]{2,})\s*$');
    final atStart = RegExp(r'^\s*([+]?[0-9][0-9\-()]*(?:\s[0-9\-()]+)*)');
    for (final raw in lines) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      String? number;
      var name = '';
      final end = atEnd.firstMatch(line);
      if (end != null &&
          end.group(1)!.replaceAll(RegExp(r'[^0-9]'), '').length >= 3) {
        number = end.group(1)!.trim();
        name = line.substring(0, end.start).trim();
      } else {
        final start = atStart.firstMatch(line);
        if (start != null &&
            start.group(1)!.replaceAll(RegExp(r'[^0-9]'), '').length >= 3) {
          number = start.group(1)!.trim();
          name = line.substring(start.end).trim();
        }
      }
      if (number == null) {
        _ignored++;
        continue;
      }
      number = number.replaceAll(RegExp(r'[\s\-(]+$'), '');
      name = name
          .replaceAll(RegExp(r'^[,;:\-،()\s]+'), '')
          .replaceAll(RegExp(r'[,;:\-،()\s]+$'), '');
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
    var items = _parse(_input.text);
    if (items.isEmpty) {
      setState(() => _status = _twoLineMode
          ? 'مفيش سطور مفهومة. اكتب الاسم في سطر والرقم في السطر اللي بعده.'
          : 'مفيش سطور مفهومة. اكتب كل سطر: الاسم, الرقم');
      return;
    }
    // المكرر: موجود عندك أصلاً، أو مكتوب مرتين في القايمة.
    final seen = <String>{};
    final fresh = <Map<String, String>>[];
    var dup = 0;
    for (final item in items) {
      final key = duplicateKey(item['number']!);
      if (key != null && (widget.existing.contains(key) || seen.contains(key))) {
        dup++;
        continue;
      }
      if (key != null) seen.add(key);
      fresh.add(item);
    }
    if (dup > 0) {
      final choice = await showDialog<int>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('أرقام مكررة'),
          content: Text('في $dup رقم موجود عندك أصلاً أو مكتوب مرتين.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, 0),
              child: const Text('إلغاء'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, 2),
              child: const Text('ضيف الكل'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, 1),
              child: Text('ضيف الجديد بس (${fresh.length})'),
            ),
          ],
        ),
      );
      if (choice == null || choice == 0 || !mounted) return;
      if (choice == 1) items = fresh;
      if (items.isEmpty) {
        setState(() => _status = 'كل الأرقام موجودة عندك بالفعل.');
        return;
      }
    }
    final ignored = _ignored;
    setState(() {
      _busy = true;
      _total = items.length;
      _done = 0;
      _status = 'بيضيف 0 من ${items.length}';
    });
    var failed = 0;
    for (final item in items) {
      try {
        await createInTarget(
          Contact(
            name: Name(first: item['name']!),
            phones: [Phone(number: item['number']!)],
          ),
          _account!,
        );
        _done++;
      } catch (e, s) {
        failed++;
        unawaited(logError('bulk add: $e', s));
      }
      if (mounted) {
        setState(() => _status = 'بيضيف $_done من ${items.length}');
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = 'تم إضافة $_done على ${_account!.label}'
          '${failed > 0 ? ' · فشل $failed' : ''}'
          '${ignored > 0 ? ' · $ignored سطر مش مفهوم اتساب' : ''}';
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
          DropdownButtonFormField<Target>(
            key: ValueKey(_account?.key),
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
                  child: Text(account.label),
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
                    ? 'محمد احمد\n01000000000\nسارة علي\n01200000000'
                    : 'محمد احمد, 01000000000',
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

// ---------------------------------------------------------------- عربي → إنجليزي (من غير نت)

/// قاموس الأسماء والكلمات الشائعة بالكتابة المصرية المعتادة.
/// كل حاجة هنا جوه التطبيق، ومفيش أي اسم بيتبعت لأي مكان.
const String kNameDict = '''
محمد=Mohamed;احمد=Ahmed;محمود=Mahmoud;مصطفي=Mostafa;مصطفى=Mostafa;علي=Aly;عمر=Omar;عمرو=Amr;
حسن=Hassan;حسين=Hussein;حسام=Hossam;ابراهيم=Ibrahim;اسماعيل=Ismail;يوسف=Youssef;يونس=Younes;
خالد=Khaled;سيد=Sayed;السيد=El Sayed;رمضان=Ramadan;شعبان=Shaaban;رجب=Ragab;عيد=Eid;
طارق=Tarek;وليد=Walid;هشام=Hesham;شريف=Sherif;كريم=Karim;كمال=Kamal;جمال=Gamal;عادل=Adel;
عاطف=Atef;عصام=Essam;عماد=Emad;ايمن=Ayman;اشرف=Ashraf;اسامه=Osama;ايهاب=Ehab;ايمان=Eman;
مجدي=Magdy;فتحي=Fathy;حمدي=Hamdy;رشدي=Roshdy;صبري=Sabry;شكري=Shoukry;فوزي=Fawzy;لطفي=Lotfy;
رامي=Ramy;سامي=Samy;هاني=Hany;تامر=Tamer;ياسر=Yasser;ناصر=Nasser;منصور=Mansour;منير=Mounir;
سمير=Samir;امير=Amir;نبيل=Nabil;جلال=Galal;بلال=Belal;صلاح=Salah;فلاح=Fallah;نجيب=Nagib;
مدحت=Medhat;رافت=Raafat;عزت=Ezzat;حازم=Hazem;حاتم=Hatem;باسم=Basem;باسل=Basel;عاصم=Assem;
قاسم=Kassem;هيثم=Haitham;معتز=Moataz;مؤمن=Moamen;مومن=Moamen;منتصر=Montaser;مروان=Marwan;
زياد=Ziad;مازن=Mazen;ماجد=Maged;محسن=Mohsen;مختار=Mokhtar;سعد=Saad;سعيد=Said;سالم=Salem;
سليمان=Soliman;سلامه=Salama;عبده=Abdo;حماده=Hamada;حمد=Hamad;شادي=Shady;فادي=Fady;وائل=Wael;
نادر=Nader;ماهر=Maher;طاهر=Taher;ظاهر=Zaher;جابر=Gaber;صابر=Saber;شاكر=Shaker;عامر=Amer;
فارس=Fares;انس=Anas;ايوب=Ayoub;موسي=Moussa;موسى=Moussa;عيسي=Eissa;عيسى=Eissa;هارون=Haroun;
نوح=Nouh;ادم=Adam;آدم=Adam;زكريا=Zakaria;يحيي=Yehia;يحيى=Yehia;داود=Dawood;سليم=Selim;
حمزه=Hamza;ريان=Rayan;مالك=Malek;ملك=Malak;جنه=Gana;جنى=Gana;جني=Gana;نور=Nour;نوران=Nouran;
فاطمه=Fatma;مريم=Mariam;عائشه=Aisha;عايشه=Aisha;خديجه=Khadiga;زينب=Zeinab;سعاد=Soad;
هدي=Hoda;هدى=Hoda;منى=Mona;مني=Mona;منه=Menna;رحاب=Rehab;رانيا=Rania;داليا=Dalia;دينا=Dina;
ريهام=Reham;سهام=Seham;امال=Amal;آمال=Amal;امل=Amal;ابتسام=Ebtesam;اسماء=Asmaa;اسراء=Esraa;
آيه=Aya;ايه=Aya;اية=Aya;الاء=Alaa;علاء=Alaa;ساره=Sara;سارة=Sara;هبه=Heba;نهي=Noha;نهى=Noha;
ياسمين=Yasmin;شيماء=Shaimaa;شيما=Shaimaa;نسمه=Nesma;نجلاء=Naglaa;نجوي=Nagwa;نجوى=Nagwa;
هناء=Hanaa;هند=Hend;وفاء=Wafaa;سميره=Samira;اميره=Amira;نبيله=Nabila;جميله=Gamila;
سماح=Samah;صفاء=Safaa;رشا=Rasha;غاده=Ghada;عبير=Abeer;مها=Maha;ندي=Nada;ندى=Nada;
رقيه=Roqaya;فرح=Farah;حبيبه=Habiba;لينا=Lina;ليلي=Laila;ليلى=Laila;سلمي=Salma;سلمى=Salma;
شهد=Shahd;روان=Rawan;جودي=Gody;تسنيم=Tasneem;رحمه=Rahma;نعمه=Neama;كريمه=Karima;
سميه=Somaya;ساميه=Samia;ناديه=Nadia;عزه=Azza;نوال=Nawal;فايزه=Fayza;زينات=Zeinat;
صباح=Sabah;انتصار=Entesar;اعتماد=Eatemad;ام=Om;ابو=Abu;أبو=Abu;بنت=Bent;ابن=Ebn;بن=Ben;
محمدين=Mohamedein;حسنين=Hassanein;عثمان=Osman;بكر=Bakr;ابوبكر=Abu Bakr;صديق=Seddik;
فرج=Farag;فرغلي=Farghaly;غريب=Gharib;عرفه=Arafa;عطيه=Attia;عوض=Awad;حجازي=Hegazy;
شحاته=Shehata;شحات=Shehat;متولي=Metwally;منصور=Mansour;الشافعي=El Shafey;المصري=El Masry;
الشريف=El Sherif;العربي=El Araby;النجار=El Naggar;الحداد=El Haddad;الدسوقي=El Desouky;
البنا=El Banna;السعيد=El Said;الشاذلي=El Shazly;الجمال=El Gamal;البحيري=El Behairy;
زكي=Zaky;ذكي=Zaky;رزق=Rezk;صادق=Sadek;حافظ=Hafez;راضي=Rady;مرسي=Morsy;قنديل=Kandil;
بدوي=Badawy;سلطان=Soltan;خليل=Khalil;جاد=Gad;نصر=Nasr;نصار=Nassar;شلبي=Shalaby;
سرور=Sorour;عبدو=Abdo;عزيز=Aziz;مرزوق=Marzouk;مبروك=Mabrouk;بركات=Barakat;فهمي=Fahmy;
حلمي=Helmy;رفعت=Refaat;سعيده=Saida;مسعد=Mosaad;مسعود=Masoud;محروس=Mahrous;
عبدالله=Abdallah;عبدالرحمن=Abdelrahman;عبدالرحيم=Abdelrahim;عبدالعزيز=Abdelaziz;
عبدالحميد=Abdelhamid;عبدالمنعم=Abdelmoneim;عبدالفتاح=Abdelfattah;عبدالقادر=Abdelkader;
عبدالحليم=Abdelhalim;عبدالسلام=Abdelsalam;عبدالباسط=Abdelbaset;عبدالمجيد=Abdelmeguid;
عبدالناصر=Abdelnasser;عبدالكريم=Abdelkarim;عبدالغني=Abdelghany;عبدالوهاب=Abdelwahab;
عبدالعظيم=Abdelazim;عبدالحكيم=Abdelhakim;عبدالجواد=Abdelgawad;عبدالمطلب=Abdelmotaleb;
عبدالرازق=Abdelrazek;عبدالرؤوف=Abdelraouf;عبدالخالق=Abdelkhalek;عبدالصمد=Abdelsamad;
عبدالستار=Abdelsattar;عبداللطيف=Abdellatif;عبدالهادي=Abdelhady;عبدالتواب=Abdeltawab;
عبدالعال=Abdelaal;عبدالنبي=Abdelnaby;عبدالمعطي=Abdelmoaty;عبدالمحسن=Abdelmohsen;
الحاج=El Hag;حاج=Hag;الحاجه=El Hagga;حاجه=Hagga;دكتور=Dr;دكتوره=Dr;د=Dr;مهندس=Eng;
مهندسه=Eng;م=Eng;استاذ=Mr;استاذه=Ms;مدام=Madam;مستر=Mr;كابتن=Captain;شيخ=Sheikh;الشيخ=El Sheikh;
عم=Uncle;خالو=Uncle;خال=Uncle;خاله=Aunt;عمه=Aunt;طنط=Aunt;تيته=Grandma;جدو=Grandpa;
ماما=Mom;بابا=Dad;اخويا=Brother;اختي=Sister;
ايزي=Easy;كاش=Cash;فودافون=Vodafone;اتصالات=Etisalat;اورنج=Orange;وي=WE;فوري=Fawry;
ماركت=Market;سوبرماركت=Supermarket;سوبر=Super;صيدليه=Pharmacy;شركه=Company;سنتر=Center;
شغل=Work;البيت=Home;بيت=Home;مكتب=Office;باص=Bus;تاكسي=Taxi;اوبر=Uber;كريم_تطبيق=Careem;
بنك=Bank;البنك=Bank;مطعم=Restaurant;كافيه=Cafe;كوفي=Coffee;جيم=Gym;نادي=Club;مستشفي=Hospital;
مستشفى=Hospital;عياده=Clinic;معمل=Lab;مدرسه=School;حضانه=Nursery;جامعه=University;
كهربائي=Electrician;سباك=Plumber;نجار=Carpenter;ميكانيكي=Mechanic;صيانه=Maintenance;
توصيل=Delivery;دليفري=Delivery;مندوب=Agent;محل=Shop;معرض=Showroom;مول=Mall;فندق=Hotel;
موبايل=Mobile;موبايلات=Mobiles;كمبيوتر=Computer;لابتوب=Laptop;نت=Internet;انترنت=Internet;
واي=Wi;فاي=Fi;ستلايت=Satellite;دش=Dish;كاميرات=Cameras;كاميرا=Camera;سيكيوريتي=Security;
امن=Security;بواب=Doorman;حارس=Guard;سواق=Driver;سائق=Driver;خدمه=Service;العملاء=Customers;
عملاء=Customers;طوارئ=Emergency;اسعاف=Ambulance;بوليس=Police;شرطه=Police;مطافي=Fire;
غاز=Gas;مياه=Water;كهربا=Electricity;كهرباء=Electricity;المياه=Water;الغاز=Gas;
بيشوي=Bishoy;ماريان=Marian;مارينا=Marina;كيرلس=Kirollos;ابانوب=Abanoub;بولس=Boulos;
بطرس=Boutros;حنا=Hanna;ميخائيل=Mikhail;جورج=George;مايكل=Michael;بيتر=Peter;ماجي=Maggie;
نرمين=Nermin;شيرين=Sherine;نيفين=Nevine;ميرفت=Mervat;عفاف=Afaf;سوزان=Suzan;هاله=Hala;
نادين=Nadine;منار=Manar;ايناس=Enas;دعاء=Doaa;ولاء=Walaa;بسنت=Basant;رضا=Reda;زين=Zein;
ادهم=Adham;اياد=Eyad;سيف=Seif;حسني=Hosny;شوقي=Shawky;شنوده=Shenouda;جرجس=Gerges;مينا=Mina;
فتح=Fath;الله=Allah;عوني=Awny;سامح=Sameh;ممدوح=Mamdouh;محفوظ=Mahfouz;مرعي=Marey;هيام=Hiam;
سهير=Soheir;عفت=Effat;بهاء=Bahaa;ضياء=Diaa;رجاء=Ragaa;نشات=Nashat;طلعت=Talaat;ثروت=Sarwat;
مدحت=Medhat;شوكت=Shawkat;عصمت=Esmat;حشمت=Heshmat;نعمت=Neamat;فريد=Farid;فريده=Farida;
مجد=Magd;نجلا=Nagla;ريم=Reem;لمياء=Lamiaa;ميار=Mayar;ملك=Malak;جميل=Gamil;سعديه=Saadia;
بسمه=Basma;بسام=Bassam;هادي=Hady;راضيه=Radia;وداد=Wedad;عبير=Abeer;رياض=Riad;فيصل=Faisal;
نزار=Nizar;نادر=Nader;عزمي=Azmy;رمزي=Ramzy;حمدان=Hamdan;شاهين=Shahin;غنيم=Ghoneim;
حنفي=Hanafy;شافعي=Shafey;درويش=Darwish;الحسيني=El Husseiny;الحسني=El Hosseiny;
عثمان=Osman;يسري=Yousry;يسرا=Yousra;يسرى=Yousra;هويدا=Howayda;نيره=Nayera;ايتن=Eten;
ويسترن=Western;يونيون=Union;امان=Aman;ممكن=Momken;مصاري=Masary;بي=B;تك=Tech;تاون=Town;
'''; // نهاية القاموس

final Map<String, String> _dict = () {
  final out = <String, String>{};
  for (final part in kNameDict.split(';')) {
    final i = part.indexOf('=');
    if (i <= 0) continue;
    final k = normArabicWord(part.substring(0, i).trim());
    final v = part.substring(i + 1).trim();
    if (k.isEmpty || v.isEmpty || k.contains('_')) continue;
    out[k] = v;
  }
  return out;
}();

/// عدد كلمات القاموس (للاختبار).
int get translitDictSize => _dict.length;

final RegExp _arabicRe = RegExp(r'[\u0600-\u06FF]');

bool hasArabic(String s) => _arabicRe.hasMatch(s);

/// تطبيع الكلمة العربي للبحث: من غير تشكيل، وأ/إ/آ → ا، ى → ي، ة → ه.
String normArabicWord(String w) {
  var s = w.replaceAll(RegExp(r'[\u064B-\u0652\u0640\u0670]'), '');
  s = s
      .replaceAll(RegExp('[أإآٱ]'), 'ا')
      .replaceAll('ى', 'ي')
      .replaceAll('ة', 'ه')
      .replaceAll('ؤ', 'و')
      .replaceAll('ئ', 'ي');
  return s.trim();
}

String _cap(String s) =>
    s.split(' ').map((p) => p.isEmpty ? p : p[0].toUpperCase() + p.substring(1)).join(' ');

const Map<String, String> _cons = {
  'ب': 'b', 'ت': 't', 'ث': 's', 'ج': 'g', 'ح': 'h', 'خ': 'kh', 'د': 'd', 'ذ': 'z',
  'ر': 'r', 'ز': 'z', 'س': 's', 'ش': 'sh', 'ص': 's', 'ض': 'd', 'ط': 't', 'ظ': 'z',
  'غ': 'gh', 'ف': 'f', 'ق': 'k', 'ك': 'k', 'ل': 'l', 'م': 'm', 'ن': 'n', 'ه': 'h',
  'پ': 'p', 'ڤ': 'v', 'گ': 'g', 'چ': 'ch',
};

/// تحويل كلمة مش في القاموس حسب النطق المصري (حروف إنجليزي بس، من غير أرقام).
String transliterateWord(String word) {
  final w = normArabicWord(word);
  if (w.isEmpty) return '';
  // كل حرف: نوعه (ساكن/حرف مد) وكتابته.
  final units = <List<String>>[]; // [kind, text]  kind: c / v
  final chars = w.split('');
  for (var i = 0; i < chars.length; i++) {
    final ch = chars[i];
    final first = units.isEmpty;
    final last = i == chars.length - 1;
    final prevIsC = units.isNotEmpty && units.last[0] == 'c';
    if (ch == 'ا') {
      units.add(['v', first ? 'a' : 'a']);
    } else if (ch == 'ع') {
      if (first) {
        units.add(['v', 'a']);
      } else if (units.isNotEmpty && units.last[0] == 'v') {
        // بعد حرف مد: نسيبه
      } else {
        units.add(['v', 'a']);
      }
    } else if (ch == 'ء') {
      if (!last && !first && prevIsC) units.add(['v', 'a']);
    } else if (ch == 'ي') {
      if (first || !prevIsC) {
        units.add(['c', 'y']);
      } else if (last) {
        units.add(['v', 'y']);
      } else if (i == 1 && chars.length == 3) {
        units.add(['v', 'ei']); // سيف → Seif، زين → Zein
      } else {
        units.add(['v', 'i']);
      }
    } else if (ch == 'و') {
      if (first || !prevIsC) {
        units.add(['c', 'w']);
      } else if (last) {
        units.add(['v', 'o']);
      } else {
        units.add(['v', 'ou']);
      }
    } else if (ch == 'ه' && last && !first) {
      units.add(['v', 'a']);
    } else {
      final t = _cons[ch];
      if (t == null) continue;
      // حرف مكرر ورا بعض = حرف واحد مشدد
      if (units.isNotEmpty && units.last[0] == 'c' && units.last[1] == t) continue;
      units.add(['c', t]);
    }
  }
  // نحط حروف متحركة قصيرة بين السواكن عشان الكلمة تتقري.
  final out = StringBuffer();
  var i = 0;
  while (i < units.length) {
    if (units[i][0] == 'v') {
      out.write(units[i][1]);
      i++;
      continue;
    }
    var j = i;
    while (j < units.length && units[j][0] == 'c') {
      j++;
    }
    final run = units.sublist(i, j).map((u) => u[1]).toList();
    final atEnd = j == units.length;
    final atStart = i == 0;
    for (var k = 0; k < run.length; k++) {
      out.write(run[k]);
      if (k == run.length - 1) break;
      if (atEnd) {
        // آخر الكلمة: حسن → Hasan، خالد → Khaled
        final beforeLast = k == run.length - 2;
        out.write(beforeLast && !atStart ? 'e' : 'a');
      } else if (k % 2 == 0) {
        // نص الكلمة: مجدي → Magdy (حركة بعد أول ساكن بس)
        out.write('a');
      }
    }
    i = j;
  }
  var s = out.toString().replaceAll('aa', 'a').replaceAll('ae', 'e');
  if (s.isEmpty) return '';
  return _cap(s);
}

/// تحويل اسم كامل. overrides = تصحيحات أحمد (كلمة عربي مطبّعة → إنجليزي، أو الاسم كله).
String toEnglishName(String name, {Map<String, String> overrides = const {}}) {
  final trimmed = name.trim();
  if (trimmed.isEmpty || !hasArabic(trimmed)) return trimmed;
  final whole = normArabicWord(trimmed.replaceAll(RegExp(r'\s+'), ' '));
  if (overrides.containsKey('#$whole')) return overrides['#$whole']!;
  final words = trimmed
      .replaceAll(RegExp(r'[\u064B-\u0652\u0640]'), '')
      .split(RegExp(r'\s+'))
      .where((w) => w.isNotEmpty)
      .toList();
  // نلزق «عبد» و «ابو بكر» في الكلمة اللي بعدها.
  final joined = <String>[];
  for (var i = 0; i < words.length; i++) {
    final n = normArabicWord(words[i]);
    if (n == 'عبد' && i + 1 < words.length && hasArabic(words[i + 1])) {
      joined.add('عبد${words[i + 1]}');
      i++;
      continue;
    }
    joined.add(words[i]);
  }
  final out = <String>[];
  for (final w in joined) {
    if (!hasArabic(w)) {
      out.add(w);
      continue;
    }
    out.add(_wordToEnglish(w, overrides));
  }
  return out.where((w) => w.isNotEmpty).join(' ');
}

String _wordToEnglish(String w, Map<String, String> overrides) {
  final n = normArabicWord(w);
  final o = overrides[n] ?? _dict[n];
  if (o != null) return o;
  // عبد + اسم مش في القاموس
  if (n.startsWith('عبد') && n.length > 3) {
    var rest = n.substring(3);
    if (rest.startsWith('ال')) rest = rest.substring(2);
    final r = overrides[rest] ?? _dict[rest] ?? transliterateWord(rest);
    return 'Abdel${r.toLowerCase()}';
  }
  // ال في الأول → El
  if (n.startsWith('ال') && n.length > 3) {
    final rest = n.substring(2);
    final r = overrides[rest] ?? _dict[rest] ?? transliterateWord(rest);
    return 'El $r';
  }
  // و في الأول (و + كلمة معروفة)
  if (n.startsWith('و') && n.length > 2) {
    final rest = n.substring(1);
    final r = overrides[rest] ?? _dict[rest];
    if (r != null) return 'and $r';
  }
  return transliterateWord(n);
}

/// بيتعلم من تعديل أحمد: لو عدد الكلمات زي بعض، كل كلمة لوحدها؛ وإلا الاسم كله.
Map<String, String> learnCorrections(String arabic, String auto, String edited) {
  final out = <String, String>{};
  final e = edited.trim();
  if (e.isEmpty || e == auto.trim()) return out;
  final a = auto.trim().split(RegExp(r'\s+'));
  final b = e.split(RegExp(r'\s+'));
  final words = arabic.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
  if (a.length == b.length && words.length == a.length) {
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i] && hasArabic(words[i])) out[normArabicWord(words[i])] = b[i];
    }
    if (out.isNotEmpty) return out;
  }
  out['#${normArabicWord(arabic.trim().replaceAll(RegExp(r'\s+'), ' '))}'] = e;
  return out;
}

const String kTranslitPrefs = 'translit_overrides';

Future<Map<String, String>> loadTranslitOverrides() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(kTranslitPrefs);
    if (raw == null) return {};
    return Map<String, String>.from(jsonDecode(raw) as Map);
  } catch (_) {
    return {};
  }
}

Future<void> saveTranslitOverrides(Map<String, String> map) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kTranslitPrefs, jsonEncode(map));
  } catch (_) {}
}
