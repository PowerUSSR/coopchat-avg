// АлХиТех: «автозапуск» на телефонах разных марок.
//
// Huawei, Honor, Xiaomi, realme, TECNO и другие сами закрывают приложения в
// фоне. Для WhatsApp и Telegram производители делают исключение, для нашего
// чата его нужно включить один раз вручную — программно Android этого не даёт.

class AutoStartGuide {
  final String title;
  final String text;

  /// Вторая кнопка (только Xiaomi: отдельные разрешения).
  final String? extraButton;

  /// Марка закрывает приложения так жёстко, что просим сразу, не дожидаясь
  /// опоздавших уведомлений.
  final bool strict;

  const AutoStartGuide._({
    required this.title,
    required this.text,
    this.extraButton,
    this.strict = false,
  });

  static const _huawei = AutoStartGuide._(
    title: 'Чтобы звонки доходили при выключенном экране',
    text:
        'На следующем экране найдите «АлХиТех Чат», выключите «Управлять '
        'автоматически» и включите все три переключателя: автозапуск, '
        'косвенный запуск и работа в фоне.',
    strict: true,
  );

  static const _xiaomi = AutoStartGuide._(
    title: 'Чтобы звонки доходили при выключенном экране',
    text:
        'На следующем экране включите автозапуск для «АлХиТех Чат». Затем '
        'откройте «Другие разрешения» и разрешите «Экран блокировки» и '
        '«Отображать всплывающие окна в фоне».',
    extraButton: 'Другие разрешения',
    strict: true,
  );

  static const _other = AutoStartGuide._(
    title: 'Чтобы звонки доходили при выключенном экране',
    text:
        'На следующем экране включите автозапуск для «АлХиТех Чат». Если '
        'открылась страница приложения — зайдите в «Батарея» и разрешите '
        'работу в фоне.',
  );

  /// null — на этой марке ничего включать не нужно.
  static AutoStartGuide? forVendor(Object? vendor) => switch (vendor) {
    'huawei' || 'honor' => _huawei,
    'xiaomi' => _xiaomi,
    'oppo' || 'vivo' || 'transsion' => _other,
    _ => null,
  };
}
