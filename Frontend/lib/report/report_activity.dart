import 'package:flutter/material.dart';

import 'data/full_report_service.dart';
import 'report_brand.dart';
import 'report_preview_screen.dart';
import 'report_providers.dart';

class ReportActivity extends StatefulWidget {
  const ReportActivity({super.key, required this.rows, this.search = ''});
  final List<Map<String, dynamic>> rows;
  final String search;

  @override
  State<ReportActivity> createState() => _ReportActivityState();
}

class _ReportActivityState extends State<ReportActivity> {
  final _service = const FullReportService();
  final _filters = <String, String>{};
  String _query = '';
  int _page = 0;
  int _sort = 5;
  bool _ascending = false;
  static const _pageSize = 10;
  static const _columns = [
    'Report',
    'Client',
    'Platforms',
    'Month',
    'Submitted by',
    'Submitted at',
    'Status',
  ];

  List<String> _platforms(Map<String, dynamic> row) =>
      (row['providers'] as List? ?? const [])
          .map((value) => providerForName(value.toString())?.label ?? '')
          .where((value) => value.isNotEmpty)
          .toSet()
          .toList();

  String _month(Map<String, dynamic> row) =>
      "${row['report_year']}-${row['report_month'].toString().padLeft(2, '0')}";

  List<String> _cells(Map<String, dynamic> row) {
    final date = DateTime.tryParse('${row['created_at']}')?.toLocal();
    return [
      (row['report_name']?.toString().trim().isNotEmpty ?? false)
          ? row['report_name'].toString()
          : 'Monthly report',
      '${row['company_name']}',
      _platforms(row).join(', '),
      _month(row),
      row['submitted_by_name']?.toString() ?? '—',
      date == null ? '—' : date.toString().substring(0, 16),
      row['status']?.toString() ?? 'pending',
    ];
  }

  Future<void> _action(Map<String, dynamic> row, String action) async {
    final id = (row['id'] as num).toInt();
    if (action == 'preview') {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => ReportPreviewScreen(
            title: '${row['company_name']}',
            subtitle: _month(row),
            loadBytes: () => _service.submissionPreviewBytes(id),
          ),
        ),
      );
      return;
    }
    try {
      final name = '${row['company_name']}'.replaceAll(
        RegExp(r'[^a-zA-Z0-9]+'),
        '_',
      );
      await _service.downloadSubmissionPdf(
        id: id,
        fileName: '${name}_${_month(row)}.$action',
      );
    } catch (error) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$error')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final options = <String, Iterable<String>>{
      'Client': widget.rows.map((row) => '${row['company_name']}'),
      'Platform': widget.rows.expand(_platforms),
      'Month': widget.rows.map(_month),
      'Status': const ['pending', 'approved', 'rejected'],
    };
    final query = '${widget.search} $_query'
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((word) => word.isNotEmpty);
    final rows =
        widget.rows.where((row) {
          final values = _cells(row);
          return query.every(values.join(' ').toLowerCase().contains) &&
              (_filters['Client'] == null || _filters['Client'] == values[1]) &&
              (_filters['Platform'] == null ||
                  _platforms(row).contains(_filters['Platform'])) &&
              (_filters['Month'] == null || _filters['Month'] == values[3]) &&
              (_filters['Status'] == null || _filters['Status'] == values[6]);
        }).toList()..sort((a, b) {
          final result = _cells(a)[_sort].compareTo(_cells(b)[_sort]);
          return _ascending ? result : -result;
        });
    final page = _page
        .clamp(0, rows.isEmpty ? 0 : (rows.length - 1) ~/ _pageSize)
        .toInt();
    return Card(
      color: Colors.white,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SectionTitle(
              title: 'Report activity',
              icon: Icons.table_rows_outlined,
              subtitle: 'Monthly submissions and review decisions',
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                SizedBox(
                  width: 220,
                  child: TextField(
                    decoration: const InputDecoration(
                      labelText: 'Search submissions',
                      prefixIcon: Icon(Icons.search),
                    ),
                    onChanged: (value) => setState(() {
                      _query = value;
                      _page = 0;
                    }),
                  ),
                ),
                for (final filter in options.entries)
                  DropdownButton<String>(
                    value: filter.value.contains(_filters[filter.key])
                        ? _filters[filter.key]
                        : '',
                    items: [
                      DropdownMenuItem(
                        value: '',
                        child: Text('All ${filter.key.toLowerCase()}s'),
                      ),
                      for (final value in filter.value.toSet().toList()..sort())
                        DropdownMenuItem(value: value, child: Text(value)),
                    ],
                    onChanged: (value) => setState(() {
                      if (value == null || value.isEmpty) {
                        _filters.remove(filter.key);
                      } else {
                        _filters[filter.key] = value;
                      }
                      _page = 0;
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            if (rows.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('No submissions match these filters.'),
              )
            else
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: DataTable(
                  sortColumnIndex: _sort,
                  sortAscending: _ascending,
                  columns: [
                    for (final label in _columns)
                      DataColumn(
                        label: Text(label),
                        onSort: (column, ascending) => setState(() {
                          _sort = column;
                          _ascending = ascending;
                        }),
                      ),
                    const DataColumn(label: Text('Actions')),
                  ],
                  rows: [
                    for (final row
                        in rows.skip(page * _pageSize).take(_pageSize))
                      DataRow(
                        cells: [
                          for (final value in _cells(row).take(6))
                            DataCell(Text(value.isEmpty ? '—' : value)),
                          DataCell(StatusBadge('${row['status']}')),
                          DataCell(
                            PopupMenuButton<String>(
                              tooltip: 'Report actions',
                              onSelected: (action) => _action(row, action),
                              itemBuilder: (_) => [
                                const PopupMenuItem(
                                  value: 'preview',
                                  child: Text('Preview'),
                                ),
                                if (row['status'] == 'approved') ...[
                                  const PopupMenuItem(
                                    value: 'pdf',
                                    child: Text('Download PDF'),
                                  ),
                                  const PopupMenuItem(
                                    value: 'pptx',
                                    child: Text('Download PowerPoint'),
                                  ),
                                  const PopupMenuItem(
                                    value: 'docx',
                                    child: Text('Download Word'),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            if (rows.length > _pageSize)
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  Text(
                    'Page ${page + 1} of ${(rows.length / _pageSize).ceil()}',
                  ),
                  IconButton(
                    tooltip: 'Previous page',
                    onPressed: page == 0
                        ? null
                        : () => setState(() => _page = page - 1),
                    icon: const Icon(Icons.chevron_left),
                  ),
                  IconButton(
                    tooltip: 'Next page',
                    onPressed: (page + 1) * _pageSize >= rows.length
                        ? null
                        : () => setState(() => _page = page + 1),
                    icon: const Icon(Icons.chevron_right),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
