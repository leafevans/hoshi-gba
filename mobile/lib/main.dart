import 'package:flutter/widgets.dart';

import 'handheld.dart';

void main() => runApp(
  WidgetsApp(
    color: const Color(0xff191a1b),
    debugShowCheckedModeBanner: false,
    builder: (context, child) => const Handheld(),
  ),
);
