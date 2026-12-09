// АлХиТех: «антивирус» в приложении.
//
// Сервер не видит файлы (сквозное шифрование), поэтому проверка идёт здесь,
// до шифрования при отправке и после расшифровки при открытии:
//  1. запрещённые расширения (программы, скрипты, установщики);
//  2. подмена расширения («счёт.pdf.exe», невидимые символы, пробелы в конце);
//  3. .zip — смотрим список файлов внутри, не распаковывая;
//  4. .rar / .7z / документы с макросами — предупреждение;
//  5. отпечаток SHA-256 — спрашиваем наш сервер, нет ли его в базах вирусов
//     (сам файл никуда не уходит, только отпечаток).

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cross_file/cross_file.dart';
import 'package:fluffychat/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

enum FileRisk { ok, warn, block }

class FileVerdict {
  final FileRisk risk;
  final String reason;
  const FileVerdict(this.risk, [this.reason = '']);
  static const ok = FileVerdict(FileRisk.ok);
}

class FileGuard {
  /// Программы, скрипты, установщики, образы дисков — отправлять нельзя.
  static const Set<String> blockedExtensions = {
    'exe', 'msi', 'msp', 'msix', 'appx', 'bat', 'cmd', 'com', 'scr', 'pif',
    'ps1', 'psm1', 'vbs', 'vbe', 'js', 'jse', 'wsf', 'wsh', 'hta', 'cpl',
    'msc', 'jar', 'lnk', 'reg', 'dll', 'sys', 'drv', 'ocx', 'apk', 'xapk',
    'iso', 'img', 'vhd', 'vhdx', 'scf', 'url', 'inf', 'gadget', 'application',
    'chm', 'sh', 'run', 'deb', 'rpm', 'dmg', 'pkg', 'appimage',
  };

  /// Архивы, внутрь которых не заглянуть, и документы с макросами.
  static const Set<String> warnExtensions = {
    'rar', '7z', 'tar', 'gz', 'tgz', 'bz2', 'xz', 'cab', 'arj', 'lzh',
    'docm', 'dotm', 'xlsm', 'xltm', 'xlam', 'pptm', 'potm', 'ppam', 'xlsb',
  };

  static const int _maxBytesToInspect = 150 * 1024 * 1024;

  /// Настоящее расширение: Windows отбрасывает пробелы и точки в конце имени.
  static String extensionOf(String name) {
    var n = name.trim();
    while (n.endsWith('.') || n.endsWith(' ')) {
      n = n.substring(0, n.length - 1);
    }
    final slash = n.lastIndexOf(RegExp(r'[/\\]'));
    if (slash >= 0) n = n.substring(slash + 1);
    final dot = n.lastIndexOf('.');
    if (dot < 0 || dot == n.length - 1) return '';
    return n.substring(dot + 1).toLowerCase();
  }

  static FileVerdict checkName(String name) {
    // Невидимые символы, которыми переворачивают имя (фото[символ]gpj.exe).
    if (RegExp('[\u202A-\u202E\u2066-\u2069\u200E\u200F]').hasMatch(name)) {
      return const FileVerdict(
        FileRisk.block,
        'В имени файла спрятаны невидимые символы — так маскируют вирусы.',
      );
    }
    final ext = extensionOf(name);
    if (blockedExtensions.contains(ext)) {
      return FileVerdict(
        FileRisk.block,
        'Программы и установщики (.$ext) отправлять нельзя. '
        'Если это действительно нужно для работы — обратитесь к администратору.',
      );
    }
    if (warnExtensions.contains(ext)) {
      final isMacro = ext.endsWith('m') || ext == 'xlam' || ext == 'ppam' || ext == 'xlsb';
      return FileVerdict(
        FileRisk.warn,
        isMacro
            ? 'Документ с макросами (.$ext). В макросах часто прячут вирусы.'
            : 'Архив .$ext не удаётся проверить изнутри.',
      );
    }
    return FileVerdict.ok;
  }

  static bool _isZip(String name, Uint8List bytes) =>
      extensionOf(name) == 'zip' ||
      (bytes.length > 4 &&
          bytes[0] == 0x50 &&
          bytes[1] == 0x4B &&
          bytes[2] == 0x03 &&
          bytes[3] == 0x04);

  /// Читает оглавление .zip (без распаковки) и проверяет имена внутри.
  static FileVerdict checkZip(Uint8List bytes) {
    try {
      final data = ByteData.sublistView(bytes);
      final len = bytes.length;
      // Конец оглавления (EOCD) — в последних 64 КБ.
      var eocd = -1;
      final from = len - 22;
      final to = (len - 22 - 65535).clamp(0, len);
      for (var i = from; i >= to; i--) {
        if (data.getUint32(i, Endian.little) == 0x06054b50) {
          eocd = i;
          break;
        }
      }
      if (eocd < 0) {
        return const FileVerdict(
          FileRisk.warn,
          'Архив повреждён или необычного формата, проверить его не удалось.',
        );
      }
      final total = data.getUint16(eocd + 10, Endian.little);
      var p = data.getUint32(eocd + 16, Endian.little);
      if (p == 0xFFFFFFFF || total == 0xFFFF) {
        return const FileVerdict(
          FileRisk.warn,
          'Очень большой архив, проверить его содержимое не удалось.',
        );
      }
      var warn = '';
      for (var i = 0; i < total; i++) {
        if (p + 46 > len || data.getUint32(p, Endian.little) != 0x02014b50) {
          break;
        }
        final flags = data.getUint16(p + 8, Endian.little);
        final nameLen = data.getUint16(p + 28, Endian.little);
        final extraLen = data.getUint16(p + 30, Endian.little);
        final commentLen = data.getUint16(p + 32, Endian.little);
        final entryName = utf8.decode(
          bytes.sublist(p + 46, p + 46 + nameLen),
          allowMalformed: true,
        );
        p += 46 + nameLen + extraLen + commentLen;
        if (entryName.endsWith('/')) continue;
        if (flags & 1 == 1) {
          return const FileVerdict(
            FileRisk.block,
            'Архив защищён паролем — проверить его нельзя. '
            'Так часто прячут вирусы. Отправьте файлы без пароля.',
          );
        }
        final inner = checkName(entryName);
        if (inner.risk == FileRisk.block) {
          return FileVerdict(
            FileRisk.block,
            'В архиве есть программа: «$entryName». Такие архивы отправлять нельзя.',
          );
        }
        final ext = extensionOf(entryName);
        if (ext == 'zip' || inner.risk == FileRisk.warn) {
          warn = 'В архиве есть вложенный архив или документ с макросами '
              '(«$entryName»), его содержимое не проверено.';
        }
      }
      if (warn.isNotEmpty) return FileVerdict(FileRisk.warn, warn);
      return FileVerdict.ok;
    } catch (e) {
      Logs().w('[FileGuard] Unable to read zip', e);
      return const FileVerdict(
        FileRisk.warn,
        'Не удалось прочитать архив, его содержимое не проверено.',
      );
    }
  }

  /// Спрашивает наш сервер: нет ли отпечатков в базах вирусов.
  /// Возвращает отпечатки, которые признаны опасными. Ошибка сети — не мешает работе.
  static Future<Map<String, String>> checkHashes(
    Client client,
    List<String> sha256s,
  ) async {
    if (sha256s.isEmpty) return {};
    final homeserver = client.homeserver;
    final token = client.accessToken;
    if (homeserver == null || token == null) return {};
    try {
      final response = await http
          .post(
            homeserver.resolve('/av/v1/check'),
            headers: {
              'Authorization': 'Bearer $token',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({'sha256': sha256s}),
          )
          .timeout(const Duration(seconds: 8));
      if (response.statusCode != 200) return {};
      final json = jsonDecode(utf8.decode(response.bodyBytes));
      final malicious = json is Map ? json['malicious'] : null;
      if (malicious is! Map) return {};
      return malicious.map((k, v) => MapEntry(k.toString(), v.toString()));
    } catch (e) {
      Logs().w('[FileGuard] Hash check unavailable', e);
      return {};
    }
  }

  static bool _isMediaName(String name) {
    const media = {
      'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif', 'bmp',
      'mp4', 'mov', 'webm', 'mkv', 'avi', '3gp',
      'mp3', 'ogg', 'oga', 'opus', 'm4a', 'aac', 'wav', 'weba',
    };
    return media.contains(extensionOf(name));
  }

  /// Полная проверка одного файла (имя, архив, отпечаток).
  static Future<FileVerdict> inspect(
    Client client,
    String name,
    Future<Uint8List> Function() readBytes, {
    int? length,
  }) async {
    final byName = checkName(name);
    if (byName.risk == FileRisk.block) return byName;
    // Фото, видео и звук не проверяем по отпечатку — экономим время и заряд.
    if (_isMediaName(name)) return byName;
    if (length != null && length > _maxBytesToInspect) {
      if (byName.risk == FileRisk.ok && extensionOf(name) == 'zip') {
        return const FileVerdict(
          FileRisk.warn,
          'Архив слишком большой, проверить его содержимое не удалось.',
        );
      }
      return byName;
    }

    final bytes = await readBytes();
    var verdict = byName;
    if (_isZip(name, bytes)) {
      final zip = checkZip(bytes);
      if (zip.risk == FileRisk.block) return zip;
      if (zip.risk == FileRisk.warn) verdict = zip;
    }
    final hash = sha256.convert(bytes).toString();
    final found = await checkHashes(client, [hash]);
    if (found.containsKey(hash)) {
      final what = found[hash]!;
      return FileVerdict(
        FileRisk.block,
        '🛡 Антивирус: файл есть в базе вирусов'
        '${what.isNotEmpty ? ' ($what)' : ''}.',
      );
    }
    return verdict;
  }

  /// Перед отправкой. true — можно отправлять все файлы.
  static Future<bool> confirmSend(
    BuildContext context,
    Client client,
    List<XFile> files,
  ) async {
    final warnings = <String>[];
    // Максимальный размер файла на сервере (по умолчанию 100 МБ).
    var maxUpload = 100 * 1000 * 1000;
    try {
      final config = await client.getConfig();
      maxUpload = config.mUploadSize ?? maxUpload;
    } catch (_) {}
    for (final file in files) {
      int? length;
      try {
        length = await file.length();
      } catch (_) {}
      if (length != null && length > maxUpload) {
        if (!context.mounted) return false;
        await showOkAlertDialog(
          context: context,
          title: '❌ Файл слишком большой',
          message:
              '«${file.name}» — ${(length / 1000000).toStringAsFixed(1)} МБ.\n\n'
              'Максимальный размер файла в чате — '
              '${(maxUpload / 1000000).round()} МБ. '
              'Разделите архив на части или передайте файл через файлообменник.',
          okLabel: 'Понятно',
        );
        return false;
      }
      final verdict = await inspect(
        client,
        file.name,
        file.readAsBytes,
        length: length,
      );
      if (!context.mounted) return false;
      if (verdict.risk == FileRisk.block) {
        await showOkAlertDialog(
          context: context,
          title: '❌ Файл не отправлен',
          message: '«${file.name}»\n\n${verdict.reason}',
          okLabel: 'Понятно',
        );
        return false;
      }
      if (verdict.risk == FileRisk.warn) {
        warnings.add('«${file.name}» — ${verdict.reason}');
      }
    }
    if (warnings.isEmpty) return true;
    final result = await showOkCancelAlertDialog(
      context: context,
      title: '⚠️ Файл не проверен',
      message:
          '${warnings.join('\n\n')}\n\nОтправляйте только то, в чём уверены.',
      okLabel: 'Всё равно отправить',
      cancelLabel: 'Отмена',
      isDestructive: true,
    );
    return result == OkCancelResult.ok;
  }

  /// Перед сохранением/открытием полученного файла. true — можно открыть.
  static Future<bool> confirmOpen(
    BuildContext context,
    Client client,
    MatrixFile file,
  ) async {
    final verdict = await inspect(
      client,
      file.name,
      () async => file.bytes,
      length: file.bytes.length,
    );
    if (!context.mounted) return false;
    if (verdict.risk == FileRisk.ok) return true;
    final isVirus = verdict.reason.startsWith('🛡');
    if (isVirus) {
      await showOkAlertDialog(
        context: context,
        title: '🛡 Опасный файл',
        message:
            '«${file.name}»\n\n${verdict.reason}\n\n'
            'Файл не будет открыт. Сообщите администратору.',
        okLabel: 'Понятно',
      );
      return false;
    }
    final result = await showOkCancelAlertDialog(
      context: context,
      title: verdict.risk == FileRisk.block
          ? '🛡 Этот файл может быть вирусом'
          : '⚠️ Файл не проверен',
      message:
          '«${file.name}»\n\n${verdict.reason}\n\n'
          'Не открывайте его, если не уверены, от кого и зачем он пришёл.',
      okLabel: 'Всё равно скачать',
      cancelLabel: 'Отмена',
      isDestructive: true,
    );
    return result == OkCancelResult.ok;
  }
}
