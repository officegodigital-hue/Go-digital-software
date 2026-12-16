// lib/report/client_monthly_reports_screen.dart
//
// Opened when a client card is tapped. Shows that client's reports as
// month-wise cards for saved reports and assigned tasks, plus a create card.
// Tapping a PDF report opens an on-screen, view-only preview (no download);
// tapping the new-report card opens the full report builder workspace.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';

import 'clients_full_report_screen.dart';
import 'report_brand.dart';
import 'report_preview_screen.dart';
import 'report_providers.dart';
import 'data/full_report_service.dart';

const _navy = Color(0xFF142F61);
const _accent = Color(0xFF2563EB);
const _muted = Color(0xFF64748B);
const _blue = Color(0xFF0E63E6);
const _sky = Color(0xFF35A4FF);
const _lineBlue = Color(0xFFDCE8FB);
typedef _MonthlyData = ({
  List<Map<String, dynamic>> reports,
  List<Map<String, dynamic>> submissions,
  List<Map<String, dynamic>> drafts,
});

const _brandGrad = LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: [_blue, _sky],
);
const _accentBar = LinearGradient(colors: [_navy, _blue, _sky]);

const _months = <String>[
  '',
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

String _monthLabel(dynamic month, dynamic year) {
  final m = int.tryParse('${month ?? ''}') ?? 0;
  final name = (m >= 1 && m <= 12) ? _months[m] : '';
  return [name, '$year'].where((p) => p.trim().isNotEmpty).join(' ');
}

String _dateLabel(dynamic value) {
  final text = value?.toString() ?? '';
  final dt = DateTime.tryParse(text.replaceFirst(' ', 'T'));
  if (dt == null) return '';
  final d = dt.toLocal();
  return '${d.day.toString().padLeft(2, '0')} ${_months[d.month].substring(0, 3)} ${d.year}';
}

String _dateTimeLabel(dynamic value) {
  final text = value?.toString() ?? '';
  final dt = DateTime.tryParse(text.replaceFirst(' ', 'T'));
  if (dt == null) return '';
  final d = dt.toLocal();
  final hour12 = d.hour % 12 == 0 ? 12 : d.hour % 12;
  final ampm = d.hour < 12 ? 'AM' : 'PM';
  final minute = d.minute.toString().padLeft(2, '0');
  return '${d.day.toString().padLeft(2, '0')} ${_months[d.month].substring(0, 3)} '
      '${d.year} · $hour12:$minute $ampm';
}

class ClientMonthlyReportsScreen extends StatefulWidget {
  const ClientMonthlyReportsScreen({
    super.key,
    required this.client,
    this.canManageReports = false,
    this.embedded = false,
    this.initialMonth,
  });

  /// The client row map: expects `name`, optionally `assignedTasks`,
  /// `assignedHandlers`, `logoBase64`/`companyLogoBase64`.
  final Map<String, dynamic> client;
  final bool canManageReports;

  /// True when opened inside the report shell (which provides the top bar and
  /// back button), so this screen omits its own AppBar.
  final bool embedded;
  final DateTime? initialMonth;

  @override
  State<ClientMonthlyReportsScreen> createState() =>
      _ClientMonthlyReportsScreenState();
}

class _ClientMonthlyReportsScreenState
    extends State<ClientMonthlyReportsScreen> {
  final _service = const FullReportService();
  late Future<_MonthlyData> _monthlyFuture;
  String? _editedLogoBase64;
  String? _editedLogoMimeType;
  bool _openingNewReport = false;
  String? get _logoBase64 =>
      _editedLogoBase64 ??
      (widget.client['logoBase64'] ?? widget.client['companyLogoBase64'])
          ?.toString();

  String get _name => widget.client['name']?.toString() ?? 'Client';

  List<dynamic> get _assignedTasks {
    final tasks = widget.client['assignedTasks'];
    return tasks is List ? tasks : const <dynamic>[];
  }

  List<({int month, int year, List<dynamic> tasks})> get _assignmentMonths {
    final grouped = <String, ({int month, int year, List<dynamic> tasks})>{};
    void addTask(dynamic task, Object? rawDate) {
      final deadline = DateTime.tryParse('${rawDate ?? ''}');
      if (deadline == null) return;
      final key =
          '${deadline.year}-${deadline.month.toString().padLeft(2, '0')}';
      final group = grouped.putIfAbsent(
        key,
        () => (month: deadline.month, year: deadline.year, tasks: <dynamic>[]),
      );
      group.tasks.add(task);
    }

    for (final task in _assignedTasks) {
      if (task is Map) addTask(task, task['deadline']);
    }
    final taskManagerCards = widget.client['taskManagerCards'];
    if (taskManagerCards is List) {
      for (final card in taskManagerCards.whereType<Map>()) {
        final date = card['submission_date'];
        for (final task
            in (card['tasks'] as List? ?? const []).whereType<Map>()) {
          final normalized = Map<String, dynamic>.from(task);
          normalized['task'] ??= task['name'];
          normalized['deadline'] ??= date;
          addTask(normalized, date);
        }
      }
    }
    return grouped.values.toList()..sort((a, b) {
      final byYear = b.year.compareTo(a.year);
      return byYear != 0 ? byYear : b.month.compareTo(a.month);
    });
  }

  List<dynamic> _tasksForMonth(DateTime month) => _assignmentMonths
      .where((row) => row.year == month.year && row.month == month.month)
      .expand((row) => row.tasks)
      .toList();

  bool _isMonth(Map<String, dynamic> row, DateTime month) =>
      '${row['report_month']}' == '${month.month}' &&
      '${row['report_year']}' == '${month.year}';

  String _monthStatus(DateTime month, _MonthlyData data) {
    final submissions = data.submissions
        .where((row) => _isMonth(row, month))
        .toList();
    final tasks = _tasksForMonth(month);
    final platforms = providersFromTaskNames(tasks);
    if (platforms.isNotEmpty &&
        submissions.any(
          (row) => (row['providers'] as List?)?.isNotEmpty ?? false,
        )) {
      final states = platforms
          .map((provider) => _platformState(provider, submissions))
          .toSet();
      if (states.contains('Rejected')) return 'Rejected';
      if (!states.contains('Pending upload')) {
        return states.contains('Submitted') ? 'Submitted' : 'Approved';
      }
    } else if (submissions.isNotEmpty) {
      return switch (submissions.first['status']) {
        'approved' => 'Approved',
        'rejected' => 'Rejected',
        _ => 'Submitted',
      };
    }
    final dates =
        tasks
            .whereType<Map>()
            .map((row) => DateTime.tryParse('${row['deadline']}'))
            .whereType<DateTime>()
            .toList()
          ..sort();
    if (dates.isNotEmpty) {
      final due = dates.first;
      final now = DateTime.now();
      final days = DateTime.utc(
        due.year,
        due.month,
        due.day,
      ).difference(DateTime.utc(now.year, now.month, now.day)).inDays;
      if (days < 0) return 'Overdue';
      if (days == 0) return 'Due today';
      if (days <= 5) return 'Due soon';
    }
    return 'Pending upload';
  }

  Widget _monthGrid(List<Widget> cards) => LayoutBuilder(
    builder: (context, constraints) {
      final columns = (constraints.maxWidth / 260).floor().clamp(1, 5).toInt();
      final width = ((constraints.maxWidth - 12 * (columns - 1)) / columns)
          .clamp(0, 320)
          .toDouble();
      return Wrap(
        spacing: 12,
        runSpacing: 12,
        children: [
          for (final card in cards)
            SizedBox(width: width, height: width * 1.18, child: card),
        ],
      );
    },
  );

  Future<void> _openMonth(DateTime month) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) {
          return StatefulBuilder(
            builder: (context, refreshMonth) {
              return Scaffold(
                appBar: AppBar(
                  title: Text(
                    '$_name · ${_monthLabel(month.month, month.year)}',
                  ),
                ),
                body: FutureBuilder<_MonthlyData>(
                  future: _monthlyFuture,
                  builder: (context, snapshot) {
                    if (snapshot.hasError)
                      return const Center(
                        child: Text('Could not load reports.'),
                      );
                    final data = snapshot.data;
                    if (data == null)
                      return const Center(child: CircularProgressIndicator());
                    final period = _monthLabel(month.month, month.year);
                    final submissions = data.submissions
                        .where((row) => _isMonth(row, month))
                        .toList();
                    final providers = providersFromTaskNames(_assignedTasks);
                    final submittedPlatforms = providers.where((provider) {
                      final status = _platformState(provider, submissions);
                      return status == 'Submitted' || status == 'Approved';
                    }).length;
                    return ListView(
                      padding: const EdgeInsets.all(20),
                      children: [
                        if (providers.isNotEmpty) ...[
                          SectionTitle(
                            title: 'Platforms',
                            subtitle:
                                '$submittedPlatforms of ${providers.length} platforms submitted',
                            icon: Icons.dashboard_outlined,
                          ),
                          const SizedBox(height: 12),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 320),
                            child: LinearProgressIndicator(
                              value: submittedPlatforms / providers.length,
                              semanticsLabel: 'Reporting platforms submitted',
                            ),
                          ),
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final provider in providers)
                                Chip(
                                  avatar: ProviderLogo(
                                    provider: provider,
                                    size: 18,
                                  ),
                                  label: Text(
                                    '${provider.label} · ${_platformState(provider, submissions)}',
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 20),
                        ],
                        _monthGrid([
                          _NewReportCard(
                            onTap: () async {
                              await _beginNewReport(
                                month: month.month,
                                year: month.year,
                              );
                              if (context.mounted) refreshMonth(() {});
                            },
                          ),
                          _DraftFolderCard(
                            onTap: () => _openDraftFolder(month: month),
                          ),
                          for (final submission in submissions)
                            _SubmissionCard(
                              submission: submission,
                              tasks:
                                  submission['providers'] as List? ??
                                  _assignedTasks,
                              onPreview: () => _previewSubmission(
                                (submission['id'] as num).toInt(),
                                period,
                              ),
                              onDownload: submission['status'] == 'approved'
                                  ? () => _downloadSubmission(
                                      (submission['id'] as num).toInt(),
                                      period,
                                    )
                                  : null,
                              onEdit:
                                  submission['can_edit'] == true &&
                                      const [
                                        'pending',
                                        'rejected',
                                      ].contains(submission['status'])
                                  ? () async {
                                      await _newReport(
                                        month: month.month,
                                        year: month.year,
                                        editSubmissionId:
                                            submission['status'] == 'pending'
                                            ? (submission['id'] as num).toInt()
                                            : null,
                                        reviseSubmissionId:
                                            submission['status'] == 'rejected'
                                            ? (submission['id'] as num).toInt()
                                            : null,
                                      );
                                      if (context.mounted) refreshMonth(() {});
                                    }
                                  : null,
                            ),
                        ]),
                        for (final report in data.reports.where(
                          (row) => _isMonth(row, month),
                        ))
                          ListTile(
                            title: Text('${report['file_name']}'),
                            subtitle: Text(
                              'Saved report · ${_dateLabel(report['created_at'])}',
                            ),
                            onTap: () => _openPreview(report),
                          ),
                      ],
                    );
                  },
                ),
              );
            },
          );
        },
      ),
    );
    if (mounted) await _refresh();
  }

  String _platformState(
    ReportProvider provider,
    List<Map<String, dynamic>> submissions,
  ) {
    for (final submission in submissions) {
      final included = submission['providers'];
      if (included is! List ||
          !providersFromTaskNames(
            included,
          ).any((item) => item.key == provider.key))
        continue;
      return switch (submission['status']) {
        'approved' => 'Approved',
        'rejected' => 'Rejected',
        _ => 'Submitted',
      };
    }
    return 'Pending upload';
  }

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    // Approved archive files are deliberately admin-only. Page and Ads
    // Handlers still need the client workspace, so their monthly page is fed
    // entirely by the shared draft and submission APIs that they are allowed
    // to open. Previously this admin-only request made the entire page show
    // "Could not load monthly reports" after a valid Task Manager assignment.
    final reports = widget.canManageReports
        ? _service
              .clientReportHistory(companyName: _name)
              .then(
                (reports) => reports
                    .whereType<Map>()
                    .map((e) => Map<String, dynamic>.from(e))
                    .toList(),
              )
        : Future<List<Map<String, dynamic>>>.value(const []);
    // A shared client workspace shows submissions from either assigned handler.
    final submissions = _service.listSubmissions(company: _name);
    final drafts = _service.clientDrafts(
      clientName: _name,
      clientId: int.tryParse('${widget.client['id'] ?? ''}'),
    );
    _monthlyFuture = Future.wait([reports, submissions, drafts]).then(
      (items) => (
        reports: items[0],
        submissions: items[1],
        drafts: _draftFolderItems(items[2], items[1]),
      ),
    );
  }

  List<Map<String, dynamic>> _draftFolderItems(
    List<Map<String, dynamic>> drafts,
    List<Map<String, dynamic>> submissions, {
    DateTime? month,
  }) {
    final items = drafts
        .where((draft) => draft['status'] != 'approved')
        .map((draft) => Map<String, dynamic>.from(draft))
        .toList();
    final linkedIds = items
        .map(
          (draft) => '${draft['submission_id'] ?? draft['submissionId'] ?? ''}',
        )
        .where((id) => id.isNotEmpty)
        .toSet();
    final draftIds = items.map((draft) => '${draft['id']}').toSet();
    for (final submission in submissions) {
      if (submission['status'] != 'pending' ||
          submission['can_edit'] != true ||
          (month != null && !_isMonth(submission, month)) ||
          linkedIds.contains('${submission['id']}')) {
        continue;
      }
      final draftId = submission['draft_id'] ?? submission['draftId'];
      if (draftId != null && draftIds.contains('$draftId')) continue;
      final reportMonth = '${submission['report_month']}'.padLeft(2, '0');
      // Older passed reports may predate a linked draft. Keep them editable
      // in the same folder and reopen the pending submission itself.
      items.add(<String, dynamic>{
        'submission_id': submission['id'],
        'status': 'pending',
        'can_edit': true,
        'report_name': submission['report_name'] ?? '$_name report',
        'reporting_month': '${submission['report_year']}-$reportMonth-01',
        'updated_at': submission['created_at'],
        'providers': submission['providers'] ?? const [],
      });
    }
    return items;
  }

  Future<List<Map<String, dynamic>>> _loadDraftFolderItems({
    DateTime? month,
  }) async {
    final loaded = await Future.wait([
      _service.clientDrafts(
        clientName: _name,
        clientId: int.tryParse('${widget.client['id'] ?? ''}'),
        reportingMonth: month == null
            ? null
            : '${month.year}-${month.month.toString().padLeft(2, '0')}',
      ),
      _service.listSubmissions(company: _name),
    ]);
    return _draftFolderItems(loaded[0], loaded[1], month: month);
  }

  Future<bool?> _openDraft(Map<String, dynamic> draft) async {
    if (draft['status'] == 'approved' || draft['can_edit'] == false) {
      _toast('This report is read-only.');
      return null;
    }
    final period = DateTime.tryParse(
      draft['reporting_month']?.toString().replaceFirst(' ', 'T') ?? '',
    );
    return _newReport(
      month: period?.month,
      year: period?.year,
      resumeDraftId: int.tryParse('${draft['id'] ?? ''}'),
      editSubmissionId: int.tryParse(
        '${draft['submission_id'] ?? draft['submissionId'] ?? ''}',
      ),
    );
  }

  Future<void> _openDraftFolder({DateTime? month}) async {
    Future<List<Map<String, dynamic>>> loadDrafts() =>
        _loadDraftFolderItems(month: month);
    var draftsFuture = loadDrafts();
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => StatefulBuilder(
          builder: (context, refreshFolder) => Scaffold(
            appBar: AppBar(
              title: Text(
                month == null
                    ? 'Draft Reports'
                    : '${_monthLabel(month.month, month.year)} Draft Reports',
              ),
              actions: [
                IconButton(
                  tooltip: 'Refresh draft reports',
                  onPressed: () =>
                      refreshFolder(() => draftsFuture = loadDrafts()),
                  icon: const Icon(Icons.refresh_rounded),
                ),
              ],
            ),
            body: FutureBuilder<List<Map<String, dynamic>>>(
              future: draftsFuture,
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return Center(
                    child: Text('Could not load drafts: ${snapshot.error}'),
                  );
                }
                if (!snapshot.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }
                final drafts = snapshot.data!;
                if (drafts.isEmpty) {
                  return const Center(child: Text('No draft reports yet.'));
                }
                return SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: _monthGrid([
                    for (final draft in drafts)
                      _DraftReportCard(
                        draft: draft,
                        onTap: () async {
                          await _openDraft(draft);
                          draftsFuture = loadDrafts();
                          if (context.mounted) refreshFolder(() {});
                        },
                        onDelete:
                            draft['status'] == 'pending' ||
                                draft['status'] == 'submitted'
                            ? null
                            : () async {
                                final id = (draft['id'] as num).toInt();
                                final shouldDelete = await showDialog<bool>(
                                  context: context,
                                  builder: (dialogContext) => AlertDialog(
                                    title: const Text('Delete draft report?'),
                                    content: Text(
                                      'Delete ${draft['report_name'] ?? 'this draft'}? This will remove its saved values and screenshots.',
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.pop(dialogContext, false),
                                        child: const Text('Cancel'),
                                      ),
                                      FilledButton(
                                        onPressed: () =>
                                            Navigator.pop(dialogContext, true),
                                        child: const Text('Delete draft'),
                                      ),
                                    ],
                                  ),
                                );
                                if (shouldDelete != true) return;
                                try {
                                  await _service.deleteClientDraft(id);
                                  draftsFuture = loadDrafts();
                                  if (context.mounted) refreshFolder(() {});
                                } catch (error) {
                                  if (context.mounted) _toast('$error');
                                }
                              },
                      ),
                  ]),
                );
              },
            ),
          ),
        ),
      ),
    );
    if (mounted) await _refresh();
  }

  Future<void> _refresh() async {
    setState(_reload);
    try {
      await _monthlyFuture;
    } catch (_) {
      // The monthly view shows the load error.
    }
  }

  Future<void> _beginNewReport({int? month, int? year}) async {
    if (_openingNewReport) return;
    setState(() => _openingNewReport = true);
    try {
      final drafts = await _loadDraftFolderItems();
      if (!mounted) return;
      if (drafts.length >= 3) {
        final openDrafts = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Draft limit reached'),
            content: Text(
              'This company already has ${drafts.length} draft or pending reports. Delete an unsubmitted draft or wait for admin approval before creating another.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('Open draft reports'),
              ),
            ],
          ),
        );
        if (openDrafts == true && mounted) await _openDraftFolder();
        return;
      }
      await _newReport(month: month, year: year);
    } catch (error) {
      if (mounted) _toast('$error');
    } finally {
      if (mounted) setState(() => _openingNewReport = false);
    }
  }

  void _toast(String message) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  ImageProvider? get _logo {
    final encoded =
        _editedLogoBase64 ??
        widget.client['logoBase64']?.toString() ??
        widget.client['companyLogoBase64']?.toString();
    if (encoded == null || encoded.isEmpty) return null;
    try {
      return MemoryImage(base64Decode(encoded));
    } catch (_) {
      return null;
    }
  }

  Future<void> _changeLogo() async {
    final selection = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['png', 'jpg', 'jpeg', 'webp'],
      withData: true,
    );
    final file = selection?.files.single;
    final bytes = file?.bytes;
    if (bytes == null || bytes.isEmpty) return;
    if (bytes.length > 5 * 1024 * 1024) {
      _toast('Choose a client logo smaller than 5 MB.');
      return;
    }
    final ext = (file?.extension ?? '').toLowerCase();
    final mime = switch (ext) {
      'jpg' || 'jpeg' => 'image/jpeg',
      'webp' => 'image/webp',
      _ => 'image/png',
    };
    try {
      await _service.saveClientProfile(
        _name,
        logoBase64: base64Encode(bytes),
        logoMimeType: mime,
      );
      if (!mounted) return;
      setState(() {
        _editedLogoBase64 = base64Encode(bytes);
        _editedLogoMimeType = mime;
      });
      _toast('Client logo updated.');
    } catch (error) {
      _toast(error.toString());
    }
  }

  PreferredSizeWidget _clientReportAppBar() {
    final logo = _logo;
    return AppBar(
      backgroundColor: Colors.white,
      foregroundColor: ReportBrand.navy,
      surfaceTintColor: Colors.white,
      elevation: .5,
      titleSpacing: 8,
      title: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: const Color(0xfff1f6ff),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: const Color(0xffdbe7f8)),
            ),
            clipBehavior: Clip.antiAlias,
            child: logo == null
                ? Center(
                    child: Text(
                      _name.isNotEmpty ? _name[0].toUpperCase() : 'C',
                      style: const TextStyle(
                        color: ReportBrand.blue,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  )
                : Image(image: logo, fit: BoxFit.cover),
          ),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              _name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
            ),
          ),
        ],
      ),
      actions: const [
        Padding(
          padding: EdgeInsets.only(right: 12, left: 4),
          child: ReportProfileMenu(compact: true),
        ),
      ],
    );
  }

  Future<void> _openPreview(Map<String, dynamic> item) async {
    final format = (item['file_format']?.toString() ?? 'pdf').toLowerCase();
    if (format != 'pdf') {
      // The inline viewer renders PDF only; other formats fall back to a save.
      try {
        await _service.downloadClientHistoryItem(item);
      } catch (error) {
        _toast(error.toString());
      }
      return;
    }
    await Navigator.push<void>(
      context,
      MaterialPageRoute<void>(
        builder: (_) => ReportPreviewScreen(
          title: _name,
          subtitle: _monthLabel(item['report_month'], item['report_year']),
          loadBytes: () => _service.clientHistoryItemBytes(item),
          embedded: widget.embedded,
        ),
      ),
    );
  }

  Future<void> _previewSubmission(int id, String period) async {
    await Navigator.push<void>(
      context,
      MaterialPageRoute<void>(
        builder: (_) => ReportPreviewScreen(
          title: _name,
          subtitle: period,
          loadBytes: () => _service.submissionPreviewBytes(id),
          embedded: widget.embedded,
        ),
      ),
    );
  }

  Future<void> _downloadSubmission(int id, String period) async {
    try {
      final safe = _name.replaceAll(RegExp(r'[^A-Za-z0-9]+'), '_');
      final suffix = period.replaceAll(RegExp(r'[^A-Za-z0-9]+'), '_');
      await _service.downloadSubmissionPdf(
        id: id,
        fileName: '${safe}_$suffix.pdf',
      );
      _toast('Report downloaded.');
    } catch (error) {
      _toast(error.toString());
    }
  }

  Future<bool?> _newReport({
    int? reviseSubmissionId,
    int? editSubmissionId,
    int? resumeDraftId,
    int? month,
    int? year,
    List<dynamic>? assignedTasks,
  }) async {
    final now = DateTime.now();
    final business = <String, dynamic>{
      if (widget.client['id'] != null) 'id': widget.client['id'],
      'name': _name,
      'reportMonth': month ?? now.month,
      'reportYear': year ?? now.year,
      // The selected month chooses the report period; the upload workspace
      // always receives every platform configured for this shared client.
      'assignedTasks': widget.client['assignedTasks'] ?? assignedTasks,
      'assignedHandlers': widget.client['assignedHandlers'],
      'existingReports': const <dynamic>[],
      'canManageReports': widget.canManageReports,
      // A Task Manager assignment opens one shared report draft. Page and Ads
      // Handlers can review and complete the same client report, regardless
      // of which platform was originally listed beside their name.
      'enforcePlatformOwnership': false,
      if (reviseSubmissionId != null) 'reviseSubmissionId': reviseSubmissionId,
      if (editSubmissionId != null) 'editSubmissionId': editSubmissionId,
      if (resumeDraftId != null) 'resumeDraftId': resumeDraftId,
      'startFreshReport':
          reviseSubmissionId == null &&
          editSubmissionId == null &&
          resumeDraftId == null,
      if (_logoBase64 != null) 'companyLogoBase64': _logoBase64,
      'companyLogoMimeType':
          _editedLogoMimeType ?? widget.client['logoMimeType'],
    };
    final submitted = await Navigator.push<bool>(
      context,
      MaterialPageRoute<bool>(
        builder: (_) => ClientsFullReportScreen(business: business),
      ),
    );
    if (mounted) await _refresh();
    return submitted;
  }

  @override
  Widget build(BuildContext context) {
    final providers = providersFromTaskNames(_assignedTasks);
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: widget.embedded ? null : _clientReportAppBar(),
      body: DecoratedBox(
        decoration: ReportBrand.pageBackground,
        child: RefreshIndicator(
          onRefresh: _refresh,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 40),
            children: [
              FadeSlideIn(child: _header(providers)),
              if (_assignedTasks.whereType<Map>().any(
                (row) => row['employee'] != null,
              )) ...[
                const SizedBox(height: 16),
                ExpansionTile(
                  title: const Text('Platform assignments'),
                  initiallyExpanded: false,
                  children: [
                    for (final task in _assignedTasks.whereType<Map>())
                      if (task['employee'] != null)
                        ListTile(
                          dense: true,
                          leading: ProviderLogo.fromName(
                            task['task']?.toString(),
                          ),
                          title: Text('${task['role']} · ${task['task']}'),
                          subtitle: Text(
                            [
                              task['employee'].toString(),
                              if (_dateLabel(task['deadline']).isNotEmpty)
                                'Due ${_dateLabel(task['deadline'])}',
                            ].join(' · '),
                          ),
                        ),
                  ],
                ),
              ],
              const SizedBox(height: 24),
              const FadeSlideIn(
                delay: Duration(milliseconds: 60),
                child: SectionTitle(
                  title: 'Monthly reports',
                  icon: Icons.calendar_month_rounded,
                  subtitle:
                      'Open a month to view its report, or create a new one.',
                ),
              ),
              const SizedBox(height: 16),
              FutureBuilder<_MonthlyData>(
                future: _monthlyFuture,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return OutlinedButton.icon(
                      onPressed: _refresh,
                      icon: const Icon(Icons.refresh),
                      label: const Text(
                        'Could not load monthly reports. Retry',
                      ),
                    );
                  }
                  final data = snapshot.data;
                  if (data == null) return const _LoadingCard();
                  final now = widget.initialMonth ?? DateTime.now();
                  final months = <DateTime>{DateTime(now.year, now.month)};
                  for (final assignment in _assignmentMonths) {
                    months.add(DateTime(assignment.year, assignment.month));
                  }
                  for (final row in [...data.reports, ...data.submissions]) {
                    final month = int.tryParse('${row['report_month']}');
                    final year = int.tryParse('${row['report_year']}');
                    if (month != null &&
                        month >= 1 &&
                        month <= 12 &&
                        year != null) {
                      months.add(DateTime(year, month));
                    }
                  }
                  final ordered = months.toList()
                    ..sort((a, b) => b.compareTo(a));
                  return _monthGrid([
                    _NewReportCard(
                      onTap: () =>
                          _beginNewReport(month: now.month, year: now.year),
                    ),
                    _DraftFolderCard(
                      count: data.drafts.length,
                      onTap: _openDraftFolder,
                    ),
                    for (final month in ordered)
                      _AssignedMonthCard(
                        month: month.month,
                        year: month.year,
                        tasks: _tasksForMonth(month),
                        status: _monthStatus(month, data),
                        onTap: () => _openMonth(month),
                      ),
                  ]);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header(List<ReportProvider> providers) {
    final logo = _logo;
    final handlerTasks = <dynamic>[
      ..._assignedTasks,
      ..._assignmentMonths.expand((assignment) => assignment.tasks),
    ];
    return Container(
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Colors.white, Color(0xfff4f8ff), Color(0xffeaf3ff)],
        ),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: _lineBlue),
        boxShadow: const [
          BoxShadow(
            color: Color(0x120b2850),
            blurRadius: 22,
            offset: Offset(0, 9),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            height: 6,
            decoration: const BoxDecoration(gradient: _accentBar),
          ),
          Padding(
            padding: const EdgeInsets.all(22),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Container(
                          width: 74,
                          height: 74,
                          decoration: BoxDecoration(
                            gradient: logo == null ? _brandGrad : null,
                            color: logo == null ? null : Colors.white,
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(color: _lineBlue, width: 1.5),
                            boxShadow: [
                              BoxShadow(
                                color: _blue.withValues(alpha: .18),
                                blurRadius: 14,
                                offset: const Offset(0, 5),
                              ),
                            ],
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: logo != null
                              ? Image(image: logo, fit: BoxFit.cover)
                              : Center(
                                  child: Text(
                                    _name.isNotEmpty
                                        ? _name[0].toUpperCase()
                                        : '?',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 30,
                                      fontWeight: FontWeight.w900,
                                    ),
                                  ),
                                ),
                        ),
                        Positioned(
                          right: -4,
                          bottom: -4,
                          child: Material(
                            color: _blue,
                            shape: const CircleBorder(),
                            child: IconButton(
                              tooltip: 'Edit client logo',
                              onPressed: _changeLogo,
                              icon: const Icon(
                                Icons.edit_rounded,
                                color: Colors.white,
                                size: 17,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(width: 18),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'CLIENT REPORT WORKSPACE',
                            style: TextStyle(
                              color: _blue,
                              fontSize: 10,
                              fontWeight: FontWeight.w900,
                              letterSpacing: 1.2,
                            ),
                          ),
                          const SizedBox(height: 5),
                          ShaderMask(
                            shaderCallback: (bounds) => const LinearGradient(
                              colors: [_navy, _blue],
                            ).createShader(bounds),
                            child: Text(
                              _name,
                              style: const TextStyle(
                                fontSize: 24,
                                fontWeight: FontWeight.w900,
                                color: Colors.white,
                                letterSpacing: -.5,
                              ),
                            ),
                          ),
                          const SizedBox(height: 4),
                          const Text(
                            'Monthly performance and assigned deliverables',
                            style: TextStyle(color: _muted, fontSize: 12.5),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (providers.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  const Text(
                    'ASSIGNED PLATFORMS',
                    style: TextStyle(
                      color: _muted,
                      fontSize: 10,
                      fontWeight: FontWeight.w900,
                      letterSpacing: .9,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 9,
                    runSpacing: 9,
                    children: providers
                        .map(
                          (p) => Tooltip(
                            message: p.label,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 7,
                              ),
                              decoration: BoxDecoration(
                                color: p.color.withValues(alpha: .12),
                                borderRadius: BorderRadius.circular(13),
                                border: Border.all(
                                  color: p.color.withValues(alpha: .38),
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: p.color.withValues(alpha: .10),
                                    blurRadius: 9,
                                    offset: const Offset(0, 3),
                                  ),
                                ],
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  ProviderLogo(provider: p, size: 18),
                                  const SizedBox(width: 7),
                                  Text(
                                    p.label,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w800,
                                      color: p.color,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        )
                        .toList(),
                  ),
                ],
                if (handlerTasks.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  const Text(
                    'PAGE & ADS HANDLERS',
                    style: TextStyle(
                      color: _muted,
                      fontSize: 10,
                      fontWeight: FontWeight.w900,
                      letterSpacing: .9,
                    ),
                  ),
                  const SizedBox(height: 8),
                  _HandlerAssignmentSummary(tasks: handlerTasks, maxRows: 4),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _HandlerAssignmentSummary extends StatelessWidget {
  const _HandlerAssignmentSummary({required this.tasks, this.maxRows = 2});

  final List<dynamic> tasks;
  final int maxRows;

  @override
  Widget build(BuildContext context) {
    final groups = <String, Map<String, dynamic>>{};
    for (final rawTask in tasks.whereType<Map>()) {
      final role = '${rawTask['role_key'] ?? ''} ${rawTask['role'] ?? ''}'
          .toLowerCase();
      final isPageHandler = role.contains('page');
      final isAdsHandler = role.contains('ads');
      if (!isPageHandler && !isAdsHandler) continue;

      final roleLabel = isPageHandler ? 'Page Handler' : 'Ads Handler';
      final employee = (rawTask['employee'] ?? rawTask['employeeName'] ?? '')
          .toString()
          .trim();
      final group = groups.putIfAbsent(
        roleLabel.toLowerCase(),
        () => {'role': roleLabel, 'employees': <String>{}, 'tasks': <String>{}},
      );
      if (employee.isNotEmpty) {
        (group['employees'] as Set<String>).add(employee);
      }
      final rawName =
          rawTask['name'] ?? rawTask['task'] ?? rawTask['deliverables'];
      final taskName = rawName?.toString().trim() ?? '';
      if (taskName.isNotEmpty) {
        (group['tasks'] as Set<String>).add(taskName);
      }
    }

    final rows = groups.values.toList();
    if (rows.isEmpty) return const SizedBox.shrink();
    final visible = rows.take(maxRows).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final row in visible) ...[
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
            decoration: BoxDecoration(
              color: row['role'] == 'Page Handler'
                  ? const Color(0xffedf5ff)
                  : const Color(0xfffff5e8),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(
                color: row['role'] == 'Page Handler'
                    ? const Color(0xffc7ddff)
                    : const Color(0xffffdfb5),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  row['role'] == 'Page Handler'
                      ? Icons.web_rounded
                      : Icons.campaign_rounded,
                  size: 17,
                  color: row['role'] == 'Page Handler'
                      ? const Color(0xff1769d2)
                      : const Color(0xffbd6900),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${row['role']} · '
                        '${(row['employees'] as Set<String>).isEmpty ? 'Unassigned' : (row['employees'] as Set<String>).join(', ')}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: _navy,
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      if ((row['tasks'] as Set<String>).isNotEmpty)
                        Text(
                          (row['tasks'] as Set<String>).join(' • '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: _muted, fontSize: 10.5),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
        if (rows.length > visible.length)
          Text(
            '+${rows.length - visible.length} more Page/Ads handlers',
            style: const TextStyle(
              color: _muted,
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
            ),
          ),
      ],
    );
  }
}

// One passed-to-admin submission presented inside the client's month grid.
class _SubmissionCard extends StatelessWidget {
  const _SubmissionCard({
    required this.submission,
    required this.tasks,
    this.onPreview,
    this.onDownload,
    this.onEdit,
  });
  final Map<String, dynamic> submission;
  final List<dynamic> tasks;
  final VoidCallback? onPreview;
  final VoidCallback? onDownload;
  final VoidCallback? onEdit;

  @override
  Widget build(BuildContext context) {
    final status = (submission['status']?.toString() ?? 'pending')
        .toLowerCase();
    final period = _monthLabel(
      submission['report_month'],
      submission['report_year'],
    );
    final submittedAt = _dateTimeLabel(submission['created_at']);
    final by = submission['submitted_by_name']?.toString() ?? 'You';
    final reviewer = submission['reviewed_by_name']?.toString() ?? '';
    final reviewedAt = _dateTimeLabel(submission['reviewed_at']);
    final note = submission['review_note']?.toString() ?? '';
    final color = switch (status) {
      'approved' => const Color(0xFF16A34A),
      'rejected' => const Color(0xFFE11D48),
      _ => const Color(0xFFD97706),
    };
    final icon = switch (status) {
      'approved' => Icons.verified_rounded,
      'rejected' => Icons.cancel_rounded,
      _ => Icons.hourglass_top_rounded,
    };
    final statusLine = switch (status) {
      'approved' =>
        reviewer.isEmpty
            ? 'Approved'
            : 'Approved by $reviewer${reviewedAt.isEmpty ? '' : ' · $reviewedAt'}',
      'rejected' =>
        'Rejected${reviewer.isEmpty ? '' : ' by $reviewer'}${note.isEmpty ? '' : ' — $note'}',
      _ => 'Pending admin review',
    };

    final providers = providersFromTaskNames(tasks);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xffE6ECF6)),
        boxShadow: const [
          BoxShadow(
            color: Color(0x0c082d61),
            blurRadius: 14,
            offset: Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42,
                height: 42,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: .12),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, color: color, size: 22),
              ),
              const Spacer(),
              StatusBadge(status),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            period.isEmpty ? 'Report' : '$period report',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w800,
              color: _navy,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            'Passed by $by'
            '${submittedAt.isEmpty ? '' : ' · $submittedAt'}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: _muted, fontSize: 12),
          ),
          const SizedBox(height: 4),
          Tooltip(
            message: statusLine,
            child: Text(
              statusLine,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: color,
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          if (providers.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              children: providers
                  .map((provider) => ProviderLogo(provider: provider, size: 19))
                  .toList(),
            ),
          ],
          const Spacer(),
          if (onPreview != null || onDownload != null || onEdit != null) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (onPreview != null)
                  OutlinedButton.icon(
                    onPressed: onPreview,
                    icon: const Icon(Icons.visibility_outlined, size: 16),
                    label: const Text('Preview'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: _accent,
                      side: const BorderSide(color: Color(0xFFBFD6F7)),
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                    ),
                  ),
                if (onDownload != null)
                  FilledButton.icon(
                    onPressed: onDownload,
                    icon: const Icon(Icons.download_rounded, size: 16),
                    label: const Text('Download'),
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF16A34A),
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 7,
                      ),
                    ),
                  ),
                if (onEdit != null &&
                    const ['pending', 'rejected'].contains(status))
                  OutlinedButton.icon(
                    onPressed: onEdit,
                    icon: const Icon(Icons.edit_outlined, size: 16),
                    label: const Text('Edit'),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _AssignedMonthCard extends StatelessWidget {
  const _AssignedMonthCard({
    required this.month,
    required this.year,
    required this.tasks,
    required this.status,
    required this.onTap,
  });

  final int month;
  final int year;
  final List<dynamic> tasks;
  final String status;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final providers = providersFromTaskNames(tasks);
    final (statusColor, statusIcon) = switch (status) {
      'Approved' => (const Color(0xFF16A34A), Icons.check_circle_rounded),
      'Rejected' => (const Color(0xFFE11D48), Icons.cancel_rounded),
      'Overdue' => (const Color(0xFFDC2626), Icons.warning_rounded),
      'Due today' => (const Color(0xFFEA580C), Icons.schedule_rounded),
      'Due soon' => (const Color(0xFFD97706), Icons.access_time_filled_rounded),
      'Submitted' => (const Color(0xFF7C3AED), Icons.send_rounded),
      _ => (const Color(0xFF2563EB), Icons.cloud_upload_rounded),
    };
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFFE2ECF9)),
        boxShadow: const [
          BoxShadow(
            color: Color(0x0C0B2850),
            blurRadius: 16,
            offset: Offset(0, 6),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  height: 4,
                  decoration: BoxDecoration(gradient: _accentBar),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 40,
                          height: 40,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            gradient: const LinearGradient(
                              colors: [Color(0xFFEEF4FF), Color(0xFFE0ECFF)],
                            ),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: const Color(0xFFD6E4FA)),
                          ),
                          child: const Icon(
                            Icons.calendar_month_rounded,
                            color: _blue,
                            size: 20,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          _monthLabel(month, year),
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w900,
                            color: _navy,
                            letterSpacing: -.3,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: statusColor.withValues(alpha: .10),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: statusColor.withValues(alpha: .30),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(statusIcon, size: 13, color: statusColor),
                              const SizedBox(width: 5),
                              Flexible(
                                child: Text(
                                  status,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w700,
                                    fontSize: 11.5,
                                    color: statusColor,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            for (final provider in providers)
                              Tooltip(
                                message: provider.label,
                                child: ProviderLogo(
                                  provider: provider,
                                  size: 20,
                                ),
                              ),
                          ],
                        ),
                        const Spacer(),
                        Align(
                          alignment: Alignment.centerRight,
                          child: Container(
                            width: 32,
                            height: 32,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: const Color(0xFFF0F5FF),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: const Color(0xFFDAE5F7),
                              ),
                            ),
                            child: const Icon(
                              Icons.arrow_forward_rounded,
                              color: _blue,
                              size: 18,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _DraftFolderCard extends StatelessWidget {
  const _DraftFolderCard({required this.onTap, this.count});

  final VoidCallback onTap;
  final int? count;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.transparent,
    borderRadius: BorderRadius.circular(20),
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          gradient: _brandGrad,
          borderRadius: BorderRadius.circular(20),
          boxShadow: [
            BoxShadow(
              color: _blue.withValues(alpha: .32),
              blurRadius: 18,
              offset: const Offset(0, 9),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 46,
              height: 46,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: .22),
                borderRadius: BorderRadius.circular(14),
              ),
              child: const Icon(
                Icons.folder_open_rounded,
                color: Colors.white,
                size: 26,
              ),
            ),
            const Spacer(),
            const Text(
              'Draft Reports',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w900,
                color: Colors.white,
              ),
            ),
            const SizedBox(height: 5),
            Text(
              count == null
                  ? 'Open saved drafts for this month'
                  : '$count draft or pending report${count == 1 ? '' : 's'} · Continue editing',
              style: TextStyle(
                color: Colors.white.withValues(alpha: .9),
                fontSize: 12.5,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _DraftProviderProgress extends StatelessWidget {
  const _DraftProviderProgress({required this.items});

  final List<Map<String, dynamic>> items;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) {
      return Text(
        'No providers started yet',
        style: TextStyle(
          color: Colors.white.withValues(alpha: .88),
          fontSize: 11.5,
        ),
      );
    }
    final uploaded = items
        .where((item) {
          final status = item['status']?.toString().toLowerCase();
          return status == 'uploaded' || status == 'reviewed';
        })
        .length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '$uploaded of ${items.length} providers have dashboard images',
          style: TextStyle(
            color: Colors.white.withValues(alpha: .96),
            fontSize: 11.5,
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 5),
        ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: LinearProgressIndicator(
            value: items.isEmpty ? 0 : uploaded / items.length,
            minHeight: 4,
            backgroundColor: Colors.white.withValues(alpha: .24),
            valueColor: const AlwaysStoppedAnimation<Color>(Colors.white),
          ),
        ),
        const SizedBox(height: 7),
        Wrap(
          spacing: 5,
          runSpacing: 5,
          children: items.map((item) {
            final provider = item['provider']?.toString() ?? '';
            final status = item['status']?.toString() ?? 'started';
            final label = providerForName(provider)?.label ?? provider;
            final statusLabel = switch (status.toLowerCase()) {
              'values entered' || 'reviewed' => 'Values entered',
              'uploaded' => 'Uploaded',
              'not started' => 'Not started',
              'selected' => 'Selected',
              _ => status,
            };
            final done =
                status.toLowerCase() == 'values entered' ||
                status.toLowerCase() == 'reviewed';
            return Tooltip(
              message: '$label · $statusLabel',
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: .16),
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: .25),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ProviderLogo.fromName(provider, size: 15),
                    const SizedBox(width: 4),
                    Text(
                      label,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 9.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      done ? Icons.check_circle : Icons.pending_outlined,
                      size: 12,
                      color: Colors.white,
                    ),
                  ],
                ),
              ),
            );
          }).toList(),
        ),
      ],
    );
  }
}

class _DraftReportCard extends StatelessWidget {
  const _DraftReportCard({
    required this.draft,
    required this.onTap,
    required this.onDelete,
  });

  final Map<String, dynamic> draft;
  final VoidCallback onTap;
  final VoidCallback? onDelete;

  List<Map<String, dynamic>> get _providerProgress {
    final raw = draft['providerProgress'];
    if (raw is List && raw.isNotEmpty) {
      return raw
          .whereType<Map>()
          .map((entry) => Map<String, dynamic>.from(entry))
          .toList();
    }
    return (draft['providers'] as List? ?? const [])
        .map(
          (provider) => <String, dynamic>{
            'provider': provider,
            'status': 'started',
          },
        )
        .toList();
  }

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.transparent,
    borderRadius: BorderRadius.circular(20),
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(20),
      child: Container(
        decoration: BoxDecoration(
          gradient: _brandGrad,
          borderRadius: BorderRadius.circular(20),
          boxShadow: [
            BoxShadow(
              color: _blue.withValues(alpha: .32),
              blurRadius: 18,
              offset: const Offset(0, 9),
            ),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          children: [
            Positioned(
              right: -28,
              top: -28,
              child: Container(
                width: 120,
                height: 120,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.white.withValues(alpha: .10),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 46,
                        height: 46,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: .22),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: .35),
                          ),
                        ),
                        child: const Icon(
                          Icons.edit_document,
                          color: Colors.white,
                          size: 26,
                        ),
                      ),
                      const Spacer(),
                      if (draft['status'] == 'pending' ||
                          draft['status'] == 'submitted')
                        const StatusBadge('pending'),
                      if (onDelete != null)
                        IconButton(
                          tooltip: 'Delete draft',
                          onPressed: onDelete,
                          icon: const Icon(
                            Icons.delete_outline,
                            color: Colors.white,
                          ),
                        ),
                    ],
                  ),
                  const Spacer(),
                  Text(
                    draft['status'] == 'pending' ||
                            draft['status'] == 'submitted'
                        ? 'Pending Report'
                        : 'Draft Report',
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w900,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    '${draft['report_name'] ?? 'Report'} · ${_resumeLabel(draft)}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: .9),
                      fontSize: 12.5,
                      height: 1.3,
                    ),
                  ),
                  const SizedBox(height: 8),
                  _DraftProviderProgress(items: _providerProgress),
                  if ((draft['posterImageCount'] as num? ?? 0) > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 7),
                      child: Text(
                        '${draft['posterImageCount']} poster image${(draft['posterImageCount'] as num) == 1 ? '' : 's'} saved',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: .92),
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );

  String _resumeLabel(Map<String, dynamic> draft) {
    if (draft['status'] == 'pending' || draft['status'] == 'submitted') {
      return 'Awaiting admin approval · Continue editing';
    }
    return 'Dashboard uploads · Continue editing';
  }
}

class _NewReportCard extends StatelessWidget {
  const _NewReportCard({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: Container(
          decoration: BoxDecoration(
            gradient: _brandGrad,
            borderRadius: BorderRadius.circular(20),
            boxShadow: [
              BoxShadow(
                color: _blue.withValues(alpha: .32),
                blurRadius: 18,
                offset: const Offset(0, 9),
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            children: [
              Positioned(
                right: -28,
                top: -28,
                child: Container(
                  width: 120,
                  height: 120,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.white.withValues(alpha: .10),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 46,
                      height: 46,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: .22),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: .35),
                        ),
                      ),
                      child: const Icon(
                        Icons.add_rounded,
                        color: Colors.white,
                        size: 26,
                      ),
                    ),
                    const Spacer(),
                    const Text(
                      'New Report',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w900,
                        color: Colors.white,
                        letterSpacing: -.3,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      'Upload dashboards & build this month',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: .9),
                        fontSize: 12.5,
                        height: 1.3,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LoadingCard extends StatelessWidget {
  const _LoadingCard();

  @override
  Widget build(BuildContext context) {
    return Container(
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFE6ECF6)),
      ),
      child: const SizedBox(
        width: 26,
        height: 26,
        child: CircularProgressIndicator(strokeWidth: 2.4),
      ),
    );
  }
}
