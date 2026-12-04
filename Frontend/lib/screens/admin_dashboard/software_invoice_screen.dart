import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:godigital_portal/services/authenticated_http.dart' as http;
import 'package:intl/intl.dart';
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
  final _notes = TextEditingController(
    text: 'All prices mentioned above are excluding GST.',
  );
  final _advance = TextEditingController(text: '50');
  bool _saving = false;
  bool _generatingPdf = false;
  String _brandCode = 'GODIGITAL';
  String get _brandName => _brandCode == 'ZODOO' ? 'Zodooo' : 'GoDigital';
  String get _brandLogoAsset => _brandCode == 'ZODOO'
      ? 'assets/branding/software/zodooo_logo.jpg'
      : 'assets/branding/software/godigital_logo.jpeg';
  int get _brandColor => _brandCode == 'ZODOO' ? 0xFF6D28D9 : 0xFF0755A6;
  String get _documentNumber {
    final value = _invoiceNo.text.trim();
    return value.isEmpty || value.toLowerCase() == 'null' || value == 'Generating number…'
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
    _PaymentMilestone('Final payment', '0'),
  ];

  static const _terms = <String>[
    'Project development cost covers development and first-time implementation only.',
    'Yearly project maintenance is charged separately from the development cost.',
    'The agreed advance must be paid before project work begins.',
    'The completed working project will be delivered within the agreed project schedule from advance-payment date.',
    'The balance is due when the agreed Scope of Work milestone is completed.',
    'The project will not go live until outstanding payment is received.',
    'Features outside the approved Scope of Work are chargeable as add-ons.',
    'Domain and hosting renewals are paid by the client.',
    'Android/iOS membership, SMS, payment gateway, WhatsApp API and third-party API charges are paid separately when required.',
    'Yearly maintenance is charged at 15% of the total project cost.',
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
    _invoiceNo.text = storedNumber == null || storedNumber.isEmpty || storedNumber.toLowerCase() == 'null'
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
    try {
      final items = jsonDecode(doc['items']?.toString() ?? '[]') as List;
      _lines.forEach((line) => line.dispose());
      _lines.clear();
      for (final item in items) {
        _lines.add(
          _SoftwareLine(
            description: item['description']?.toString() ?? '',
            rate: item['rate']?.toString() ?? '0',
            quantity: item['qty']?.toString() ?? '1',
          ),
        );
      }
    } catch (_) {}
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
  double get _subtotal => _lines.fold(
    0.0,
    (sum, line) => sum + _amount(line.rate.text) * _amount(line.quantity.text),
  );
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

  Future<void> _generatePdf({bool print = false}) async {
    if (_generatingPdf) return;
    if (!(_formKey.currentState?.validate() ?? false)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Fill the required fields before creating the PDF.')),
      );
      return;
    }
    setState(() => _generatingPdf = true);
    try {
    final pdf = pw.Document();
    final issuerName = _brandName;
    final logoData = await rootBundle.load(_brandLogoAsset);
    final brandLogo = pw.MemoryImage(logoData.buffer.asUint8List());
    final goDigitalSealData =
        await rootBundle.load('assets/images/office_seal.png');
    final goDigitalSeal =
        pw.MemoryImage(goDigitalSealData.buffer.asUint8List());
    pw.MemoryImage? zodoooSeal;
    if (_brandCode == 'ZODOO') {
      final zodoooSealData = await rootBundle.load(
        'assets/branding/software/zodooo_seal.png',
      );
      zodoooSeal = pw.MemoryImage(zodoooSealData.buffer.asUint8List());
    }
    final brandColor = PdfColor.fromInt(_brandColor);
    final projectCost = _subtotal;
    final documentTitle = widget.isQuotation ? 'QUOTATION' : 'INVOICE';
    final documentLabel = widget.isQuotation ? 'Quotation' : 'Invoice';
    const issuerEmail = 'godigitalmadras@gmail.com';
    const issuerPhone = '+91 94449 43094';
    const issuerWebsite = 'www.godigital.ind.in';
    const issuerCity = 'Chennai, Tamil Nadu - 603203';
    const issuerAddress =
        'No.8, Kandaliyamman Koil Street, Maraimalai Nagar, Chengalpattu, Chennai - 603203';
    const bankName = 'IDFC FIRST BANK';
    const bankAccount = '10075087276';
    const ifsc = 'IDFB0080121';
    const branch = 'KILPAUK';

    String money(double value) =>
        NumberFormat('#,##,##0', 'en_IN').format(value.round());
    String clean(String value, [String fallback = '-']) {
      final result = value.trim();
      return result.isEmpty ? fallback : result;
    }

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
      padding: const pw.EdgeInsets.all(5),
      child: text(
        value,
        size: size,
        bold: bold,
        align: align,
      ),
    );

    // Shared document chrome follows the approved quotation layout: a
    // segmented colour rule at the top and a contact strip above the full
    // company footer. Zodooo uses the same structure in its purple brand.
    pw.Widget header() => pw.Column(
      children: [
        pw.Row(
          children: [
            pw.Expanded(child: pw.Container(height: 9, color: brandColor)),
            pw.SizedBox(width: 7),
            ...List<pw.Widget>.generate(
              4,
              (_) => pw.Padding(
                padding: const pw.EdgeInsets.only(right: 5),
                child: pw.Container(width: 9, height: 9, color: brandColor),
              ),
            ),
          ],
        ),
        pw.SizedBox(height: 13),
        pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.SizedBox(
              width: 250,
              height: 58,
              child: _brandCode == 'ZODOO'
                  ? pw.Image(brandLogo, fit: pw.BoxFit.contain)
                  : pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.start,
                      children: [
                        text('GoDigital', size: 28, bold: true, color: brandColor),
                        pw.Container(
                          margin: const pw.EdgeInsets.only(left: 16, top: 1),
                          width: 112,
                          height: 3,
                          color: brandColor,
                        ),
                      ],
                    ),
            ),
            pw.Expanded(
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  text(issuerName, size: 12, bold: true),
                  pw.SizedBox(height: 3),
                  text(issuerCity, size: 8.5),
                  text('Email: $issuerEmail', size: 8.5),
                  text('Office: $issuerPhone', size: 8.5),
                ],
              ),
            ),
          ],
        ),
        pw.SizedBox(height: 10),
        pw.Divider(thickness: 1.1),
      ],
    );

    pw.Widget footer() => pw.Column(
      children: [
        text(
          'Office. $issuerPhone   |   Email. $issuerEmail   |   Website. $issuerWebsite',
          size: 8.1,
          bold: true,
          align: pw.TextAlign.center,
        ),
        pw.SizedBox(height: 8),
        pw.Container(
          width: double.infinity,
          height: 35,
          color: brandColor,
          padding: const pw.EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: pw.Column(
            mainAxisAlignment: pw.MainAxisAlignment.center,
            children: [
              text(
                issuerName.toUpperCase(),
                size: 7.2,
                bold: true,
                color: PdfColors.white,
                align: pw.TextAlign.center,
              ),
              pw.SizedBox(height: 2),
              text(
                issuerAddress,
                size: 6.6,
                color: PdfColors.white,
                align: pw.TextAlign.center,
              ),
            ],
          ),
        ),
      ],
    );

    pw.Widget seal() => pw.SizedBox(
      width: 68,
      height: 68,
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
              text(voucher ? 'Client Signature' : 'For Client', bold: true, align: pw.TextAlign.center),
              if (!voucher) text('(Authorised Signatory)', size: 8, align: pw.TextAlign.center),
            ],
          ),
        ),
        pw.SizedBox(
          width: 170,
          child: pw.Column(
            children: [
              pw.Divider(thickness: 0.8),
              text(voucher ? 'Manager - $issuerName' : 'For $issuerName', bold: true, align: pw.TextAlign.center),
              if (!voucher) text('(Authorised Signatory)', size: 8, align: pw.TextAlign.center),
            ],
          ),
        ),
      ],
    );

    final scopeRows = List<pw.TableRow>.generate(_lines.length, (index) {
      final line = _lines[index];
      final quantity = _amount(line.quantity.text);
      final rate = _amount(line.rate.text);
      return pw.TableRow(
        verticalAlignment: pw.TableCellVerticalAlignment.top,
        children: [
          cell('${index + 1}', align: pw.TextAlign.center),
          cell(clean(line.pdfDescription), bold: true, size: 8.4),
          cell(quantity.toStringAsFixed(quantity == quantity.roundToDouble() ? 0 : 2), align: pw.TextAlign.center),
          cell(money(rate), align: pw.TextAlign.right),
          cell(money(rate * quantity), align: pw.TextAlign.right),
        ],
      );
    });

    pw.Widget scopeTable() => pw.Table(
      border: pw.TableBorder.all(width: 0.7),
      columnWidths: const {
        0: pw.FixedColumnWidth(33),
        1: pw.FlexColumnWidth(4.4),
        2: pw.FixedColumnWidth(35),
        3: pw.FixedColumnWidth(56),
        4: pw.FixedColumnWidth(68),
      },
      children: [
        pw.TableRow(
          decoration: pw.BoxDecoration(
            color: PdfColor.fromInt(
              _brandCode == 'ZODOO' ? 0xFFF5F3FF : 0xFFF1F7FF,
            ),
          ),
          children: [
            cell('S No', bold: true, align: pw.TextAlign.center),
            cell('DESCRIPTIONS', bold: true, align: pw.TextAlign.center),
            cell('QTY', bold: true, align: pw.TextAlign.center),
            cell('RATE\n(INR)', bold: true, align: pw.TextAlign.center),
            cell('AMOUNT\n(INR)', bold: true, align: pw.TextAlign.center),
          ],
        ),
        ...scopeRows,
        pw.TableRow(
          decoration: pw.BoxDecoration(
            color: PdfColor.fromInt(0xFFF8FAFC),
          ),
          children: [
            pw.SizedBox(),
            cell('Total Amount (INR)', bold: true, align: pw.TextAlign.right),
            pw.SizedBox(),
            pw.SizedBox(),
            cell(money(projectCost), bold: true, align: pw.TextAlign.right),
          ],
        ),
      ],
    );

    pdf.addPage(
      pw.Page(
        pageFormat: PdfPageFormat.letter,
        margin: const pw.EdgeInsets.all(20),
        build: (context) => pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            header(),
            pw.SizedBox(height: 14),
            pw.Center(child: text(documentTitle, size: 16, bold: true)),
            pw.SizedBox(height: 3),
            pw.Center(child: pw.Container(width: 112, height: 1.2, color: brandColor)),
            pw.SizedBox(height: 22),
            pw.Container(
              padding: const pw.EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: pw.BoxDecoration(
                color: PdfColor.fromInt(
                  _brandCode == 'ZODOO' ? 0xFFF5F3FF : 0xFFF1F7FF,
                ),
                border: pw.Border.all(color: brandColor, width: 0.45),
              ),
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  text('$documentLabel No.     : $_documentNumber', size: 9.5, bold: true),
                  pw.SizedBox(height: 5),
                  text('$documentLabel Date    : ${clean(_invoiceDate.text)}', size: 9.5, bold: true),
                ],
              ),
            ),
            pw.SizedBox(height: 18),
            text('TO,', size: 11, bold: true),
            pw.SizedBox(height: 4),
            text(clean(_companyName.text, clean(_clientName.text)), size: 11, bold: true),
            if (_address.text.trim().isNotEmpty) ...[
              pw.SizedBox(height: 3),
              text(_address.text.trim(), size: 8.5),
            ],
            pw.SizedBox(height: 16),
            scopeTable(),
            pw.SizedBox(height: 14),
            pw.Container(
              width: double.infinity,
              padding: const pw.EdgeInsets.all(8),
              decoration: pw.BoxDecoration(
                color: PdfColor.fromInt(0xFFF8FAFC),
                border: pw.Border.all(color: PdfColor.fromInt(0xFFE2E8F0)),
              ),
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  text('Note', size: 9.5, bold: true, color: brandColor),
                  pw.SizedBox(height: 3),
                  text(clean(_notes.text, '1. Taxes, if applicable, will be charged extra.'), size: 8.5),
                ],
              ),
            ),
            pw.Spacer(),
            pw.Divider(color: brandColor, thickness: 0.6),
            pw.SizedBox(height: 5),
            text('Bank Account Details', size: 10.5, bold: true, color: brandColor),
            pw.SizedBox(height: 7),
            pw.Row(
              crossAxisAlignment: pw.CrossAxisAlignment.end,
              children: [
                pw.Expanded(
                  child: pw.Column(
                    crossAxisAlignment: pw.CrossAxisAlignment.start,
                    children: [
                      text(
                        'NAME: ${issuerName.toUpperCase()}, BANK: $bankName',
                        size: 8.1,
                        bold: true,
                        color: brandColor,
                      ),
                      pw.SizedBox(height: 3),
                      text(
                        'A/C NO. $bankAccount, BRANCH: $branch, IFSC: $ifsc',
                        size: 8.1,
                        bold: true,
                        color: brandColor,
                      ),
                    ],
                  ),
                ),
                pw.Spacer(),
                seal(),
                pw.SizedBox(width: 14),
              ],
            ),
            pw.SizedBox(height: 10),
            footer(),
          ],
        ),
      ),
    );

    pdf.addPage(
      pw.Page(
        pageFormat: PdfPageFormat.letter,
        margin: const pw.EdgeInsets.all(20),
        build: (context) => pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            header(),
            pw.SizedBox(height: 16),
            pw.Center(child: text('Terms & Conditions', size: 16, bold: true)),
            pw.SizedBox(height: 3),
            pw.Center(child: pw.Container(width: 150, height: 1, color: PdfColors.black)),
            pw.SizedBox(height: 22),
            ..._editableTerms.map(
              (term) => pw.Padding(
                padding: const pw.EdgeInsets.only(bottom: 7),
                child: pw.Row(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    text('-', size: 10, bold: true),
                    pw.SizedBox(width: 8),
                    pw.Expanded(child: text(term, size: 9.4)),
                  ],
                ),
              ),
            ),
            pw.SizedBox(height: 15),
            text('Acceptance:', size: 11, bold: true),
            pw.SizedBox(height: 7),
            text('We hereby accept the above ${documentLabel.toLowerCase()} along with the terms and conditions mentioned herein.', size: 9.5),
            pw.Spacer(),
            pw.Row(
              crossAxisAlignment: pw.CrossAxisAlignment.end,
              children: [
                pw.Expanded(child: signatures()),
                pw.SizedBox(width: 22),
                seal(),
              ],
            ),
            pw.SizedBox(height: 20),
            footer(),
          ],
        ),
      ),
    );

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
            cell('${percent.toStringAsFixed(percent == percent.roundToDouble() ? 0 : 2)}%', align: pw.TextAlign.center),
            cell(money(amount), align: pw.TextAlign.right),
          ],
        ),
      );
    }

    pdf.addPage(
      pw.Page(
        pageFormat: PdfPageFormat.letter,
        margin: const pw.EdgeInsets.all(20),
        build: (context) => pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            header(),
            pw.SizedBox(height: 16),
            text('PAYMENT TERMS', size: 15, bold: true),
            pw.SizedBox(height: 4),
            pw.Container(width: 130, height: 1, color: PdfColors.black),
            pw.SizedBox(height: 18),
            pw.Table(
              border: pw.TableBorder.all(width: 0.7),
              columnWidths: const {
                0: pw.FixedColumnWidth(36),
                1: pw.FlexColumnWidth(3.2),
                2: pw.FixedColumnWidth(82),
                3: pw.FixedColumnWidth(88),
              },
              children: [
                pw.TableRow(
                  decoration: pw.BoxDecoration(
                    color: PdfColor.fromInt(
                      _brandCode == 'ZODOO' ? 0xFFF5F3FF : 0xFFF1F7FF,
                    ),
                  ),
                  children: [
                    cell('S No', bold: true, align: pw.TextAlign.center),
                    cell('PAYMENT MILESTONE', bold: true, align: pw.TextAlign.center),
                    cell('PERCENTAGE', bold: true, align: pw.TextAlign.center),
                    cell('AMOUNT (INR)', bold: true, align: pw.TextAlign.center),
                  ],
                ),
                ...paymentRows,
                pw.TableRow(
                  decoration: pw.BoxDecoration(color: PdfColor.fromInt(0xFFF8FAFC)),
                  children: [
                    pw.SizedBox(),
                    cell('Total', bold: true, align: pw.TextAlign.right),
                    cell('${_milestones.fold<double>(0, (sum, item) => sum + _amount(item.percent.text)).toStringAsFixed(0)}%', bold: true, align: pw.TextAlign.center),
                    cell(money(projectCost), bold: true, align: pw.TextAlign.right),
                  ],
                ),
              ],
            ),
            pw.SizedBox(height: 36),
            pw.Center(child: text('ADVANCE PAYMENT VOUCHER', size: 14, bold: true)),
            pw.SizedBox(height: 4),
            pw.Center(child: pw.Container(width: 222, height: 1, color: PdfColors.black)),
            pw.SizedBox(height: 24),
            text('Received with thanks from.................................................................', size: 9.5),
            pw.SizedBox(height: 18),
            text('a sum of Rupees...........................................................................', size: 9.5),
            pw.SizedBox(height: 18),
            text('(Rs.....................................)  towards advance payment for the', size: 9.5),
            pw.SizedBox(height: 18),
            text('project as per $documentLabel No. $_documentNumber dated ${clean(_invoiceDate.text)}.', size: 9.5),
            pw.Spacer(),
            pw.Row(
              crossAxisAlignment: pw.CrossAxisAlignment.end,
              children: [
                pw.Expanded(child: signatures(voucher: true)),
                pw.SizedBox(width: 22),
                seal(),
              ],
            ),
            pw.SizedBox(height: 20),
            footer(),
          ],
        ),
      ),
    );

    final filename =
        'Software_${widget.isQuotation ? 'quotation' : 'invoice'}_$_documentNumber.pdf';
    final bytes = await pdf.save();
    if (print) {
      await Printing.layoutPdf(onLayout: (_) async => bytes, name: filename);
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
        'date': _invoiceDate.text,
        'items': _lines
            .map(
              (line) => {
                'description': line.pdfDescription,
                'qty': _amount(line.quantity.text),
                'rate': _amount(line.rate.text),
                'amount': _amount(line.quantity.text) * _amount(line.rate.text),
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
      _lineItems(),
      const SizedBox(height: 20),
      _paymentPlan(),
      const SizedBox(height: 20),
      _termsEditor(),
      const SizedBox(height: 20),
      _card('Invoice note', [
        _field('Note shown below the table', _notes, maxLines: 3),
      ]),
      const SizedBox(height: 30),
    ],
  );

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

  Widget _lineItems() => _card('Software scope & pricing', [
    const Text(
      'Add one project scope, then list its numbered features below. Quantity and rate apply once to the full scope.',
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
    TextButton.icon(
      onPressed: () => setState(() => _lines.add(_SoftwareLine())),
      icon: const Icon(Icons.add_circle_outline),
      label: const Text('Add invoice row'),
    ),
  ]);

  Widget _lineRow(int index) {
    final line = _lines[index];
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Row(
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
          Expanded(
            flex: 4,
            child: Column(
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
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 70,
            child: _field('Qty', line.quantity, numeric: true),
          ),
          const SizedBox(width: 8),
          SizedBox(width: 120, child: _field('Rate', line.rate, numeric: true)),
          IconButton(
            tooltip: 'Remove row',
            onPressed: _lines.length == 1
                ? null
                : () => setState(() {
                    final item = _lines.removeAt(index);
                    item.dispose();
                  }),
            icon: const Icon(Icons.delete_outline, color: Color(0xFFDC2626)),
          ),
        ],
      ),
    );
  }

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
          Container(
            color: accent,
            height: 7,
          ),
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
                            'Chennai, Tamil Nadu - 603203',
                            style: TextStyle(fontSize: 8.5),
                          ),
                          const Text(
                            'godigitalmadras@gmail.com',
                            style: TextStyle(fontSize: 8.5),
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
                      Container(width: 1, height: 28, color: accent.withValues(alpha: .25)),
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
                const SizedBox(height: 3),
                Text(
                  _companyName.text.trim().isEmpty
                      ? (_clientName.text.trim().isEmpty ? 'Client company name' : _clientName.text)
                      : _companyName.text,
                  style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 11),
                ),
                if (_address.text.trim().isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(_address.text, style: const TextStyle(fontSize: 8.5)),
                ],
                const SizedBox(height: 14),
                Table(
                  border: TableBorder.all(color: const Color(0xFF94A3B8)),
                  columnWidths: const {
                    0: FixedColumnWidth(32),
                    1: FlexColumnWidth(4),
                    2: FixedColumnWidth(36),
                    3: FixedColumnWidth(58),
                  },
                  children: [
                    TableRow(
                      decoration: BoxDecoration(color: tint),
                      children: [
                        cell(const Text('S.No'), header: true, align: TextAlign.center),
                        cell(const Text('DESCRIPTION'), header: true, align: TextAlign.center),
                        cell(const Text('QTY'), header: true, align: TextAlign.center),
                        cell(const Text('AMOUNT'), header: true, align: TextAlign.right),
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
                                  style: const TextStyle(fontWeight: FontWeight.w800),
                                ),
                                ...List.generate(
                                  scopePoints.length,
                                  (pointIndex) => Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: Text('${pointIndex + 1}. ${scopePoints[pointIndex]}'),
                                  ),
                                ),
                                if (line.subRows.where((item) => item.text.trim().isNotEmpty).length > 4)
                                  const Padding(
                                    padding: EdgeInsets.only(top: 2),
                                    child: Text('... see full scope in PDF'),
                                  ),
                              ],
                            ),
                          ),
                          cell(
                            Text(line.quantity.text.isEmpty ? '0' : line.quantity.text),
                            align: TextAlign.center,
                          ),
                          cell(
                            Text(_money(_amount(line.quantity.text) * _amount(line.rate.text))),
                            align: TextAlign.right,
                          ),
                        ],
                      );
                    }),
                    TableRow(
                      decoration: const BoxDecoration(color: Color(0xFFF8FAFC)),
                      children: [
                        const SizedBox(),
                        cell(const Text('TOTAL AMOUNT', style: TextStyle(fontWeight: FontWeight.w900)), align: TextAlign.right),
                        const SizedBox(),
                        cell(Text(_money(_subtotal), style: const TextStyle(fontWeight: FontWeight.w900)), align: TextAlign.right),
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
                        ? 'Note: Taxes, if applicable, will be charged extra.'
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
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('BANK ACCOUNT DETAILS', style: TextStyle(fontSize: 9, fontWeight: FontWeight.w900)),
                          SizedBox(height: 4),
                          Text('GO DIGITAL | IDFC FIRST BANK', style: TextStyle(fontSize: 8, fontWeight: FontWeight.w700)),
                          Text('A/C 10075087276 | KILPAUK', style: TextStyle(fontSize: 8)),
                          Text('IFSC: IDFB0080121', style: TextStyle(fontSize: 8)),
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
                  'Office. +91 94449 43094  |  godigitalmadras@gmail.com  |  www.godigital.ind.in',
                  style: const TextStyle(fontSize: 8, fontWeight: FontWeight.w700),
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
              '$brandLabel  |  No.8, Kandaliyamman Koil Street, Maraimalai Nagar, Chengalpattu, Chennai - 603203',
              style: const TextStyle(color: Colors.white, fontSize: 8, fontWeight: FontWeight.w700),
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
      Text(label, style: const TextStyle(fontSize: 8, color: Color(0xFF64748B))),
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
    String rate = '0',
    String quantity = '1',
  }) : description = TextEditingController(text: description),
       rate = TextEditingController(text: rate),
       quantity = TextEditingController(text: quantity),
       subRows = [TextEditingController()];
  final TextEditingController description;
  final TextEditingController rate;
  final TextEditingController quantity;
  final List<TextEditingController> subRows;
  String get pdfDescription {
    final points = subRows
        .map((row) => row.text.trim())
        .where((text) => text.isNotEmpty)
        .toList();
    if (points.isEmpty) return description.text;
    return '${description.text}\n${List.generate(points.length, (index) => '${index + 1}. ${points[index]}').join('\n')}';
  }

  void dispose() {
    description.dispose();
    rate.dispose();
    quantity.dispose();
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
