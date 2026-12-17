import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:godigital_portal/widgets/employee_performance.dart';
import 'package:godigital_portal/services/authenticated_http.dart' as http;
import 'package:godigital_portal/services/auth_service.dart';
import 'package:godigital_portal/services/socket_auth.dart';
import 'package:provider/provider.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;

import '../../services/api_config.dart';
import 'dashboard_work_tables.dart';

/// The Software Developer dashboard is deliberately separate from the generic
/// employee dashboard. Developers work from two sources: assigned client work
/// in Employee Workspace and project work in Tech Workspace. This view keeps
/// the counts and queues together, while each row still opens in its original
/// workspace.
class SoftwareDeveloperDashboardPage extends StatefulWidget {
  final ValueChanged<Map<String, dynamic>>? onOpenWorkspace;
  final ValueChanged<Map<String, dynamic>>? onOpenTech;
  final VoidCallback? onViewAllNotifications;

  const SoftwareDeveloperDashboardPage({
    super.key,
    this.onOpenWorkspace,
    this.onOpenTech,
    this.onViewAllNotifications,
  });

  @override
  State<SoftwareDeveloperDashboardPage> createState() =>
      _SoftwareDeveloperDashboardPageState();
}

class _SoftwareDeveloperDashboardPageState
    extends State<SoftwareDeveloperDashboardPage> {
  static const _navy = Color(0xFF04296B);
  static const _blue = Color(0xFF0757D5);
  static const _ink = Color(0xFF17233D);
  static const _muted = Color(0xFF64748B);
  static const _line = Color(0xFFE3EAF5);

  bool _loading = true;
  String? _error;
  String _employeeName = '';
  String _token = '';
  Map<String, dynamic> _summary = <String, dynamic>{};
  Map<String, dynamic> _taskCards = <String, dynamic>{};
  List<Map<String, dynamic>> _projects = <Map<String, dynamic>>[];
  io.Socket? _socket;
  Timer? _refreshDebounce;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _readIdentity();
      _load();
      _connectSocket();
    });
  }

  @override
  void dispose() {
    _refreshDebounce?.cancel();
    _socket?.dispose();
    super.dispose();
  }

  void _readIdentity() {
    final auth = context.read<AuthService>();
    final user = auth.user;
    _employeeName =
        '${user?['fullName'] ?? user?['name'] ?? user?['username'] ?? ''}'.trim();
    _token = auth.token ?? '';
  }

  void _connectSocket() {
    _socket = io.io(
      ApiConfig.socketUrl,
      io.OptionBuilder()
          .setAuthFn(authenticateSocket)
          .setTransports(['websocket'])
          .enableForceNew()
          .disableAutoConnect()
          .build(),
    )..connect();
    void queue(dynamic _) {
      _refreshDebounce?.cancel();
      _refreshDebounce = Timer(const Duration(milliseconds: 450), () {
        if (mounted) _load(silent: true);
      });
    }

    _socket!
      ..on('task_updated', queue)
      ..on('tech_updated', queue)
      ..on('taskAssigned', queue)
      ..on('calendar:assigned', queue);
  }

  int _asInt(dynamic value) =>
      value is int ? value : int.tryParse('${value ?? 0}') ?? 0;

  List<Map<String, dynamic>> _list(dynamic value) => value is List
      ? value
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList()
      : <Map<String, dynamic>>[];

  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        if (_token.isNotEmpty) 'Authorization': 'Bearer $_token',
      };

  Future<void> _load({bool silent = false}) async {
    _readIdentity();
    if (_employeeName.isEmpty) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    if (!silent && mounted) setState(() => _loading = true);
    try {
      final encodedName = Uri.encodeComponent(_employeeName);
      final responses = await Future.wait([
        http.get(
          Uri.parse('${ApiConfig.baseUrl}/dashboard/summary/$encodedName?filter=This%20Week'),
          headers: _headers,
        ),
        http.get(
          Uri.parse('${ApiConfig.baseUrl}/workspace-tasks/dashboard').replace(
            queryParameters: {'employee': _employeeName, 'filter': 'This Week'},
          ),
          headers: _headers,
        ),
        http.get(
          Uri.parse('${ApiConfig.baseUrl}/tech-projects/projects'),
          headers: _headers,
        ),
      ]);

      Map<String, dynamic> summary = _summary;
      Map<String, dynamic> cards = _taskCards;
      List<Map<String, dynamic>> projects = _projects;
      if (responses[0].statusCode == 200) {
        final body = jsonDecode(responses[0].body) as Map<String, dynamic>;
        summary = Map<String, dynamic>.from(body['data'] as Map? ?? {});
      }
      if (responses[1].statusCode == 200) {
        final body = jsonDecode(responses[1].body) as Map<String, dynamic>;
        cards = Map<String, dynamic>.from(body['cards'] as Map? ?? {});
      }
      if (responses[2].statusCode == 200) {
        final body = jsonDecode(responses[2].body) as Map<String, dynamic>;
        projects = _list(body['data']);
      }
      if (!mounted) return;
      setState(() {
        _summary = summary;
        _taskCards = cards;
        _projects = projects;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (!silent) {
          _error = 'Unable to load the software work summary. Please try again.';
        }
      });
    }
  }

  void _applyTaskCards(Map<String, dynamic> cards) {
    if (!mounted) return;
    setState(() => _taskCards = cards);
  }

  DateTime _weekStart() {
    final today = DateTime.now();
    return DateTime(today.year, today.month, today.day)
        .subtract(Duration(days: today.weekday - 1));
  }

  bool _isNewAssignment(Map<String, dynamic> project) {
    final members = _list(project['members']);
    final mine = members.cast<Map<String, dynamic>>().firstWhere(
          (member) =>
              '${member['employee_name'] ?? ''}'.trim().toLowerCase() ==
              _employeeName.toLowerCase(),
          orElse: () => <String, dynamic>{},
        );
    final raw = '${mine['added_at'] ?? project['created_at'] ?? ''}';
    final assignedAt = DateTime.tryParse(raw);
    return assignedAt != null && !assignedAt.isBefore(_weekStart());
  }

  int get _assignedClients => _asInt(_summary['assignedClientsCount']);
  int get _newClients => _asInt(_taskCards['new_clients_count']);
  int get _heldTasks => _asInt(_taskCards['hold_count']);
  int get _inactiveClients => _asInt(_summary['inactiveTodayCount']);
  int get _completedProjects =>
      _projects.where((project) => '${project['status']}'.toUpperCase() == 'COMPLETED').length;
  int get _pendingProjects => _projects.length - _completedProjects;
  int get _newProjects => _projects.where(_isNewAssignment).length;

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < 680;
    return RefreshIndicator(
      onRefresh: _load,
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(compact ? 12 : 22, compact ? 12 : 18, compact ? 12 : 22, 28),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _hero(compact),
            const SizedBox(height: 16),
            _metrics(),
            const SizedBox(height: 16),
            _projectsPanel(),
            const SizedBox(height: 16),
            _workQueueHeader(),
            const SizedBox(height: 10),
            DashboardWorkTables(
              employeeName: _employeeName,
              token: _token,
              filter: 'This Week',
              onOpenWorkspace: widget.onOpenWorkspace,
              onOpenTech: widget.onOpenTech,
              onCards: _applyTaskCards,
            ),
            if (_error != null) ...[
              const SizedBox(height: 14),
              _errorCard(),
            ],
          ],
        ),
      ),
    );
  }

  Widget _hero(bool compact) => Container(
        padding: EdgeInsets.all(compact ? 16 : 22),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [_navy, _blue, Color(0xFF14B8D4)],
          ),
          boxShadow: [
            BoxShadow(
              color: _blue.withValues(alpha: .22),
              blurRadius: 22,
              offset: const Offset(0, 9),
            ),
          ],
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final copy = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: .16),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: Colors.white.withValues(alpha: .25)),
                  ),
                  child: const Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.code_rounded, size: 14, color: Color(0xFFBFE8FF)),
                    SizedBox(width: 6),
                    Text('SOFTWARE DEVELOPER',
                        style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 10, letterSpacing: .7)),
                  ]),
                ),
                const SizedBox(height: 10),
                Text(
                  _employeeName.isEmpty ? 'Software delivery dashboard' : 'Hello, $_employeeName',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: compact ? 21 : 25,
                    fontWeight: FontWeight.w900,
                    letterSpacing: -.4,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Your assigned clients, software projects and weekly delivery queue — in one place.',
                  style: TextStyle(color: Colors.white.withValues(alpha: .86), fontSize: 12.5, height: 1.35),
                ),
                const SizedBox(height: 10),
                const EmployeePerformanceButton(),
              ],
            );
            final refresh = OutlinedButton.icon(
              onPressed: _loading ? null : () => _load(),
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.white,
                side: BorderSide(color: Colors.white.withValues(alpha: .55)),
                visualDensity: VisualDensity.compact,
              ),
              icon: const Icon(Icons.refresh_rounded, size: 17),
              label: const Text('Refresh'),
            );
            if (constraints.maxWidth < 620) {
              return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [copy, const SizedBox(height: 14), refresh]);
            }
            return Row(children: [Expanded(child: copy), refresh]);
          },
        ),
      );

  Widget _metrics() {
    final items = [
      _Metric(_MetricType.assignedClients, 'Assigned Clients', _assignedClients, Icons.groups_rounded, const Color(0xFF0B5DD7), 'Active clients'),
      _Metric(_MetricType.newClients, 'New Clients', _newClients, Icons.fiber_new_rounded, const Color(0xFF00B83E), 'Today'),
      _Metric(_MetricType.heldTasks, 'Held Tasks', _heldTasks, Icons.pause_circle_filled_rounded, const Color(0xFFFF7900), 'Action required'),
      _Metric(_MetricType.inactiveClients, 'Inactive Clients', _inactiveClients, Icons.person_off_rounded, const Color(0xFFF00000), 'Today'),
      _Metric(_MetricType.assignedProjects, 'Assigned Projects', _projects.length, Icons.folder_copy_rounded, const Color(0xFF8438EF), 'Tech Workspace'),
      _Metric(_MetricType.newProjects, 'New Projects', _newProjects, Icons.add_to_queue_rounded, const Color(0xFF1AAAE1), 'Assigned this week'),
      _Metric(_MetricType.completedProjects, 'Completed Projects', _completedProjects, Icons.task_alt_rounded, const Color(0xFF00B84A), 'Delivery complete'),
      _Metric(_MetricType.pendingProjects, 'Pending Projects', _pendingProjects, Icons.pending_actions_rounded, const Color(0xFFFA5600), 'Open delivery work'),
    ];
    return LayoutBuilder(builder: (context, constraints) {
      final columns = constraints.maxWidth >= 1200
          ? 4
          : constraints.maxWidth >= 850
              ? 3
              : constraints.maxWidth >= 520
                  ? 2
                  : 1;
      const gap = 12.0;
      final cardWidth = (constraints.maxWidth - gap * (columns - 1)) / columns;
      return Wrap(
        spacing: gap,
        runSpacing: gap,
        children: items.map((item) => SizedBox(width: cardWidth, child: _metricCard(item))).toList(),
      );
    });
  }

  Widget _metricCard(_Metric item) => Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () => _showMetricDetails(item),
          borderRadius: BorderRadius.circular(10),
          child: Container(
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: const Color(0xFFDCE6F2)),
              boxShadow: [
                BoxShadow(
                  color: item.color.withValues(alpha: .10),
                  blurRadius: 13,
                  offset: const Offset(0, 5),
                ),
              ],
            ),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            height: 32,
            color: item.color,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(children: [
              Container(
                width: 23,
                height: 23,
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(2),
                ),
                child: Icon(item.icon, color: item.color, size: 15),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  item.label,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
              const SizedBox(width: 23),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 9, 10, 10),
            child: Column(children: [
              Text(
                '${item.value}'.padLeft(2, '0'),
                style: const TextStyle(
                  color: _ink,
                  fontSize: 28,
                  fontWeight: FontWeight.w900,
                  height: 1,
                ),
              ),
              const SizedBox(height: 7),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: item.color.withValues(alpha: .10),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  item.caption,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: item.color,
                    fontSize: 9.5,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ]),
          ),
            ]),
          ),
        ),
      );

  List<Map<String, dynamic>> _metricRecords(_MetricType type) {
    final cardNewClients = _list(_taskCards['new_clients']);
    final cardHeldTasks = _list(_taskCards['hold_list']);
    switch (type) {
      case _MetricType.assignedClients:
        return _list(_summary['assignedClientsList']);
      case _MetricType.newClients:
        return cardNewClients.isNotEmpty
            ? cardNewClients
            : _list(_summary['newClientsList']);
      case _MetricType.heldTasks:
        return cardHeldTasks.isNotEmpty
            ? cardHeldTasks
            : _list(_summary['onHoldList']);
      case _MetricType.inactiveClients:
        return _list(_summary['inactiveTodayList']);
      case _MetricType.assignedProjects:
        return _projects;
      case _MetricType.newProjects:
        return _projects.where(_isNewAssignment).toList();
      case _MetricType.completedProjects:
        return _projects
            .where(
              (project) => '${project['status']}'.toUpperCase() == 'COMPLETED',
            )
            .toList();
      case _MetricType.pendingProjects:
        return _projects
            .where(
              (project) => '${project['status']}'.toUpperCase() != 'COMPLETED',
            )
            .toList();
    }
  }

  bool _isProjectMetric(_MetricType type) => switch (type) {
        _MetricType.assignedProjects ||
        _MetricType.newProjects ||
        _MetricType.completedProjects ||
        _MetricType.pendingProjects => true,
        _ => false,
      };

  String _metricDialogTitle(_MetricType type) => switch (type) {
        _MetricType.assignedClients => 'Assigned Clients & Allocated Tasks',
        _MetricType.newClients => 'New Client Assignments',
        _MetricType.heldTasks => 'Held Tasks',
        _MetricType.inactiveClients => 'Inactive Clients',
        _MetricType.assignedProjects => 'Assigned Software Projects',
        _MetricType.newProjects => 'New Project Assignments',
        _MetricType.completedProjects => 'Completed Software Projects',
        _MetricType.pendingProjects => 'Pending Software Projects',
      };

  String _recordTitle(_MetricType type, Map<String, dynamic> record) {
    if (_isProjectMetric(type)) {
      return '${record['name'] ?? 'Software project'}'.trim();
    }
    return '${record['clientName'] ?? record['client'] ?? record['company_name'] ?? record['name'] ?? 'Client'}'.trim();
  }

  String _recordSubtitle(_MetricType type, Map<String, dynamic> record) {
    final rawDate = '${record['submissionDate'] ?? record['submission_date'] ?? record['holdDate'] ?? record['inactiveDate'] ?? ''}'.trim();
    if (_isProjectMetric(type)) {
      final client = '${record['client_name'] ?? ''}'.trim();
      final target = '${record['target_date'] ?? ''}'.trim();
      return [client, if (target.isNotEmpty) 'Target: $target']
          .where((value) => value.isNotEmpty)
          .join('  •  ');
    }
    final note = '${record['note'] ?? ''}'.trim();
    return [note, if (rawDate.isNotEmpty) rawDate]
        .where((value) => value.isNotEmpty)
        .join('  •  ');
  }

  List<String> _recordChips(_MetricType type, Map<String, dynamic> record) {
    if (type == _MetricType.assignedClients) {
      final tasks = record['tasks'];
      return tasks is List
          ? tasks
              .map((task) => '$task'.trim())
              .where((task) => task.isNotEmpty)
              .toList()
          : const [];
    }
    if (type == _MetricType.heldTasks) {
      final task = '${record['task'] ?? ''}'.trim();
      return [if (task.isNotEmpty) task, 'On hold'];
    }
    if (type == _MetricType.inactiveClients) return const ['Inactive'];
    if (_isProjectMetric(type)) {
      final counts = Map<String, dynamic>.from(record['counts'] as Map? ?? {});
      final status = '${record['status'] ?? 'ACTIVE'}'.trim();
      final progress = _asInt(record['progress']);
      return [
        status,
        '$progress% complete',
        '${_asInt(counts['approved'])}/${_asInt(counts['total'])} approved',
      ];
    }
    return const ['New assignment'];
  }

  Future<void> _showMetricDetails(_Metric metric) async {
    final records = _metricRecords(metric.type);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        clipBehavior: Clip.antiAlias,
        insetPadding: const EdgeInsets.all(20),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 610, maxHeight: 620),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.fromLTRB(18, 15, 8, 15),
                color: metric.color,
                child: Row(children: [
                  Container(
                    width: 29,
                    height: 29,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Icon(metric.icon, size: 18, color: metric.color),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _metricDialogTitle(metric.type),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    onPressed: () => Navigator.of(dialogContext).pop(),
                    icon: const Icon(Icons.close_rounded, color: Colors.white),
                  ),
                ]),
              ),
              Flexible(
                child: records.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(30),
                          child: Column(mainAxisSize: MainAxisSize.min, children: [
                            Icon(metric.icon, color: metric.color.withValues(alpha: .55), size: 36),
                            const SizedBox(height: 10),
                            Text(
                              'No ${metric.label.toLowerCase()} right now.',
                              style: const TextStyle(color: _muted, fontSize: 13, fontWeight: FontWeight.w700),
                            ),
                          ]),
                        ),
                      )
                    : ListView.separated(
                        shrinkWrap: true,
                        padding: const EdgeInsets.all(14),
                        itemCount: records.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 9),
                        itemBuilder: (_, index) => _metricRecordCard(
                          metric,
                          records[index],
                          index,
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _metricRecordCard(
    _Metric metric,
    Map<String, dynamic> record,
    int index,
  ) {
    final subtitle = _recordSubtitle(metric.type, record);
    final chips = _recordChips(metric.type, record);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: metric.color.withValues(alpha: .20)),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Container(
          width: 26,
          height: 26,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: metric.color.withValues(alpha: .10),
            shape: BoxShape.circle,
          ),
          child: Text(
            '${index + 1}',
            style: TextStyle(color: metric.color, fontSize: 12, fontWeight: FontWeight.w900),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(
              _recordTitle(metric.type, record),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: _ink, fontSize: 13, fontWeight: FontWeight.w900),
            ),
            if (subtitle.isNotEmpty) ...[
              const SizedBox(height: 3),
              Text(subtitle, style: const TextStyle(color: _muted, fontSize: 11)),
            ],
            if (chips.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 5,
                runSpacing: 5,
                children: chips
                    .take(10)
                    .map(
                      (chip) => Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                        decoration: BoxDecoration(
                          color: metric.color.withValues(alpha: .09),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          chip,
                          style: TextStyle(color: metric.color, fontSize: 9.5, fontWeight: FontWeight.w800),
                        ),
                      ),
                    )
                    .toList(),
              ),
            ],
          ]),
        ),
      ]),
    );
  }

  Widget _projectsPanel() => Container(
        decoration: _box(),
        clipBehavior: Clip.antiAlias,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Container(
            padding: const EdgeInsets.fromLTRB(18, 15, 14, 14),
            color: const Color(0xFFF7FAFF),
            child: Row(children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(color: const Color(0xFFE8F0FF), borderRadius: BorderRadius.circular(9)),
                child: const Icon(Icons.developer_board_rounded, color: _blue, size: 19),
              ),
              const SizedBox(width: 10),
              const Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Assigned software projects', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w900, color: _ink)),
                  SizedBox(height: 2),
                  Text('Open a project to manage tasks in Tech Workspace.', style: TextStyle(fontSize: 11.5, color: _muted)),
                ]),
              ),
              TextButton.icon(
                onPressed: () =>
                    widget.onOpenTech?.call(const <String, dynamic>{}),
                icon: const Icon(Icons.arrow_forward_rounded, size: 16),
                label: const Text('Tech Workspace'),
              ),
            ]),
          ),
          if (_loading && _projects.isEmpty)
            const Padding(padding: EdgeInsets.all(26), child: Center(child: CircularProgressIndicator(strokeWidth: 2)))
          else if (_projects.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: Text('No software project has been assigned yet.', style: TextStyle(color: _muted, fontSize: 13))),
            )
          else
            Padding(
              padding: const EdgeInsets.all(12),
              child: LayoutBuilder(builder: (context, constraints) {
                final columns = constraints.maxWidth >= 1050 ? 3 : constraints.maxWidth >= 650 ? 2 : 1;
                const gap = 12.0;
                final width = (constraints.maxWidth - gap * (columns - 1)) / columns;
                return Wrap(
                  spacing: gap,
                  runSpacing: gap,
                  children: _projects
                      .asMap()
                      .entries
                      .map((entry) => SizedBox(
                            width: width,
                            child: _projectCard(entry.value, entry.key),
                          ))
                      .toList(),
                );
              }),
            ),
        ]),
      );

  Widget _projectCard(Map<String, dynamic> project, int index) {
    final status = '${project['status'] ?? 'ACTIVE'}'.toUpperCase();
    final counts = Map<String, dynamic>.from(project['counts'] as Map? ?? {});
    final progress = _asInt(project['progress']);
    final statusColor = switch (status) {
      'COMPLETED' => const Color(0xFF16A34A),
      'ON HOLD' => const Color(0xFFEA580C),
      'PLANNING' => const Color(0xFF7C3AED),
      _ => const [
          Color(0xFF0757D5),
          Color(0xFF7C3AED),
          Color(0xFF0891B2),
          Color(0xFF0F9D58),
          Color(0xFFDB2777),
          Color(0xFFD97706),
        ][index % 6],
    };
    return InkWell(
      onTap: () => widget.onOpenTech?.call({'project': '${project['name'] ?? ''}'}),
      borderRadius: BorderRadius.circular(14),
      child: Container(
        decoration: BoxDecoration(
          color: statusColor.withValues(alpha: .055),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: statusColor.withValues(alpha: .30)),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(
            padding: const EdgeInsets.fromLTRB(13, 11, 11, 11),
            decoration: BoxDecoration(
              color: statusColor,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(13)),
            ),
            child: Row(children: [
              const Icon(Icons.folder_open_rounded, size: 19, color: Colors.white),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${project['name'] ?? 'Software project'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w900, color: Colors.white, fontSize: 13),
                ),
              ),
              _statusChip(status, Colors.white),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 13, 14, 14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(
                '${project['client_name'] ?? 'Internal software delivery'}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: _muted, fontSize: 11.5, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 13),
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: LinearProgressIndicator(
                  value: progress / 100,
                  minHeight: 7,
                  color: statusColor,
                  backgroundColor: statusColor.withValues(alpha: .18),
                ),
              ),
              const SizedBox(height: 7),
              Row(children: [
                Text('$progress% complete', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: _ink)),
                const Spacer(),
                Text('${_asInt(counts['approved'])}/${_asInt(counts['total'])} approved', style: const TextStyle(fontSize: 10.5, color: _muted)),
              ]),
              Divider(height: 22, color: statusColor.withValues(alpha: .16)),
              Row(children: [
                _miniCount(Icons.pending_actions_rounded, _asInt(counts['added']) + _asInt(counts['in_progress']), 'Open'),
                const SizedBox(width: 12),
                _miniCount(Icons.pause_circle_outline_rounded, _asInt(counts['on_hold']), 'Hold'),
                const Spacer(),
                Icon(Icons.arrow_forward_rounded, color: statusColor, size: 17),
              ]),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _miniCount(IconData icon, int value, String label) => Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 13, color: _muted),
        const SizedBox(width: 4),
        Text('$value $label', style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: _muted)),
      ]);

  Widget _statusChip(String status, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(color: color.withValues(alpha: .20), borderRadius: BorderRadius.circular(20)),
        child: Text(status, style: TextStyle(fontSize: 8.5, color: color, fontWeight: FontWeight.w900, letterSpacing: .3)),
      );

  Widget _workQueueHeader() => Row(children: [
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(color: const Color(0xFFE8F0FF), borderRadius: BorderRadius.circular(10)),
          child: const Icon(Icons.view_list_rounded, size: 19, color: _blue),
        ),
        const SizedBox(width: 10),
        const Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Delivery work queue', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900, color: _ink)),
            SizedBox(height: 2),
            Text('Pending and weekly work from Employee Workspace + Tech Workspace.', style: TextStyle(fontSize: 11.5, color: _muted)),
          ]),
        ),
      ]);

  Widget _errorCard() => Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: const Color(0xFFFFF7ED), borderRadius: BorderRadius.circular(13), border: Border.all(color: const Color(0xFFFED7AA))),
        child: Row(children: [
          const Icon(Icons.cloud_off_rounded, color: Color(0xFFEA580C)),
          const SizedBox(width: 9),
          Expanded(child: Text(_error!, style: const TextStyle(color: Color(0xFF9A3412), fontSize: 12))),
          TextButton(onPressed: _load, child: const Text('Retry')),
        ]),
      );

  BoxDecoration _box() => BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _line),
        boxShadow: [BoxShadow(color: _blue.withValues(alpha: .045), blurRadius: 18, offset: const Offset(0, 6))],
      );
}

enum _MetricType {
  assignedClients,
  newClients,
  heldTasks,
  inactiveClients,
  assignedProjects,
  newProjects,
  completedProjects,
  pendingProjects,
}

class _Metric {
  final _MetricType type;
  final String label;
  final int value;
  final IconData icon;
  final Color color;
  final String caption;

  const _Metric(
    this.type,
    this.label,
    this.value,
    this.icon,
    this.color,
    this.caption,
  );
}
