import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:godigital_portal/services/authenticated_http.dart' as http;
import 'package:godigital_portal/services/api_config.dart';
import 'package:godigital_portal/services/auth_service.dart';
import 'package:provider/provider.dart';
import '../../layouts/admin_layout.dart';
import 'software_invoice_screen.dart';

class SoftwarePaymentsHub extends StatefulWidget {
  const SoftwarePaymentsHub({super.key, this.initialPage = 'home'});
  final String initialPage;
  @override
  State<SoftwarePaymentsHub> createState() => _SoftwarePaymentsHubState();
}

class _SoftwarePaymentsHubState extends State<SoftwarePaymentsHub> {
  String _page = 'home';
  bool _loading = true;
  List<Map<String, dynamic>> _quotations = [];
  List<Map<String, dynamic>> _invoices = [];
  String _brandFilter = 'ALL';
  final Set<String> _expanded = {};
  static const _goDigitalLogo = 'assets/branding/software/godigital_logo.jpeg';
  static const _zodoooLogo = 'assets/branding/software/zodooo_logo.jpg';
  @override
  void initState() {
    super.initState();
    _page = widget.initialPage;
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final token = Provider.of<AuthService>(context, listen: false).token;
      final headers = {'Authorization': 'Bearer $token'};
      final results = await Future.wait([
        http.get(
          Uri.parse('${ApiConfig.baseUrl}/software-payments/quotations'),
          headers: headers,
        ),
        http.get(
          Uri.parse('${ApiConfig.baseUrl}/software-payments/invoices'),
          headers: headers,
        ),
      ]);
      if (!mounted) return;
      setState(() {
        _quotations = _rows(results[0].body);
        _invoices = _rows(results[1].body);
        if (_quotations.isNotEmpty && _expanded.isEmpty) {
          _expanded.add('q-${_quotations.first['id']}');
        }
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  List<Map<String, dynamic>> _rows(String body) {
    try {
      final value = jsonDecode(body);
      return List<Map<String, dynamic>>.from(value['data'] ?? []);
    } catch (_) {
      return [];
    }
  }

  Future<void> _convert(Map<String, dynamic> quotation) async {
    final token = Provider.of<AuthService>(context, listen: false).token;
    final response = await http.post(
      Uri.parse(
        '${ApiConfig.baseUrl}/software-payments/quotations/${quotation['id']}/convert',
      ),
      headers: {
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({'paymentTerms': []}),
    );
    if (!mounted) return;
    final body = jsonDecode(response.body);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          response.statusCode < 300
              ? 'Software invoice ${body['data']['number']} created.'
              : (body['message'] ?? 'Could not convert quotation.'),
        ),
      ),
    );
    if (response.statusCode < 300) {
      final created = Map<String, dynamic>.from(quotation)
        ..['id'] = body['data']['id']
        ..['invoice_no'] = body['data']['number']
        ..['invoice_date'] = DateFormat('dd/MM/yyyy').format(DateTime.now())
        ..['status'] = 'DRAFT';
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) =>
              SoftwareInvoiceScreen(isQuotation: false, document: created),
        ),
      );
      if (!mounted) return;
      setState(() => _page = 'invoices');
      _load();
    }
  }

  Future<void> _delete(Map<String, dynamic> row, bool quotation) async {
    final type = quotation ? 'quotation' : 'invoice';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete $type?'),
        content: const Text('This document will be permanently removed.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final token = Provider.of<AuthService>(context, listen: false).token;
    final response = await http.delete(
      Uri.parse(
        '${ApiConfig.baseUrl}/software-payments/${quotation ? 'quotations' : 'invoices'}/${row['id']}',
      ),
      headers: {'Authorization': 'Bearer $token'},
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          response.statusCode < 300
              ? '${type[0].toUpperCase()}${type.substring(1)} deleted.'
              : 'Could not delete $type.',
        ),
      ),
    );
    if (response.statusCode < 300) _load();
  }

  void _view(Map<String, dynamic> row, bool quotation) {
    _openDocument(row, quotation, true);
  }

  void _openDocument(
    Map<String, dynamic> row,
    bool quotation,
    bool readOnly, {
    bool downloadOnOpen = false,
  }) => Navigator.push(
    context,
    MaterialPageRoute(
      builder: (_) => SoftwareInvoiceScreen(
        isQuotation: quotation,
        document: row,
        readOnly: readOnly,
        downloadOnOpen: downloadOnOpen,
      ),
    ),
  );

  List<String> _scopeItems(dynamic raw) {
    try {
      final decoded = jsonDecode(raw?.toString() ?? '[]');
      if (decoded is! List) return [];
      return decoded
          .whereType<Map>()
          .map((item) => item['description']?.toString().trim() ?? '')
          .where((description) => description.isNotEmpty)
          .toList();
    } catch (_) {
      return [];
    }
  }

  void _go(String page) {
    setState(() => _page = page);
    if (page.endsWith('history')) _load();
  }

  @override
  Widget build(BuildContext context) => AdminLayout(
    pageTitle: 'Software Payments',
    currentRoute: '/software-invoices',
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_page != 'home') ...[
            TextButton.icon(
              onPressed: () => _go('home'),
              icon: const Icon(Icons.arrow_back_rounded),
              label: const Text('Back to overview'),
            ),
            const SizedBox(height: 8),
          ],
          _nav(),
          const SizedBox(height: 22),
          if (_page == 'home')
            _home()
          else
            _history(_page == 'quotation-history'),
        ],
      ),
    ),
  );
  Widget _nav() => Wrap(
    spacing: 10,
    runSpacing: 10,
    children: [
      _navButton('Overview', Icons.dashboard_outlined, 'home'),
      _navButton(
        'Quotation History',
        Icons.history_edu_outlined,
        'quotation-history',
      ),
      _routeButton(
        'Add Quotation',
        Icons.note_add_outlined,
        '/software-quotation-new',
      ),
      _navButton(
        'Invoice History',
        Icons.receipt_long_outlined,
        'invoice-history',
      ),
      _routeButton(
        'Add Invoice',
        Icons.add_card_outlined,
        '/software-invoice-new',
      ),
    ],
  );
  Widget _navButton(
    String text,
    IconData icon,
    String page,
  ) => OutlinedButton.icon(
    onPressed: () => _go(page),
    icon: Icon(icon),
    label: Text(text),
    style: OutlinedButton.styleFrom(
      foregroundColor: _page == page ? Colors.white : const Color(0xFF0755A6),
      backgroundColor: _page == page ? const Color(0xFF0755A6) : Colors.white,
      side: BorderSide(
        color: _page == page
            ? const Color(0xFF0755A6)
            : const Color(0xFFD5E2F1),
      ),
      shape: const StadiumBorder(),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
    ),
  );
  Widget _routeButton(String text, IconData icon, String route) =>
      ElevatedButton.icon(
        onPressed: () => Navigator.pushNamed(context, route),
        icon: Icon(icon),
        label: Text(text),
        style: ElevatedButton.styleFrom(
          backgroundColor: const Color(0xFF0755A6),
          foregroundColor: Colors.white,
          shape: const StadiumBorder(),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          textStyle: const TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
          ),
        ),
      );
  Widget _home() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _salesHero(),
      const SizedBox(height: 20),
      _companyFilter(),
      const SizedBox(height: 16),
      LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth >= 1000
              ? (constraints.maxWidth - 36) / 3
              : constraints.maxWidth >= 680
              ? (constraints.maxWidth - 18) / 2
              : constraints.maxWidth;
          return Wrap(
            spacing: 18,
            runSpacing: 16,
            children: [
              _metric(
                'Software quotations',
                _filtered(_quotations).length,
                Icons.description_outlined,
                const [Color(0xFFF6FAFF), Color(0xFFE1F0FF)],
                const Color(0xFF0755A6),
                width,
              ),
              _metric(
                'Software invoices',
                _filtered(_invoices).length,
                Icons.receipt_long_outlined,
                const [Color(0xFFFCFAFF), Color(0xFFF0E9FF)],
                const Color(0xFF7C3AED),
                width,
              ),
              _metric(
                'Converted',
                _filtered(
                  _quotations,
                ).where((e) => e['status'] == 'CONVERTED').length,
                Icons.link_rounded,
                const [Color(0xFFF7FFFA), Color(0xFFDDFBE9)],
                const Color(0xFF16A34A),
                width,
              ),
            ],
          );
        },
      ),
      const SizedBox(height: 28),
      _history(true),
    ],
  );

  Widget _salesHero() => Container(
    width: double.infinity,
    height: 100,
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      gradient: const LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
        colors: [Color(0xFF082B69), Color(0xFF0757C6), Color(0xFF0877E9)],
      ),
      borderRadius: BorderRadius.circular(16),
      boxShadow: [
        BoxShadow(
          color: const Color(0xFF0757C6).withValues(alpha: .18),
          blurRadius: 18,
          offset: const Offset(0, 7),
        ),
      ],
    ),
    child: Stack(
      children: [
        Positioned(
          right: 350,
          top: -82,
          child: Transform.rotate(
            angle: -.46,
            child: Container(
              width: 310,
              height: 185,
              decoration: BoxDecoration(
                border: Border.all(
                  color: Colors.white.withValues(alpha: .13),
                  width: 1.2,
                ),
                borderRadius: BorderRadius.circular(80),
              ),
            ),
          ),
        ),
        Positioned(
          right: -44,
          bottom: -88,
          child: Container(
            width: 230,
            height: 160,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: .06),
              borderRadius: BorderRadius.circular(120),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 27, vertical: 20),
          child: Row(
            children: [
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Software sales workspace',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 25,
                        height: 1,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    SizedBox(height: 8),
                    Text(
                      'Create, track and convert company-branded quotations and invoices in one workspace.',
                      style: TextStyle(
                        color: Color(0xFFE2F0FF),
                        fontSize: 12.5,
                      ),
                    ),
                  ],
                ),
              ),
              _heroBrand(_goDigitalLogo, 'GoDigital'),
              const SizedBox(width: 14),
              Container(width: 1, height: 40, color: Colors.white54),
              const SizedBox(width: 14),
              _heroBrand(_zodoooLogo, 'Zodooo', purple: true),
            ],
          ),
        ),
      ],
    ),
  );
  Widget _heroBrand(String asset, String name, {bool purple = false}) =>
      Container(
        height: 52,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: purple ? const Color(0xFF7C3AED) : Colors.white,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: Image.asset(
                asset,
                width: 30,
                height: 30,
                fit: BoxFit.contain,
              ),
            ),
            const SizedBox(width: 7),
            Text(
              name,
              style: TextStyle(
                color: purple ? Colors.white : const Color(0xFF0755A6),
                fontWeight: FontWeight.w800,
              ),
            ),
          ],
        ),
      );
  Widget _metric(
    String label,
    int count,
    IconData icon,
    List<Color> colors,
    Color accent,
    double width,
  ) => Container(
    width: width,
    height: 92,
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      gradient: LinearGradient(colors: colors),
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: accent.withValues(alpha: .20)),
    ),
    child: Stack(
      children: [
        Positioned(
          right: -26,
          bottom: -42,
          child: Container(
            width: 150,
            height: 88,
            decoration: BoxDecoration(
              color: accent.withValues(alpha: .10),
              borderRadius: BorderRadius.circular(80),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 15),
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: .74),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Icon(icon, color: accent, size: 22),
              ),
              const SizedBox(width: 16),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '$count',
                    style: const TextStyle(
                      color: Color(0xFF13213C),
                      fontSize: 28,
                      height: 1,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                  const SizedBox(height: 7),
                  Text(
                    label,
                    style: const TextStyle(
                      color: Color(0xFF31415F),
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    ),
  );
  List<Map<String, dynamic>> _filtered(List<Map<String, dynamic>> rows) =>
      _brandFilter == 'ALL'
      ? rows
      : rows
            .where((row) => (row['brand_code'] ?? 'GODIGITAL') == _brandFilter)
            .toList();

  Widget _companyFilter() => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
    decoration: BoxDecoration(
      color: const Color(0xFFF0F6FF),
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: const Color(0xFFC9DDFC)),
    ),
    child: Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 2),
          child: Text(
            'Company',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: Color(0xFF34435C),
            ),
          ),
        ),
        _filterChip('All software', 'ALL', Icons.apps_rounded),
        _filterChip('GoDigital', 'GODIGITAL', Icons.developer_mode_rounded),
        _filterChip('Zodooo', 'ZODOO', Icons.auto_awesome_rounded),
      ],
    ),
  );

  Widget _filterChip(String label, String value, IconData icon) {
    final selected = _brandFilter == value;
    final color = value == 'ZODOO'
        ? const Color(0xFF7135DF)
        : const Color(0xFF0755A6);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => setState(() => _brandFilter = value),
        borderRadius: BorderRadius.circular(7),
        child: Container(
          height: 31,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: selected ? color : Colors.white,
            borderRadius: BorderRadius.circular(7),
            border: Border.all(
              color: selected ? color : color.withValues(alpha: .80),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                selected ? Icons.check_circle_rounded : icon,
                size: 16,
                color: selected ? Colors.white : color,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  color: selected ? Colors.white : color,
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _history(bool quotations) {
    final rows = _filtered(quotations ? _quotations : _invoices);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                quotations
                    ? 'Software quotation history'
                    : 'Software invoice history',
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: 'Refresh history',
                onPressed: _load,
                icon: const Icon(Icons.refresh_rounded),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (_loading)
            const Center(
              child: Padding(
                padding: EdgeInsets.all(30),
                child: CircularProgressIndicator(),
              ),
            )
          else if (rows.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'No software documents yet. Use the add button above to create one.',
              ),
            )
          else
            ...rows.map((row) => _documentRow(row, quotations)),
        ],
      ),
    );
  }

  Widget _documentRow(Map<String, dynamic> row, bool quotation) {
    final isZodoo = row['brand_code'] == 'ZODOO';
    final brand = isZodoo ? 'Zodooo' : 'GoDigital';
    final number = (quotation ? row['quotation_no'] : row['invoice_no'])
        .toString();
    final date =
        (quotation ? row['quotation_date'] : row['invoice_date'])?.toString() ??
        '';
    final amount = row['total_amount']?.toString() ?? '0.00';
    final status = (row['status'] ?? 'DRAFT').toString();
    final scopeItems = _scopeItems(row['items']);
    final key = '${quotation ? 'q' : 'i'}-${row['id']}';
    final isOpen = _expanded.contains(key);
    final logo = Container(
      width: 184,
      height: 130,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: isZodoo
              ? const [Color(0xFFF5F0FF), Colors.white]
              : const [Color(0xFFEAF4FF), Colors.white],
        ),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isZodoo ? const Color(0xFFE2D5FF) : const Color(0xFFD9E9FA),
        ),
      ),
      child: Image.asset(
        isZodoo ? _zodoooLogo : _goDigitalLogo,
        fit: BoxFit.contain,
      ),
    );
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _detail('Client', row['client_name']),
        _detail('Company', brand),
        _detail(quotation ? 'Quotation no.' : 'Invoice no.', number),
        _detail('Status', status),
        _detail('Amount', '₹$amount'),
        _detail('Date', date),
      ],
    );
    final scope = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(
              Icons.layers_outlined,
              size: 19,
              color: Color(0xFF0755A6),
            ),
            const SizedBox(width: 8),
            Text(
              'Scope (${scopeItems.length})',
              style: const TextStyle(
                fontWeight: FontWeight.w800,
                color: Color(0xFF0755A6),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (scopeItems.isEmpty)
          const Text(
            'No scope details available.',
            style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
          )
        else
          ...scopeItems.indexed.map(
            (entry) => Padding(
              padding: const EdgeInsets.only(bottom: 7),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 20,
                    height: 20,
                    alignment: Alignment.center,
                    decoration: const BoxDecoration(
                      color: Color(0xFFDCEEFF),
                      shape: BoxShape.circle,
                    ),
                    child: Text(
                      '${entry.$1 + 1}',
                      style: const TextStyle(
                        color: Color(0xFF0755A6),
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      entry.$2,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFF334155),
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
    final actions = LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        return Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (quotation)
              SizedBox(
                width: width,
                child: FilledButton.icon(
                  onPressed: () => _convert(row),
                  icon: Icon(
                    status.toUpperCase() == 'CONVERTED'
                        ? Icons.receipt_long_outlined
                        : Icons.swap_horiz_rounded,
                    size: 17,
                  ),
                  label: Text(
                    status.toUpperCase() == 'CONVERTED'
                        ? 'Open linked invoice'
                        : 'Convert to invoice',
                  ),
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF6D28D9),
                    foregroundColor: Colors.white,
                  ),
                ),
              ),
            SizedBox(
              width: width,
              child: FilledButton.icon(
                onPressed: () => _view(row, quotation),
                icon: const Icon(Icons.visibility_outlined, size: 17),
                label: const Text('View'),
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF075BD5),
                  foregroundColor: Colors.white,
                ),
              ),
            ),
            SizedBox(
              width: width,
              child: OutlinedButton.icon(
                onPressed: () => _openDocument(row, quotation, false),
                icon: const Icon(Icons.edit_outlined, size: 17),
                label: const Text('Edit'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: const Color(0xFF075BD5),
                  backgroundColor: const Color(0xFFF8FBFF),
                  side: const BorderSide(color: Color(0xFFB9D8FF)),
                ),
              ),
            ),
            SizedBox(
              width: width,
              child: FilledButton.icon(
                onPressed: () =>
                    _openDocument(row, quotation, true, downloadOnOpen: true),
                icon: const Icon(Icons.download_rounded, size: 17),
                label: const Text('Download PDF'),
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF079B42),
                  foregroundColor: Colors.white,
                ),
              ),
            ),
            SizedBox(
              width: width,
              child: OutlinedButton.icon(
                onPressed: () => _delete(row, quotation),
                icon: const Icon(Icons.delete_outline, size: 17),
                label: const Text('Delete'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: const Color(0xFFDC2626),
                  backgroundColor: const Color(0xFFFFFAFA),
                  side: const BorderSide(color: Color(0xFFF87171)),
                ),
              ),
            ),
          ],
        );
      },
    );
    final separator = Container(
      width: 1,
      height: 112,
      color: const Color(0xFFCBD5E1),
    );

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: isOpen ? const Color(0xFFF8FBFF) : Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isOpen ? const Color(0xFF1674D1) : const Color(0xFFE2E8F0),
        ),
      ),
      child: Column(
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => setState(
              () => isOpen ? _expanded.remove(key) : _expanded.add(key),
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final client = Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        row['client_name']?.toString() ?? 'Unnamed client',
                        style: const TextStyle(fontWeight: FontWeight.w800),
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        '$brand  •  $number',
                        style: const TextStyle(
                          fontSize: 11,
                          color: Color(0xFF64748B),
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                );
                final identity = Expanded(
                  child: Row(
                    children: [
                      _documentIndex(row['id']),
                      const SizedBox(width: 9),
                      _brandMark(isZodoo),
                      const SizedBox(width: 9),
                      client,
                    ],
                  ),
                );
                final amountAndDate = Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '₹$amount',
                      style: const TextStyle(fontWeight: FontWeight.w900),
                    ),
                    const SizedBox(width: 12),
                    Container(
                      width: 1,
                      height: 22,
                      color: const Color(0xFFCBD5E1),
                    ),
                    const SizedBox(width: 10),
                    const Icon(
                      Icons.calendar_month_outlined,
                      size: 16,
                      color: Color(0xFF475569),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      date,
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFF475569),
                      ),
                    ),
                  ],
                );
                final toggle = Icon(
                  isOpen
                      ? Icons.keyboard_arrow_up_rounded
                      : Icons.keyboard_arrow_down_rounded,
                  color: const Color(0xFF0755A6),
                );
                if (constraints.maxWidth < 720) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [identity, toggle]),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          _statusPill(status),
                          const Spacer(),
                          Text(
                            '₹$amount',
                            style: const TextStyle(fontWeight: FontWeight.w900),
                          ),
                        ],
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 5),
                          child: Text(
                            date,
                            style: const TextStyle(
                              fontSize: 11,
                              color: Color(0xFF475569),
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                }
                return Row(
                  children: [
                    identity,
                    const SizedBox(width: 14),
                    _statusPill(status),
                    const Spacer(),
                    amountAndDate,
                    const SizedBox(width: 12),
                    toggle,
                  ],
                );
              },
            ),
          ),
          if (isOpen) ...[
            const Divider(height: 24),
            LayoutBuilder(
              builder: (context, constraints) {
                if (constraints.maxWidth < 900) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Align(alignment: Alignment.center, child: logo),
                      const SizedBox(height: 18),
                      details,
                      const Divider(height: 24),
                      scope,
                      const Divider(height: 24),
                      actions,
                    ],
                  );
                }
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    logo,
                    const SizedBox(width: 16),
                    Expanded(flex: 4, child: details),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: separator,
                    ),
                    Expanded(flex: 4, child: scope),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: separator,
                    ),
                    Expanded(flex: 4, child: actions),
                  ],
                );
              },
            ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFFF1EAFE),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Text(
                'View and Edit open the ${quotation ? 'quotation' : 'invoice'} form.',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 11,
                  color: Color(0xFF6D28D9),
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _documentIndex(dynamic id) => Container(
    width: 28,
    height: 28,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: const Color(0xFFE8F1FF),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Text(
      id?.toString() ?? '—',
      style: const TextStyle(
        color: Color(0xFF0755A6),
        fontWeight: FontWeight.w800,
      ),
    ),
  );

  Widget _brandMark(bool isZodoo) => Container(
    width: 36,
    height: 36,
    padding: const EdgeInsets.all(3),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(9),
      border: Border.all(
        color: isZodoo ? const Color(0xFFA7F3D0) : const Color(0xFFBFDBFE),
      ),
    ),
    child: ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: Image.asset(
        isZodoo ? _zodoooLogo : _goDigitalLogo,
        fit: BoxFit.contain,
      ),
    ),
  );

  Widget _detail(String label, dynamic value) => Padding(
    padding: const EdgeInsets.only(bottom: 7),
    child: Row(
      children: [
        Icon(_detailIcon(label), size: 15, color: const Color(0xFF405574)),
        const SizedBox(width: 7),
        SizedBox(
          width: 85,
          child: Text(
            label,
            style: const TextStyle(fontSize: 11, color: Color(0xFF64748B)),
          ),
        ),
        Expanded(
          child: Text(
            ':  ${value?.toString() ?? '—'}',
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    ),
  );

  IconData _detailIcon(String label) => switch (label) {
    'Client' => Icons.person_outline_rounded,
    'Company' => Icons.business_outlined,
    'Status' => Icons.sell_outlined,
    'Amount' => Icons.currency_rupee_rounded,
    'Date' => Icons.calendar_month_outlined,
    _ => Icons.description_outlined,
  };

  Widget _statusPill(String text) {
    final normalized = text.toUpperCase();
    final converted = normalized == 'CONVERTED' || normalized == 'PAID';
    final color = converted ? const Color(0xFF16803D) : const Color(0xFF475569);
    final background = converted
        ? const Color(0xFFD9FBE7)
        : const Color(0xFFF1F5F9);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(99),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}
