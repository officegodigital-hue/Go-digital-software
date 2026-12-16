import 'dart:typed_data';

import 'package:image/image.dart' as image;
import 'package:image_picker/image_picker.dart';

/// The report OCR accepts JPEG, PNG and WebP. This prepares every selected
/// image for that flow without a file-size ceiling: it bakes camera rotation,
/// gives very small captures an OCR-friendly pixel canvas, and uses JPEG/PNG
/// output. Enlarging a small image cannot invent missing text; it only gives
/// the OCR engine a more usable raster to inspect.
class DashboardImageNormalizer {
  DashboardImageNormalizer._();

  static const int _minimumOcrLongEdge = 1600;

  static Future<XFile?> prepare(XFile source) async {
    final sourceBytes = await source.readAsBytes();
    final decoded = image.decodeImage(sourceBytes);
    if (decoded == null) return null;

    var prepared = image.bakeOrientation(decoded);
    final longestEdge = prepared.width > prepared.height
        ? prepared.width
        : prepared.height;
    if (longestEdge > 0 && longestEdge < _minimumOcrLongEdge) {
      final scale = _minimumOcrLongEdge / longestEdge;
      prepared = image.copyResize(
        prepared,
        width: (prepared.width * scale).round(),
        height: (prepared.height * scale).round(),
        interpolation: image.Interpolation.cubic,
      );
    }

    // Preserve PNG's lossless treatment for dashboard screenshots. Other
    // supported image types are normalized to high-quality JPEG so the OCR
    // service receives a predictable, widely supported format.
    final isPng =
        (source.mimeType ?? '').toLowerCase() == 'image/png' ||
        source.name.toLowerCase().endsWith('.png');
    final bytes = isPng
        ? Uint8List.fromList(image.encodePng(prepared, level: 4))
        : Uint8List.fromList(image.encodeJpg(prepared, quality: 96));
    final extension = isPng ? 'png' : 'jpg';
    final filename = source.name.replaceFirst(RegExp(r'\.[^.]+$'), '');
    return XFile.fromData(
      bytes,
      name: '${filename.isEmpty ? 'report_image' : filename}_ocr.$extension',
      mimeType: isPng ? 'image/png' : 'image/jpeg',
    );
  }
}
