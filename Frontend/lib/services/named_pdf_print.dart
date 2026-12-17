import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:pdf/pdf.dart';
import 'package:printing/printing.dart';
import 'package:universal_html/html.dart' as html;

Future<void> printNamedPdf({
  required Future<Uint8List> Function(PdfPageFormat) onLayout,
  required String name,
  PdfPageFormat? format,
}) async {
  // Browser printing can return before the Save as PDF dialog is closed.
  // Keep this title in place so the dialog can still use it when saving.
  if (kIsWeb) html.document.title = name.replaceFirst(RegExp(r'\.pdf$', caseSensitive: false), '');
  await Printing.layoutPdf(onLayout: onLayout, name: name, format: format ?? PdfPageFormat.standard);
}
