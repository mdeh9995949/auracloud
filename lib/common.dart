import 'package:flutter/material.dart';

final navKey = GlobalKey<NavigatorState>();
final messengerKey = GlobalKey<ScaffoldMessengerState>();

/// Context-free snackbar, safe to call after async gaps.
void toast(String m) => messengerKey.currentState
  ?..hideCurrentSnackBar()
  ..showSnackBar(SnackBar(content: Text(m)));

Color labelColor(int rgb) => Color(0xFF000000 | rgb);

String mb(num bytes) => bytes >= 1073741824
    ? '${(bytes / 1073741824).toStringAsFixed(2)} GB'
    : '${(bytes / 1048576).toStringAsFixed(1)} MB';
