// lib/shared/utils/dashboard_image_validation.dart
import 'dart:typed_data';

enum DashboardImageValidationIssue { unsupported }

class DashboardImageValidationResult {
  const DashboardImageValidationResult({required this.isValid, this.issue});

  final bool isValid;
  final DashboardImageValidationIssue? issue;
}

class DashboardImageValidation {
  static DashboardImageValidationResult check(Uint8List bytes) {
    // Do not reject an image because of its byte size. A clear 89 KB image can
    // be perfectly usable, and a high-resolution dashboard can legitimately be
    // much larger. Upload preparation converts decodable images into JPEG/PNG
    // before this check, so this only protects the OCR/report flow from data
    // which is not an image at all.
    // Verify common image signatures (PNG, JPEG, WebP).
    bool isSupported = false;
    if (bytes.length > 12) {
      // PNG signature: 89 50 4E 47 0D 0A 1A 0A
      if (bytes[0] == 0x89 &&
          bytes[1] == 0x50 &&
          bytes[2] == 0x4E &&
          bytes[3] == 0x47) {
        isSupported = true;
      }
      // JPEG signature: FF D8 FF
      else if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
        isSupported = true;
      }
      // WebP signature: RIFF ... WEBP
      else if (bytes[0] == 0x52 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x46 &&
          bytes[3] == 0x46 &&
          bytes[8] == 0x57 &&
          bytes[9] == 0x45 &&
          bytes[10] == 0x42 &&
          bytes[11] == 0x50) {
        isSupported = true;
      }
    }

    if (!isSupported) {
      return const DashboardImageValidationResult(
        isValid: false,
        issue: DashboardImageValidationIssue.unsupported,
      );
    }

    return const DashboardImageValidationResult(isValid: true);
  }
}
