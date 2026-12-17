import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:godigital_portal/services/authenticated_http.dart' as http;
import 'package:intl/intl.dart';
import '../../layouts/admin_layout.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:path_provider/path_provider.dart';
import '../../services/api_config.dart';
import '../../services/named_pdf_print.dart';
import 'package:provider/provider.dart';
import '../../services/auth_service.dart';

import 'dart:io';
import 'dart:async';

class _QuotationItemRow {
  int? packageId;
  bool isPackageRow;
  final TextEditingController descriptionCtrl;
  final TextEditingController qtyCtrl;
  final TextEditingController rateCtrl;
  final TextEditingController taxCtrl;
  final TextEditingController discountCtrl;
  final TextEditingController paidCtrl;

  _QuotationItemRow({
    this.packageId,
    required this.isPackageRow,
    String description = '',
    String qty = '1',
    String rate = '0.00',
    String tax = '0.00',
    String discount = '0.00',
    String paid = '0.00',
  }) : descriptionCtrl = TextEditingController(text: description),
       qtyCtrl = TextEditingController(text: qty),
       rateCtrl = TextEditingController(text: rate),
       taxCtrl = TextEditingController(text: tax),
       discountCtrl = TextEditingController(text: discount),
       paidCtrl = TextEditingController(text: paid);

  void dispose() {
    descriptionCtrl.dispose();
    qtyCtrl.dispose();
    rateCtrl.dispose();
    taxCtrl.dispose();
    discountCtrl.dispose();
    paidCtrl.dispose();
  }
}

class CreateQuotationScreen extends StatefulWidget {
  final int? quotationId;
  final bool viewOnly;

  const CreateQuotationScreen({
    super.key,
    this.quotationId,
    this.viewOnly = false,
  });

  @override
  State<CreateQuotationScreen> createState() => _CreateQuotationScreenState();
}

class UpperCaseTextFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    return newValue.copyWith(
      text: newValue.text.toUpperCase(),
      selection: newValue.selection,
      composing: newValue.composing,
    );
  }
}

class _CreateQuotationScreenState extends State<CreateQuotationScreen> {
  static String get _baseUrl => ApiConfig.baseUrl;

  final quotationNoController = TextEditingController(text: "Loading...");
  final clientNameController = TextEditingController(text: "");
  final dateController = TextEditingController();
  final expiryController = TextEditingController();
  final discountController = TextEditingController(text: "0.00");

  // Checkboxes for Print inclusion matching Invoice screen
  bool _includeNotes = false;
  bool _includeTerms = false;

  final notesController = TextEditingController(
    text:
        "All the prices mentioned above are:\n"
        "• Excluding GST\n"
        "• Above the price are one month maintenance",
  );

  final termsController = TextEditingController(
    text:
        '• Project development only\n• 50% advance required\n• No refund after approval',
  );

  bool includeGST = true;
  bool agreedToTerms = false;
  bool _isSaving = false;
  bool _isPrinting = false;

  int? _quotationId;
  bool _viewOnly = false;
  bool _loadingExisting = false;
  bool _argsProcessed = false;

  List<Map<String, dynamic>> _clients = [];
  bool _loadingClients = false;
  bool _showClientDropdown = false;
  Timer? _debounce;

  final LayerLink _clientLayerLink = LayerLink();
  OverlayEntry? _clientOverlay;

  List<Map<String, dynamic>> _packages = [];
  bool _loadingPackages = true;

  late List<_QuotationItemRow> _items;

  @override
  void initState() {
    super.initState();
    _items = [_QuotationItemRow(isPackageRow: true)];
    final now = DateTime.now();
    dateController.text = DateFormat('dd/MM/yyyy').format(now);
    expiryController.text = DateFormat(
      'dd/MM/yyyy',
    ).format(now.add(const Duration(days: 5)));
    _fetchPackages();

    _quotationId = widget.quotationId;
    _viewOnly = widget.viewOnly;

    if (_quotationId != null) {
      _loadExistingQuotation(_quotationId!);
    } else {
      _fetchNextQuotationNumber();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_argsProcessed) return;
    _argsProcessed = true;

    if (widget.quotationId == null) {
      final args = ModalRoute.of(context)?.settings.arguments;
      if (args is Map) {
        final id = args['quotationId'];
        final view = args['viewOnly'] == true;
        if (id is int) {
          setState(() {
            _quotationId = id;
            _viewOnly = view;
          });
          _loadExistingQuotation(id);
        }
      }
    }
  }

  Future<void> _searchClients(String query) async {
    if (query.isEmpty) {
      setState(() {
        _clients = [];
      });
      _hideClientOverlay();
      return;
    }

    setState(() => _loadingClients = true);
    try {
      final response = await http.get(
        Uri.parse(
          '$_baseUrl/clients/search/query?query=${Uri.encodeComponent(query)}',
        ),
      );

      if (response.statusCode == 200) {
        final body = jsonDecode(response.body);
        setState(() {
          _clients = List<Map<String, dynamic>>.from(body['data'] ?? []);
          _loadingClients = false;
        });
        if (_clients.isNotEmpty) {
          _showClientOverlay();
        } else {
          _hideClientOverlay();
        }
      } else {
        setState(() => _loadingClients = false);
      }
    } catch (e) {
      setState(() => _loadingClients = false);
    }
  }

  void _onClientSearchChanged(String value) {
    if (_debounce?.isActive ?? false) _debounce!.cancel();

    _debounce = Timer(const Duration(milliseconds: 500), () {
      if (mounted) _searchClients(value);
    });

    setState(() {
      _showClientDropdown = true;
    });
  }

  void _selectClient(Map<String, dynamic> client) {
    clientNameController.text = (client['company_name'] ?? '').toUpperCase();
    _hideClientOverlay();
  }

  void _showClientOverlay() {
    _clientOverlay?.remove();

    _clientOverlay = OverlayEntry(
      builder: (context) => Positioned(
        width: 320,
        child: CompositedTransformFollower(
          link: _clientLayerLink,
          showWhenUnlinked: false,
          offset: const Offset(0, 52),
          child: Material(
            elevation: 12,
            borderRadius: BorderRadius.circular(8),
            child: Container(
              constraints: const BoxConstraints(maxHeight: 220),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: ListView.builder(
                padding: EdgeInsets.zero,
                shrinkWrap: true,
                itemCount: _clients.length,
                itemBuilder: (context, index) {
                  final client = _clients[index];
                  return ListTile(
                    title: Text(client['company_name'] ?? ''),
                    onTap: () {
                      _selectClient(client);
                    },
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );

    Overlay.of(context).insert(_clientOverlay!);
  }

  void _hideClientOverlay() {
    _clientOverlay?.remove();
    _clientOverlay = null;
  }

  Future<void> _loadExistingQuotation(int id) async {
    setState(() => _loadingExisting = true);
    try {
      final response = await http.get(Uri.parse('$_baseUrl/quotations/$id'));
      if (response.statusCode == 200) {
        final body = jsonDecode(response.body);
        final data = body['data'];

        for (final item in _items) {
          item.dispose();
        }

        final List<_QuotationItemRow> loadedItems = [];
        for (final it in (data['items'] as List)) {
          loadedItems.add(
            _QuotationItemRow(
              isPackageRow: it['package_id'] != null,
              packageId: it['package_id'],
              description: it['description'] ?? '',
              qty: (it['qty'] ?? 1).toString(),
              rate:
                  double.tryParse(it['rate'].toString())?.toStringAsFixed(2) ??
                  '0.00',
              tax:
                  double.tryParse(
                    it['tax_percent']?.toString() ?? '0.00',
                  )?.toStringAsFixed(2) ??
                  '0.00',
              discount:
                  double.tryParse(
                    it['discount_amount']?.toString() ?? '0.00',
                  )?.toStringAsFixed(2) ??
                  '0.00',
              paid:
                  double.tryParse(
                    it['paid_amount'].toString(),
                  )?.toStringAsFixed(2) ??
                  '0.00',
            ),
          );
        }

        setState(() {
          quotationNoController.text = data['quotation_no'] ?? '';
          clientNameController.text = (data['client_name'] ?? '').toUpperCase();
          dateController.text = data['quotation_date'] ?? '';
          expiryController.text = data['expiry_date'] ?? '';
          discountController.text =
              double.tryParse(
                data['discount'].toString(),
              )?.toStringAsFixed(2) ??
              '0.00';
          notesController.text = data['notes'] ?? notesController.text;
          termsController.text = data['terms'] ?? termsController.text;
          includeGST = data['include_gst'] == 1 || data['include_gst'] == true;
          _items = loadedItems.isNotEmpty
              ? loadedItems
              : [_QuotationItemRow(isPackageRow: true)];
          _loadingExisting = false;
        });
      } else {
        setState(() => _loadingExisting = false);
      }
    } catch (e) {
      setState(() => _loadingExisting = false);
    }
  }

  Future<void> _selectCalendarDate(
    BuildContext context,
    TextEditingController controller,
  ) async {
    DateTime initialDate = DateTime.now();
    try {
      if (controller.text.isNotEmpty) {
        initialDate = DateFormat('dd/MM/yyyy').parse(controller.text);
      }
    } catch (_) {}

    final DateTime? pickedDate = await showDatePicker(
      context: context,
      initialDate: initialDate,
      firstDate: DateTime(2020),
      lastDate: DateTime(2035),
    );

    if (pickedDate != null) {
      setState(() {
        controller.text = DateFormat('dd/MM/yyyy').format(pickedDate);
      });
    }
  }

  @override
  void dispose() {
    for (final item in _items) {
      item.dispose();
    }
    _clientOverlay?.remove();
    _clientOverlay = null;
    quotationNoController.dispose();
    clientNameController.dispose();
    dateController.dispose();
    expiryController.dispose();
    discountController.dispose();
    notesController.dispose();
    termsController.dispose();
    super.dispose();
  }

  Future<void> _fetchPackages() async {
    try {
      final response = await http.get(Uri.parse('$_baseUrl/packages'));
      if (response.statusCode == 200) {
        final body = jsonDecode(response.body);
        setState(() {
          _packages = List<Map<String, dynamic>>.from(body['data']);
          _loadingPackages = false;
        });
      } else {
        setState(() => _loadingPackages = false);
      }
    } catch (e) {
      setState(() => _loadingPackages = false);
    }
  }

  Future<void> _fetchNextQuotationNumber() async {
    try {
      final authService = Provider.of<AuthService>(context, listen: false);
      final token = authService.token;

      final response = await http.get(
        Uri.parse('$_baseUrl/quotations/next-number'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $token',
        },
      );

      if (response.statusCode == 200) {
        final body = jsonDecode(response.body);
        setState(() {
          quotationNoController.text =
              body['data']['quotationNo'] ?? body['quotationNo'] ?? '';
        });
      } else {
        _setDefaultQuotationNumber();
      }
    } catch (e) {
      _setDefaultQuotationNumber();
    }
  }

  void _setDefaultQuotationNumber() {
    final now = DateTime.now();
    final yyyy = now.year.toString();
    final mm = now.month.toString().padLeft(2, '0');
    final dd = now.day.toString().padLeft(2, '0');
    setState(() {
      quotationNoController.text = 'QT-$yyyy$mm${dd}301';
    });
  }

  double _parseAmount(String text) =>
      double.tryParse(text.replaceAll(',', '')) ?? 0.0;

  String _extractRateFromPrice(String price) {
    final digits = price.replaceAll(RegExp(r'[^0-9.]'), '');
    final value = double.tryParse(digits) ?? 0.0;
    return value.toStringAsFixed(2);
  }

  void _onPackageSelected(_QuotationItemRow row, int packageId) {
    final pkg = _packages.firstWhere(
      (p) => p['id'] == packageId,
      orElse: () => {},
    );
    if (pkg.isEmpty) return;

    final features = (pkg['features'] as List?)?.cast<String>() ?? [];
    final featuresList = features.isNotEmpty ? features.join('\n• ') : '';

    setState(() {
      row.packageId = packageId;
      final packageTitle = pkg['title'] ?? '';
      row.descriptionCtrl.text = featuresList.isEmpty
          ? packageTitle
          : '$packageTitle\n• $featuresList';
      row.rateCtrl.text = _extractRateFromPrice(
        pkg['price']?.toString() ?? '0',
      );
    });
  }

  void _addSection() {
    setState(() {
      _items.add(_QuotationItemRow(isPackageRow: false));
    });
  }

  void _removeRow(int index) {
    if (_items.length <= 1) return;
    setState(() {
      _items[index].dispose();
      _items.removeAt(index);
    });
  }

  double _rowAmount(_QuotationItemRow row) {
    final rate = _parseAmount(row.rateCtrl.text);
    final qty = int.tryParse(row.qtyCtrl.text) ?? 1;
    final taxPct = _parseAmount(row.taxCtrl.text);

    final base = rate * qty;
    final taxAmt = includeGST ? (base * (taxPct / 100)) : 0.0;

    return base + taxAmt;
  }

  double _rowPending(_QuotationItemRow row) {
    final amount = _rowAmount(row);
    final discount = _parseAmount(row.discountCtrl.text);
    final paid = _parseAmount(row.paidCtrl.text);
    final pending = amount - discount - paid;
    return pending < 0 ? 0 : pending;
  }

  Future<bool> _saveQuotation(
    double subtotal,
    double discount,
    double tax,
    double total,
    double paid,
    double balance,
  ) async {
    final authService = Provider.of<AuthService>(context, listen: false);
    final token = authService.token;

    final items = _items
        .map(
          (row) => {
            "packageId": row.packageId,
            "description": row.descriptionCtrl.text.trim(),
            "qty": int.tryParse(row.qtyCtrl.text) ?? 1,
            "rate": _parseAmount(row.rateCtrl.text),
            "tax": _parseAmount(row.taxCtrl.text),
            "discount": _parseAmount(row.discountCtrl.text),
            "amount": _rowAmount(row),
            "paidAmount": _parseAmount(row.paidCtrl.text),
            "pendingAmount": _rowPending(row),
          },
        )
        .toList();

    final payload = {
      "quotationNo": quotationNoController.text,
      "clientName": clientNameController.text,
      "quotationDate": dateController.text,
      "expiryDate": expiryController.text,
      "includeGST": includeGST,
      "discount": discount,
      "notes": notesController.text,
      "terms": termsController.text,
      "subtotal": subtotal,
      "tax": tax,
      "totalAmount": total,
      "paidAmount": paid,
      "balanceAmount": balance,
      "items": items,
    };

    try {
      final isEdit = _quotationId != null;
      final response = isEdit
          ? await http.put(
              Uri.parse('$_baseUrl/quotations/$_quotationId'),
              headers: {
                'Content-Type': 'application/json',
                'Authorization': 'Bearer $token',
              },
              body: jsonEncode(payload),
            )
          : await http.post(
              Uri.parse('$_baseUrl/quotations'),
              headers: {
                'Content-Type': 'application/json',
                'Authorization': 'Bearer $token',
              },
              body: jsonEncode(payload),
            );

      if (response.statusCode == 200 || response.statusCode == 201) {
        try {
          final savedBody = jsonDecode(response.body);
          final savedNo =
              savedBody['data']?['quotationNo'] ??
              savedBody['data']?['quotation_no'];
          if (savedNo != null &&
              savedNo.toString().trim().isNotEmpty &&
              mounted) {
            setState(() {
              quotationNoController.text = savedNo.toString().trim();
            });
          }
        } catch (_) {}
        return true;
      } else {
        final body = jsonDecode(response.body);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(body['message'] ?? 'Failed to save quotation'),
              backgroundColor: Colors.redAccent,
            ),
          );
        }
        return false;
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Cannot connect to server'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
      return false;
    }
  }

  Future<Uint8List?> _generateQuotationPDFBytes(
    double subtotal,
    double discount,
    double total,
    double tax,
    double paid,
    double balance, [
    bool includeSopInPrint = false,
  ]) async {
    try {
      final logoImage = pw.MemoryImage(
        (await rootBundle.load(
          'assets/images/godigital_logo.png',
        )).buffer.asUint8List(),
      );
      final sealImage = pw.MemoryImage(
        (await rootBundle.load(
          'assets/images/office_seal.png',
        )).buffer.asUint8List(),
      );

      final font = await PdfGoogleFonts.notoSansRegular();
      final fontBold = await PdfGoogleFonts.notoSansBold();

      final pdf = pw.Document(
        title: _quotationPdfFileName().replaceFirst(RegExp(r'\.pdf$'), ''),
      );

      const PdfColor blue = PdfColor.fromInt(0xFF015DC2);
      const PdfColor white = PdfColor.fromInt(0xFFFFFFFF);
      const PdfColor grey = PdfColor.fromInt(0xFFF0F0F0);
      const PdfColor black = PdfColor.fromInt(0xFF000000);

      final validItems = _items.where((item) {
        final desc = item.descriptionCtrl.text.trim();
        final qty = item.qtyCtrl.text.trim();
        return desc.isNotEmpty && qty.isNotEmpty;
      }).toList();

      if (validItems.isEmpty) return null;

      final descriptionLineCount = validItems.fold<int>(
        0,
        (count, item) => count + item.descriptionCtrl.text.split('\n').length,
      );
      final supplementaryLineCount =
          (_includeNotes ? notesController.text.split('\n').length + 2 : 0) +
          (_includeTerms ? termsController.text.split('\n').length + 1 : 0);
      final compactLayout = descriptionLineCount + supplementaryLineCount > 14;
      final veryCompactLayout =
          descriptionLineCount + supplementaryLineCount > 22;
      final itemTextSize = veryCompactLayout
          ? 7.5
          : (compactLayout ? 8.5 : 10.0);
      final itemPadding = veryCompactLayout ? 3.0 : (compactLayout ? 4.5 : 8.0);
      final summaryTextSize = compactLayout ? 10.0 : 12.0;
      final supplementaryTextSize = veryCompactLayout
          ? 7.0
          : (compactLayout ? 8.0 : 9.0);
      final sealSize = compactLayout ? 60.0 : 80.0;

      String formatAmount(double value) =>
          NumberFormat('#,##,##0', 'en_IN').format(value.round());

      pw.Widget tableCell(
        String text, {
        bool bold = false,
        pw.Alignment align = pw.Alignment.centerLeft,
        double? fontSize,
      }) {
        return pw.Container(
          padding: pw.EdgeInsets.all(itemPadding),
          alignment: align,
          child: pw.Text(
            text,
            style: pw.TextStyle(
              font: bold ? fontBold : font,
              fontSize: fontSize ?? itemTextSize,
            ),
          ),
        );
      }

      pw.Widget invoiceStyleHeader() => pw.Container(
        height: 35,
        padding: const pw.EdgeInsets.fromLTRB(16, 12, 16, 14),
        child: pw.Row(
          children: [
            pw.Expanded(child: pw.Container(height: 9, color: blue)),
            pw.SizedBox(width: 8),
            pw.Container(width: 10, height: 9, color: blue),
            pw.SizedBox(width: 4),
            pw.Container(width: 10, height: 9, color: blue),
            pw.SizedBox(width: 4),
            pw.Container(width: 10, height: 9, color: blue),
            pw.SizedBox(width: 4),
            pw.Container(width: 20, height: 9, color: blue),
          ],
        ),
      );

      pw.Widget quotationFooter({bool showContact = false}) => pw.Padding(
        padding: const pw.EdgeInsets.fromLTRB(16, 0, 16, 10),
        child: pw.Column(
          mainAxisSize: pw.MainAxisSize.min,
          crossAxisAlignment: pw.CrossAxisAlignment.stretch,
          children: [
            if (showContact)
              pw.Padding(
                padding: const pw.EdgeInsets.fromLTRB(4, 4, 4, 6),
                child: pw.Text(
                  'Office.  +91 94449 43094   |   Email. godigitalmadras@gmail.com   |   Website. www.godigital.ind.in',
                  style: pw.TextStyle(font: fontBold, fontSize: 8.7),
                ),
              ),
            pw.Container(
              color: blue,
              padding: const pw.EdgeInsets.symmetric(
                horizontal: 20,
                vertical: 7,
              ),
              child: pw.Column(
                mainAxisSize: pw.MainAxisSize.min,
                children: [
                  pw.Text(
                    'GO DIGITAL',
                    textAlign: pw.TextAlign.center,
                    style: pw.TextStyle(
                      font: fontBold,
                      fontSize: 10.5,
                      color: white,
                    ),
                  ),
                  pw.SizedBox(height: 2),
                  pw.Text(
                    'No. 14, Udhayasuriyan Nagar, Guduvancheri, Tamil Nadu 603202',
                    textAlign: pw.TextAlign.center,
                    style: pw.TextStyle(
                      font: font,
                      fontSize: 8.5,
                      color: white,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );

      pw.Widget quotationBankDetails() => pw.Padding(
        padding: const pw.EdgeInsets.symmetric(horizontal: 20),
        child: pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Align(
              alignment: pw.Alignment.centerRight,
              child: pw.SizedBox(
                width: sealSize,
                height: sealSize,
                child: pw.Image(sealImage, fit: pw.BoxFit.contain),
              ),
            ),
            pw.Text(
              'BANK ACCOUNT DETAILS',
              style: pw.TextStyle(
                font: fontBold,
                fontSize: compactLayout ? 12 : 15,
                decoration: pw.TextDecoration.underline,
              ),
            ),
            pw.SizedBox(height: 3),
            pw.SizedBox(width: double.infinity, child: pw.FittedBox(fit: pw.BoxFit.fill, child: pw.Text(
              'NAME: GO DIGITAL | BANK: IDFC FIRST BANK | A/C NO: 10075087276 | BRANCH: KILPAUK | IFSC: IDFB0080121',
              style: pw.TextStyle(
                font: fontBold,
                fontSize: compactLayout ? 7.5 : 11.5,
                color: blue,
              ),
            ))),
            pw.SizedBox(height: 3),
            pw.SizedBox(width: double.infinity, child: pw.FittedBox(fit: pw.BoxFit.fill, child: pw.Text(
              'Office: +91 94449 43094 | Email: godigitalmadras@gmail.com | Website: www.godigital.ind.in',
              style: pw.TextStyle(
                font: fontBold,
                fontSize: 10,
              ),
            ))),
          ],
        ),
      );

      pdf.addPage(
        pw.Page(
          pageFormat: PdfPageFormat.a4,
          margin: pw.EdgeInsets.zero,
          build: (pw.Context ctx) {
            return pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.stretch,
              children: [
                invoiceStyleHeader(),

                pw.Expanded(
                  child: pw.Padding(
                    padding: pw.EdgeInsets.fromLTRB(
                      20,
                      compactLayout ? 4 : 10,
                      20,
                      compactLayout ? 4 : 10,
                    ),
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.start,
                      children: [
                        pw.Container(
                          width: 140,
                          height: compactLayout ? 40 : 50,
                          child: pw.Image(logoImage, fit: pw.BoxFit.contain),
                        ),

                        pw.SizedBox(height: compactLayout ? 1 : 3),

                        pw.Container(
                          decoration: pw.BoxDecoration(
                            border: pw.Border.all(color: black, width: 1),
                          ),
                          child: pw.Column(
                            children: [
                              pw.Container(
                                decoration: pw.BoxDecoration(
                                  border: pw.Border(
                                    bottom: pw.BorderSide(
                                      color: black,
                                      width: 1,
                                    ),
                                  ),
                                ),
                                child: pw.Row(
                                  children: [
                                    pw.Expanded(
                                      flex: 2,
                                      child: pw.Container(
                                        padding: const pw.EdgeInsets.all(10),
                                        decoration: pw.BoxDecoration(
                                          border: pw.Border(
                                            right: pw.BorderSide(
                                              color: black,
                                              width: 1,
                                            ),
                                          ),
                                        ),
                                        alignment: pw.Alignment.center,
                                        child: pw.Text(
                                          'GO DIGITAL',
                                          style: pw.TextStyle(
                                            font: fontBold,
                                            fontSize: 11,
                                          ),
                                        ),
                                      ),
                                    ),
                                    pw.Expanded(
                                      flex: 2,
                                      child: pw.Container(
                                        padding: const pw.EdgeInsets.all(8),
                                        decoration: pw.BoxDecoration(
                                          border: pw.Border(
                                            right: pw.BorderSide(
                                              color: black,
                                              width: 1,
                                            ),
                                          ),
                                        ),
                                        child: pw.Column(
                                          crossAxisAlignment:
                                              pw.CrossAxisAlignment.center,
                                          children: [
                                            pw.Text(
                                              'Quotation No.',
                                              style: pw.TextStyle(
                                                font: fontBold,
                                                fontSize: 9,
                                              ),
                                            ),
                                            pw.SizedBox(height: 2),
                                            pw.Text(
                                              quotationNoController.text,
                                              style: pw.TextStyle(
                                                font: font,
                                                fontSize: 10,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    pw.Expanded(
                                      flex: 2,
                                      child: pw.Container(
                                        padding: const pw.EdgeInsets.all(8),
                                        child: pw.Column(
                                          crossAxisAlignment:
                                              pw.CrossAxisAlignment.center,
                                          children: [
                                            pw.Text(
                                              'Quotation Date',
                                              style: pw.TextStyle(
                                                font: fontBold,
                                                fontSize: 9,
                                              ),
                                            ),
                                            pw.SizedBox(height: 2),
                                            pw.Text(
                                              dateController.text,
                                              style: pw.TextStyle(
                                                font: font,
                                                fontSize: 10,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              pw.Container(
                                padding: const pw.EdgeInsets.all(10),
                                alignment: pw.Alignment.centerLeft,
                                child: pw.Column(
                                  crossAxisAlignment:
                                      pw.CrossAxisAlignment.start,
                                  children: [
                                    pw.Text(
                                      'TO',
                                      style: pw.TextStyle(
                                        font: fontBold,
                                        fontSize: 10,
                                      ),
                                    ),
                                    pw.SizedBox(height: 2),
                                    pw.Container(
                                      padding: const pw.EdgeInsets.only(
                                        left: 10,
                                      ),
                                      child: pw.Text(
                                        clientNameController.text,
                                        style: pw.TextStyle(
                                          font: font,
                                          fontSize: 10,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),

                        pw.Table(
                          border: pw.TableBorder.all(color: black, width: 1),
                          defaultVerticalAlignment:
                              pw.TableCellVerticalAlignment.middle,
                          columnWidths: {
                            0: const pw.FixedColumnWidth(40),
                            1: const pw.FlexColumnWidth(2),
                            2: const pw.FixedColumnWidth(40),
                            3: const pw.FixedColumnWidth(60),
                            4: const pw.FixedColumnWidth(65),
                          },
                          children: [
                            pw.TableRow(
                              decoration: pw.BoxDecoration(color: grey),
                              children: [
                                tableCell(
                                  'S.No',
                                  bold: true,
                                  align: pw.Alignment.center,
                                ),
                                tableCell(
                                  'DESCRIPTIONS',
                                  bold: true,
                                  align: pw.Alignment.center,
                                ),
                                tableCell(
                                  'QTY',
                                  bold: true,
                                  align: pw.Alignment.center,
                                ),
                                tableCell(
                                  'RATE',
                                  bold: true,
                                  align: pw.Alignment.center,
                                ),
                                tableCell(
                                  'AMOUNT',
                                  bold: true,
                                  align: pw.Alignment.center,
                                ),
                              ],
                            ),

                            for (int i = 0; i < validItems.length; i++)
                              pw.TableRow(
                                children: [
                                  tableCell(
                                    (i + 1).toString(),
                                    align: pw.Alignment.center,
                                  ),
                                  pw.Container(
                                    padding: pw.EdgeInsets.all(itemPadding),
                                    alignment: pw.Alignment.centerLeft,
                                    child:
                                        validItems[i]
                                            .descriptionCtrl
                                            .text
                                            .isEmpty
                                        ? pw.Text(
                                            '-',
                                            style: pw.TextStyle(
                                              font: font,
                                              fontSize: itemTextSize,
                                            ),
                                          )
                                        : pw.Column(
                                            crossAxisAlignment:
                                                pw.CrossAxisAlignment.start,
                                            children: [
                                              pw.Text(
                                                validItems[i]
                                                    .descriptionCtrl
                                                    .text
                                                    .split('\n')[0],
                                                style: pw.TextStyle(
                                                  font: fontBold,
                                                  fontSize: itemTextSize,
                                                  color: black,
                                                ),
                                              ),
                                              ...validItems[i]
                                                  .descriptionCtrl
                                                  .text
                                                  .split('\n')
                                                  .skip(1)
                                                  .map((line) {
                                                    return pw.Padding(
                                                      padding:
                                                          pw.EdgeInsets.only(
                                                            top: compactLayout
                                                                ? 1
                                                                : 2,
                                                          ),
                                                      child: pw.Text(
                                                        line.trim(),
                                                        style: pw.TextStyle(
                                                          font: font,
                                                          fontSize:
                                                              itemTextSize,
                                                          color: black,
                                                        ),
                                                      ),
                                                    );
                                                  }),
                                            ],
                                          ),
                                  ),
                                  tableCell(
                                    (int.tryParse(validItems[i].qtyCtrl.text) ??
                                            1)
                                        .toString(),
                                    align: pw.Alignment.center,
                                  ),
                                  tableCell(
                                    formatAmount(
                                      _parseAmount(validItems[i].rateCtrl.text),
                                    ),
                                    align: pw.Alignment.center,
                                  ),
                                  tableCell(
                                    formatAmount(_rowAmount(validItems[i])),
                                    align: pw.Alignment.center,
                                  ),
                                ],
                              ),
                          ],
                        ),

                        pw.Table(
                          border: pw.TableBorder.all(color: black, width: 1),
                          columnWidths: {
                            0: const pw.FlexColumnWidth(3),
                            1: const pw.FixedColumnWidth(65),
                          },
                          children: [
                            pw.TableRow(
                              children: [
                                pw.Container(
                                  padding: pw.EdgeInsets.all(
                                    compactLayout ? 3 : 4,
                                  ),
                                  alignment: pw.Alignment.center,
                                  child: pw.Text(
                                    'TOTAL AMOUNT',
                                    style: pw.TextStyle(
                                      font: fontBold,
                                      fontSize: summaryTextSize,
                                    ),
                                  ),
                                ),
                                pw.Container(
                                  padding: pw.EdgeInsets.all(
                                    compactLayout ? 3 : 4,
                                  ),
                                  alignment: pw.Alignment.center,
                                  child: pw.Text(
                                    '₹ ${formatAmount(subtotal)} /-',
                                    style: pw.TextStyle(
                                      font: fontBold,
                                      fontSize: summaryTextSize,
                                    ),
                                  ),
                                ),
                              ],
                            ),

                            if (discount > 0)
                              pw.TableRow(
                                children: [
                                  pw.Container(
                                    padding: pw.EdgeInsets.all(
                                      compactLayout ? 3 : 4,
                                    ),
                                    alignment: pw.Alignment.center,
                                    child: pw.Text(
                                      'DISCOUNT',
                                      style: pw.TextStyle(
                                        font: fontBold,
                                        fontSize: summaryTextSize,
                                      ),
                                    ),
                                  ),
                                  pw.Container(
                                    padding: pw.EdgeInsets.all(
                                      compactLayout ? 3 : 4,
                                    ),
                                    alignment: pw.Alignment.center,
                                    child: pw.Text(
                                      '₹ ${formatAmount(discount)} /-',
                                      style: pw.TextStyle(
                                        font: fontBold,
                                        fontSize: summaryTextSize,
                                      ),
                                    ),
                                  ),
                                ],
                              ),

                            if (tax > 0)
                              pw.TableRow(
                                children: [
                                  pw.Container(
                                    padding: pw.EdgeInsets.all(
                                      compactLayout ? 3 : 4,
                                    ),
                                    alignment: pw.Alignment.center,
                                    child: pw.Text(
                                      'TAX (18% GST)',
                                      style: pw.TextStyle(
                                        font: fontBold,
                                        fontSize: summaryTextSize,
                                      ),
                                    ),
                                  ),
                                  pw.Container(
                                    padding: pw.EdgeInsets.all(
                                      compactLayout ? 3 : 4,
                                    ),
                                    alignment: pw.Alignment.center,
                                    child: pw.Text(
                                      '₹ ${formatAmount(tax)} /-',
                                      style: pw.TextStyle(
                                        font: fontBold,
                                        fontSize: summaryTextSize,
                                      ),
                                    ),
                                  ),
                                ],
                              ),

                            pw.TableRow(
                              children: [
                                pw.Container(
                                  padding: pw.EdgeInsets.all(
                                    compactLayout ? 3 : 4,
                                  ),
                                  alignment: pw.Alignment.center,
                                  child: pw.Text(
                                    'GRAND TOTAL',
                                    style: pw.TextStyle(
                                      font: fontBold,
                                      fontSize: summaryTextSize,
                                    ),
                                  ),
                                ),
                                pw.Container(
                                  padding: pw.EdgeInsets.all(
                                    compactLayout ? 3 : 4,
                                  ),
                                  alignment: pw.Alignment.center,
                                  child: pw.Text(
                                    '₹ ${formatAmount(total)} /-',
                                    style: pw.TextStyle(
                                      font: fontBold,
                                      fontSize: summaryTextSize,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),

                        pw.SizedBox(height: compactLayout ? 4 : 10),

                        if (_includeNotes &&
                            notesController.text.isNotEmpty) ...[
                          pw.Text(
                            'Notes',
                            style: pw.TextStyle(
                              font: fontBold,
                              fontSize: veryCompactLayout ? 6.5 : 8,
                            ),
                          ),
                          pw.SizedBox(height: compactLayout ? 1 : 2),
                          if (expiryController.text.isNotEmpty)
                            pw.Text(
                              'Valid until: ${expiryController.text}',
                              style: pw.TextStyle(
                                font: fontBold,
                                fontSize: supplementaryTextSize,
                                color: blue,
                              ),
                            ),
                          ...notesController.text.split('\n').map((note) {
                            return pw.Padding(
                              padding: pw.EdgeInsets.only(
                                bottom: compactLayout ? 1 : 2,
                              ),
                              child: pw.Text(
                                note.trim().isEmpty ? '' : note.trim(),
                                style: pw.TextStyle(
                                  font: font,
                                  fontSize: supplementaryTextSize,
                                ),
                              ),
                            );
                          }),
                          pw.SizedBox(height: compactLayout ? 3 : 6),
                        ],

                        if (_includeTerms &&
                            termsController.text.isNotEmpty) ...[
                          pw.Text(
                            'Terms & Conditions',
                            style: pw.TextStyle(
                              font: fontBold,
                              fontSize: veryCompactLayout ? 6.5 : 8,
                            ),
                          ),
                          pw.SizedBox(height: compactLayout ? 1 : 2),
                          ...termsController.text.split('\n').map((term) {
                            return pw.Padding(
                              padding: pw.EdgeInsets.only(
                                bottom: compactLayout ? 1 : 2,
                              ),
                              child: pw.Text(
                                term.trim().isEmpty ? '' : term.trim(),
                                style: pw.TextStyle(
                                  font: font,
                                  fontSize: supplementaryTextSize,
                                ),
                              ),
                            );
                          }),
                        ],
                      ],
                    ),
                  ),
                ),

                quotationBankDetails(),
                pw.SizedBox(height: compactLayout ? 2 : 4),
                quotationFooter(),
              ],
            );
          },
        ),
      );

      // Only for Save & Print / Print Quotation: append original two SOP pages.
      // The quotation's existing PDF page(s), layout and calculations are unchanged.
      if (includeSopInPrint) {
        for (final sopAssetPath in <String>[
          'assets/images/quotation_sop_page_1.png',
          'assets/images/quotation_sop_page_2.png',
        ]) {
          final sopBytes = (await rootBundle.load(
            sopAssetPath,
          )).buffer.asUint8List();
          final sopImage = pw.MemoryImage(sopBytes);
          pdf.addPage(
            pw.Page(
              pageFormat: PdfPageFormat.a4,
              margin: pw.EdgeInsets.zero,
              build: (pw.Context context) => pw.Center(
                child: pw.Image(
                  sopImage,
                  width: PdfPageFormat.a4.width,
                  height: PdfPageFormat.a4.height,
                  fit: pw.BoxFit.contain,
                ),
              ),
            ),
          );
        }
      }
      return await pdf.save();
    } catch (e) {
      return null;
    }
  }

  String _quotationPdfFileName() {
    final rawClientName = clientNameController.text.trim();
    final clientName = rawClientName.isEmpty
        ? 'client'
        : rawClientName
              .replaceAll(RegExp(r'[\\/:*?"<>|]+'), ' ')
              .replaceAll(RegExp(r'\s+'), ' ')
              .trim()
              .toLowerCase();

    DateTime documentDate;
    try {
      documentDate = DateFormat('dd/MM/yyyy').parseStrict(dateController.text);
    } catch (_) {
      documentDate = DateTime.tryParse(dateController.text) ?? DateTime.now();
    }

    final monthYear = DateFormat('MMM yyyy').format(documentDate).toLowerCase();
    return '$clientName - quotation - $monthYear.pdf';
  }

  Future<void> _shareQuotationPDF(
    double subtotal,
    double discount,
    double total,
    double tax,
    double paid,
    double balance,
  ) async {
    try {
      final pdfBytes = await _generateQuotationPDFBytes(
        subtotal,
        discount,
        total,
        tax,
        paid,
        balance,
      );
      if (pdfBytes == null || pdfBytes.isEmpty) return;

      final fileName = _quotationPdfFileName();
      try {
        final directory = await getApplicationDocumentsDirectory();
        final file = File('${directory.path}/$fileName');
        await file.writeAsBytes(pdfBytes);

        await Share.shareXFiles(
          [XFile(file.path)],
          text:
              'Please find the quotation attached: ${quotationNoController.text}',
          subject: fileName.replaceAll('.pdf', ''),
        );
        return;
      } catch (_) {}

      await Printing.sharePdf(bytes: pdfBytes, filename: fileName);
    } catch (e) {}
  }

  Future<void> _printQuotation(
    double subtotal,
    double discount,
    double total,
    double tax,
    double paid,
    double balance,
  ) async {
    try {
      final pdfBytes = await _generateQuotationPDFBytes(
        subtotal,
        discount,
        total,
        tax,
        paid,
        balance,
        true,
      );
      if (pdfBytes == null || pdfBytes.isEmpty) return;

      await printNamedPdf(
        onLayout: (PdfPageFormat format) async => pdfBytes,
        name: _quotationPdfFileName(),
        format: PdfPageFormat.a4,
      );
    } catch (e) {}
  }

  void _showSavedSuccessDialog() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 300, maxWidth: 420),
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 56,
                  height: 56,
                  decoration: const BoxDecoration(
                    color: Color(0xFFDCFCE7),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.check_rounded,
                    color: Color(0xFF16A34A),
                    size: 32,
                  ),
                ),
                const SizedBox(height: 16),
                const Text(
                  "Quotation Saved Successfully",
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: Color(0xFF0F172A),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  "${quotationNoController.text} has been saved.",
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 13,
                    color: Color(0xFF64748B),
                  ),
                ),
                const SizedBox(height: 24),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.pop(context);
                      Navigator.pushNamedAndRemoveUntil(
                        context,
                        '/quotations',
                        (route) => false,
                      );
                    },
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF0052CC),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(6),
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      elevation: 0,
                    ),
                    child: const Text(
                      "Go to Quotations",
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    double subtotal = 0;
    double overallPaid = 0;
    double calculatedItemDiscounts = 0;
    double calculatedItemTaxes = 0;

    for (final row in _items) {
      final rate = _parseAmount(row.rateCtrl.text);
      final qty = double.tryParse(row.qtyCtrl.text) ?? 1.0;
      final taxPct = _parseAmount(row.taxCtrl.text);
      double discountAmt = _parseAmount(row.discountCtrl.text);

      final base = rate * qty;
      final itemTax = includeGST ? (base * taxPct / 100) : 0.0;
      final amountBeforeDiscount = base + itemTax;

      if (discountAmt > amountBeforeDiscount) {
        discountAmt = amountBeforeDiscount;
      }

      subtotal += base;
      calculatedItemTaxes += itemTax;
      calculatedItemDiscounts += discountAmt;
      overallPaid += _parseAmount(row.paidCtrl.text);
    }

    final totalAmount = subtotal + calculatedItemTaxes;
    final totalDiscount = calculatedItemDiscounts;
    final taxTotal = calculatedItemTaxes;

    double grandTotal = totalAmount - totalDiscount;
    if (grandTotal < 0) grandTotal = 0;

    double balanceAmount = grandTotal - overallPaid;
    if (balanceAmount < 0) balanceAmount = 0;

    if (_loadingExisting) {
      return AdminLayout(
        pageTitle: "Quotation",
        currentRoute: "/quotations",
        child: const Center(
          child: CircularProgressIndicator(color: Color(0xFF0052CC)),
        ),
      );
    }

    final pageTitle = _viewOnly
        ? "View Quotation"
        : (_quotationId != null ? "Edit Quotation" : "Create Quotation");

    Future<void> saveQuotation() async {
      setState(() => _isSaving = true);
      final ok = await _saveQuotation(
        subtotal,
        0.0,
        taxTotal,
        grandTotal,
        overallPaid,
        balanceAmount,
      );
      if (!mounted) return;
      setState(() => _isSaving = false);
      if (ok) _showSavedSuccessDialog();
    }

    Future<void> saveAndPrint() async {
      setState(() => _isPrinting = true);

      if (_viewOnly) {
        await _printQuotation(
          subtotal,
          totalDiscount,
          grandTotal,
          taxTotal,
          overallPaid,
          balanceAmount,
        );
      } else {
        await _saveQuotation(
          subtotal,
          0.0,
          taxTotal,
          grandTotal,
          overallPaid,
          balanceAmount,
        );
        await _printQuotation(
          subtotal,
          totalDiscount,
          grandTotal,
          taxTotal,
          overallPaid,
          balanceAmount,
        );
      }

      if (mounted) setState(() => _isPrinting = false);
    }

    return AdminLayout(
      pageTitle: pageTitle,
      currentRoute: "/quotations",
      child: LayoutBuilder(
        builder: (context, constraints) {
          final isMobile = constraints.maxWidth < 700;
          final isTablet =
              constraints.maxWidth >= 700 && constraints.maxWidth < 1050;

          return SingleChildScrollView(
            padding: EdgeInsets.only(
              left: isMobile ? 0 : 2,
              right: isMobile ? 0 : 2,
              bottom: 30,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // PAGE HERO (Matched exact Invoice styling & Color)
                Container(
                  width: double.infinity,
                  padding: EdgeInsets.all(isMobile ? 16 : 22),
                  decoration: BoxDecoration(
                    color: const Color(0xFF0052CC),
                    borderRadius: BorderRadius.circular(isMobile ? 18 : 20),
                    boxShadow: [
                      BoxShadow(
                        color: const Color(0xFF0052CC).withValues(alpha: .14),
                        blurRadius: 24,
                        offset: const Offset(0, 9),
                      ),
                    ],
                  ),
                  child: isMobile
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Container(
                                  width: 42,
                                  height: 42,
                                  decoration: BoxDecoration(
                                    color: Colors.white.withValues(alpha: .14),
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: const Icon(
                                    Icons.request_quote_rounded,
                                    color: Colors.white,
                                    size: 22,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        pageTitle.toUpperCase(),
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 17,
                                          fontWeight: FontWeight.w900,
                                        ),
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        _viewOnly
                                            ? "Review quotation details"
                                            : "Create and manage quotation",
                                        style: const TextStyle(
                                          color: Color(0xFFDCE8FF),
                                          fontSize: 11,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 14),
                            Row(
                              children: [
                                Expanded(
                                  child: _heroActionButton(
                                    icon: Icons.arrow_back_rounded,
                                    label: "Back",
                                    onTap: () => Navigator.pop(context),
                                    outlined: true,
                                  ),
                                ),
                                if (!_viewOnly) ...[
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: _heroActionButton(
                                      icon: Icons.save_rounded,
                                      label: _isSaving ? "Saving..." : "Save",
                                      onTap: _isSaving ? null : saveQuotation,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ],
                        )
                      : Row(
                          children: [
                            Container(
                              width: 48,
                              height: 48,
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: .14),
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: const Icon(
                                Icons.request_quote_rounded,
                                color: Colors.white,
                                size: 25,
                              ),
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text(
                                    "QUOTATION CENTER",
                                    style: TextStyle(
                                      color: Color(0xFFBFD5FF),
                                      fontSize: 10,
                                      letterSpacing: 1.2,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    pageTitle,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 22,
                                      fontWeight: FontWeight.w900,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    _viewOnly
                                        ? "Review quotation details and print"
                                        : "Create, update and print professional quotations",
                                    style: const TextStyle(
                                      color: Color(0xFFDCE8FF),
                                      fontSize: 11,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            _heroActionButton(
                              icon: Icons.arrow_back_rounded,
                              label: "Back",
                              onTap: () => Navigator.pop(context),
                              outlined: true,
                            ),
                            if (!_viewOnly) ...[
                              const SizedBox(width: 10),
                              _heroActionButton(
                                icon: Icons.save_rounded,
                                label: _isSaving
                                    ? "Saving..."
                                    : "Save Quotation",
                                onTap: _isSaving ? null : saveQuotation,
                              ),
                            ],
                          ],
                        ),
                ),

                SizedBox(height: isMobile ? 14 : 18),

                // QUOTATION INFORMATION SECTION
                _sectionCard(
                  title: "Quotation Information",
                  icon: Icons.info_outline_rounded,
                  isMobile: isMobile,
                  child: isMobile
                      ? Column(
                          children: [
                            _buildInlineFormInput(
                              "Quotation No",
                              quotationNoController,
                              readOnly: true,
                              fillColor: const Color(0xFFEFF6FF),
                            ),
                            const SizedBox(height: 12),
                            _buildDatePickerFormInput(
                              "Quotation Date",
                              dateController,
                            ),
                            const SizedBox(height: 12),
                            _buildClientNameDropdown(),
                            const SizedBox(height: 12),
                            _buildDatePickerFormInput(
                              "Expire Date",
                              expiryController,
                            ),
                          ],
                        )
                      : Row(
                          children: [
                            Expanded(
                              child: _buildInlineFormInput(
                                "Quotation No",
                                quotationNoController,
                                readOnly: true,
                                fillColor: const Color(0xFFEFF6FF),
                              ),
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: _buildDatePickerFormInput(
                                "Quotation Date",
                                dateController,
                              ),
                            ),
                            const SizedBox(width: 14),
                            Expanded(child: _buildClientNameDropdown()),
                            const SizedBox(width: 14),
                            Expanded(
                              child: _buildDatePickerFormInput(
                                "Expire Date",
                                expiryController,
                              ),
                            ),
                          ],
                        ),
                ),

                const SizedBox(height: 16),

                // LINE ITEMS SECTION
                _sectionCard(
                  title: "Quotation Items",
                  icon: Icons.list_alt_rounded,
                  isMobile: isMobile,
                  trailing: !_viewOnly
                      ? TextButton.icon(
                          onPressed: _addSection,
                          icon: const Icon(
                            Icons.add_rounded,
                            size: 17,
                            color: Color(0xFF0052CC),
                          ),
                          label: const Text(
                            "Add Item",
                            style: TextStyle(
                              color: Color(0xFF0052CC),
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        )
                      : null,
                  child: isMobile
                      ? Column(
                          children: [
                            for (int i = 0; i < _items.length; i++)
                              _buildMobileQuotationItemCard(_items[i], i),
                          ],
                        )
                      : _buildDesktopQuotationItems(),
                ),

                const SizedBox(height: 16),

                // NOTES + TERMS SECTION
                _sectionCard(
                  title: "Additional Information",
                  icon: Icons.notes_rounded,
                  isMobile: isMobile,
                  child: isMobile
                      ? Column(
                          children: [
                            _buildNotesEditor(),
                            const SizedBox(height: 14),
                            _buildTermsEditor(),
                          ],
                        )
                      : Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(child: _buildNotesEditor()),
                            const SizedBox(width: 18),
                            Expanded(child: _buildTermsEditor()),
                          ],
                        ),
                ),

                const SizedBox(height: 16),

                // PAYMENT SUMMARY MATCHED TO INVOICE LAYOUT
                if (isMobile) ...[
                  _buildMobileSummary(
                    subtotal,
                    totalAmount,
                    totalDiscount,
                    taxTotal,
                    grandTotal,
                    overallPaid,
                    balanceAmount,
                    saveAndPrint,
                  ),
                ] else ...[
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Expanded(flex: 5, child: SizedBox.shrink()),
                      const SizedBox(width: 18),
                      Expanded(
                        flex: 4,
                        child: _buildDesktopSummary(
                          subtotal,
                          totalAmount,
                          totalDiscount,
                          taxTotal,
                          grandTotal,
                          overallPaid,
                          balanceAmount,
                          saveAndPrint,
                        ),
                      ),
                    ],
                  ),
                ],

                const SizedBox(height: 18),

                if (isMobile)
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () => Navigator.pop(context),
                            icon: const Icon(Icons.close_rounded, size: 17),
                            label: const Text("Cancel"),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: const Color(0xFF475569),
                              side: const BorderSide(color: Color(0xFFCBD5E1)),
                              padding: const EdgeInsets.symmetric(vertical: 13),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                          ),
                        ),
                        if (!_viewOnly) ...[
                          const SizedBox(width: 8),
                          Expanded(
                            child: ElevatedButton.icon(
                              onPressed: _isSaving ? null : saveQuotation,
                              icon: _isSaving
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.white,
                                      ),
                                    )
                                  : const Icon(Icons.save_rounded, size: 17),
                              label: const Text("Save Quotation"),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFF0052CC),
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(
                                  vertical: 13,
                                ),
                                elevation: 0,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _heroActionButton({
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
    bool outlined = false,
  }) {
    return SizedBox(
      height: 42,
      child: outlined
          ? OutlinedButton.icon(
              onPressed: onTap,
              icon: Icon(icon, size: 16),
              label: Text(label),
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.white,
                side: BorderSide(color: Colors.white.withValues(alpha: .38)),
                backgroundColor: Colors.white.withValues(alpha: .08),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            )
          : ElevatedButton.icon(
              onPressed: onTap,
              icon: Icon(icon, size: 16),
              label: Text(label),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: const Color(0xFF0052CC),
                elevation: 0,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
    );
  }

  Widget _sectionCard({
    required String title,
    required IconData icon,
    required Widget child,
    required bool isMobile,
    Widget? trailing,
  }) {
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(isMobile ? 15 : 16),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: .025),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              isMobile ? 14 : 18,
              isMobile ? 13 : 15,
              isMobile ? 10 : 14,
              isMobile ? 12 : 15,
            ),
            child: Row(
              children: [
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: const Color(0xFFEFF6FF),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Icon(icon, size: 17, color: const Color(0xFF0052CC)),
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: isMobile ? 13 : 14,
                      fontWeight: FontWeight.w900,
                      color: const Color(0xFF0F172A),
                    ),
                  ),
                ),
                ?trailing,
              ],
            ),
          ),
          const Divider(height: 1, color: Color(0xFFF1F5F9)),
          Padding(padding: EdgeInsets.all(isMobile ? 14 : 18), child: child),
        ],
      ),
    );
  }

  Widget _buildDesktopQuotationItems() {
    return Column(
      children: [
        Container(
          height: 42,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: const BoxDecoration(
            color: Color(0xFFF7F9FC),
            borderRadius: BorderRadius.vertical(top: Radius.circular(10)),
          ),
          child: Row(
            children: const [
              SizedBox(width: 34, child: Text("S.No", style: _tableLabelStyle)),
              Expanded(
                flex: 4,
                child: Text("Description", style: _tableLabelStyle),
              ),
              SizedBox(
                width: 78,
                child: Text(
                  "Rate",
                  textAlign: TextAlign.center,
                  style: _tableLabelStyle,
                ),
              ),
              SizedBox(
                width: 52,
                child: Text(
                  "QTY",
                  textAlign: TextAlign.center,
                  style: _tableLabelStyle,
                ),
              ),
              SizedBox(
                width: 62,
                child: Text(
                  "Tax %",
                  textAlign: TextAlign.center,
                  style: _tableLabelStyle,
                ),
              ),
              SizedBox(
                width: 76,
                child: Text(
                  "Discount",
                  textAlign: TextAlign.center,
                  style: _tableLabelStyle,
                ),
              ),
              SizedBox(
                width: 92,
                child: Text(
                  "Amount",
                  textAlign: TextAlign.center,
                  style: _tableLabelStyle,
                ),
              ),
              SizedBox(width: 28),
            ],
          ),
        ),
        for (int i = 0; i < _items.length; i++) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 34,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      (i + 1).toString().padLeft(2, '0'),
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w900,
                        color: Color(0xFF64748B),
                      ),
                    ),
                  ),
                ),
                Expanded(
                  flex: 4,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Column(
                      children: [
                        _buildBeautifulPackageDropdown(_items[i]),
                        const SizedBox(height: 6),
                        _buildDescriptionField(_items[i]),
                      ],
                    ),
                  ),
                ),
                SizedBox(
                  width: 78,
                  child: _buildInnerNumInput(
                    _items[i].rateCtrl,
                    textAlign: TextAlign.center,
                    readOnly: _viewOnly,
                    onChanged: () => setState(() {}),
                  ),
                ),
                const SizedBox(width: 5),
                SizedBox(
                  width: 52,
                  child: _buildInnerNumInput(
                    _items[i].qtyCtrl,
                    textAlign: TextAlign.center,
                    readOnly: _viewOnly,
                    onChanged: () => setState(() {}),
                  ),
                ),
                const SizedBox(width: 5),
                SizedBox(
                  width: 62,
                  child: _buildInnerNumInput(
                    _items[i].taxCtrl,
                    textAlign: TextAlign.center,
                    readOnly: _viewOnly,
                    onChanged: () => setState(() {}),
                  ),
                ),
                const SizedBox(width: 5),
                SizedBox(
                  width: 76,
                  child: _buildInnerNumInput(
                    _items[i].discountCtrl,
                    textAlign: TextAlign.center,
                    readOnly: _viewOnly,
                    onChanged: () => setState(() {}),
                  ),
                ),
                SizedBox(
                  width: 92,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: _amountChip(
                      "₹${_rowAmount(_items[i]).toStringAsFixed(2)}",
                    ),
                  ),
                ),
                SizedBox(
                  width: 28,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: _viewOnly
                        ? const SizedBox.shrink()
                        : IconButton(
                            onPressed: _items.length > 1
                                ? () => _removeRow(i)
                                : null,
                            icon: Icon(
                              Icons.delete_outline_rounded,
                              size: 18,
                              color: _items.length > 1
                                  ? const Color(0xFFDC2626)
                                  : const Color(0xFFCBD5E1),
                            ),
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(),
                            tooltip: "Remove",
                          ),
                  ),
                ),
              ],
            ),
          ),
          if (i < _items.length - 1)
            const Divider(height: 1, color: Color(0xFFF1F5F9)),
        ],
      ],
    );
  }

  Widget _buildMobileQuotationItemCard(_QuotationItemRow row, int index) {
    final amount = _rowAmount(row);

    return Container(
      margin: EdgeInsets.only(bottom: index == _items.length - 1 ? 0 : 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Container(
                width: 28,
                height: 28,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: const Color(0xFFEFF6FF),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  "${index + 1}",
                  style: const TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w900,
                    color: Color(0xFF0052CC),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  row.descriptionCtrl.text.isNotEmpty
                      ? row.descriptionCtrl.text.split('\n').first
                      : "Quotation Item ${index + 1}",
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w900,
                    color: Color(0xFF0F172A),
                  ),
                ),
              ),
              if (!_viewOnly)
                IconButton(
                  onPressed: _items.length > 1 ? () => _removeRow(index) : null,
                  icon: Icon(
                    Icons.delete_outline_rounded,
                    size: 18,
                    color: _items.length > 1
                        ? const Color(0xFFDC2626)
                        : const Color(0xFFCBD5E1),
                  ),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 32,
                    minHeight: 32,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          row.isPackageRow
              ? _buildBeautifulPackageDropdown(row)
              : _buildDescriptionField(row),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: _mobileItemField(
                  "Rate",
                  _buildInnerNumInput(
                    row.rateCtrl,
                    textAlign: TextAlign.center,
                    readOnly: _viewOnly,
                    onChanged: () => setState(() {}),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _mobileItemField(
                  "Qty",
                  _buildInnerNumInput(
                    row.qtyCtrl,
                    textAlign: TextAlign.center,
                    readOnly: _viewOnly,
                    onChanged: () => setState(() {}),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _mobileItemField(
                  "Tax %",
                  _buildInnerNumInput(
                    row.taxCtrl,
                    textAlign: TextAlign.center,
                    readOnly: _viewOnly,
                    onChanged: () => setState(() {}),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: _mobileItemField(
                  "Discount",
                  _buildInnerNumInput(
                    row.discountCtrl,
                    textAlign: TextAlign.center,
                    readOnly: _viewOnly,
                    onChanged: () => setState(() {}),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _mobileValueBox(
                  "Amount",
                  "₹${amount.toStringAsFixed(2)}",
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _mobileItemField(String label, Widget child) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 9,
            fontWeight: FontWeight.w800,
            color: Color(0xFF64748B),
          ),
        ),
        const SizedBox(height: 4),
        child,
      ],
    );
  }

  Widget _mobileValueBox(
    String label,
    String value, {
    Color valueColor = const Color(0xFF0F172A),
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 9,
            fontWeight: FontWeight.w800,
            color: Color(0xFF64748B),
          ),
        ),
        const SizedBox(height: 4),
        Container(
          height: 38,
          width: double.infinity,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: const Color(0xFFCBD5E1)),
          ),
          child: Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w900,
              color: valueColor,
            ),
          ),
        ),
      ],
    );
  }

  Widget _amountChip(String text, {Color color = const Color(0xFF0F172A)}) {
    return Text(
      text,
      textAlign: TextAlign.center,
      style: TextStyle(
        fontSize: 10.5,
        fontWeight: FontWeight.w900,
        color: color,
      ),
    );
  }

  Widget _buildNotesEditor() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _toggleTitle(
          "Notes",
          Icons.sticky_note_2_outlined,
          _includeNotes,
          (value) => setState(() => _includeNotes = value),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: notesController,
          maxLines: 4,
          readOnly: _viewOnly,
          style: const TextStyle(fontSize: 11, color: Color(0xFF334155)),
          decoration: InputDecoration(
            hintText: "Add internal notes...",
            hintStyle: const TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
            filled: true,
            fillColor: const Color(0xFFF8FAFC),
            contentPadding: const EdgeInsets.all(11),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: Color(0xFF0052CC)),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTermsEditor() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _toggleTitle(
          "Terms & Conditions",
          Icons.gavel_outlined,
          _includeTerms,
          (value) => setState(() => _includeTerms = value),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: termsController,
          maxLines: 4,
          readOnly: _viewOnly,
          style: const TextStyle(fontSize: 11, color: Color(0xFF334155)),
          decoration: InputDecoration(
            hintText: "Enter terms & conditions...",
            hintStyle: const TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
            filled: true,
            fillColor: const Color(0xFFF8FAFC),
            contentPadding: const EdgeInsets.all(11),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: Color(0xFF0052CC)),
            ),
          ),
        ),
      ],
    );
  }

  Widget _toggleTitle(
    String label,
    IconData icon,
    bool value,
    ValueChanged<bool> onChanged,
  ) {
    return Row(
      children: [
        Checkbox(
          value: value,
          activeColor: const Color(0xFF0052CC),
          onChanged: _viewOnly ? null : (v) => onChanged(v ?? false),
          visualDensity: VisualDensity.compact,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        Icon(icon, size: 16, color: const Color(0xFF0052CC)),
        const SizedBox(width: 7),
        Expanded(
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w800,
              color: Color(0xFF475569),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDesktopSummary(
    double subtotal,
    double totalAmount,
    double totalDiscount,
    double taxTotal,
    double grandTotal,
    double overallPaid,
    double balanceAmount,
    VoidCallback saveAndPrint,
  ) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: .025),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        children: [
          _summaryHeader(),
          const SizedBox(height: 16),
          _buildSummaryLineItem("Subtotal", "₹${subtotal.toStringAsFixed(2)}"),
          const SizedBox(height: 11),
          _buildSummaryLineItem(
            "Total Amount",
            "₹${totalAmount.toStringAsFixed(2)}",
          ),
          const SizedBox(height: 11),
          _buildSummaryLineItem(
            "Discount Total",
            "₹${totalDiscount.toStringAsFixed(2)}",
            textColor: const Color(0xFFDC2626),
          ),
          const SizedBox(height: 11),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                "Include 18% GST",
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: Color(0xFF475569),
                ),
              ),
              Switch(
                value: includeGST,
                activeThumbColor: const Color(0xFF0052CC),
                onChanged: _viewOnly
                    ? null
                    : (val) => setState(() => includeGST = val),
              ),
            ],
          ),
          const SizedBox(height: 11),
          _buildSummaryLineItem(
            "Tax Total (GST)",
            "₹${taxTotal.toStringAsFixed(2)}",
          ),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 13),
            child: Divider(height: 1),
          ),
          _buildSummaryLineItem(
            "Grand Total",
            "₹${grandTotal.toStringAsFixed(2)}",
            isBold: true,
            textColor: const Color(0xFF0052CC),
          ),
          const SizedBox(height: 18),
          _savePrintButton(saveAndPrint),
          const SizedBox(height: 10),
          _sharePdfButton(
            subtotal,
            totalDiscount,
            grandTotal,
            taxTotal,
            overallPaid,
            balanceAmount,
          ),
        ],
      ),
    );
  }

  Widget _buildMobileSummary(
    double subtotal,
    double totalAmount,
    double totalDiscount,
    double taxTotal,
    double grandTotal,
    double overallPaid,
    double balanceAmount,
    VoidCallback saveAndPrint,
  ) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: .025),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        children: [
          _summaryHeader(),
          const SizedBox(height: 14),
          _mobileSummaryTile(
            "Subtotal",
            "₹${subtotal.toStringAsFixed(2)}",
            Icons.calculate_outlined,
          ),
          _mobileSummaryTile(
            "Tax / GST",
            "₹${taxTotal.toStringAsFixed(2)}",
            Icons.percent_rounded,
          ),
          _mobileSummaryTile(
            "Discount",
            "₹${totalDiscount.toStringAsFixed(2)}",
            Icons.discount_outlined,
            valueColor: const Color(0xFFDC2626),
          ),
          _mobileSummaryTile(
            "Total Amount",
            "₹${totalAmount.toStringAsFixed(2)}",
            Icons.receipt_long_outlined,
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                "Include 18% GST",
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF64748B),
                ),
              ),
              Switch(
                value: includeGST,
                activeThumbColor: const Color(0xFF0052CC),
                onChanged: _viewOnly
                    ? null
                    : (val) => setState(() => includeGST = val),
              ),
            ],
          ),
          Container(
            margin: const EdgeInsets.only(top: 5, bottom: 8),
            padding: const EdgeInsets.all(13),
            decoration: BoxDecoration(
              color: const Color(0xFFEFF6FF),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFBFDBFE)),
            ),
            child: Column(
              children: [
                _buildSummaryLineItem(
                  "Grand Total",
                  "₹${grandTotal.toStringAsFixed(2)}",
                  isBold: true,
                  textColor: const Color(0xFF0052CC),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          _savePrintButton(saveAndPrint),
          const SizedBox(height: 8),
          _sharePdfButton(
            subtotal,
            totalDiscount,
            grandTotal,
            taxTotal,
            overallPaid,
            balanceAmount,
          ),
        ],
      ),
    );
  }

  Widget _summaryHeader() {
    return Row(
      children: [
        Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: const Color(0xFFEFF6FF),
            borderRadius: BorderRadius.circular(9),
          ),
          child: const Icon(
            Icons.payments_outlined,
            size: 18,
            color: Color(0xFF0052CC),
          ),
        ),
        const SizedBox(width: 9),
        const Expanded(
          child: Text(
            "Payment Summary",
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w900,
              color: Color(0xFF0F172A),
            ),
          ),
        ),
      ],
    );
  }

  Widget _mobileSummaryTile(
    String label,
    String value,
    IconData icon, {
    Color valueColor = const Color(0xFF334155),
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: Row(
        children: [
          Icon(icon, size: 15, color: const Color(0xFF64748B)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: Color(0xFF64748B),
              ),
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w800,
              color: valueColor,
            ),
          ),
        ],
      ),
    );
  }

  Widget _savePrintButton(VoidCallback onPressed) {
    return SizedBox(
      width: double.infinity,
      height: 46,
      child: ElevatedButton.icon(
        onPressed: _isPrinting ? null : onPressed,
        icon: _isPrinting
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              )
            : const Icon(Icons.print_rounded, size: 18),
        label: Text(
          _viewOnly ? "Print Quotation" : "Save & Print Quotation",
          style: const TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.w900,
            fontSize: 12,
          ),
        ),
        style: ElevatedButton.styleFrom(
          backgroundColor: const Color(0xFF0052CC),
          foregroundColor: Colors.white,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
      ),
    );
  }

  Widget _sharePdfButton(
    double subtotal,
    double discount,
    double total,
    double tax,
    double paid,
    double balance,
  ) {
    return SizedBox(
      width: double.infinity,
      height: 44,
      child: OutlinedButton.icon(
        onPressed: () =>
            _shareQuotationPDF(subtotal, discount, total, tax, paid, balance),
        icon: const Icon(
          Icons.share_outlined,
          size: 17,
          color: Color(0xFF0052CC),
        ),
        label: const Text(
          "Share as PDF",
          style: TextStyle(
            color: Color(0xFF0052CC),
            fontWeight: FontWeight.w800,
            fontSize: 12,
          ),
        ),
        style: OutlinedButton.styleFrom(
          side: const BorderSide(color: Color(0xFF93C5FD)),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
      ),
    );
  }

  Widget _buildBeautifulPackageDropdown(_QuotationItemRow row) {
    final validValue = _packages.any((p) => p['id'] == row.packageId)
        ? row.packageId
        : null;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: Container(
        height: 38,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          border: Border.all(color: const Color(0xFFCBD5E1)),
          borderRadius: BorderRadius.circular(4),
        ),
        child: DropdownButtonHideUnderline(
          child: DropdownButton<int>(
            value: validValue,
            isExpanded: true,
            hint: const Text(
              "Select Package",
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
            items: _packages.map((pkg) {
              return DropdownMenuItem<int>(
                value: pkg['id'] as int,
                child: Text(
                  pkg['title'] ?? '',
                  style: const TextStyle(fontSize: 12),
                ),
              );
            }).toList(),
            onChanged: (val) {
              if (val != null) {
                _onPackageSelected(row, val);
              }
            },
          ),
        ),
      ),
    );
  }

  Widget _buildClientNameDropdown() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          "Client Name",
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: Color(0xFF475569),
          ),
        ),
        const SizedBox(height: 6),
        CompositedTransformTarget(
          link: _clientLayerLink,
          child: SizedBox(
            height: 38,
            child: TextField(
              controller: clientNameController,
              inputFormatters: [UpperCaseTextFormatter()],
              onChanged: _onClientSearchChanged,
              decoration: InputDecoration(
                hintText: "Search client...",
                suffixIcon: _loadingClients
                    ? const Padding(
                        padding: EdgeInsets.all(10),
                        child: SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    : const Icon(Icons.arrow_drop_down),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDatePickerFormInput(
    String label,
    TextEditingController controller,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: Color(0xFF475569),
          ),
        ),
        const SizedBox(height: 6),
        SizedBox(
          height: 38,
          child: TextField(
            controller: controller,
            readOnly: true,
            onTap: () => _selectCalendarDate(context, controller),
            style: const TextStyle(fontSize: 12),
            decoration: InputDecoration(
              suffixIcon: const Icon(Icons.calendar_today_rounded, size: 14),
              contentPadding: const EdgeInsets.symmetric(horizontal: 10),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildInlineFormInput(
    String label,
    TextEditingController controller, {
    bool readOnly = false,
    Color? fillColor,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: Color(0xFF475569),
          ),
        ),
        const SizedBox(height: 6),
        SizedBox(
          height: 38,
          child: TextField(
            controller: controller,
            readOnly: readOnly,
            style: const TextStyle(fontSize: 12),
            decoration: InputDecoration(
              filled: fillColor != null,
              fillColor: fillColor,
              contentPadding: const EdgeInsets.symmetric(horizontal: 10),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDescriptionField(_QuotationItemRow row) {
    return SizedBox(
      child: TextField(
        controller: row.descriptionCtrl,
        maxLines: null,
        keyboardType: TextInputType.multiline,
        style: const TextStyle(fontSize: 12),
        decoration: InputDecoration(
          hintText: "Description",
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 8,
            vertical: 8,
          ),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(4)),
        ),
      ),
    );
  }

  Widget _buildInnerNumInput(
    TextEditingController controller, {
    required TextAlign textAlign,
    VoidCallback? onChanged,
    bool readOnly = false,
  }) {
    return SizedBox(
      height: 38,
      child: TextField(
        controller: controller,
        readOnly: readOnly,
        textAlign: textAlign,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        onChanged: (_) => onChanged?.call(),
        style: const TextStyle(fontSize: 12),
        decoration: InputDecoration(
          contentPadding: const EdgeInsets.symmetric(horizontal: 8),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(4)),
        ),
      ),
    );
  }

  Widget _buildSummaryLineItem(
    String label,
    String value, {
    bool isBold = false,
    Color? textColor,
  }) {
    final style = TextStyle(
      fontSize: isBold ? 14 : 13,
      fontWeight: isBold ? FontWeight.bold : FontWeight.w500,
      color:
          textColor ??
          (isBold ? const Color(0xFF0F172A) : const Color(0xFF475569)),
    );
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(label, style: style),
        Text(value, style: style),
      ],
    );
  }

  static const TextStyle _tableLabelStyle = TextStyle(
    fontSize: 11,
    fontWeight: FontWeight.bold,
    color: Color(0xFF475569),
  );
}
