// АлХиТех: горизонтальная прокрутка ряда фильтров (Все / Непрочитанные / Группы / …)
// в веб-версии: колесо мыши, перетаскивание мышью и тонкая полоса прокрутки.

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

class HorizontalWheelScroll extends StatefulWidget {
  final Widget Function(BuildContext context, ScrollController controller)
  builder;

  const HorizontalWheelScroll({required this.builder, super.key});

  @override
  State<HorizontalWheelScroll> createState() => _HorizontalWheelScrollState();
}

class _HorizontalWheelScrollState extends State<HorizontalWheelScroll> {
  final ScrollController _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (!_controller.hasClients) return;
    final position = _controller.position;
    if (position.maxScrollExtent <= 0) return;
    final delta = event.scrollDelta.dy != 0
        ? event.scrollDelta.dy
        : event.scrollDelta.dx;
    if (delta == 0) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      final target = (position.pixels + delta).clamp(
        0.0,
        position.maxScrollExtent,
      );
      _controller.jumpTo(target);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerSignal: _onPointerSignal,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(
          dragDevices: {
            PointerDeviceKind.touch,
            PointerDeviceKind.trackpad,
            PointerDeviceKind.mouse,
          },
        ),
        child: Scrollbar(
          controller: _controller,
          thickness: 3,
          child: widget.builder(context, _controller),
        ),
      ),
    );
  }
}
