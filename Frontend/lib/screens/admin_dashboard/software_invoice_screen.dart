import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'package:godigital_portal/services/authenticated_http.dart' as http;
import 'package:intl/intl.dart';
import '../../services/named_pdf_print.dart';
import 'package:provider/provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../../layouts/admin_layout.dart';
import '../../services/api_config.dart';
import '../../services/auth_service.dart';

/// A software-project-only invoice composer.  It intentionally does not share
/// the general invoice ledger because software projects need their own scope,
/// terms page and milestone payment voucher.
class SoftwareInvoiceScreen extends StatefulWidget {
  const SoftwareInvoiceScreen({
    super.key,
    this.isQuotation = false,
    this.document,
    this.readOnly = false,
    this.downloadOnOpen = false,
  });
  final bool isQuotation;
  final Map<String, dynamic>? document;
  final bool readOnly;
  final bool downloadOnOpen;

  @override
  State<SoftwareInvoiceScreen> createState() => _SoftwareInvoiceScreenState();
}

class _SoftwareInvoiceScreenState extends State<SoftwareInvoiceScreen> {
  final _formKey = GlobalKey<FormState>();
  final _invoiceNo = TextEditingController(text: 'Generating number…');
  final _invoiceDate = TextEditingController(
    text: DateFormat('dd/MM/yyyy').format(DateTime.now()),
  );
  final _clientName = TextEditingController();
  final _companyName = TextEditingController();
  final _address = TextEditingController();
  final _gst = TextEditingController();
  final _bankAccountName = TextEditingController(text: 'GO DIGITAL');
  final _bankName = TextEditingController(text: 'IDFC FIRST BANK');
  final _bankAccountNumber = TextEditingController(text: '10075087276');
  final _bankBranch = TextEditingController(text: 'KILPAUK');
  final _bankIfsc = TextEditingController(text: 'IDFB0080121');
  final _notes = TextEditingController(
    text: 'GST is 0% unless entered for a scope line.',
  );
  final _advance = TextEditingController(text: '50');
  bool _saving = false;
  bool _generatingPdf = false;
  bool _uploadingSop = false;
  String _sopPdfUrl = '';
  String _sopPdfName = '';
  String _brandCode = 'GODIGITAL';
  String get _brandName => _brandCode == 'ZODOO' ? 'Zodooo' : 'GoDigital';
  String get _brandLogoAsset => _brandCode == 'ZODOO'
      ? 'assets/branding/software/zodooo_logo.png'
      : 'assets/branding/software/godigital_invoice_logo.png';
  int get _brandColor => _brandCode == 'ZODOO' ? 0xFF6D28D9 : 0xFF0755A6;
  String get _issuerEmail => _brandCode == 'ZODOO'
      ? 'info.zodooo@gmail.com'
      : 'godigitalmadras@gmail.com';
  String get _issuerWebsite =>
      _brandCode == 'ZODOO' ? 'www.zodooo.com' : 'www.godigital.ind.in';
  String get _issuerAddress =>
      'No:14, Udaya Suriyan Nagar, Guduvanchery - 603202, Near Olala Cafe';
  String get _documentNumber {
    final value = _invoiceNo.text.trim();
    return value.isEmpty ||
            value.toLowerCase() == 'null' ||
            value == 'Generating number…'
        ? 'DRAFT'
        : value;
  }

  final List<_SoftwareLine> _lines = [
    _SoftwareLine(
      description: 'Customized software development as per Scope of Work',
      rate: '225000',
    ),
  ];
  final List<_PaymentMilestone> _milestones = [
    _PaymentMilestone('Advance payment', '50'),
    _PaymentMilestone('Final payment', '50'),
  ];

  static const _terms = <String>[
    'Project development cost only covers development and first-time implementation.',
    'Yearly project maintenance cost must be covered separately by the client.',
    '50% of the total project development cost must be paid in advance.',
    'The completed project will be delivered within the agreed project schedule from the advance-payment date.',
    'Once a project milestone is completed according to the Scope of Work, the remaining 50% must be paid immediately.',
    'The project will not go live until the remaining payment is received.',
    'Any feature not included in the approved Scope of Work is chargeable as an add-on.',
    'Yearly domain and hosting renewal charges are paid by the client.',
    'Android and iOS membership fees are excluded.',
    'SMS, payment gateway, WhatsApp API and other third-party API charges are paid separately by the client when required.',
    'Yearly maintenance is charged at 20% of the total project cost.',
  ];
  late List<String> _editableTerms = List<String>.of(_terms);

  @override
  void dispose() {
    _invoiceNo.dispose();
    _invoiceDate.dispose();
    _clientName.dispose();
    _companyName.dispose();
    _address.dispose();
    _gst.dispose();
    _bankAccountName.dispose();
    _bankName.dispose();
    _bankAccountNumber.dispose();
    _bankBranch.dispose();
    _bankIfsc.dispose();
    _notes.dispose();
    _advance.dispose();
    for (final line in _lines) {
      line.dispose();
    }
    for (final milestone in _milestones) {
      milestone.dispose();
    }
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    if (widget.document == null) {
      _loadNextNumber();
    } else {
      _loadDocument();
    }
    if (widget.downloadOnOpen && widget.document != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _generatePdf();
      });
    }
  }

  void _loadDocument() {
    final doc = widget.document!;
    _brandCode = doc['brand_code']?.toString() ?? 'GODIGITAL';
    final storedNumber =
        (widget.isQuotation ? doc['quotation_no'] : doc['invoice_no'])
            ?.toString()
            .trim();
    _invoiceNo.text =
        storedNumber == null ||
            storedNumber.isEmpty ||
            storedNumber.toLowerCase() == 'null'
        ? 'DRAFT'
        : storedNumber;
    _invoiceDate.text =
        (widget.isQuotation ? doc['quotation_date'] : doc['invoice_date'])
            ?.toString() ??
        '';
    _clientName.text = doc['client_name']?.toString() ?? '';
    _companyName.text = doc['company_name']?.toString() ?? '';
    _address.text = doc['address']?.toString() ?? '';
    _gst.text = doc['gstin']?.toString() ?? '';
    _notes.text = doc['notes']?.toString() ?? '';
    _sopPdfUrl = doc['sop_pdf_url']?.toString() ?? '';
    _sopPdfName = doc['sop_pdf_name']?.toString() ?? '';
    try {
      final rawBankDetails = doc['bank_details'];
      final bankDetails = rawBankDetails is Map
          ? rawBankDetails
          : jsonDecode(rawBankDetails?.toString() ?? '{}');
      if (bankDetails is Map) {
        _bankAccountName.text =
            bankDetails['accountName']?.toString() ?? _bankAccountName.text;
        _bankName.text = bankDetails['bankName']?.toString() ?? _bankName.text;
        _bankAccountNumber.text =
            bankDetails['accountNumber']?.toString() ?? _bankAccountNumber.text;
        _bankBranch.text =
            bankDetails['branch']?.toString() ?? _bankBranch.text;
        _bankIfsc.text = bankDetails['ifsc']?.toString() ?? _bankIfsc.text;
      }
    } catch (_) {}
    try {
      final items = jsonDecode(doc['items']?.toString() ?? '[]') as List;
      _lines.forEach((line) => line.dispose());
      _lines.clear();
      for (final item in items) {
        _lines.add(
          _SoftwareLine(
            description: item['description']?.toString() ?? '',
            scopePoints: item['scopePoints'] is List
                ? (item['scopePoints'] as List)
                      .map((point) => point.toString())
                      .toList()
                : null,
            rate: item['rate']?.toString() ?? '0',
            quantity: item['qty']?.toString() ?? '1',
            taxPercent:
                item['taxPercent']?.toString() ??
                item['tax']?.toString() ??
                '0',
            discount: item['discount']?.toString() ?? '0',
          ),
        );
      }
    } catch (_) {}
    if (!widget.isQuotation) {
      try {
        final paymentTerms =
            jsonDecode(doc['payment_terms']?.toString() ?? '[]') as List;
        if (paymentTerms.isNotEmpty) {
          _milestones.forEach((milestone) => milestone.dispose());
          _milestones
            ..clear()
            ..addAll(
              paymentTerms.map(
                (item) => _PaymentMilestone(
                  item['description']?.toString() ?? 'Payment milestone',
                  item['percentage']?.toString() ?? '0',
                ),
              ),
            );
        }
      } catch (_) {}
    }
  }

  Future<void> _loadNextNumber() async {
    try {
      final token = Provider.of<AuthService>(context, listen: false).token;
      final kind = widget.isQuotation ? 'quotation' : 'invoice';
      final response = await http.get(
        Uri.parse(
          '${ApiConfig.baseUrl}/software-payments/next-number?kind=$kind&brandCode=$_brandCode',
        ),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (!mounted || response.statusCode >= 300) return;
      final body = jsonDecode(response.body);
      setState(
        () => _invoiceNo.text =
            body['data']['number']?.toString() ?? 'Generated on save',
      );
    } catch (_) {
      if (mounted) setState(() => _invoiceNo.text = 'Generated on save');
    }
  }

  double _amount(String value) =>
      double.tryParse(value.replaceAll(',', '').trim()) ?? 0;
  double _lineBase(_SoftwareLine line) =>
      _amount(line.rate.text) * _amount(line.quantity.text);
  double _lineDiscount(_SoftwareLine line) {
    final discount = _amount(line.discount.text);
    final base = _lineBase(line);
    return discount > base ? base : discount;
  }

  double _lineTax(_SoftwareLine line) =>
      (_lineBase(line) - _lineDiscount(line)) *
      _amount(line.taxPercent.text) /
      100;
  double _lineTotal(_SoftwareLine line) =>
      _lineBase(line) - _lineDiscount(line) + _lineTax(line);
  double get _baseTotal =>
      _lines.fold(0.0, (sum, line) => sum + _lineBase(line));
  double get _discountTotal =>
      _lines.fold(0.0, (sum, line) => sum + _lineDiscount(line));
  double get _taxTotal => _lines.fold(0.0, (sum, line) => sum + _lineTax(line));
  double get _subtotal =>
      _lines.fold(0.0, (sum, line) => sum + _lineTotal(line));
  double get _advanceAmount => _subtotal * (_amount(_advance.text) / 100);
  String _money(double value) => NumberFormat.currency(
    locale: 'en_IN',
    symbol: '₹',
    decimalDigits: 2,
  ).format(value);

  Future<void> _chooseDate() async {
    final selected = await showDatePicker(
      context: context,
      initialDate: DateTime.now(),
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
    );
    if (selected != null) {
      setState(
        () => _invoiceDate.text = DateFormat('dd/MM/yyyy').format(selected),
      );
    }
  }

  Future<void> _pickSopPdf() async {
    if (_uploadingSop || widget.readOnly) return;
    final picked = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['pdf'],
      withData: true,
    );
    if (picked == null || picked.files.isEmpty) return;

    final file = picked.files.single;
    final bytes = file.bytes;
    if (bytes == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not read the selected SOP PDF.')),
        );
      }
      return;
    }
    if (bytes.length > 25 * 1024 * 1024) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('SOP PDF must be 25 MB or smaller.')),
        );
      }
      return;
    }

    setState(() => _uploadingSop = true);
    try {
      final request = http.MultipartRequest(
        'POST',
        Uri.parse('${ApiConfig.baseUrl}/software-payments/sop'),
      );
      request.files.add(
        http.MultipartFile.fromBytes('file', bytes, filename: file.name),
      );
      final response = await http.Response.fromStream(await request.send());
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      if (response.statusCode >= 300) {
        throw Exception(
          body['message']?.toString() ?? 'Could not upload SOP PDF.',
        );
      }
      final data = body['data'] as Map<String, dynamic>? ?? const {};
      if (!mounted) return;
      setState(() {
        _sopPdfUrl = data['url']?.toString() ?? '';
        _sopPdfName = data['name']?.toString() ?? file.name;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'SOP PDF attached. It will be appended after the document pages.',
          ),
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error.toString().replaceFirst('Exception: ', '')),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _uploadingSop = false);
    }
  }

  Future<Uint8List> _appendSopPdf(Uint8List documentBytes) async {
    if (_sopPdfUrl.trim().isEmpty) return documentBytes;
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('${ApiConfig.baseUrl}/software-payments/merge-sop'),
    );
    request.fields['sopPdfUrl'] = _sopPdfUrl;
    request.files.add(
      http.MultipartFile.fromBytes(
        'basePdf',
        documentBytes,
        filename: _documentPdfFileName(),
      ),
    );
    final response = await http.Response.fromStream(await request.send());
    if (response.statusCode >= 300) {
      try {
        final body = jsonDecode(response.body) as Map<String, dynamic>;
        throw Exception(
          body['message']?.toString() ?? 'Could not append SOP PDF.',
        );
      } catch (error) {
        if (error is Exception) rethrow;
        throw Exception('Could not append SOP PDF.');
      }
    }
    return response.bodyBytes;
  }

  String _documentPdfFileName() {
    final rawClientName = _companyName.text.trim().isEmpty
        ? _clientName.text.trim()
        : _companyName.text.trim();
    final clientName = rawClientName.isEmpty
        ? 'client'
        : rawClientName
              .replaceAll(RegExp(r'[\\/:*?"<>|]+'), ' ')
              .replaceAll(RegExp(r'\s+'), ' ')
              .trim()
              .toLowerCase();

    DateTime documentDate;
    try {
      documentDate = DateFormat('dd/MM/yyyy').parseStrict(_invoiceDate.text);
    } catch (_) {
      documentDate = DateTime.tryParse(_invoiceDate.text) ?? DateTime.now();
    }

    final documentType = widget.isQuotation ? 'quotation' : 'invoice';
    final monthYear = DateFormat('MMM yyyy').format(documentDate).toLowerCase();
    return '$clientName - $documentType - $monthYear.pdf';
  }

  Future<void> _generatePdf({bool print = false}) async {
    if (_generatingPdf) return;
    if (!(_formKey.currentState?.validate() ?? false)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Fill the required fields before creating the PDF.'),
        ),
      );
      return;
    }
    setState(() => _generatingPdf = true);
    try {
      String clean(String value, [String fallback = '-']) {
        final result = value.trim();
        return result.isEmpty ? fallback : result;
      }

      final documentFileName = _documentPdfFileName();
      final pdf = pw.Document(
        title: documentFileName.replaceFirst(RegExp(r'\.pdf$'), ''),
      );
      final issuerName = _brandName;
      final logoData = await rootBundle.load(_brandLogoAsset);
      final brandLogo = pw.MemoryImage(logoData.buffer.asUint8List());
      final goDigitalSealData = await rootBundle.load(
        'assets/images/office_seal.png',
      );
      final goDigitalSeal = pw.MemoryImage(
        goDigitalSealData.buffer.asUint8List(),
      );
      pw.MemoryImage? zodoooSeal;
      if (_brandCode == 'ZODOO') {
        final zodoooSealData = await rootBundle.load(
          'assets/branding/software/zodooo_seal.png',
        );
        zodoooSeal = pw.MemoryImage(zodoooSealData.buffer.asUint8List());
      }
      final brandColor = PdfColor.fromInt(_brandColor);
      final brandGradient = pw.LinearGradient(
        begin: pw.Alignment.centerLeft,
        end: pw.Alignment.centerRight,
        colors: _brandCode == 'ZODOO'
            ? [
                PdfColor.fromInt(0xFF7C2AE8),
                PdfColor.fromInt(0xFF4338CA),
                PdfColor.fromInt(0xFF3B82F6),
              ]
            : [
                PdfColor.fromInt(0xFF064E9F),
                PdfColor.fromInt(0xFF0755A6),
                PdfColor.fromInt(0xFF0E7AE6),
              ],
      );
      final projectCost = _subtotal;
      final documentLabel = widget.isQuotation ? 'Quotation' : 'Invoice';
      final issuerEmail = _issuerEmail;
      const issuerPhone = '+91 94449 43094';
      final issuerWebsite = _issuerWebsite;
      final issuerAddress = _issuerAddress;
      final bankAccountName = clean(_bankAccountName.text, 'GO DIGITAL');
      final bankName = clean(_bankName.text, 'IDFC FIRST BANK');
      final bankAccount = clean(_bankAccountNumber.text, '10075087276');
      final ifsc = clean(_bankIfsc.text, 'IDFB0080121');
      final branch = clean(_bankBranch.text, 'KILPAUK');

      String money(double value) =>
          NumberFormat('#,##,##0', 'en_IN').format(value.round());

      final showTaxColumn = _lines.any(
        (line) => _amount(line.taxPercent.text) > 0,
      );
      final showDiscountColumn = _lines.any((line) => _lineDiscount(line) > 0);
      final scopeCharacterCount = _lines.fold<int>(
        0,
        (total, line) => total + line.pdfDescription.length,
      );
      final firstPageCharacterCount =
          scopeCharacterCount + _notes.text.trim().length;
      final compactFirstPage =
          _lines.length > 2 || firstPageCharacterCount > 780;
      final veryCompactFirstPage =
          _lines.length > 3 || firstPageCharacterCount > 1320;
      final scopeCellPadding = veryCompactFirstPage
          ? 2.5
          : (compactFirstPage ? 3.5 : 5.0);

      pw.Text text(
        String value, {
        double size = 9,
        bool bold = false,
        PdfColor? color,
        pw.TextAlign? align,
      }) => pw.Text(
        value,
        textAlign: align,
        style: pw.TextStyle(
          fontSize: size,
          fontWeight: bold ? pw.FontWeight.bold : pw.FontWeight.normal,
          color: color,
        ),
      );

      pw.Widget cell(
        String value, {
        bool bold = false,
        pw.TextAlign align = pw.TextAlign.left,
        double size = 8.5,
        int? maxLines,
      }) => pw.Padding(
        padding: pw.EdgeInsets.all(scopeCellPadding),
        child: text(value, size: size, bold: bold, align: align),
      );

      // Shared document chrome follows the approved quotation layout: a
      // segmented colour rule at the top and a contact strip above the full
      // company footer. Zodooo uses the same structure in its purple brand.
      // The reference quotation centres its data tables while keeping header
      // and footer chrome almost full-page width.
      const documentColumnWidth = 438.0;
      const pageMargin = pw.EdgeInsets.all(9);

      pw.Widget centredDocumentColumn(pw.Widget child) => pw.Center(
        child: pw.SizedBox(width: documentColumnWidth, child: child),
      );

      pw.Widget header() => pw.Column(
        children: [
          pw.Row(
            children: [
              pw.Expanded(
                child: pw.Container(
                  height: 12,
                  decoration: pw.BoxDecoration(gradient: brandGradient),
                ),
              ),
              pw.SizedBox(width: 7),
              for (var index = 0; index < 4; index++) ...[
                pw.Container(
                  width: 12,
                  height: 12,
                  decoration: pw.BoxDecoration(gradient: brandGradient),
                ),
                if (index < 3) pw.SizedBox(width: 7),
              ],
              pw.SizedBox(width: 9),
              pw.Container(
                width: 25,
                height: 12,
                decoration: pw.BoxDecoration(gradient: brandGradient),
              ),
            ],
          ),
          pw.SizedBox(height: compactFirstPage ? 6 : 12),
          pw.Align(
            alignment: pw.Alignment.centerLeft,
            child: pw.SizedBox(
              width: _brandCode == 'ZODOO' ? 185 : 155,
              height: veryCompactFirstPage ? 44 : (compactFirstPage ? 54 : 68),
              child: pw.Image(brandLogo, fit: pw.BoxFit.contain),
            ),
          ),
          pw.SizedBox(height: compactFirstPage ? 4 : 10),
        ],
      );

      pw.Widget footer() => pw.Column(
        children: [
          text(
            'Office: $issuerPhone   |   Email: $issuerEmail   |   Website: $issuerWebsite',
            size: 10.5,
            bold: true,
            align: pw.TextAlign.center,
          ),
          pw.SizedBox(height: 9),
          pw.Container(
            width: double.infinity,
            height: 50,
            decoration: _brandCode == 'ZODOO'
                ? pw.BoxDecoration(gradient: brandGradient)
                : pw.BoxDecoration(color: brandColor),
            padding: const pw.EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: pw.Column(
              mainAxisAlignment: pw.MainAxisAlignment.center,
              children: [
                text(
                  issuerName.toUpperCase(),
                  size: 10.0,
                  bold: true,
                  color: PdfColors.white,
                  align: pw.TextAlign.center,
                ),
                pw.SizedBox(height: 2),
                text(
                  issuerAddress,
                  size: 8.9,
                  color: PdfColors.white,
                  align: pw.TextAlign.center,
                ),
              ],
            ),
          ),
        ],
      );

      pw.Widget seal() => pw.SizedBox(
        width: veryCompactFirstPage ? 52 : (compactFirstPage ? 60 : 76),
        height: veryCompactFirstPage ? 52 : (compactFirstPage ? 60 : 76),
        child: _brandCode == 'ZODOO'
            ? pw.Image(zodoooSeal!, fit: pw.BoxFit.contain)
            : pw.Image(goDigitalSeal, fit: pw.BoxFit.contain),
      );

      pw.Widget signatures({bool voucher = false}) => pw.Row(
        mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
        crossAxisAlignment: pw.CrossAxisAlignment.end,
        children: [
          pw.SizedBox(
            width: 160,
            child: pw.Column(
              children: [
                pw.Divider(thickness: 0.8),
                text(
                  voucher ? 'Client Signature' : 'For Client',
                  bold: true,
                  align: pw.TextAlign.center,
                ),
                if (!voucher)
                  text(
                    '(Authorised Signatory)',
                    size: 8,
                    align: pw.TextAlign.center,
                  ),
              ],
            ),
          ),
          pw.SizedBox(
            width: 170,
            child: pw.Column(
              children: [
                pw.Divider(thickness: 0.8),
                text(
                  voucher ? 'Manager - $issuerName' : 'For $issuerName',
                  bold: true,
                  align: pw.TextAlign.center,
                ),
                if (!voucher)
                  text(
                    '(Authorised Signatory)',
                    size: 8,
                    align: pw.TextAlign.center,
                  ),
              ],
            ),
          ),
        ],
      );

      pw.Widget voucherField(
        String label, {
        double lineWidth = 165,
        String suffix = '',
      }) => pw.Row(
        crossAxisAlignment: pw.CrossAxisAlignment.center,
        children: [
          pw.SizedBox(width: 118, child: text(label, size: 9, bold: true)),
          pw.SizedBox(width: 12),
          pw.SizedBox(
            width: lineWidth,
            child: text('........................................', size: 9),
          ),
          if (suffix.isNotEmpty) text(suffix, size: 8.6, bold: true),
        ],
      );

      final quotationTextSize = veryCompactFirstPage
          ? 7.8
          : (compactFirstPage ? 8.8 : 10.0);
      final quotationHeaderSize = veryCompactFirstPage
          ? 7.2
          : (compactFirstPage ? 8.2 : 9.4);
      double scopeTextSize(String description) {
        final baseSize = description.length > 900
            ? 7.6
            : description.length > 650
            ? 8.2
            : description.length > 420
            ? 9.0
            : quotationTextSize;
        if (veryCompactFirstPage && baseSize > 7.6) return baseSize - 1.0;
        if (compactFirstPage && baseSize > 8.2) return baseSize - 0.5;
        return baseSize;
      }

      final shortScope = _lines.length == 1 && scopeCharacterCount < 270;
      final scopeRowHeight = shortScope && !compactFirstPage ? 88.0 : null;
      final scopeColumnWidths = {
        0: const pw.FixedColumnWidth(34),
        1: const pw.FlexColumnWidth(4.1),
        2: const pw.FixedColumnWidth(36),
        3: const pw.FixedColumnWidth(58),
        if (showTaxColumn) 4: const pw.FixedColumnWidth(44),
        if (showDiscountColumn)
          (showTaxColumn ? 5 : 4): const pw.FixedColumnWidth(55),
        (showTaxColumn
            ? (showDiscountColumn ? 6 : 5)
            : (showDiscountColumn ? 5 : 4)): const pw.FixedColumnWidth(
          70,
        ),
      };

      pw.Widget scopeDescriptionCell(_SoftwareLine line, String description) {
        final featureSize = scopeTextSize(description) > 7.3
            ? scopeTextSize(description) - 0.3
            : scopeTextSize(description);
        return pw.Container(
          height: scopeRowHeight,
          padding: pw.EdgeInsets.all(scopeCellPadding),
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            mainAxisAlignment: pw.MainAxisAlignment.start,
            children: [
              text(
                clean(line.scopeHeading),
                bold: true,
                size: scopeTextSize(description),
              ),
              if (line.scopePoints.isNotEmpty)
                pw.SizedBox(height: compactFirstPage ? 1 : 2),
              ...List<pw.Widget>.generate(
                line.scopePoints.length,
                (index) => text(
                  '${index + 1}. ${line.scopePoints[index]}',
                  size: featureSize,
                ),
              ),
            ],
          ),
        );
      }

      final scopeRows = List<pw.TableRow>.generate(_lines.length, (index) {
        final line = _lines[index];
        final description = clean(line.pdfDescription);
        final quantity = _amount(line.quantity.text);
        final rate = _amount(line.rate.text);
        final taxPercent = _amount(line.taxPercent.text);
        final discount = _lineDiscount(line);
        return pw.TableRow(
          verticalAlignment: pw.TableCellVerticalAlignment.middle,
          children: [
            cell('${index + 1}', align: pw.TextAlign.center),
            scopeDescriptionCell(line, description),
            cell(
              quantity.toStringAsFixed(
                quantity == quantity.roundToDouble() ? 0 : 2,
              ),
              align: pw.TextAlign.center,
              size: quotationTextSize,
            ),
            cell(
              money(rate),
              align: pw.TextAlign.center,
              size: quotationTextSize,
            ),
            if (showTaxColumn)
              cell(
                '${taxPercent.toStringAsFixed(taxPercent == taxPercent.roundToDouble() ? 0 : 2)}%',
                align: pw.TextAlign.center,
                size: quotationTextSize,
              ),
            if (showDiscountColumn)
              cell(
                money(discount),
                align: pw.TextAlign.center,
                size: quotationTextSize,
              ),
            cell(
              money(_lineTotal(line)),
              align: pw.TextAlign.center,
              size: quotationTextSize,
            ),
          ],
        );
      });

      pw.Widget scopeTable() => pw.Column(
        children: [
          pw.Table(
            border: const pw.TableBorder(
              top: pw.BorderSide(width: 0.7),
              left: pw.BorderSide(width: 0.7),
              right: pw.BorderSide(width: 0.7),
              horizontalInside: pw.BorderSide(width: 0.7),
              verticalInside: pw.BorderSide(width: 0.7),
            ),
            columnWidths: scopeColumnWidths,
            children: [
              pw.TableRow(
                decoration: widget.isQuotation
                    ? null
                    : pw.BoxDecoration(
                        color: PdfColor.fromInt(
                          _brandCode == 'ZODOO' ? 0xFFF5F3FF : 0xFFF1F7FF,
                        ),
                      ),
                children: [
                  cell(
                    'S.No',
                    bold: true,
                    align: pw.TextAlign.center,
                    size: quotationHeaderSize,
                  ),
                  cell(
                    'DESCRIPTIONS',
                    bold: true,
                    align: pw.TextAlign.center,
                    size: quotationHeaderSize,
                  ),
                  cell(
                    'QTY',
                    bold: true,
                    align: pw.TextAlign.center,
                    size: quotationHeaderSize,
                  ),
                  cell(
                    'RATE (INR)',
                    bold: true,
                    align: pw.TextAlign.center,
                    size: quotationHeaderSize,
                  ),
                  if (showTaxColumn)
                    cell(
                      'TAX %',
                      bold: true,
                      align: pw.TextAlign.center,
                      size: quotationHeaderSize,
                    ),
                  if (showDiscountColumn)
                    cell(
                      'DISCOUNT',
                      bold: true,
                      align: pw.TextAlign.center,
                      size: quotationHeaderSize,
                    ),
                  cell(
                    'AMOUNT (INR)',
                    bold: true,
                    align: pw.TextAlign.center,
                    size: quotationHeaderSize,
                  ),
                ],
              ),
              ...scopeRows,
            ],
          ),
          pw.Table(
            border: pw.TableBorder.all(width: 0.7),
            columnWidths: const {
              0: pw.FixedColumnWidth(368),
              1: pw.FixedColumnWidth(70),
            },
            children: [
              pw.TableRow(
                decoration: widget.isQuotation
                    ? null
                    : pw.BoxDecoration(color: PdfColor.fromInt(0xFFF8FAFC)),
                children: [
                  cell(
                    'Total Amount (INR)',
                    bold: true,
                    align: pw.TextAlign.center,
                    size: quotationHeaderSize,
                  ),
                  cell(
                    money(projectCost),
                    bold: true,
                    align: pw.TextAlign.center,
                    size: quotationHeaderSize,
                  ),
                ],
              ),
            ],
          ),
        ],
      );

      pw.Widget quotationSummary() => centredDocumentColumn(
        pw.Table(
          border: const pw.TableBorder(
            top: pw.BorderSide(width: 0.7),
            left: pw.BorderSide(width: 0.7),
            right: pw.BorderSide(width: 0.7),
            verticalInside: pw.BorderSide(width: 0.7),
          ),
          columnWidths: const {
            0: pw.FlexColumnWidth(1.08),
            1: pw.FlexColumnWidth(1.25),
            2: pw.FlexColumnWidth(1.08),
          },
          children: [
            pw.TableRow(
              children: [
                pw.Container(
                  height: veryCompactFirstPage
                      ? 30
                      : (compactFirstPage ? 34 : 40),
                  alignment: pw.Alignment.center,
                  padding: pw.EdgeInsets.all(scopeCellPadding),
                  child: text(
                    issuerName,
                    bold: true,
                    align: pw.TextAlign.center,
                    size: quotationHeaderSize,
                  ),
                ),
                pw.Container(
                  height: veryCompactFirstPage
                      ? 30
                      : (compactFirstPage ? 34 : 40),
                  alignment: pw.Alignment.center,
                  padding: pw.EdgeInsets.all(scopeCellPadding),
                  child: text(
                    '$documentLabel No.\n$_documentNumber',
                    bold: true,
                    align: pw.TextAlign.center,
                    size: quotationHeaderSize,
                  ),
                ),
                pw.Container(
                  height: veryCompactFirstPage
                      ? 30
                      : (compactFirstPage ? 34 : 40),
                  alignment: pw.Alignment.center,
                  padding: pw.EdgeInsets.all(scopeCellPadding),
                  child: text(
                    '$documentLabel Date\n${clean(_invoiceDate.text)}',
                    bold: true,
                    align: pw.TextAlign.center,
                    size: quotationHeaderSize,
                  ),
                ),
              ],
            ),
          ],
        ),
      );

      pw.Widget quotationRecipientAndScope() => centredDocumentColumn(
        pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Table(
              border: pw.TableBorder(
                top: const pw.BorderSide(width: 0.7),
                left: const pw.BorderSide(width: 0.7),
                right: const pw.BorderSide(width: 0.7),
              ),
              children: [
                pw.TableRow(
                  children: [
                    pw.Padding(
                      padding: pw.EdgeInsets.fromLTRB(
                        7,
                        compactFirstPage ? 3 : 6,
                        7,
                        compactFirstPage ? 3 : 6,
                      ),
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          text(
                            'TO:',
                            size: veryCompactFirstPage
                                ? 7.2
                                : (compactFirstPage ? 8 : 8.8),
                            bold: true,
                          ),
                          pw.Padding(
                            padding: const pw.EdgeInsets.only(left: 18),
                            child: text(
                              [
                                clean(
                                  _companyName.text,
                                  clean(_clientName.text),
                                ),
                                if (_address.text.trim().isNotEmpty)
                                  _address.text.trim(),
                              ].join(', '),
                              size: veryCompactFirstPage
                                  ? 7.6
                                  : (compactFirstPage ? 8.5 : 9.4),
                              bold: true,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
            scopeTable(),
            pw.SizedBox(height: compactFirstPage ? 3 : 7),
            text(
              'Note:',
              size: veryCompactFirstPage ? 7.2 : (compactFirstPage ? 8 : 9.3),
              bold: true,
            ),
            pw.SizedBox(height: compactFirstPage ? 1 : 3),
            text(
              clean(_notes.text, 'GST is 0% unless entered for a scope line.'),
              size: veryCompactFirstPage ? 7 : (compactFirstPage ? 7.8 : 8.7),
            ),
          ],
        ),
      );

      pw.Widget quotationBankAndSeal() => centredDocumentColumn(
        pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Align(alignment: pw.Alignment.centerRight, child: seal()),
            pw.SizedBox(height: 2),
            pw.Text(
              'BANK ACCOUNT DETAILS:',
              style: pw.TextStyle(
                fontSize: veryCompactFirstPage
                    ? 8.2
                    : (compactFirstPage ? 9.2 : 10.4),
                fontWeight: pw.FontWeight.bold,
                decoration: pw.TextDecoration.underline,
              ),
            ),
            pw.SizedBox(height: 3),
            text(
              'NAME: $bankAccountName, BANK: $bankName, A/C NO. $bankAccount, BRANCH: $branch, IFSC: $ifsc',
              size: veryCompactFirstPage ? 6.8 : (compactFirstPage ? 7.5 : 8.2),
              bold: true,
              color: brandColor,
            ),
          ],
        ),
      );

      final printableTerms = _editableTerms
          .map((term) => term.trim())
          .where((term) => term.isNotEmpty)
          .toList();
      final termsCharacterCount = printableTerms.fold<int>(
        0,
        (total, term) => total + term.length,
      );
      final denseTerms =
          printableTerms.length > 11 || termsCharacterCount > 1400;
      final veryDenseTerms =
          printableTerms.length > 14 || termsCharacterCount > 1850;
      final termsTextSize = veryDenseTerms
          ? 7.4
          : denseTerms
          ? 8.5
          : 10.2;
      final termsBulletDiameter = veryDenseTerms
          ? 3.5
          : denseTerms
          ? 4.0
          : 4.5;
      final termsGap = veryDenseTerms
          ? 4.0
          : denseTerms
          ? 7.0
          : 0.0;
      final termsContentHeight = veryDenseTerms
          ? 440.0
          : denseTerms
          ? 415.0
          : 390.0;

      pw.Widget termsSignatures() => centredDocumentColumn(
        pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.end,
          children: [
            pw.Expanded(child: signatures()),
            pw.SizedBox(width: 22),
            seal(),
          ],
        ),
      );

      pw.Widget voucherSignatures() => pw.Row(
        crossAxisAlignment: pw.CrossAxisAlignment.end,
        children: [
          pw.SizedBox(
            width: 105,
            child: pw.Column(
              children: [
                pw.Divider(thickness: 0.8),
                text('[Client Sign]', size: 9.5),
              ],
            ),
          ),
          pw.Spacer(),
          pw.SizedBox(
            width: 120,
            child: pw.Column(
              children: [
                pw.Divider(thickness: 0.8),
                text('[Manager Sign]', size: 9.5),
              ],
            ),
          ),
        ],
      );

      pdf.addPage(
        pw.Page(
          pageFormat: PdfPageFormat.letter,
          margin: pageMargin,
          build: (context) => pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              header(),
              pw.SizedBox(height: compactFirstPage ? 4 : 8),
              quotationSummary(),
              quotationRecipientAndScope(),
              pw.Spacer(),
              quotationBankAndSeal(),
              pw.SizedBox(height: compactFirstPage ? 4 : 10),
              footer(),
            ],
          ),
        ),
      );

      pdf.addPage(
        pw.Page(
          pageFormat: PdfPageFormat.letter,
          margin: pageMargin,
          build: (context) => pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              header(),
              pw.SizedBox(height: 6),
              pw.Center(
                child: text('Terms & Conditions', size: 16, bold: true),
              ),
              pw.SizedBox(height: 3),
              pw.Center(
                child: pw.Container(
                  width: 150,
                  height: 1,
                  color: PdfColors.black,
                ),
              ),
              pw.SizedBox(height: 13),
              pw.SizedBox(
                height: termsContentHeight,
                child: centredDocumentColumn(
                  pw.Column(
                    crossAxisAlignment: pw.CrossAxisAlignment.start,
                    mainAxisAlignment: pw.MainAxisAlignment.spaceEvenly,
                    children: [
                      ...printableTerms.map(
                        (term) => pw.Padding(
                          padding: pw.EdgeInsets.only(bottom: termsGap),
                          child: pw.Row(
                            crossAxisAlignment: pw.CrossAxisAlignment.start,
                            children: [
                              pw.Container(
                                width: termsBulletDiameter,
                                height: termsBulletDiameter,
                                margin: const pw.EdgeInsets.only(top: 4),
                                decoration: const pw.BoxDecoration(
                                  color: PdfColors.black,
                                  shape: pw.BoxShape.circle,
                                ),
                              ),
                              pw.SizedBox(width: 9),
                              pw.Expanded(
                                child: text(term, size: termsTextSize),
                              ),
                            ],
                          ),
                        ),
                      ),
                      pw.Row(
                        children: [
                          pw.Container(
                            width: 11,
                            height: 11,
                            decoration: pw.BoxDecoration(
                              shape: pw.BoxShape.circle,
                              border: pw.Border.all(width: 0.75),
                            ),
                          ),
                          pw.SizedBox(width: 8),
                          text(
                            'Accepted all above terms and conditions.',
                            size: termsTextSize,
                            bold: true,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              pw.Spacer(),
              termsSignatures(),
              pw.Spacer(),
              pw.SizedBox(height: 8),
              footer(),
            ],
          ),
        ),
      );

      // Payment terms and the advance voucher are invoice-only. Quotations end
      // after their terms and acceptance page, matching the approved template.
      if (!widget.isQuotation) {
        final paymentRows = <pw.TableRow>[];
        for (var index = 0; index < _milestones.length; index++) {
          final milestone = _milestones[index];
          final percent = _amount(milestone.percent.text);
          final amount = projectCost * percent / 100;
          paymentRows.add(
            pw.TableRow(
              children: [
                cell('${index + 1}', align: pw.TextAlign.center),
                cell(clean(milestone.title.text)),
                cell(
                  '${percent.toStringAsFixed(percent == percent.roundToDouble() ? 0 : 2)}%',
                  align: pw.TextAlign.center,
                ),
                cell(money(amount), align: pw.TextAlign.right),
              ],
            ),
          );
        }

        pdf.addPage(
          pw.Page(
            pageFormat: PdfPageFormat.letter,
            margin: pageMargin,
            build: (context) => pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                header(),
                pw.SizedBox(height: 88),
                centredDocumentColumn(
                  pw.Column(
                    children: [
                      pw.Container(
                        width: double.infinity,
                        height: 21,
                        alignment: pw.Alignment.center,
                        decoration: pw.BoxDecoration(
                          color: PdfColor.fromInt(0xFFA3A3A3),
                          border: pw.Border.all(width: 0.8),
                        ),
                        child: text(
                          'PAYMENT TERMS',
                          size: 10.5,
                          bold: true,
                          color: PdfColors.white,
                          align: pw.TextAlign.center,
                        ),
                      ),
                      pw.Table(
                        border: pw.TableBorder.all(width: 0.7),
                        columnWidths: const {
                          0: pw.FixedColumnWidth(48),
                          1: pw.FlexColumnWidth(3.2),
                          2: pw.FixedColumnWidth(80),
                          3: pw.FixedColumnWidth(90),
                        },
                        children: [
                          pw.TableRow(
                            children: [
                              cell(
                                'TERM',
                                bold: true,
                                align: pw.TextAlign.center,
                              ),
                              cell(
                                'DESCRIPTION',
                                bold: true,
                                align: pw.TextAlign.center,
                              ),
                              cell(
                                'PERCENTAGE',
                                bold: true,
                                align: pw.TextAlign.center,
                              ),
                              cell(
                                'AMOUNT',
                                bold: true,
                                align: pw.TextAlign.center,
                              ),
                            ],
                          ),
                          ...paymentRows,
                        ],
                      ),
                    ],
                  ),
                ),
                pw.SizedBox(height: 34),
                centredDocumentColumn(
                  pw.Column(
                    crossAxisAlignment: pw.CrossAxisAlignment.start,
                    children: [
                      text('Advance Payment Voucher', size: 15, bold: true),
                      pw.SizedBox(height: 3),
                      pw.Container(
                        width: 162,
                        height: 1,
                        color: PdfColors.black,
                      ),
                      pw.SizedBox(height: 24),
                      voucherField('Total Project Cost'),
                      pw.SizedBox(height: 15),
                      voucherField('Advance Payment'),
                      pw.SizedBox(height: 15),
                      voucherField(
                        'Paid Amount',
                        lineWidth: 212,
                        suffix: '(In words)',
                      ),
                      pw.SizedBox(height: 15),
                      voucherField('Balance Amount'),
                      pw.SizedBox(height: 15),
                      voucherField('Date'),
                      pw.SizedBox(height: 15),
                      voucherField('Name of Client', lineWidth: 205),
                      pw.SizedBox(height: 15),
                      voucherField('Company Name', lineWidth: 180),
                    ],
                  ),
                ),
                pw.Spacer(),
                pw.Row(
                  crossAxisAlignment: pw.CrossAxisAlignment.end,
                  children: [
                    pw.Expanded(child: voucherSignatures()),
                    pw.SizedBox(width: 22),
                    seal(),
                  ],
                ),
                pw.SizedBox(height: 12),
                footer(),
              ],
            ),
          ),
        );
      }

      final filename = documentFileName;
      final bytes = await _appendSopPdf(await pdf.save());
      if (print) {
        await printNamedPdf(onLayout: (_) async => bytes, name: filename);
      } else {
        await Printing.sharePdf(bytes: bytes, filename: filename);
      }
    } catch (error, stackTrace) {
      debugPrint('Software PDF generation failed: $error\n$stackTrace');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Could not create the PDF: ${error.toString().replaceFirst('Exception: ', '')}',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _generatingPdf = false);
    }
  }

  Future<void> _saveDocument() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    setState(() => _saving = true);
    try {
      final token = Provider.of<AuthService>(context, listen: false).token;
      final payload = {
        'brandCode': _brandCode,
        'clientName': _clientName.text,
        'companyName': _companyName.text,
        'address': _address.text,
        'gstin': _gst.text,
        'bankDetails': {
          'accountName': _bankAccountName.text,
          'bankName': _bankName.text,
          'accountNumber': _bankAccountNumber.text,
          'branch': _bankBranch.text,
          'ifsc': _bankIfsc.text,
        },
        'date': _invoiceDate.text,
        'items': _lines
            .map(
              (line) => {
                'description': line.scopeHeading,
                'scopePoints': line.scopePoints,
                'qty': _amount(line.quantity.text),
                'rate': _amount(line.rate.text),
                'taxPercent': _amount(line.taxPercent.text),
                'discount': _lineDiscount(line),
                'amount': _lineTotal(line),
              },
            )
            .toList(),
        'notes': _notes.text,
        'terms': _editableTerms,
        'paymentTerms': _milestones
            .map(
              (term) => {
                'description': term.title.text,
                'percentage': _amount(term.percent.text),
              },
            )
            .toList(),
        'sopPdfUrl': _sopPdfUrl,
        'sopPdfName': _sopPdfName,
        'totalAmount': _subtotal,
      };
      final endpoint = widget.isQuotation ? 'quotations' : 'invoices';
      final editing = widget.document != null;
      final response = editing
          ? await http.put(
              Uri.parse(
                '${ApiConfig.baseUrl}/software-payments/$endpoint/${widget.document!['id']}',
              ),
              headers: {
                'Authorization': 'Bearer $token',
                'Content-Type': 'application/json',
              },
              body: jsonEncode(payload),
            )
          : await http.post(
              Uri.parse('${ApiConfig.baseUrl}/software-payments/$endpoint'),
              headers: {
                'Authorization': 'Bearer $token',
                'Content-Type': 'application/json',
              },
              body: jsonEncode(payload),
            );
      if (!mounted) return;
      final body = jsonDecode(response.body);
      if (response.statusCode < 300) {
        setState(() => _invoiceNo.text = body['data']['number'].toString());
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '${widget.isQuotation ? 'Software quotation' : 'Software invoice'} ${editing ? 'updated' : body['data']['number']} saved.',
            ),
          ),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              body['message']?.toString() ?? 'Could not save document.',
            ),
          ),
        );
      }
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not connect to the server.')),
        );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  static String _pdfMoney(double value) =>
      'Rs. ${NumberFormat('#,##,##0.00', 'en_IN').format(value)}';

  @override
  Widget build(BuildContext context) {
    return AdminLayout(
      pageTitle: widget.isQuotation
          ? 'Add Software Quotation'
          : 'Add Software Invoice',
      currentRoute: '/software-invoices',
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 1000;
          return SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Form(
              key: _formKey,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextButton.icon(
                    onPressed: () => Navigator.of(context).maybePop(),
                    icon: const Icon(Icons.arrow_back_rounded),
                    label: const Text('Back to software payments'),
                    style: TextButton.styleFrom(
                      foregroundColor: const Color(0xFF0755A6),
                    ),
                  ),
                  const SizedBox(height: 10),
                  _hero(),
                  const SizedBox(height: 20),
                  if (wide)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(flex: 5, child: _editor()),
                        const SizedBox(width: 20),
                        SizedBox(width: 430, child: _summary()),
                      ],
                    )
                  else ...[
                    _summary(),
                    const SizedBox(height: 20),
                    _editor(),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _hero() => Container(
    padding: const EdgeInsets.all(22),
    decoration: BoxDecoration(
      gradient: LinearGradient(
        colors: _brandCode == 'ZODOO'
            ? const [Color(0xFF24114A), Color(0xFF7C3AED)]
            : const [Color(0xFF062C68), Color(0xFF0B67C2)],
      ),
      borderRadius: BorderRadius.circular(18),
    ),
    child: Row(
      children: [
        Container(
          width: 58,
          height: 58,
          padding: const EdgeInsets.all(5),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Image.asset(_brandLogoAsset, fit: BoxFit.contain),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.isQuotation
                    ? '$_brandName software quotation'
                    : '$_brandName software invoice',
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                  color: Colors.white,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Save the document, download the PDF directly, or use Print when you need a paper copy.',
                style: TextStyle(color: Colors.white.withValues(alpha: .82)),
              ),
            ],
          ),
        ),
        OutlinedButton.icon(
          onPressed: _saving || _generatingPdf
              ? null
              : () => _generatePdf(print: true),
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.white,
            side: const BorderSide(color: Colors.white54),
          ),
          icon: const Icon(Icons.print_outlined),
          label: const Text('Print'),
        ),
        const SizedBox(width: 10),
        OutlinedButton.icon(
          onPressed: _saving ? null : _saveDocument,
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.white,
            side: const BorderSide(color: Colors.white54),
          ),
          icon: const Icon(Icons.save_outlined),
          label: Text(
            _saving
                ? 'Saving...'
                : 'Save ${widget.isQuotation ? 'quotation' : 'invoice'}',
          ),
        ),
      ],
    ),
  );

  Widget _editor() => Column(
    children: [
      _card('Company, document & client details', [
        DropdownButtonFormField<String>(
          value: _brandCode,
          decoration: const InputDecoration(
            labelText: 'Issue under company',
            prefixIcon: Icon(Icons.business_outlined),
            border: OutlineInputBorder(),
          ),
          items: const [
            DropdownMenuItem(
              value: 'GODIGITAL',
              child: Text('GoDigital software'),
            ),
            DropdownMenuItem(value: 'ZODOO', child: Text('Zodooo software')),
          ],
          onChanged: _saving
              ? null
              : (value) {
                  if (value == null) return;
                  setState(() => _brandCode = value);
                  _loadNextNumber();
                },
        ),
        const SizedBox(height: 12),
        Text(
          'Each company has its own ${widget.isQuotation ? 'quotation' : 'invoice'} sequence. Regular sidebar invoices remain separate.',
          style: const TextStyle(color: Color(0xFF64748B), fontSize: 12),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: _field(
                widget.isQuotation ? 'Quotation number' : 'Invoice number',
                _invoiceNo,
                readOnly: true,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _field(
                widget.isQuotation ? 'Quotation date' : 'Invoice date',
                _invoiceDate,
                readOnly: true,
                onTap: _chooseDate,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(child: _field('Client name', _clientName, required: true)),
            const SizedBox(width: 12),
            Expanded(child: _field('Client company name', _companyName)),
          ],
        ),
        const SizedBox(height: 12),
        _field('Address', _address, maxLines: 2),
        const SizedBox(height: 12),
        _field('GSTIN (optional)', _gst),
      ]),
      const SizedBox(height: 20),
      _bankDetailsEditor(),
      const SizedBox(height: 20),
      _lineItems(),
      const SizedBox(height: 20),
      _paymentPlan(),
      const SizedBox(height: 20),
      _termsEditor(),
      const SizedBox(height: 20),
      _sopAttachmentEditor(),
      const SizedBox(height: 20),
      _card('Invoice note', [
        _field('Note shown below the table', _notes, maxLines: 3),
      ]),
      const SizedBox(height: 30),
    ],
  );

  Widget _bankDetailsEditor() => _card('Bank account details', [
    const Text(
      'These are default values. Edit them for this quotation or invoice whenever needed.',
      style: TextStyle(color: Color(0xFF64748B), fontSize: 12),
    ),
    const SizedBox(height: 12),
    LayoutBuilder(
      builder: (context, constraints) {
        final accountName = _field(
          'Account holder name',
          _bankAccountName,
          required: true,
        );
        final bankName = _field('Bank name', _bankName, required: true);
        final accountNumber = _field(
          'Account number',
          _bankAccountNumber,
          required: true,
          numeric: true,
        );
        final branch = _field('Branch', _bankBranch, required: true);
        final ifsc = _field('IFSC code', _bankIfsc, required: true);

        if (constraints.maxWidth < 620) {
          return Column(
            children: [
              accountName,
              const SizedBox(height: 12),
              bankName,
              const SizedBox(height: 12),
              accountNumber,
              const SizedBox(height: 12),
              branch,
              const SizedBox(height: 12),
              ifsc,
            ],
          );
        }

        return Column(
          children: [
            Row(
              children: [
                Expanded(child: accountName),
                const SizedBox(width: 12),
                Expanded(child: bankName),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(child: accountNumber),
                const SizedBox(width: 12),
                Expanded(child: branch),
                const SizedBox(width: 12),
                Expanded(child: ifsc),
              ],
            ),
          ],
        );
      },
    ),
  ]);

  Widget _termsEditor() => _card('Terms & conditions', [
    const Text(
      'Add, edit or remove terms. These print on the separate terms page.',
      style: TextStyle(color: Color(0xFF64748B), fontSize: 12),
    ),
    const SizedBox(height: 12),
    ...List.generate(
      _editableTerms.length,
      (index) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          children: [
            Expanded(
              child: TextFormField(
                initialValue: _editableTerms[index],
                maxLines: 2,
                onChanged: (value) => _editableTerms[index] = value,
                decoration: InputDecoration(
                  prefixText: '${index + 1}. ',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
              ),
            ),
            IconButton(
              onPressed: _editableTerms.length == 1
                  ? null
                  : () => setState(() => _editableTerms.removeAt(index)),
              icon: const Icon(Icons.remove_circle_outline),
            ),
          ],
        ),
      ),
    ),
    TextButton.icon(
      onPressed: () =>
          setState(() => _editableTerms.add('New software project term')),
      icon: const Icon(Icons.add_circle_outline),
      label: const Text('Add term'),
    ),
  ]);

  Widget _sopAttachmentEditor() => _card('SOP PDF attachment (optional)', [
    Text(
      widget.isQuotation
          ? 'Attach an SOP PDF. It is appended after the two quotation pages when you download or print.'
          : 'Attach an SOP PDF. It is appended from page 4 after the three invoice pages when you download or print.',
      style: const TextStyle(color: Color(0xFF64748B), fontSize: 12),
    ),
    const SizedBox(height: 12),
    if (_sopPdfUrl.isNotEmpty)
      Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: const Color(0xFFF0FDF4),
          border: Border.all(color: const Color(0xFF86EFAC)),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            const Icon(Icons.picture_as_pdf_outlined, color: Color(0xFF15803D)),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                _sopPdfName.isEmpty ? 'Attached SOP PDF' : _sopPdfName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            if (!widget.readOnly)
              TextButton.icon(
                onPressed: _uploadingSop
                    ? null
                    : () => setState(() {
                        _sopPdfUrl = '';
                        _sopPdfName = '';
                      }),
                icon: const Icon(Icons.close_rounded, size: 18),
                label: const Text('Remove'),
              ),
          ],
        ),
      )
    else if (!widget.readOnly)
      OutlinedButton.icon(
        onPressed: _uploadingSop ? null : _pickSopPdf,
        icon: _uploadingSop
            ? const SizedBox(
                width: 17,
                height: 17,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.attach_file_rounded),
        label: Text(_uploadingSop ? 'Uploading SOP PDF...' : 'Attach SOP PDF'),
      ),
  ]);

  Widget _lineItems() => _card('Software scope & pricing', [
    const Text(
      'Add one project scope and its numbered features. Tax starts at 0%; rate, quantity, tax and discount update the amount immediately.',
      style: TextStyle(color: Color(0xFF64748B), fontSize: 12),
    ),
    const SizedBox(height: 15),
    ...List.generate(
      _lines.length,
      (index) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: _lineRow(index),
      ),
    ),
    const SizedBox(height: 10),
    Wrap(
      spacing: 10,
      runSpacing: 8,
      children: [
        _pricingTotal('Base', _baseTotal, const Color(0xFFE8F1FF)),
        _pricingTotal('Discount', _discountTotal, const Color(0xFFFFF1E8)),
        _pricingTotal('GST / Tax', _taxTotal, const Color(0xFFF1EAFE)),
        _pricingTotal(
          'Total amount',
          _subtotal,
          const Color(0xFFE9F9EF),
          bold: true,
        ),
      ],
    ),
    const SizedBox(height: 4),
    TextButton.icon(
      onPressed: () => setState(() => _lines.add(_SoftwareLine())),
      icon: const Icon(Icons.add_circle_outline),
      label: const Text('Add invoice row'),
    ),
  ]);

  Widget _pricingTotal(
    String label,
    double value,
    Color background, {
    bool bold = false,
  }) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    decoration: BoxDecoration(
      color: background,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '$label: ',
          style: const TextStyle(fontSize: 12, color: Color(0xFF475569)),
        ),
        Text(
          _money(value),
          style: TextStyle(
            fontSize: 12,
            fontWeight: bold ? FontWeight.w800 : FontWeight.w700,
          ),
        ),
      ],
    ),
  );

  Widget _lineRow(int index) {
    final line = _lines[index];
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final scopeEditor = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _field('Scope heading', line.description, required: true),
              const SizedBox(height: 8),
              ...List.generate(
                line.subRows.length,
                (subIndex) => Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 28,
                        child: Text(
                          '${subIndex + 1}.',
                          style: const TextStyle(fontWeight: FontWeight.w800),
                        ),
                      ),
                      Expanded(
                        child: _field(
                          'Feature / scope point',
                          line.subRows[subIndex],
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close_rounded, size: 17),
                        tooltip: 'Remove scope point',
                        onPressed: line.subRows.length == 1
                            ? null
                            : () => setState(() {
                                final controller = line.subRows.removeAt(
                                  subIndex,
                                );
                                controller.dispose();
                              }),
                      ),
                    ],
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: () =>
                    setState(() => line.subRows.add(TextEditingController())),
                icon: const Icon(Icons.add_circle_outline, size: 18),
                label: const Text('Add scope point'),
              ),
            ],
          );
          final pricingFields = <Widget>[
            SizedBox(
              width: 96,
              child: _field('Rate', line.rate, numeric: true),
            ),
            SizedBox(
              width: 68,
              child: _field('Qty', line.quantity, numeric: true),
            ),
            SizedBox(
              width: 72,
              child: _field('Tax %', line.taxPercent, numeric: true),
            ),
            SizedBox(
              width: 96,
              child: _field('Discount', line.discount, numeric: true),
            ),
            SizedBox(width: 108, child: _calculatedAmount(_lineTotal(line))),
          ];
          final removeButton = IconButton(
            tooltip: 'Remove row',
            onPressed: _lines.length == 1
                ? null
                : () => setState(() {
                    final item = _lines.removeAt(index);
                    item.dispose();
                  }),
            icon: const Icon(Icons.delete_outline, color: Color(0xFFDC2626)),
          );

          if (constraints.maxWidth >= 940) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 30,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      '${index + 1}',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ),
                ),
                Expanded(flex: 4, child: scopeEditor),
                const SizedBox(width: 10),
                Wrap(spacing: 8, runSpacing: 8, children: pricingFields),
                removeButton,
              ],
            );
          }

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    '${index + 1}.',
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                  const Spacer(),
                  removeButton,
                ],
              ),
              scopeEditor,
              const SizedBox(height: 10),
              Wrap(spacing: 8, runSpacing: 8, children: pricingFields),
            ],
          );
        },
      ),
    );
  }

  Widget _calculatedAmount(double value) => InputDecorator(
    decoration: InputDecoration(
      labelText: 'Amount',
      isDense: true,
      filled: true,
      fillColor: const Color(0xFFF8FAFC),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(9),
        borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
      ),
    ),
    child: Text(
      _money(value),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12),
    ),
  );

  Widget _paymentPlan() => _card('Advance & milestone plan', [
    _field('Advance payment (%)', _advance, numeric: true),
    const SizedBox(height: 12),
    ...List.generate(_milestones.length, (index) {
      final item = _milestones[index];
      final finalTerm = index == _milestones.length - 1;
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          children: [
            SizedBox(
              width: 30,
              child: Text('${index + 1}', textAlign: TextAlign.center),
            ),
            Expanded(child: _field('Milestone', item.title)),
            const SizedBox(width: 8),
            SizedBox(
              width: 100,
              child: _field(
                finalTerm ? 'Balance' : '%',
                item.percent,
                numeric: true,
                readOnly: finalTerm,
              ),
            ),
            IconButton(
              onPressed: _milestones.length <= 1
                  ? null
                  : () => setState(() {
                      final removed = _milestones.removeAt(index);
                      removed.dispose();
                    }),
              icon: const Icon(Icons.remove_circle_outline, size: 20),
            ),
          ],
        ),
      );
    }),
    Align(
      alignment: Alignment.centerLeft,
      child: TextButton.icon(
        onPressed: () => setState(
          () => _milestones.insert(
            _milestones.length - 1,
            _PaymentMilestone('New milestone', '0'),
          ),
        ),
        icon: const Icon(Icons.add_circle_outline),
        label: const Text('Add payment milestone'),
      ),
    ),
  ]);

  Widget _summary() {
    final accent = Color(_brandColor);
    final tint = _brandCode == 'ZODOO'
        ? const Color(0xFFF5F3FF)
        : const Color(0xFFF1F7FF);
    final brandLabel = _brandCode == 'ZODOO' ? 'ZODOOO' : 'GO DIGITAL';
    final documentLabel = widget.isQuotation ? 'QUOTATION' : 'INVOICE';
    final issuerEmail = _issuerEmail;
    final issuerWebsite = _issuerWebsite;
    final issuerAddress = _issuerAddress;
    final showTaxColumn = _lines.any(
      (line) => _amount(line.taxPercent.text) > 0,
    );
    final showDiscountColumn = _lines.any((line) => _lineDiscount(line) > 0);
    final previewColumnWidths = <int, TableColumnWidth>{
      0: const FixedColumnWidth(28),
      1: const FlexColumnWidth(3.8),
      2: const FixedColumnWidth(31),
      3: const FixedColumnWidth(48),
      if (showTaxColumn) 4: const FixedColumnWidth(34),
      if (showDiscountColumn)
        (showTaxColumn ? 5 : 4): const FixedColumnWidth(44),
      (showTaxColumn
          ? (showDiscountColumn ? 6 : 5)
          : (showDiscountColumn ? 5 : 4)): const FixedColumnWidth(
        58,
      ),
    };

    Widget cell(
      Widget child, {
      bool header = false,
      TextAlign align = TextAlign.left,
    }) => Padding(
      padding: const EdgeInsets.all(7),
      child: DefaultTextStyle.merge(
        textAlign: align,
        style: TextStyle(
          fontSize: header ? 10 : 9.5,
          height: 1.35,
          fontWeight: header ? FontWeight.w800 : FontWeight.w500,
          color: const Color(0xFF0F172A),
        ),
        child: child,
      ),
    );

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFCBD5E1)),
        boxShadow: const [
          BoxShadow(
            color: Color(0x140F172A),
            blurRadius: 20,
            offset: Offset(0, 8),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          Container(color: accent, height: 7),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 15, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 130,
                      height: 43,
                      padding: const EdgeInsets.all(3),
                      child: Image.asset(_brandLogoAsset, fit: BoxFit.contain),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            brandLabel,
                            style: const TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 3),
                          const Text(
                            'Guduvanchery - 603202',
                            style: TextStyle(fontSize: 8.5),
                          ),
                          Text(
                            issuerEmail,
                            style: const TextStyle(fontSize: 8.5),
                          ),
                          const Text(
                            '+91 94449 43094',
                            style: TextStyle(fontSize: 8.5),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 11),
                Divider(color: accent, height: 1),
                const SizedBox(height: 13),
                Center(
                  child: Column(
                    children: [
                      Text(
                        documentLabel,
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w900,
                          letterSpacing: .3,
                        ),
                      ),
                      Container(width: 92, height: 2, color: accent),
                    ],
                  ),
                ),
                const SizedBox(height: 15),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: tint,
                    border: Border.all(color: accent.withValues(alpha: .35)),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: _previewDetail(
                          widget.isQuotation ? 'Quotation no.' : 'Invoice no.',
                          _documentNumber,
                        ),
                      ),
                      Container(
                        width: 1,
                        height: 28,
                        color: accent.withValues(alpha: .25),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _previewDetail(
                          'Date',
                          _invoiceDate.text.isEmpty ? '-' : _invoiceDate.text,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 15),
                const Text(
                  'TO',
                  style: TextStyle(fontWeight: FontWeight.w900, fontSize: 10),
                ),
                const SizedBox(height: 8),
                Text(
                  _companyName.text.trim().isEmpty
                      ? (_clientName.text.trim().isEmpty
                            ? 'Client company name'
                            : _clientName.text)
                      : _companyName.text,
                  style: const TextStyle(
                    fontWeight: FontWeight.w800,
                    fontSize: 11,
                  ),
                ),
                if (_address.text.trim().isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(_address.text, style: const TextStyle(fontSize: 8.5)),
                ],
                const SizedBox(height: 14),
                Table(
                  border: TableBorder.all(color: const Color(0xFF94A3B8)),
                  columnWidths: previewColumnWidths,
                  children: [
                    TableRow(
                      decoration: BoxDecoration(color: tint),
                      children: [
                        cell(
                          const Text('S.No'),
                          header: true,
                          align: TextAlign.center,
                        ),
                        cell(
                          const Text('DESCRIPTION'),
                          header: true,
                          align: TextAlign.center,
                        ),
                        cell(
                          const Text('QTY'),
                          header: true,
                          align: TextAlign.center,
                        ),
                        cell(
                          const Text('RATE'),
                          header: true,
                          align: TextAlign.right,
                        ),
                        if (showTaxColumn)
                          cell(
                            const Text('TAX'),
                            header: true,
                            align: TextAlign.center,
                          ),
                        if (showDiscountColumn)
                          cell(
                            const Text('DISC'),
                            header: true,
                            align: TextAlign.right,
                          ),
                        cell(
                          const Text('AMOUNT'),
                          header: true,
                          align: TextAlign.right,
                        ),
                      ],
                    ),
                    ...List.generate(_lines.length, (index) {
                      final line = _lines[index];
                      final scopePoints = line.subRows
                          .map((item) => item.text.trim())
                          .where((item) => item.isNotEmpty)
                          .take(4)
                          .toList();
                      return TableRow(
                        children: [
                          cell(Text('${index + 1}'), align: TextAlign.center),
                          cell(
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  line.description.text.trim().isEmpty
                                      ? 'Software scope'
                                      : line.description.text,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                ...List.generate(
                                  scopePoints.length,
                                  (pointIndex) => Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: Text(
                                      '${pointIndex + 1}. ${scopePoints[pointIndex]}',
                                    ),
                                  ),
                                ),
                                if (line.subRows
                                        .where(
                                          (item) => item.text.trim().isNotEmpty,
                                        )
                                        .length >
                                    4)
                                  const Padding(
                                    padding: EdgeInsets.only(top: 2),
                                    child: Text('... see full scope in PDF'),
                                  ),
                              ],
                            ),
                          ),
                          cell(
                            Text(
                              line.quantity.text.isEmpty
                                  ? '0'
                                  : line.quantity.text,
                            ),
                            align: TextAlign.center,
                          ),
                          cell(
                            Text(_money(_amount(line.rate.text))),
                            align: TextAlign.right,
                          ),
                          if (showTaxColumn)
                            cell(
                              Text(
                                '${_amount(line.taxPercent.text).toStringAsFixed(0)}%',
                              ),
                              align: TextAlign.center,
                            ),
                          if (showDiscountColumn)
                            cell(
                              Text(_money(_lineDiscount(line))),
                              align: TextAlign.right,
                            ),
                          cell(
                            Text(
                              _money(_lineTotal(line)),
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            align: TextAlign.right,
                          ),
                        ],
                      );
                    }),
                    TableRow(
                      decoration: const BoxDecoration(color: Color(0xFFF8FAFC)),
                      children: [
                        const SizedBox(),
                        cell(
                          const Text(
                            'TOTAL AMOUNT',
                            style: TextStyle(fontWeight: FontWeight.w900),
                          ),
                          align: TextAlign.right,
                        ),
                        const SizedBox(),
                        const SizedBox(),
                        if (showTaxColumn) const SizedBox(),
                        if (showDiscountColumn) const SizedBox(),
                        cell(
                          Text(
                            _money(_subtotal),
                            style: const TextStyle(fontWeight: FontWeight.w900),
                          ),
                          align: TextAlign.right,
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(9),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    border: Border.all(color: const Color(0xFFE2E8F0)),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    _notes.text.trim().isEmpty
                        ? 'Note: GST is 0% unless entered for a scope line.'
                        : 'Note: ${_notes.text}',
                    style: const TextStyle(fontSize: 9, height: 1.35),
                  ),
                ),
                const SizedBox(height: 14),
                Divider(color: accent, height: 1),
                const SizedBox(height: 8),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'BANK ACCOUNT DETAILS',
                            style: TextStyle(
                              fontSize: 9,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${_bankAccountName.text.trim().isEmpty ? 'GO DIGITAL' : _bankAccountName.text.trim()} | ${_bankName.text.trim().isEmpty ? 'IDFC FIRST BANK' : _bankName.text.trim()}',
                            style: const TextStyle(
                              fontSize: 8,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          Text(
                            'A/C ${_bankAccountNumber.text.trim().isEmpty ? '10075087276' : _bankAccountNumber.text.trim()} | ${_bankBranch.text.trim().isEmpty ? 'KILPAUK' : _bankBranch.text.trim()}',
                            style: const TextStyle(fontSize: 8),
                          ),
                          Text(
                            'IFSC: ${_bankIfsc.text.trim().isEmpty ? 'IDFB0080121' : _bankIfsc.text.trim()}',
                            style: const TextStyle(fontSize: 8),
                          ),
                        ],
                      ),
                    ),
                    SizedBox(
                      width: 58,
                      height: 58,
                      child: Image.asset(
                        _brandCode == 'ZODOO'
                            ? 'assets/branding/software/zodooo_seal.png'
                            : 'assets/images/office_seal.png',
                        fit: BoxFit.contain,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  'Office. +91 94449 43094  |  $issuerEmail  |  $issuerWebsite',
                  style: const TextStyle(
                    fontSize: 8,
                    fontWeight: FontWeight.w700,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
          Container(
            width: double.infinity,
            color: accent,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Text(
              '$brandLabel  |  $issuerAddress',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 8,
                fontWeight: FontWeight.w700,
              ),
              textAlign: TextAlign.center,
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(14),
            child: SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: _generatingPdf ? null : _generatePdf,
                style: ElevatedButton.styleFrom(
                  backgroundColor: accent,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 13),
                ),
                icon: const Icon(Icons.picture_as_pdf),
                label: Text(
                  _generatingPdf
                      ? 'Preparing PDF...'
                      : 'Download ${widget.isQuotation ? 'quotation' : 'invoice'} PDF',
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _previewDetail(String label, String value) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        label,
        style: const TextStyle(fontSize: 8, color: Color(0xFF64748B)),
      ),
      const SizedBox(height: 3),
      Text(
        value,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 10),
      ),
    ],
  );

  Widget _summaryRow(
    String label,
    String value, {
    bool bold = false,
    Color? color,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 9),
    child: Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: TextStyle(
              color: const Color(0xFF475569),
              fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
        Text(
          value,
          style: TextStyle(
            fontWeight: FontWeight.w800,
            color: color ?? const Color(0xFF0F172A),
          ),
        ),
      ],
    ),
  );
  Widget _card(String title, List<Widget> children) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(18),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: const Color(0xFFE2E8F0)),
      boxShadow: const [
        BoxShadow(
          color: Color(0x0A0F172A),
          blurRadius: 14,
          offset: Offset(0, 5),
        ),
      ],
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w800,
            color: Color(0xFF0F172A),
          ),
        ),
        const SizedBox(height: 16),
        ...children,
      ],
    ),
  );
  Widget _field(
    String label,
    TextEditingController controller, {
    bool required = false,
    bool numeric = false,
    bool readOnly = false,
    int maxLines = 1,
    VoidCallback? onTap,
  }) => TextFormField(
    controller: controller,
    readOnly: readOnly,
    onTap: onTap,
    maxLines: maxLines,
    keyboardType: numeric
        ? const TextInputType.numberWithOptions(decimal: true)
        : TextInputType.text,
    inputFormatters: numeric
        ? [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))]
        : null,
    onChanged: (_) => setState(() {}),
    validator: required
        ? (value) => value == null || value.trim().isEmpty ? 'Required' : null
        : null,
    decoration: InputDecoration(
      labelText: label,
      isDense: true,
      filled: readOnly,
      fillColor: const Color(0xFFF8FAFC),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(9),
        borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
      ),
    ),
  );
}

class _SoftwareLine {
  _SoftwareLine({
    String description = '',
    List<String>? scopePoints,
    String rate = '0',
    String quantity = '1',
    String taxPercent = '0',
    String discount = '0',
  }) : description = TextEditingController(text: description),
       rate = TextEditingController(text: rate),
       quantity = TextEditingController(text: quantity),
       taxPercent = TextEditingController(text: taxPercent),
       discount = TextEditingController(text: discount),
       subRows = scopePoints == null || scopePoints.isEmpty
           ? [TextEditingController()]
           : scopePoints
                 .map((point) => TextEditingController(text: point))
                 .toList();
  final TextEditingController description;
  final TextEditingController rate;
  final TextEditingController quantity;
  final TextEditingController taxPercent;
  final TextEditingController discount;
  final List<TextEditingController> subRows;
  List<String> get scopePoints {
    final enteredPoints = subRows
        .map((row) => row.text.trim())
        .where((text) => text.isNotEmpty)
        .toList();
    if (enteredPoints.isNotEmpty) return enteredPoints;

    return RegExp(r'(?:^|\n)\s*\d+\.\s*([^\n]+)')
        .allMatches(description.text)
        .map((match) => match.group(1)?.trim() ?? '')
        .where((point) => point.isNotEmpty)
        .toList();
  }

  String get scopeHeading {
    final rawDescription = description.text.trim();
    final firstPoint = RegExp(r'\r?\n\s*1\.\s*').firstMatch(rawDescription);
    return firstPoint == null
        ? rawDescription
        : rawDescription.substring(0, firstPoint.start).trim();
  }

  String get pdfDescription {
    final points = scopePoints;
    if (points.isEmpty) return scopeHeading;
    return '$scopeHeading\n${List.generate(points.length, (index) => '${index + 1}. ${points[index]}').join('\n')}';
  }

  void dispose() {
    description.dispose();
    rate.dispose();
    quantity.dispose();
    taxPercent.dispose();
    discount.dispose();
    for (final row in subRows) {
      row.dispose();
    }
  }
}

class _PaymentMilestone {
  _PaymentMilestone(String title, String percent)
    : title = TextEditingController(text: title),
      percent = TextEditingController(text: percent);
  final TextEditingController title;
  final TextEditingController percent;
  void dispose() {
    title.dispose();
    percent.dispose();
  }
}
