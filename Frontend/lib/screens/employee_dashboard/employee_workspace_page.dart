import 'package:url_launcher/url_launcher.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:godigital_portal/services/authenticated_http.dart' as http;
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;

import '../../core/constants/employee_role.dart';
import 'package:godigital_portal/core/theme/premium_theme.dart';
import '../../services/api_config.dart';
import '../../services/auth_service.dart';
import '../../services/socket_auth.dart';
import 'content_calendar_screen.dart';
import 'workspace_my_tasks_section.dart';
import 'workspace_task_review_section.dart';
import 'task_actions.dart';
import 'additional_task_dialog.dart';
import 'package:godigital_portal/layouts/admin_layout.dart';

part 'admin_workspace_page.dart';

class EmployeeWorkspacePage extends StatefulWidget {
  final EmployeeRole role;
  final List<String> allowedPages;
  final String? initialSection;

  /// Called with a sidebar page name (e.g. 'Day Planner') when a workspace
  /// button should open another page. Wire it to the dashboard's page switch.
  final ValueChanged<String>? onNavigate;

  /// Open a specific client card + tab, e.g. from the top-bar running chip:
  /// {client, due_date: 'yyyy-mm-dd', section: 'My Tasks' | 'Content Calendar'}
  final Map<String, dynamic>? focus;

  /// Top-bar search text — filters the client cards by client name.
  final String searchQuery;

  const EmployeeWorkspacePage({
    super.key,
    required this.role,
    required this.allowedPages,
    this.initialSection,
    this.onNavigate,
    this.focus,
    this.searchQuery = '',
  });

  @override
  State<EmployeeWorkspacePage> createState() => _EmployeeWorkspacePageState();
}

class _EmployeeWorkspacePageState extends State<EmployeeWorkspacePage> {
  _WorkspaceClient? _selectedClient;
  // Client whose previous / current cards are open (key = _clientKey(name)).
  String? _openGroup;
  Map<String, dynamic>? _pendingFocus;
  String? _focusSection;
  int _focusStamp = 0;

  @override
  void initState() {
    super.initState();
    _pendingFocus = widget.focus;
  }

  @override
  void didUpdateWidget(covariant EmployeeWorkspacePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.focus != null && !identical(widget.focus, oldWidget.focus)) {
      // Go back to the card list; it reloads and opens the requested card.
      setState(() {
        _pendingFocus = widget.focus;
        _selectedClient = null;
        _focusStamp++;
      });
    }
  }

  /// Pick the card for a pending focus request once the cards are loaded.
  /// An additional task lives inside its client's existing card, so a focus
  /// on an additional task's own date opens that card on "Additional Tasks".
  void _applyFocus(List<_WorkspaceClient> clients) {
    final focus = _pendingFocus;
    if (focus == null) return;
    final name = _clientKey('${focus['client'] ?? ''}');
    final due = '${focus['due_date'] ?? ''}';
    final sameClient = clients
        .where((c) => _clientKey(c.name) == name)
        .toList();
    if (sameClient.isEmpty) {
      _pendingFocus = null;
      return;
    }
    bool viaExtra(_WorkspaceClient c) =>
        due.isNotEmpty &&
        c.additionalDates.any((x) => _dateKey(x) == _dateKey(due));
    final match = sameClient.firstWhere(
      (c) =>
          due.isNotEmpty &&
          (_dateKey(c.submissionDate) == _dateKey(due) || viaExtra(c)),
      orElse: () => sameClient.first,
    );
    setState(() {
      _selectedClient = match;
      _openGroup = _clientKey(match.name);
      _focusSection = viaExtra(match)
          ? 'Additional Tasks'
          : '${focus['section'] ?? 'My Tasks'}';
      _pendingFocus = null;
    });
  }

  /// 'Page Handler' / 'Ads Handler' when the Tasks Assign screen names this
  /// employee as such for the client (or they prepare its calendar), else null.
  String? _handlerRoleFor(_WorkspaceClient client) {
    for (final t in client.tasks) {
      if (t.role == 'Ads Handler') return 'Ads Handler';
    }
    for (final t in client.tasks) {
      if (t.role == 'Page Handler' || t.role == 'Content Calendar') {
        return 'Page Handler';
      }
    }
    return null;
  }

  List<_WorkspaceSection> _clientSections(_WorkspaceClient client) {
    final pages = widget.allowedPages.toSet();
    final sections = <_WorkspaceSection>[
      _WorkspaceSection('My Tasks', Icons.task_alt_rounded),
    ];
    if (pages.contains('Additional Task') ||
        client.additionalDates.isNotEmpty) {
      sections.add(
        _WorkspaceSection('Additional Tasks', Icons.add_task_rounded),
      );
    }
    // The Content Calendar belongs to the client's assignment (Tasks Assign):
    // it shows when this employee is the Page / Ads Handler for THIS client,
    // whatever their job role is.
    final canSeeContentCalendar = _handlerRoleFor(client) != null;
    if (canSeeContentCalendar) {
      sections.add(
        _WorkspaceSection('Content Calendar', Icons.event_note_rounded),
      );
    }

    // Completed rows move here until a manager approves / asks for rework.
    sections.add(_WorkspaceSection('Task Review', Icons.fact_check_rounded));
    if (pages.contains('Chat') || pages.contains('Notifications')) {
      sections.add(_WorkspaceSection('Team Chat', Icons.forum_rounded));
    }
    sections.add(_WorkspaceSection('Live Tracking', Icons.timer_rounded));
    return sections;
  }

  String _dateKey(String value) {
    final parsed = DateTime.tryParse(value.trim());
    if (parsed == null) return value.trim().toLowerCase();
    return '${parsed.year.toString().padLeft(4, '0')}-'
        '${parsed.month.toString().padLeft(2, '0')}-'
        '${parsed.day.toString().padLeft(2, '0')}';
  }

  /// Who gets the "Add Additional Task" button: Page Handler, Ads Handler
  /// and Web Developer employees.
  bool _canAddTask(String loginRole) =>
      widget.role == EmployeeRole.pageHandler ||
      widget.role == EmployeeRole.adsHandler ||
      _isWebDeveloper(loginRole);

  /// Web Developer / Website Designer / Developer. Checks the login role
  /// text (e.g. "Web Developer"), the role title and the enum name, because
  /// the app may map a web developer to a role whose title has no
  /// "developer" in it.
  bool _isWebDeveloper(String loginRole) {
    final texts = [loginRole, widget.role.title, '${widget.role}'];
    for (final t in texts) {
      final r = t.toLowerCase().replaceAll(RegExp(r'[^a-z]'), '');
      if (r.contains('developer') ||
          r.contains('webdev') ||
          r.contains('website') ||
          r.contains('webdesign')) {
        return true;
      }
    }
    return false;
  }

  /// "Add Additional Task" → form → open the new card on My Tasks.
  Future<void> _openAddTask(
    String employeeName,
    String token, {
    String? client,
  }) async {
    final created = await AdditionalTaskDialog.show(
      context,
      employeeName: employeeName,
      token: token,
      initialClient: client,
    );
    if (!mounted || created == null) return;
    setState(() {
      _pendingFocus = {
        'client': created['client'],
        'due_date': created['due_date'],
        'section': 'Additional Tasks',
      };
      _selectedClient = null;
      _focusStamp++; // reload the cards, then open the new one
    });
  }

  int _initialClientSectionIndex(List<_WorkspaceSection> sections) {
    final requested = _focusSection ?? widget.initialSection;
    final requestedIndex = sections.indexWhere(
      (section) => section.title == requested,
    );
    if (requestedIndex >= 0) return requestedIndex;
    final tasksIndex = sections.indexWhere(
      (section) => section.title == 'My Tasks',
    );
    return tasksIndex < 0 ? 0 : tasksIndex;
  }

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthService>();
    final user = auth.user;
    final employeeName =
        (user?['fullName'] ?? user?['full_name'] ?? user?['name'] ?? '')
            .toString()
            .trim();
    final employeeId = int.tryParse((user?['id'] ?? '').toString()) ?? 0;
    final rawRole = (auth.userRole ?? widget.role.title).trim();

    return PremiumTheme.wrap(
      context,
      Container(
        color: const Color(0xFFF4F7FC),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: _selectedClient == null
                  ? _ClientWorkspace(
                      key: ValueKey('client-cards-$_focusStamp'),
                      employeeName: employeeName,
                      role: widget.role,
                      onAddTask: _canAddTask(rawRole)
                          ? () => _openAddTask(employeeName, auth.token ?? '')
                          : null,
                      // Page/Ads handlers must load their assigned clients just
                      // like the reference Client sidebar, even if the standalone
                      // Assigned Task page is not enabled for their account.
                      // Every role sees the tasks the admin assigned to them
                      // (developer, UI/UX … included), not only handlers.
                      showAssignedTasks: true,
                      showAdditionalTasks: widget.allowedPages.contains(
                        'Additional Task',
                      ),
                      searchQuery: widget.searchQuery,
                      onClientsLoaded: (clients) {
                        if (_pendingFocus != null) {
                          _applyFocus(clients);
                          return;
                        }
                        final selectedClient = _selectedClient;
                        if (selectedClient == null) return;
                        for (final client in clients) {
                          if (client.name.toLowerCase() ==
                                  selectedClient.name.toLowerCase() &&
                              _dateKey(client.submissionDate) ==
                                  _dateKey(selectedClient.submissionDate)) {
                            setState(() => _selectedClient = client);
                            break;
                          }
                        }
                      },
                      openGroup: _openGroup,
                      onOpenGroup: (key) => setState(() => _openGroup = key),
                      onSelectClient: (client) {
                        setState(() {
                          _focusSection = null;
                          _selectedClient = client;
                        });
                      },
                    )
                  : _buildClientWorkspace(
                      employeeName,
                      employeeId,
                      auth.token ?? '',
                      rawRole,
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildClientWorkspace(
    String employeeName,
    int employeeId,
    String authToken,
    String rawRole,
  ) {
    final client = _selectedClient!;
    final sections = _clientSections(client);

    return DefaultTabController(
      key: ValueKey(
        '${client.name}:${client.submissionDate}:${sections.map((item) => item.title).join()}:${_focusSection ?? ''}',
      ),
      length: sections.length,
      initialIndex: _initialClientSectionIndex(sections),
      child: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFFE5F1FF), Color(0xFFF3F8FF)],
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
              child: _EmployeeClientHeader(
                client: client,
                role: widget.role.title,
                onAllClients: () => setState(() {
                  _selectedClient = null;
                  _openGroup = null;
                  _focusSection = null;
                }),
                onBack: () => setState(() {
                  _selectedClient = null;
                  _openGroup = _clientKey(client.name);
                  _focusSection = null;
                }),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Container(
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFCCDEF7)),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x142563EB),
                      blurRadius: 13,
                      offset: Offset(0, 4),
                    ),
                  ],
                ),
                child: _CountedTabBar(
                  key: ValueKey(
                    'tabs-${client.name}-${client.submissionDate}-${client.additionalDates.join()}',
                  ),
                  sections: sections,
                  clientName: client.name,
                  submissionDate: client.submissionDate,
                  extraDates: client.additionalDates,
                  additionalOpen: client.additionalOpen,
                  additionalOpenSameDate: client.additionalSameDateOpen,
                  employeeName: employeeName,
                  authToken: authToken,
                ),
              ),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: TabBarView(
                children: [
                  for (final section in sections)
                    _WorkspaceTabKeepAlive(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (section.title != 'Task Review')
                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                              child: Text(
                                section.title,
                                style: const TextStyle(
                                  color: Color(0xFF102654),
                                  fontWeight: FontWeight.w800,
                                  fontSize: 20,
                                ),
                              ),
                            ),
                          Expanded(
                            child: _buildClientSection(
                              section,
                              client,
                              employeeName,
                              employeeId,
                              authToken,
                              rawRole,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildClientSection(
    _WorkspaceSection section,
    _WorkspaceClient client,
    String employeeName,
    int employeeId,
    String authToken,
    String rawRole,
  ) {
    switch (section.title) {
      case 'My Tasks':
        return WorkspaceMyTasksSection(
          key: ValueKey('my-tasks-${client.name}-${client.submissionDate}'),
          // Additional work lives in its own tab (except on a card that only
          // has additional work).
          view: client.additionalOnly ? null : 'main',
          clientName: client.name,
          submissionDate: client.submissionDate,
          employeeName: employeeName,
          authToken: authToken,
          onOpenDayPlanner: widget.onNavigate == null
              ? null
              : () => widget.onNavigate!('Day Planner'),
        );
      case 'Additional Tasks':
        // No additional task attached to this card → plain list.
        if (client.additionalDates.isEmpty) {
          return _ClientTasksSection(client: client, includeAdditional: true);
        }
        // Each additional task keeps its own submit date: its work is loaded
        // (and later reviewed) by that date, never with the whole card.
        return _DateSwitcher(
          key: ValueKey('add-${client.name}-${client.additionalDates.join()}'),
          entries: [
            for (final d in client.additionalDates)
              (label: 'Additional · ${_formatDate(d)}', date: d),
          ],
          builder: (date) => WorkspaceMyTasksSection(
            key: ValueKey('add-tasks-${client.name}-$date'),
            view: 'additional',
            clientName: client.name,
            submissionDate: date,
            employeeName: employeeName,
            authToken: authToken,
            onOpenDayPlanner: widget.onNavigate == null
                ? null
                : () => widget.onNavigate!('Day Planner'),
          ),
        );
      case 'Content Calendar':
        return ContentCalendarScreen(
          key: ValueKey(client.name),
          apiBaseUrl: ApiConfig.baseUrl,
          authToken: authToken,
          currentUserId: employeeId,
          currentUserName: employeeName,
          currentUserRole: _handlerRoleFor(client) ?? rawRole,
          viaAssignment: true,
          initialClient: {
            'client_name': client.name,
            'submission_date': client.submissionDate,
          },
          myTasksMode: true,
        );
      case 'Task Review':
        if (client.additionalDates.isEmpty) {
          return WorkspaceTaskReviewSection(
            key: ValueKey(
              'task-review-${client.name}-${client.submissionDate}',
            ),
            clientName: client.name,
            submissionDate: client.submissionDate,
            employeeName: employeeName,
            authToken: authToken,
            premiumWorkspace: true,
          );
        }
        // Main work and each additional task are reviewed separately.
        return _DateSwitcher(
          key: ValueKey('rev-${client.name}-${client.additionalDates.join()}'),
          entries: [
            (
              label: 'Main · ${_formatDate(client.submissionDate)}',
              date: client.submissionDate,
            ),
            for (final d in client.additionalDates)
              if (_dayKey(d) != _dayKey(client.submissionDate))
                (label: 'Additional · ${_formatDate(d)}', date: d),
          ],
          builder: (date) => WorkspaceTaskReviewSection(
            key: ValueKey('task-review-${client.name}-$date'),
            clientName: client.name,
            submissionDate: date,
            employeeName: employeeName,
            authToken: authToken,
            premiumWorkspace: true,
          ),
        );
      case 'Team Chat':
        return _WorkspaceTeamChat(
          key: ValueKey('chat-${client.name}'),
          employeeName: employeeName,
          clientName: client.name,
          premiumWorkspace: true,
        );
      case 'Live Tracking':
        return _ClientLiveTrackingSection(
          client: client,
          employeeName: employeeName,
          authToken: authToken,
        );
      default:
        return const Center(
          child: Text('This client workspace section is unavailable.'),
        );
    }
  }
}

/// Chips that switch the date a section (Additional Tasks / Task Review)
/// loads its data for.
class _DateSwitcher extends StatefulWidget {
  final List<({String label, String date})> entries;
  final Widget Function(String date) builder;

  const _DateSwitcher({
    super.key,
    required this.entries,
    required this.builder,
  });

  @override
  State<_DateSwitcher> createState() => _DateSwitcherState();
}

class _DateSwitcherState extends State<_DateSwitcher> {
  int _i = 0;

  @override
  Widget build(BuildContext context) {
    final i = _i.clamp(0, widget.entries.length - 1);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.entries.length > 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (var k = 0; k < widget.entries.length; k++)
                  ChoiceChip(
                    label: Text(widget.entries[k].label),
                    selected: k == i,
                    onSelected: (_) => setState(() => _i = k),
                  ),
              ],
            ),
          ),
        Expanded(child: widget.builder(widget.entries[i].date)),
      ],
    );
  }
}

class _WorkspaceHeader extends StatelessWidget {
  final int clientCount;
  final VoidCallback? onAddTask;

  const _WorkspaceHeader({required this.clientCount, this.onAddTask});

  @override
  Widget build(BuildContext context) {
    final addAction = onAddTask == null
        ? null
        : FilledButton.icon(
            onPressed: onAddTask,
            style: FilledButton.styleFrom(
              backgroundColor: Colors.white,
              foregroundColor: const Color(0xFF102D69),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(11),
              ),
            ),
            icon: const Icon(Icons.add_rounded, size: 18),
            label: const Text('Add Additional Task'),
          );

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(17),
        border: Border.all(color: const Color(0xFF419AFF)),
        gradient: const LinearGradient(
          colors: [Color(0xFF061640), Color(0xFF07339E), Color(0xFF005AE8)],
          stops: [0, .56, 1],
        ),
        boxShadow: const [
          BoxShadow(
            color: Color(0x502563EB),
            blurRadius: 16,
            offset: Offset(0, 5),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          Positioned(
            right: -66,
            top: 20,
            child: IgnorePointer(
              child: Container(
                width: 450,
                height: 170,
                transform: Matrix4.rotationZ(-.24),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(120),
                  gradient: const LinearGradient(
                    colors: [Color(0x001E90FF), Color(0x665CCAFF)],
                  ),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final title = Row(
                  children: [
                    const Icon(
                      Icons.groups_2_outlined,
                      size: 33,
                      color: Colors.white,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            'My Clients',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 22,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          Text(
                            '$clientCount assigned ${clientCount == 1 ? 'client' : 'clients'}',
                            style: const TextStyle(
                              color: Color(0xFFE0EDFF),
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                );

                if (addAction == null) return title;
                if (constraints.maxWidth < 480 ||
                    MediaQuery.textScalerOf(context).scale(14) > 20) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [title, const SizedBox(height: 8), addAction],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: title),
                    const SizedBox(width: 12),
                    addAction,
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Workspace tabs with live count badges:
///   My Tasks         → rows still to do (tooltip lists the categories)
///   Additional Tasks → pending rows of the additional tasks on this card
///   Task Review      → team work waiting for this Ads / Page Handler's decision
///                      (main work + additional tasks)
class _CountedTabBar extends StatefulWidget {
  final List<_WorkspaceSection> sections;
  final String clientName;
  final String submissionDate;
  // Own submit dates of additional tasks attached to this card.
  final List<String> extraDates;
  // Open additional rows (all dates) and the part sharing the card's own date.
  final int additionalOpen;
  final int additionalOpenSameDate;
  final String employeeName;
  final String authToken;

  const _CountedTabBar({
    super.key,
    required this.sections,
    required this.clientName,
    required this.submissionDate,
    this.extraDates = const [],
    this.additionalOpen = 0,
    this.additionalOpenSameDate = 0,
    required this.employeeName,
    required this.authToken,
  });

  @override
  State<_CountedTabBar> createState() => _CountedTabBarState();
}

class _CountedTabBarState extends State<_CountedTabBar> {
  int _myPending = 0;
  String _myTooltip = '';
  int _toReview = 0;
  io.Socket? _socket;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _load();
    _socket = io.io(
      ApiConfig.socketUrl,
      io.OptionBuilder()
          .setTransports(['websocket'])
          .setAuthFn(authenticateSocket)
          .enableForceNew()
          .disableAutoConnect()
          .build(),
    )..connect();
    void refresh(dynamic _) {
      _debounce?.cancel();
      _debounce = Timer(const Duration(milliseconds: 500), () {
        if (mounted) _load();
      });
    }

    _socket!
      ..on('task_updated', refresh)
      ..on('calendar:assigned', refresh);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _socket?.dispose();
    super.dispose();
  }

  int _n(dynamic v) => int.tryParse('${v ?? 0}') ?? 0;

  Future<Map?> _counts(String raw) async {
    final date = raw.length >= 10 ? raw.substring(0, 10) : raw;
    final uri = Uri.parse('${ApiConfig.baseUrl}/workspace-tasks/counts')
        .replace(
          queryParameters: {
            'employee': widget.employeeName,
            'client': widget.clientName,
            'date': date,
          },
        );
    final res = await http.get(
      uri,
      headers: {
        if (widget.authToken.isNotEmpty)
          'Authorization': 'Bearer ${widget.authToken}',
      },
    );
    if (res.statusCode != 200) return null;
    return jsonDecode(res.body)['data'] as Map?;
  }

  Future<void> _load() async {
    try {
      final main = await _counts(widget.submissionDate);
      if (main == null || !mounted) return;
      final my = main['my_tasks'] as Map? ?? {};
      var toReview = _n((main['review'] as Map?)?['to_review']);
      for (final d in widget.extraDates) {
        // Same date as the card is already inside the main counts.
        if (_dayKey(d) == _dayKey(widget.submissionDate)) continue;
        final data = await _counts(d);
        if (data == null) continue;
        toReview += _n((data['review'] as Map?)?['to_review']);
      }
      if (!mounted) return;
      final categories = (my['by_category'] as List? ?? [])
          .whereType<Map>()
          .map((c) => '${c['name']}: ${c['pending']}')
          .join('\n');
      setState(() {
        _myPending = _n(my['pending']);
        _myTooltip = categories;
        _toReview = toReview;
      });
    } catch (_) {
      // Badges are optional — keep the last values on a network hiccup.
    }
  }

  Widget _tab(_WorkspaceSection section) {
    final count = switch (section.title) {
      'My Tasks' =>
        _myPending > widget.additionalOpenSameDate
            ? _myPending - widget.additionalOpenSameDate
            : 0,
      'Additional Tasks' => widget.additionalOpen,
      'Task Review' => _toReview,
      _ => 0,
    };
    Widget icon = Icon(section.icon, size: 17);
    if (count > 0) {
      icon = Badge(
        label: Text('$count'),
        backgroundColor: const Color(0xFFDC2626),
        child: icon,
      );
    }
    final tab = Tab(
      height: 40,
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: const Color(0xFFCDDEF8)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            icon,
            const SizedBox(width: 7),
            Flexible(
              child: Text(
                section.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
    final tip = section.title == 'My Tasks' && _myTooltip.isNotEmpty
        ? 'Pending in My Tasks\n$_myTooltip'
        : section.title == 'Task Review' && _toReview > 0
        ? '$_toReview team task(s) waiting for your review'
        : null;
    return tip == null ? tab : Tooltip(message: tip, child: tab);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        const labelStyle = TextStyle(fontSize: 12, fontWeight: FontWeight.w800);
        final availablePerTab =
            (constraints.maxWidth - 12) / widget.sections.length;
        final textStyle =
            Theme.of(context).textTheme.titleSmall?.merge(labelStyle) ??
            labelStyle;
        final scrollable = widget.sections.any((section) {
          final painter = TextPainter(
            text: TextSpan(text: section.title, style: textStyle),
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
            maxLines: 1,
          )..layout();
          final fits = painter.width + 50 <= availablePerTab;
          painter.dispose();
          return !fits;
        });
        return TabBar(
          isScrollable: scrollable,
          tabAlignment: scrollable ? TabAlignment.start : TabAlignment.fill,
          padding: const EdgeInsets.all(6),
          labelPadding: const EdgeInsets.symmetric(horizontal: 3),
          dividerHeight: 0,
          labelColor: Colors.white,
          unselectedLabelColor: const Color(0xFF102654),
          labelStyle: labelStyle,
          unselectedLabelStyle: const TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
          ),
          indicatorSize: TabBarIndicatorSize.tab,
          indicatorPadding: const EdgeInsets.symmetric(
            horizontal: 3,
            vertical: 2,
          ),
          indicator: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            gradient: const LinearGradient(
              colors: [Color(0xFF093DB8), Color(0xFF0064E2)],
            ),
            boxShadow: const [
              BoxShadow(
                color: Color(0x332563EB),
                blurRadius: 8,
                offset: Offset(0, 2),
              ),
            ],
          ),
          tabs: [for (final section in widget.sections) _tab(section)],
        );
      },
    );
  }
}

class _WorkspaceSection {
  final String title;
  final IconData icon;

  const _WorkspaceSection(this.title, this.icon);
}

class _WorkspaceTabKeepAlive extends StatefulWidget {
  final Widget child;

  const _WorkspaceTabKeepAlive({required this.child});

  @override
  State<_WorkspaceTabKeepAlive> createState() => _WorkspaceTabKeepAliveState();
}

class _WorkspaceTabKeepAliveState extends State<_WorkspaceTabKeepAlive>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}

class _EmployeeClientHeader extends StatefulWidget {
  final _WorkspaceClient client;
  final String role;
  final VoidCallback onAllClients;
  final VoidCallback onBack;

  const _EmployeeClientHeader({
    required this.client,
    required this.role,
    required this.onAllClients,
    required this.onBack,
  });

  @override
  State<_EmployeeClientHeader> createState() => _EmployeeClientHeaderState();
}

class _EmployeeClientHeaderState extends State<_EmployeeClientHeader> {
  bool _showDetails = false;

  @override
  Widget build(BuildContext context) {
    final client = widget.client;
    final compactButton = OutlinedButton.styleFrom(
      foregroundColor: const Color(0xFF1648A7),
      backgroundColor: const Color(0xFFF9FCFF),
      side: const BorderSide(color: Color(0xFFACC9F3)),
      minimumSize: const Size(0, 34),
      visualDensity: VisualDensity.compact,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
              onPressed: widget.onAllClients,
              style: compactButton,
              icon: const Icon(Icons.grid_view_rounded, size: 16),
              label: const Text('All Clients'),
            ),
            OutlinedButton.icon(
              onPressed: widget.onBack,
              style: compactButton,
              icon: const Icon(Icons.arrow_back_rounded, size: 16),
              label: const Text('Back'),
            ),
          ],
        ),
        const SizedBox(height: 7),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Color(0xFF061640), Color(0xFF07339E), Color(0xFF005AE8)],
              stops: [0, .56, 1],
            ),
            border: Border.all(color: const Color(0xFF60A5FA)),
            borderRadius: BorderRadius.circular(13),
            boxShadow: const [
              BoxShadow(
                color: Color(0x362563EB),
                blurRadius: 13,
                offset: Offset(0, 4),
              ),
            ],
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final name = Text(
                client.name,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.w800,
                ),
              );
              final date = Text(
                'Submit ${_formatDate(client.submissionDate)}',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              );
              final progress = Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      '${client.progress}% approved',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: constraints.maxWidth < 340 ? 52 : 88,
                    child: LinearProgressIndicator(
                      value: (client.progress / 100).clamp(0.0, 1.0).toDouble(),
                      minHeight: 5,
                      color: const Color(0xFFBFE9FF),
                      backgroundColor: const Color(0x557AC5FF),
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ],
              );
              final details = TextButton.icon(
                onPressed: () => setState(() => _showDetails = !_showDetails),
                style: TextButton.styleFrom(
                  foregroundColor: Colors.white,
                  backgroundColor: const Color(0x22FFFFFF),
                  visualDensity: VisualDensity.compact,
                ),
                icon: Icon(
                  _showDetails ? Icons.expand_less : Icons.expand_more,
                  size: 16,
                ),
                label: Text(_showDetails ? 'Hide details' : 'Show details'),
              );
              return Wrap(
                spacing: 15,
                runSpacing: 5,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [name, date, progress, details],
              );
            },
          ),
        ),
        if (_showDetails)
          Container(
            margin: const EdgeInsets.only(top: 7),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: const Color(0xFFCCDEF7)),
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  Text('${widget.role} workspace'),
                  for (final stat in _ContentTypeStat.fromTasks(client.tasks))
                    Padding(
                      padding: const EdgeInsets.only(left: 7),
                      child: Chip(
                        avatar: Icon(stat.icon, size: 14, color: stat.color),
                        label: Text('${stat.label} ${stat.done}/${stat.total}'),
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _ClientContextHeader extends StatefulWidget {
  final _WorkspaceClient client;
  final String role;
  final String employeeName;
  final VoidCallback onBack;

  const _ClientContextHeader({
    required this.client,
    required this.role,
    required this.employeeName,
    required this.onBack,
  });

  @override
  State<_ClientContextHeader> createState() => _ClientContextHeaderState();
}

class _ClientContextHeaderState extends State<_ClientContextHeader> {
  // Remembered while the app is open, so the choice sticks between clients.
  static bool _collapsed = false;

  @override
  Widget build(BuildContext context) {
    final client = widget.client;
    final toggle = TextButton.icon(
      onPressed: () => setState(() => _collapsed = !_collapsed),
      style: TextButton.styleFrom(
        foregroundColor: const Color(0xFF1456C0),
        backgroundColor: const Color(0xFFEFF5FF),
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      ),
      icon: Icon(
        _collapsed ? Icons.unfold_more_rounded : Icons.unfold_less_rounded,
        size: 17,
      ),
      label: Text(
        _collapsed ? 'Show details' : 'Hide details',
        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
      ),
    );
    final back = TextButton.icon(
      onPressed: widget.onBack,
      icon: const Icon(Icons.arrow_back_rounded, size: 17),
      label: const Text('All clients'),
    );

    if (_collapsed) {
      // Hidden: only the way back (+ the toggle to open it again).
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0xFFE2E8F0)),
        ),
        child: Row(children: [back, const Spacer(), toggle]),
      );
    }

    return AnimatedSize(
      duration: const Duration(milliseconds: 180),
      alignment: Alignment.topCenter,
      child: Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: const Color(0xFFE2E8F0)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      back,
                      Text(
                        client.name,
                        style: const TextStyle(
                          color: Color(0xFF14213D),
                          fontWeight: FontWeight.w800,
                          fontSize: 19,
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFEAF2FF),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(
                          '${widget.role} workspace',
                          style: const TextStyle(
                            color: Color(0xFF1456C0),
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                toggle,
              ],
            ),
            const SizedBox(height: 4),
            Text(
              [
                if (widget.employeeName.isNotEmpty)
                  'Welcome, ${widget.employeeName}',
                'Client workspace',
                'Submit date: ${_formatDate(client.submissionDate)}',
              ].join(' · '),
              style: const TextStyle(color: Color(0xFF64748B), fontSize: 12),
            ),
            const SizedBox(height: 14),
            _ClientStatTiles(client: client),
            const SizedBox(height: 12),
            Row(
              children: [
                Text(
                  '${client.progress}% approved',
                  style: const TextStyle(
                    color: Color(0xFF1456C0),
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                  ),
                ),

                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: LinearProgressIndicator(
                      value: client.progress / 100,
                      minHeight: 7,
                      backgroundColor: const Color(0xFFE8EEF8),
                      color: const Color(0xFF1A68D1),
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

/// One box per content type allocated on this client (Content Calendar,
/// Creative Poster, Voice Over, Motion Graphics, Facebook …) showing
/// approved / total rows. Used on the client card and in the opened client
/// header. Only types that exist on this client are shown.
///
/// On the fixed-height client card ([compact]) the boxes only use the height
/// that is left, so the card never overflows: when more types exist than fit,
/// the last box shows "+N more".
class _ClientStatTiles extends StatelessWidget {
  final _WorkspaceClient client;
  final bool compact;
  final double tileHeight;

  const _ClientStatTiles({
    required this.client,
    this.compact = false,
    this.tileHeight = 104,
  });

  @override
  Widget build(BuildContext context) {
    final items = _ContentTypeStat.fromTasks(client.tasks);
    if (items.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        // GODIGITAL_PORTRAIT_TILES_V1
        // Every task box has the same fixed portrait size.
        const spacing = 8.0;
        const tileWidth = 82.0;
        var columns = ((constraints.maxWidth + spacing) / (tileWidth + spacing))
            .floor();
        if (columns < 1) columns = 1;
        if (columns > 8) columns = 8;

        final neededRows = (items.length + columns - 1) ~/ columns;
        var rows = neededRows;
        if (constraints.maxHeight.isFinite) {
          final fit =
              ((constraints.maxHeight + spacing) / (tileHeight + spacing))
                  .floor();
          if (fit < rows) rows = fit < 1 ? 1 : fit;
        }
        final capacity = rows * columns;
        final overflow = items.length > capacity;
        final shown = overflow ? items.take(capacity - 1).toList() : items;
        final hidden = items.length - shown.length;

        final tiles = <Widget>[
          for (final s in shown) _ContentTypeTile(stat: s, compact: compact),
          if (overflow)
            _MoreTypesTile(
              count: hidden,
              names: items.skip(shown.length).map((s) => s.label).toList(),
              compact: compact,
            ),
        ];

        final gridWidth = columns * tileWidth + (columns - 1) * spacing;
        return Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: gridWidth,
            child: Wrap(
              spacing: spacing,
              runSpacing: spacing,
              children: [
                for (final t in tiles)
                  SizedBox(width: tileWidth, height: tileHeight, child: t),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Approved / total rows of one content type on a client card.
class _ContentTypeStat {
  final String label;
  final IconData icon;
  final Color color;
  final int done;
  final int total;

  const _ContentTypeStat({
    required this.label,
    required this.icon,
    required this.color,
    required this.done,
    required this.total,
  });

  bool get isComplete => total > 0 && done >= total;

  /// Groups the card's tasks by content type. The task data has no separate
  /// type field, so the type comes from the task name (the deliverable name
  /// from Tasks Assign, e.g. "Creative Poster" or
  /// "Content Calendar · Creative Poster"). Every "Content Calendar · …"
  /// category is counted inside one Content Calendar box.
  static List<_ContentTypeStat> fromTasks(List<_WorkspaceTask> tasks) {
    final order = <String>[];
    final labels = <String, String>{};
    final done = <String, int>{};
    final total = <String, int>{};
    for (final t in tasks) {
      final label = _contentTypeLabel(t);
      if (label.isEmpty) continue;
      final key = label.toLowerCase();
      if (!labels.containsKey(key)) {
        order.add(key);
        labels[key] = label;
      }
      final rows = t.total < 1 ? 1 : t.total;
      total[key] = (total[key] ?? 0) + rows;
      done[key] =
          (done[key] ?? 0) +
          (t.completedCount > rows ? rows : t.completedCount);
    }
    return [
      for (final key in order)
        () {
          final (icon, color) = _contentTypeVisual(labels[key]!);
          return _ContentTypeStat(
            label: labels[key]!,
            icon: icon,
            color: color,
            done: done[key] ?? 0,
            total: total[key] ?? 0,
          );
        }(),
    ];
  }
}

String _contentTypeLabel(_WorkspaceTask t) {
  var name = t.name.trim();
  if (t.role == 'Content Calendar' ||
      name.toLowerCase().startsWith('content calendar')) {
    return 'Content Calendar';
  }
  // "Creative Poster (3)" → "Creative Poster"
  name = name.replaceAll(RegExp(r'\s*\(\d+\)\s*$'), '').trim();
  if (name.isEmpty) return '';
  // Tidy casing: "creative poster" / "CREATIVE POSTER" → "Creative Poster".
  final lettersOnly = name.replaceAll(RegExp(r'[^A-Za-z]'), '');
  final allUpper =
      lettersOnly.isNotEmpty &&
      lettersOnly == lettersOnly.toUpperCase() &&
      lettersOnly.length > 4;
  final allLower = name == name.toLowerCase();
  if (allUpper || allLower) {
    name = name
        .split(RegExp(r'\s+'))
        .map(
          (w) =>
              w.isEmpty ? w : w[0].toUpperCase() + w.substring(1).toLowerCase(),
        )
        .join(' ');
  }
  return name;
}

/// Icon + accent colour for a content type, matched on words in its name.
(IconData, Color) _contentTypeVisual(String label) {
  final s = label.toLowerCase();
  bool has(List<String> words) => words.any(s.contains);

  if (has(['content calendar', 'calendar'])) {
    return (Icons.calendar_month_rounded, const Color(0xFF16A34A));
  }
  if (has(['facebook', 'fb '])) {
    return (Icons.facebook, const Color(0xFF1877F2));
  }
  if (has(['instagram', 'insta'])) {
    return (Icons.camera_alt_rounded, const Color(0xFFE1306C));
  }
  if (has(['youtube', 'yt '])) {
    return (Icons.smart_display_rounded, const Color(0xFFFF0000));
  }
  if (has(['linkedin'])) {
    return (Icons.business_center_rounded, const Color(0xFF0A66C2));
  }
  if (has(['whatsapp'])) {
    return (Icons.chat_rounded, const Color(0xFF25D366));
  }
  if (has(['twitter', ' x post', 'tweet'])) {
    return (Icons.alternate_email_rounded, const Color(0xFF0F172A));
  }
  if (has(['voice', 'dubbing', 'audio', 'podcast'])) {
    return (Icons.mic_rounded, const Color(0xFF7C3AED));
  }
  if (has(['motion', 'animation', 'gif'])) {
    return (Icons.animation_rounded, const Color(0xFFDB2777));
  }
  if (has(['reel', 'short'])) {
    return (Icons.movie_filter_rounded, const Color(0xFFEA580C));
  }
  if (has(['video', 'vedio', 'edit'])) {
    return (Icons.videocam_rounded, const Color(0xFFDC2626));
  }
  if (has(['carousel'])) {
    return (Icons.view_carousel_rounded, const Color(0xFF0891B2));
  }
  if (has(['story', 'stories'])) {
    return (Icons.amp_stories_rounded, const Color(0xFFC026D3));
  }
  if (has(['poster', 'creative', 'banner', 'flyer', 'design', 'post'])) {
    return (Icons.palette_rounded, const Color(0xFFEA580C));
  }
  if (has(['logo', 'brand'])) {
    return (Icons.brush_rounded, const Color(0xFF9333EA));
  }
  if (has(['photo', 'shoot', 'image'])) {
    return (Icons.photo_camera_rounded, const Color(0xFF0D9488));
  }
  if (has(['gmb', 'google business', 'google my business', 'gbp'])) {
    return (Icons.storefront_rounded, const Color(0xFF1A73E8));
  }
  if (has(['ads', 'ad ', 'campaign', 'meta', 'google'])) {
    return (Icons.campaign_rounded, const Color(0xFFD97706));
  }
  if (has(['seo'])) {
    return (Icons.travel_explore_rounded, const Color(0xFF059669));
  }
  if (has(['website', 'landing', 'web'])) {
    return (Icons.language_rounded, const Color(0xFF2563EB));
  }
  if (has(['blog', 'article', 'caption', 'script', 'copy', 'content'])) {
    return (Icons.article_rounded, const Color(0xFF475569));
  }
  if (has(['report', 'analytics', 'insight'])) {
    return (Icons.insights_rounded, const Color(0xFF4F46E5));
  }
  return (Icons.task_alt_rounded, const Color(0xFF0757D5));
}

/// Shared look of a content-type box: soft gradient in the type's colour,
/// and a lift + glow when the mouse is over it.
class _GlowTile extends StatefulWidget {
  final Color color;
  final String tooltip;
  final bool compact;
  final Widget child;

  const _GlowTile({
    required this.color,
    required this.tooltip,
    required this.child,
    this.compact = false,
  });

  @override
  State<_GlowTile> createState() => _GlowTileState();
}

class _GlowTileState extends State<_GlowTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.color;
    final top = Color.alphaBlend(
      c.withValues(alpha: _hover ? 0.22 : 0.13),
      Colors.white,
    );
    final bottom = Color.alphaBlend(
      c.withValues(alpha: _hover ? 0.07 : 0.03),
      Colors.white,
    );
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          transform: Matrix4.translationValues(0, _hover ? -2 : 0, 0),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [top, bottom],
            ),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: c.withValues(alpha: _hover ? 0.55 : 0.22),
            ),
            boxShadow: [
              BoxShadow(
                color: c.withValues(alpha: _hover ? 0.30 : 0.06),
                blurRadius: _hover ? 16 : 6,
                offset: Offset(0, _hover ? 6 : 2),
              ),
            ],
          ),
          child: widget.child,
        ),
      ),
    );
  }
}

class _ContentTypeTile extends StatelessWidget {
  final _ContentTypeStat stat;
  final bool compact;

  const _ContentTypeTile({required this.stat, this.compact = false});

  static const _green = Color(0xFF16A34A);

  @override
  Widget build(BuildContext context) {
    final complete = stat.isComplete;
    final accent = complete ? _green : stat.color;
    // "Creative Poster" → "Creative" / "Poster" on two lines.
    final words = stat.label.trim().split(RegExp(r'\s+'));
    final label = words.length <= 1
        ? stat.label
        : '${words.first}\n${words.skip(1).join(' ')}';
    return _GlowTile(
      color: accent,
      compact: compact,
      tooltip: complete
          ? '${stat.label}: all ${stat.total} completed'
          : '${stat.label}: ${stat.done} of ${stat.total} completed',
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // Line 1: completed / total — big, dark, bold, highlighted.
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.18),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: accent.withValues(alpha: 0.5)),
            ),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: '${stat.done}',
                      style: const TextStyle(
                        fontWeight: FontWeight.w900,
                        fontSize: 20,
                        color: Color(0xFF0B1220),
                      ),
                    ),
                    TextSpan(
                      text: '/${stat.total}',
                      style: const TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 14,
                        color: Color(0xFF1E293B),
                      ),
                    ),
                  ],
                ),
                style: const TextStyle(height: 1.2),
              ),
            ),
          ),
          const SizedBox(height: 8),
          // Line 2: the type icon, plain (no highlight).
          Icon(stat.icon, size: 22, color: stat.color),
          const SizedBox(height: 6),
          // Line 3: the task name, one word per line.
          Text(
            label,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 10.5,
              height: 1.15,
              color: Color(0xFF1E293B),
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

/// Last box when more content types exist than fit on the card.
class _MoreTypesTile extends StatelessWidget {
  final int count;
  final List<String> names;
  final bool compact;

  const _MoreTypesTile({
    required this.count,
    required this.names,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    const color = Color(0xFF475569);
    return _GlowTile(
      color: color,
      compact: compact,
      tooltip: names.join('\n'),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            '+$count',
            style: const TextStyle(
              fontSize: 20,
              color: Color(0xFF0B1220),
              fontWeight: FontWeight.w900,
              height: 1.2,
            ),
          ),
          const SizedBox(height: 8),
          const Icon(Icons.more_horiz_rounded, size: 22, color: color),
          const SizedBox(height: 6),
          const Text(
            'More\ntypes',
            maxLines: 2,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 10.5,
              height: 1.15,
              color: Color(0xFF1E293B),
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

class _ClientTasksSection extends StatelessWidget {
  final _WorkspaceClient? client;
  final bool includeAdditional;
  final bool reviewOnly;
  const _ClientTasksSection({
    required this.client,
    this.includeAdditional = false,
    this.reviewOnly = false,
  });

  @override
  Widget build(BuildContext context) {
    if (client == null) {
      return const Center(
        child: Text(
          'Open a client card to view its assigned tasks.',
          style: TextStyle(color: Color(0xFF64748B)),
        ),
      );
    }

    final tasks = client!.tasks.where((task) {
      if (reviewOnly) {
        return task.status == _WorkspaceTaskStatus.inReview ||
            task.status == _WorkspaceTaskStatus.onHold;
      }
      return task.isAdditional == includeAdditional;
    }).toList();

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 20),
      children: [
        if (tasks.isEmpty)
          Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFFE2E8F0)),
            ),
            child: Text(
              reviewOnly
                  ? 'No tasks are waiting for review or rework.'
                  : 'No ${includeAdditional ? 'additional ' : ''}tasks are assigned for this client.',
              style: const TextStyle(color: Color(0xFF64748B)),
            ),
          )
        else
          for (final task in tasks) _WorkspaceTaskTile(task: task),
      ],
    );
  }
}

class _WorkspaceTaskTile extends StatelessWidget {
  final _WorkspaceTask task;

  const _WorkspaceTaskTile({required this.task});

  @override
  Widget build(BuildContext context) {
    final color = _statusColor(task.status);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(Icons.task_alt_rounded, color: color, size: 20),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  task.name,
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF14213D),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '${task.role} · ${task.completedCount}/${task.total} complete',
                  style: const TextStyle(
                    color: Color(0xFF64748B),
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              _statusLabel(task.status),
              style: TextStyle(
                color: color,
                fontSize: 11,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ClientLiveTrackingSection extends StatefulWidget {
  final _WorkspaceClient client;
  final String employeeName;
  final String authToken;

  const _ClientLiveTrackingSection({
    required this.client,
    required this.employeeName,
    required this.authToken,
  });

  @override
  State<_ClientLiveTrackingSection> createState() =>
      _ClientLiveTrackingSectionState();
}

class _ClientLiveTrackingSectionState
    extends State<_ClientLiveTrackingSection> {
  bool _loading = true;
  String? _error;
  List<Map<String, dynamic>> _rows = [];
  Timer? _ticker;
  Timer? _refreshDebounce;
  io.Socket? _socket;

  @override
  void initState() {
    super.initState();
    _load();
    // Running timers (tasks and Content Calendar categories) tick every second.
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      var changed = false;
      for (final row in _rows) {
        if (row['running'] == true) {
          row['duration_secs'] =
              (int.tryParse('${row['duration_secs'] ?? 0}') ?? 0) + 1;
          changed = true;
        }
      }
      if (changed) setState(() {});
    });
    _socket = io.io(
      ApiConfig.socketUrl,
      io.OptionBuilder()
          .setTransports(['websocket'])
          .setAuthFn(authenticateSocket)
          .enableForceNew()
          .disableAutoConnect()
          .build(),
    )..connect();
    _socket!.on('task_updated', (_) {
      _refreshDebounce?.cancel();
      _refreshDebounce = Timer(const Duration(milliseconds: 400), () {
        if (mounted) _load(silent: true);
      });
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _refreshDebounce?.cancel();
    _socket?.dispose();
    super.dispose();
  }

  Future<void> _load({bool silent = false}) async {
    if (!silent)
      setState(() {
        _loading = true;
        _error = null;
      });
    try {
      final date = widget.client.submissionDate.length >= 10
          ? widget.client.submissionDate.substring(0, 10)
          : widget.client.submissionDate;
      final uri = Uri.parse('${ApiConfig.baseUrl}/workspace-tasks/live')
          .replace(
            queryParameters: {
              'employee': widget.employeeName,
              'client': widget.client.name,
              'date': date,
            },
          );
      final response = await http.get(
        uri,
        headers: {
          'Content-Type': 'application/json',
          if (widget.authToken.isNotEmpty)
            'Authorization': 'Bearer ${widget.authToken}',
        },
      );
      if (response.statusCode != 200)
        throw Exception('Request failed (${response.statusCode})');
      final decoded = jsonDecode(response.body);
      final rows = decoded is Map && decoded['data'] is List
          ? (decoded['data'] as List)
                .whereType<Map>()
                .map((r) => Map<String, dynamic>.from(r))
                .toList()
          : <Map<String, dynamic>>[];
      if (!mounted) return;
      setState(() {
        _rows = rows;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        if (!silent) _error = 'Unable to load live tracking: $e';
        _loading = false;
      });
    }
  }

  String _duration(dynamic value) {
    final seconds = int.tryParse((value ?? 0).toString()) ?? 0;
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(seconds ~/ 3600)}:${two((seconds % 3600) ~/ 60)}:${two(seconds % 60)}';
  }

  String _time(dynamic value) {
    final raw = (value ?? '').toString().trim();
    if (raw.isEmpty || raw == 'null') return '—';
    final parsed = DateTime.tryParse(raw);
    return parsed == null
        ? raw
        : DateFormat('dd MMM, hh:mm a').format(parsed.toLocal());
  }

  final Set<String> _busy = {};

  Map<String, String> get _jsonHeaders => {
    'Content-Type': 'application/json',
    if (widget.authToken.isNotEmpty)
      'Authorization': 'Bearer ${widget.authToken}',
  };

  Future<String?> _askReason(String title, String hint) async {
    final controller = TextEditingController();
    String? error;
    final result = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (c) => StatefulBuilder(
        builder: (c, setD) => AlertDialog(
          title: Text(title),
          content: SizedBox(
            width: 420,
            child: TextField(
              controller: controller,
              autofocus: true,
              minLines: 2,
              maxLines: 4,
              decoration: InputDecoration(
                labelText: 'Reason *',
                hintText: hint,
                errorText: error,
                border: const OutlineInputBorder(),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                if (controller.text.trim().isEmpty) {
                  setD(() => error = 'Reason is required');
                  return;
                }
                Navigator.pop(c, controller.text.trim());
              },
              child: const Text('Continue'),
            ),
          ],
        ),
      ),
    );
    controller.dispose();
    return result;
  }

  /// Start / Hold / Complete / Restart from Live Tracking.
  Future<void> _act(Map<String, dynamic> row, String action) async {
    final key = '${row['key']}';
    if (_busy.contains(key)) return;
    final isCalendar = row['kind'] == 'CONTENT_CALENDAR';
    final body = <String, dynamic>{};
    if (action == 'hold') {
      final reason = await _askReason(
        'Hold ${row['title']}',
        'Why are you putting this on hold?',
      );
      if (reason == null) return;
      body['reason'] = reason;
    }
    if (action == 'complete') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text('Complete ${row['title']}?'),
          content: Text(
            isCalendar
                ? 'The category is marked prepared. Assign it from the Content Calendar.'
                : 'It moves to Task Review and is completed once approved.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Complete'),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    late final Uri uri;
    if (isCalendar) {
      final sheetAction = action == 'restart' ? 'start' : action;
      uri = Uri.parse(
        '${ApiConfig.baseUrl}/tasks/content-calendar/sheet-$sheetAction',
      );
      body.addAll({
        'source_assignment_id': row['source_assignment_id'],
        'source_role': row['source_role'],
        'source_task_index': row['source_task_index'],
        if (sheetAction == 'start') 'day_planner_confirmed': true,
      });
    } else {
      uri = Uri.parse(
        '${ApiConfig.baseUrl}/tracking-items/${row['task_id']}/$action',
      );
    }
    setState(() => _busy.add(key));
    try {
      var res = await http.post(
        uri,
        headers: _jsonHeaders,
        body: jsonEncode(body),
      );
      if (res.statusCode == 409 &&
          res.body.contains('DAY_PLAN_CONFIRM_REQUIRED')) {
        if (!mounted || !await TaskActions.confirmDayPlan(context, res)) return;
        body['day_planner_confirmed'] = true;
        res = await http.post(
          uri,
          headers: _jsonHeaders,
          body: jsonEncode(body),
        );
      }
      if (res.statusCode == 409 &&
          res.body.contains('AUTO_HOLD_REASON_REQUIRED')) {
        String running = 'Your running task';
        try {
          final list = (jsonDecode(res.body)['running'] as List? ?? [])
              .whereType<Map>();
          if (list.isNotEmpty)
            running = list.map((r) => '${r['title']}').join(', ');
        } catch (_) {}
        final reason = await _askReason(
          'Put the running task on hold?',
          '$running will be held. Why?',
        );
        if (reason == null) return;
        res = await http.post(
          uri,
          headers: _jsonHeaders,
          body: jsonEncode({...body, 'auto_hold_reason': reason}),
        );
      }
      if (!mounted) return;
      if (res.statusCode != 200) {
        String msg = 'Unable to $action';
        try {
          msg = '${jsonDecode(res.body)['message'] ?? msg}';
        } catch (_) {}
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(msg)));
      }
      await _load(silent: true);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Unable to $action. Check your connection.')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy.remove(key));
    }
  }

  Widget _actionButtons(Map<String, dynamic> row) {
    final status = '${row['status'] ?? ''}'.toUpperCase();
    final busy = _busy.contains('${row['key']}');
    Widget btn(String label, IconData icon, Color color, String action) =>
        Padding(
          padding: const EdgeInsets.only(left: 6),
          child: OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              foregroundColor: color,
              side: BorderSide(color: color.withValues(alpha: 0.6)),
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            onPressed: busy ? null : () => _act(row, action),
            icon: Icon(icon, size: 15),
            label: Text(
              label,
              style: const TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        );
    const blue = Color(0xFF004AAD);
    const orange = Color(0xFFEA580C);
    const green = Color(0xFF16A34A);
    const amber = Color(0xFFB45309);
    final buttons = <Widget>[
      if (status == 'IDLE')
        btn('START', Icons.play_arrow_rounded, blue, 'start'),
      if (status == 'IN PROGRESS') ...[
        btn('HOLD', Icons.pause_rounded, orange, 'hold'),
        btn('COMPLETE', Icons.check_rounded, green, 'complete'),
      ],
      if (status == 'ON HOLD' || status == 'REWORK')
        btn('RESTART', Icons.replay_rounded, amber, 'restart'),
    ];
    return Row(mainAxisSize: MainAxisSize.min, children: buttons);
  }

  (String, Color, Color) _statusStyle(String status) => switch (status) {
    'IN PROGRESS' => (
      'IN PROGRESS',
      const Color(0xFFEFF6FF),
      const Color(0xFF004AAD),
    ),
    'ON HOLD' => ('ON HOLD', const Color(0xFFFEF3C7), const Color(0xFF92400E)),
    'COMPLETED' => (
      'PREPARED',
      const Color(0xFFEDE9FE),
      const Color(0xFF6D28D9),
    ),
    'IN REVIEW' => (
      'IN REVIEW',
      const Color(0xFFEDE9FE),
      const Color(0xFF6D28D9),
    ),
    'REWORK' => ('REWORK', const Color(0xFFFFEDD5), const Color(0xFFC2410C)),
    'APPROVED' => (
      'APPROVED',
      const Color(0xFFDCFCE7),
      const Color(0xFF15803D),
    ),
    'ASSIGNED' => (
      'ASSIGNED',
      const Color(0xFFDCFCE7),
      const Color(0xFF15803D),
    ),
    'REJECTED' => (
      'REJECTED',
      const Color(0xFFFEE2E2),
      const Color(0xFFB91C1C),
    ),
    _ => (
      status.isEmpty ? 'IDLE' : status,
      const Color(0xFFF1F5F9),
      const Color(0xFF64748B),
    ),
  };

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _load,
              icon: const Icon(Icons.refresh),
              label: const Text('Retry'),
            ),
          ],
        ),
      );
    }
    if (_rows.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Nothing is being tracked for this client yet. Start a task in My Tasks or a category in Content Calendar.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Color(0xFF64748B)),
          ),
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.separated(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 20),
        itemCount: _rows.length,
        separatorBuilder: (_, __) => const SizedBox(height: 10),
        itemBuilder: (context, i) {
          final row = _rows[i];
          final isCalendar = row['kind'] == 'CONTENT_CALENDAR';
          final (label, bg, fg) = _statusStyle(
            '${row['status'] ?? ''}'.toUpperCase(),
          );
          final running = row['running'] == true;
          final holdReason = '${row['hold_reason'] ?? ''}'.trim();
          return Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: running
                    ? const Color(0xFF93C5FD)
                    : const Color(0xFFBDD6FC),
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x112563EB),
                  blurRadius: 8,
                  offset: Offset(0, 3),
                ),
              ],
            ),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: isCalendar
                        ? const Color(0xFFEAF2FF)
                        : const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    isCalendar
                        ? Icons.calendar_month_rounded
                        : Icons.task_alt_rounded,
                    size: 20,
                    color: isCalendar
                        ? const Color(0xFF004AAD)
                        : const Color(0xFF334155),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${row['title'] ?? ''}',
                        style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          color: Color(0xFF0F172A),
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        [
                          if ('${row['heading'] ?? ''}'.trim().isNotEmpty)
                            '${row['heading']}',
                          if (isCalendar)
                            'Last activity ${_time(row['last_activity_at'])}'
                          else
                            'Started ${_time(row['started_at'])}',
                          if (holdReason.isNotEmpty &&
                              row['status'] == 'ON HOLD')
                            'Hold: $holdReason',
                        ].join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: Color(0xFF64748B),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Text(
                  _duration(row['duration_secs']),
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.w800,
                    fontSize: 14,
                    color: running
                        ? const Color(0xFF004AAD)
                        : const Color(0xFF0F172A),
                  ),
                ),
                const SizedBox(width: 12),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                      color: fg,
                    ),
                  ),
                ),
                _actionButtons(row),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Team Chat inside a client workspace:
///   • "<CLIENT> group" — everyone assigned on this client
///   • one-to-one chat with a team member (only people on this client)
class _WorkspaceTeamChat extends StatefulWidget {
  final String employeeName;
  final String clientName;
  final String? initialTarget;
  final bool premiumWorkspace;

  const _WorkspaceTeamChat({
    super.key,
    required this.employeeName,
    required this.clientName,
    this.initialTarget,
    this.premiumWorkspace = false,
  });

  @override
  State<_WorkspaceTeamChat> createState() => _WorkspaceTeamChatState();
}

class _WorkspaceTeamChatState extends State<_WorkspaceTeamChat> {
  static const _group = '__group__';
  final TextEditingController _messageController = TextEditingController();
  List<Map<String, dynamic>> _members = [];
  List<Map<String, dynamic>> _groupMessages = [];
  List<Map<String, dynamic>> _directMessages = [];
  String _selected = _group;
  String? _error;
  bool _loading = true;
  bool _sending = false;
  io.Socket? _socket;

  bool _same(String a, String b) =>
      a.trim().toLowerCase() == b.trim().toLowerCase();

  @override
  void initState() {
    super.initState();
    if (widget.initialTarget != null &&
        widget.initialTarget!.trim().isNotEmpty) {
      _selected = widget.initialTarget!.trim();
    }
    _loadAll();
    _socket = io.io(
      ApiConfig.socketUrl,
      io.OptionBuilder()
          .setTransports(['websocket'])
          .setAuthFn(authenticateSocket)
          .enableForceNew()
          .disableAutoConnect()
          .build(),
    )..connect();
    _socket!
      ..on('workspace_client_chat', (data) {
        final client = data is Map ? '${data['client'] ?? ''}' : '';
        if (client.isEmpty || _same(client, widget.clientName)) _loadGroup();
      })
      ..on('receive_message', (_) => _loadDirect())
      ..on('messages_seen', (_) => _loadDirect());
  }

  @override
  void dispose() {
    _socket?.dispose();
    _messageController.dispose();
    super.dispose();
  }

  Future<void> _loadAll() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await http.get(
        Uri.parse(
          '${ApiConfig.baseUrl}/workspace-tasks/team',
        ).replace(queryParameters: {'client': widget.clientName}),
      );
      if (res.statusCode != 200)
        throw Exception('Request failed (${res.statusCode})');
      final members =
          ((jsonDecode(res.body)['data'] as Map?)?['members'] as List? ?? [])
              .whereType<Map>()
              .map((m) => Map<String, dynamic>.from(m))
              .where((m) => !_same('${m['name']}', widget.employeeName))
              .toList();
      if (!mounted) return;
      setState(() => _members = members);
      await Future.wait([_loadGroup(), _loadDirect()]);
      if (mounted) setState(() => _loading = false);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Could not load team chat: $e';
        _loading = false;
      });
    }
  }

  Future<void> _loadGroup() async {
    try {
      final res = await http.get(
        Uri.parse(
          '${ApiConfig.baseUrl}/workspace-tasks/team/chat',
        ).replace(queryParameters: {'client': widget.clientName}),
      );
      if (res.statusCode != 200 || !mounted) return;
      setState(() {
        _groupMessages = (jsonDecode(res.body)['data'] as List? ?? [])
            .whereType<Map>()
            .map((m) => Map<String, dynamic>.from(m))
            .toList();
      });
    } catch (_) {}
  }

  Future<void> _loadDirect() async {
    try {
      final res = await http.get(
        Uri.parse(
          '${ApiConfig.baseUrl}/chat/${Uri.encodeComponent(widget.employeeName)}',
        ),
      );
      if (res.statusCode != 200 || !mounted) return;
      final body = jsonDecode(res.body);
      setState(() {
        _directMessages = (body is Map ? body['data'] as List? ?? [] : [])
            .whereType<Map>()
            .map((m) => Map<String, dynamic>.from(m))
            .where((m) => !_chatIsGroup(m['isGroup']))
            .toList();
      });
    } catch (_) {}
  }

  List<Map<String, dynamic>> get _conversation {
    if (_selected == _group) {
      // Newest first, like the one-to-one chat feed.
      return [
        for (final m in _groupMessages.reversed)
          {
            'senderName': m['sender_name'],
            'message': m['message'],
            'time': m['created_at'],
          },
      ];
    }
    return _directMessages.where((m) {
      final sender = '${m['senderName'] ?? ''}';
      final target = '${m['recipientName'] ?? ''}';
      return (_same(sender, widget.employeeName) && _same(target, _selected)) ||
          (_same(sender, _selected) && _same(target, widget.employeeName));
    }).toList();
  }

  Future<void> _send() async {
    final text = _messageController.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      final http.Response res;
      if (_selected == _group) {
        res = await http.post(
          Uri.parse('${ApiConfig.baseUrl}/workspace-tasks/team/chat'),
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({
            'client': widget.clientName,
            'employee': widget.employeeName,
            'message': text,
          }),
        );
      } else {
        res = await http.post(
          Uri.parse('${ApiConfig.baseUrl}/chat/send'),
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({
            'senderName': widget.employeeName,
            'recipientName': _selected,
            'isGroup': 0,
            'message': text,
          }),
        );
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        String msg = 'Message could not be sent (${res.statusCode})';
        try {
          msg = '${jsonDecode(res.body)['message'] ?? msg}';
        } catch (_) {}
        throw Exception(msg);
      }
      _messageController.clear();
      await (_selected == _group ? _loadGroup() : _loadDirect());
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  String _time(dynamic value) {
    final parsed = DateTime.tryParse('${value ?? ''}');
    if (parsed == null) return '${value ?? ''}';
    return DateFormat('dd MMM, hh:mm a').format(parsed.toLocal());
  }

  Widget _contact(String id, String title, String subtitle, IconData icon) {
    final selected = _selected == id;
    return ListTile(
      dense: true,
      selected: selected,
      selectedTileColor: const Color(0xFFEAF2FF),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      leading: CircleAvatar(
        radius: 16,
        backgroundColor: selected
            ? const Color(0xFF1456C0)
            : const Color(0xFFEAF2FF),
        foregroundColor: selected ? Colors.white : const Color(0xFF1456C0),
        child: Icon(icon, size: 16),
      ),
      title: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5),
      ),
      subtitle: Text(
        subtitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 11),
      ),
      onTap: () => setState(() => _selected = id),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _loadAll,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Try again'),
            ),
          ],
        ),
      );
    }
    final conversation = _conversation;
    final isGroup = _selected == _group;
    final panelBorder = widget.premiumWorkspace
        ? const Color(0xFFBED7FD)
        : const Color(0xFFE2E8F0);
    final contacts = Container(
      width: widget.premiumWorkspace ? 228 : 260,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: panelBorder),
      ),
      child: ListView(
        padding: const EdgeInsets.all(8),
        children: [
          _contact(
            _group,
            '${widget.clientName} group',
            '${_members.length + 1} members',
            Icons.groups_rounded,
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(10, 10, 10, 4),
            child: Text(
              'TEAM ON THIS CLIENT',
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w800,
                color: Color(0xFF64748B),
                letterSpacing: 0.6,
              ),
            ),
          ),
          if (_members.isEmpty)
            const Padding(
              padding: EdgeInsets.all(10),
              child: Text(
                'No other employees are assigned to this client.',
                style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
              ),
            ),
          for (final m in _members)
            _contact(
              '${m['name']}',
              '${m['name']}',
              ((m['roles'] as List?) ?? []).join(', '),
              Icons.person_rounded,
            ),
        ],
      ),
    );

    final chat = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            isGroup ? '${widget.clientName} group' : _selected,
            style: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w800,
              color: Color(0xFF14213D),
            ),
          ),
        ),
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: panelBorder),
            ),
            child: conversation.isEmpty
                ? Center(
                    child: Text(
                      isGroup
                          ? 'Say hello to the ${widget.clientName} team.'
                          : 'Start a conversation.',
                      style: const TextStyle(color: Color(0xFF64748B)),
                    ),
                  )
                : ListView.builder(
                    reverse: true,
                    padding: const EdgeInsets.all(16),
                    itemCount: conversation.length,
                    itemBuilder: (context, index) {
                      final message = conversation[index];
                      final sender = '${message['senderName'] ?? ''}';
                      final isMine = _same(sender, widget.employeeName);
                      return Align(
                        alignment: isMine
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: Container(
                          constraints: const BoxConstraints(maxWidth: 520),
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 13,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: isMine
                                ? const Color(0xFFEAF2FF)
                                : const Color(0xFFF1F5F9),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (isGroup && !isMine)
                                Text(
                                  sender,
                                  style: const TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w800,
                                    color: Color(0xFF1456C0),
                                  ),
                                ),
                              Text(
                                '${message['message'] ?? ''}',
                                style: const TextStyle(
                                  color: Color(0xFF14213D),
                                  fontSize: 13,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                _time(message['time']),
                                style: const TextStyle(
                                  color: Color(0xFF64748B),
                                  fontSize: 10,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _messageController,
                minLines: 1,
                maxLines: 4,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => _send(),
                decoration: InputDecoration(
                  hintText: isGroup
                      ? (widget.premiumWorkspace
                            ? 'Message the team…'
                            : 'Message the ${widget.clientName} team…')
                      : 'Write a message…',
                  isDense: widget.premiumWorkspace,
                  filled: true,
                  fillColor: Colors.white,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(color: panelBorder),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filled(
              tooltip: 'Send',
              style: widget.premiumWorkspace
                  ? IconButton.styleFrom(
                      backgroundColor: const Color(0xFF095AEC),
                    )
                  : null,
              onPressed: _sending ? null : _send,
              icon: _sending
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.send_rounded),
            ),
          ],
        ),
      ],
    );

    final chatPanel = widget.premiumWorkspace
        ? Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: const Color(0xFFF6FAFF),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: panelBorder),
            ),
            child: chat,
          )
        : chat;
    return Padding(
      padding: widget.premiumWorkspace
          ? const EdgeInsets.fromLTRB(16, 2, 16, 20)
          : const EdgeInsets.fromLTRB(24, 4, 24, 24),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 760) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DropdownButtonFormField<String>(
                  value: _selected,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Chat',
                    border: OutlineInputBorder(),
                  ),
                  items: [
                    DropdownMenuItem(
                      value: _group,
                      child: Text('${widget.clientName} group'),
                    ),
                    for (final m in _members)
                      DropdownMenuItem(
                        value: '${m['name']}',
                        child: Text('${m['name']}'),
                      ),
                  ],
                  onChanged: (v) => setState(() => _selected = v ?? _group),
                ),
                const SizedBox(height: 10),
                Expanded(child: chatPanel),
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              contacts,
              const SizedBox(width: 14),
              Expanded(child: chatPanel),
            ],
          );
        },
      ),
    );
  }
}

/// Same client whatever the spacing / punctuation / case.
String _clientKey(String s) =>
    s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');

String _dayKey(String s) => s.length >= 10 ? s.substring(0, 10) : s;

bool _chatIsGroup(dynamic value) =>
    value == true || value == 1 || value?.toString() == '1';

/// One client = one overview card.  Current is active work in this/next month;
/// Previous is strictly the immediately preceding calendar month, never an
/// arbitrary older assignment.
class _ClientGroup {
  final String key;
  final String name;
  final _WorkspaceClient? previous;
  final _WorkspaceClient? current;
  final _WorkspaceClient? historicalHead;

  const _ClientGroup(
    this.key,
    this.name,
    this.previous,
    this.current,
    this.historicalHead,
  );

  _WorkspaceClient get head => current ?? historicalHead ?? previous!;
}

/// The server puts additional work on the card of its own submit date. When
/// that card also holds normal work, pull the additional part out so it can
/// be shown in the card's Additional Tasks tab instead of My Tasks.
List<_WorkspaceClient> _splitSameDateCards(List<_WorkspaceClient> cards) {
  bool extra(_WorkspaceTask t) => t.isAdditional || t.handlerAssigned;
  final out = <_WorkspaceClient>[];
  for (final c in cards) {
    final add = c.tasks.where(extra).toList();
    final main = c.tasks.where((t) => !extra(t)).toList();
    if (add.isEmpty || main.isEmpty) {
      out.add(c);
      continue;
    }
    out.add(c.copyWithTasks(main));
    out.add(
      _WorkspaceClient(
        name: c.name,
        submissionDate: c.submissionDate,
        employeeRole: c.employeeRole,
        tasks: add,
        assignedAt: c.assignedAt,
        isAdditional: true,
        additionalBy: c.additionalBy,
        package: c.package,
        maintenanceDay: c.maintenanceDay,
      ),
    );
  }
  return out;
}

/// An additional task NEVER gets its own card. It joins the card of its own
/// submit date; otherwise the client's CURRENT card (nearest submit date today
/// or later), or the latest card when none is upcoming. Only a client with no
/// card at all keeps it standalone.
List<_WorkspaceClient> _attachAdditionalCards(List<_WorkspaceClient> cards) {
  final t = DateTime.now();
  final today = DateTime(t.year, t.month, t.day);
  final currentMonth = DateTime(t.year, t.month);
  DateTime d(_WorkspaceClient c) => c.dueDate ?? DateTime(2100);

  final hosts = cards.where((c) => !c.additionalOnly).toList();
  final extras = cards.where((c) => c.additionalOnly);
  final attached = <_WorkspaceClient, List<_WorkspaceClient>>{};
  final standalone = <_WorkspaceClient>[];

  for (final extra in extras) {
    final mine = hosts
        .where((h) => _clientKey(h.name) == _clientKey(extra.name))
        .toList();
    if (mine.isEmpty) {
      standalone.add(extra);
      continue;
    }
    // Never attach current additional work to an expired normal card.  Leaving
    // it standalone creates the visible current card; the expired cycle then
    // becomes the Previous card in the client detail view.
    final currentHosts = mine.where((h) => !d(h).isBefore(currentMonth)).toList();
    if (currentHosts.isEmpty) {
      standalone.add(extra);
      continue;
    }
    final sameDay = currentHosts
        .where(
          (h) => _dayKey(h.submissionDate) == _dayKey(extra.submissionDate),
        )
        .toList();
    _WorkspaceClient host;
    if (sameDay.isNotEmpty) {
      host = sameDay.first;
    } else {
      currentHosts.sort((a, b) => d(a).compareTo(d(b)));
      final upcoming = currentHosts.where((h) => !d(h).isBefore(today)).toList();
      host = upcoming.isNotEmpty ? upcoming.first : currentHosts.first;
    }
    (attached[host] ??= []).add(extra);
  }
  return [
    for (final h in hosts)
      attached[h] == null ? h : h.withAdditional(attached[h]!),
    ...standalone,
  ];
}

List<_WorkspaceClient> _arrangeCards(List<_WorkspaceClient> cards) =>
    _attachAdditionalCards(_splitSameDateCards(cards));

class _WorkspaceClient {
  final String name;
  final String submissionDate;
  final EmployeeRole employeeRole;
  final List<_WorkspaceTask> tasks;
  // Team work on this client+date waiting for this Ads/Page Handler's review.
  final int toReview;
  // When the admin last assigned work on this card (drives the NEW ribbon).
  final DateTime? assignedAt;
  // Everyone assigned on this client: [{role, employee, tasks:[{name, completed, total}]}]
  final List<Map<String, dynamic>> team;
  // Work given by a Page / Ads Handler (Content Calendar) or an additional
  // task → "ADDITIONAL TASK" ribbon. e.g. ['VIJI (Page Handler)']
  final bool isAdditional;
  final List<String> additionalBy;
  // Own submit dates of additional tasks attached INSIDE this card (instead of
  // showing them as separate cards). Each date is used to load / review only
  // that additional task's work.
  final List<String> additionalDates;
  // Open rows of additional work that shares THIS card's own submit date.
  final int additionalSameDateOpen;
  // From Tasks Assign: the package and the monthly maintain day (e.g. '12').
  final String package;
  final String maintenanceDay;

  const _WorkspaceClient({
    required this.name,
    required this.submissionDate,
    required this.employeeRole,
    required this.tasks,
    this.toReview = 0,
    this.assignedAt,
    this.team = const [],
    this.isAdditional = false,
    this.additionalBy = const [],
    this.additionalDates = const [],
    this.additionalSameDateOpen = 0,
    this.package = '',
    this.maintenanceDay = '',
  });

  DateTime? get dueDate {
    final d = DateTime.tryParse(submissionDate);
    return d == null ? null : DateTime(d.year, d.month, d.day);
  }

  /// A card that only holds additional / handler-assigned work.
  bool get additionalOnly =>
      tasks.isNotEmpty &&
      tasks.every((t) => t.isAdditional || t.handlerAssigned);

  /// Rows of the additional work on this card (for the card chip).
  int get additionalRows => tasks
      .where((t) => t.isAdditional || t.handlerAssigned)
      .fold(0, (s, t) => s + t.total);

  /// Additional rows still to do (drives the Additional Tasks tab badge).
  int get additionalOpen => tasks
      .where((t) => t.isAdditional || t.handlerAssigned)
      .fold(
        0,
        (s, t) =>
            s +
            t.pendingCount +
            t.inProgressCount +
            t.onHoldCount +
            t.reworkCount,
      );

  _WorkspaceClient copyWithTasks(List<_WorkspaceTask> newTasks) =>
      _WorkspaceClient(
        name: name,
        submissionDate: submissionDate,
        employeeRole: employeeRole,
        tasks: newTasks,
        toReview: toReview,
        assignedAt: assignedAt,
        team: team,
        package: package,
        maintenanceDay: maintenanceDay,
      );

  /// This card plus the additional-only cards attached to it.
  _WorkspaceClient withAdditional(List<_WorkspaceClient> extra) {
    final mergedTeam = team.map((m) => Map<String, dynamic>.from(m)).toList();
    for (final e in extra) {
      for (final m in e.team) {
        final i = mergedTeam.indexWhere(
          (x) =>
              '${x['employee']}'.toLowerCase() ==
              '${m['employee']}'.toLowerCase(),
        );
        if (i < 0) {
          mergedTeam.add(Map<String, dynamic>.from(m));
        } else {
          mergedTeam[i]['tasks'] = [
            ...(mergedTeam[i]['tasks'] as List? ?? []),
            ...(m['tasks'] as List? ?? []),
          ];
        }
      }
    }
    return _WorkspaceClient(
      name: name,
      submissionDate: submissionDate,
      employeeRole: employeeRole,
      tasks: [...tasks, ...extra.expand((e) => e.tasks)],
      toReview: toReview + extra.fold(0, (s, e) => s + e.toReview),
      assignedAt: assignedAt,
      team: mergedTeam,
      isAdditional: true,
      additionalBy: {
        ...additionalBy,
        ...extra.expand((e) => e.additionalBy),
      }.toList(),
      additionalDates: {...extra.map((e) => e.submissionDate)}.toList(),
      additionalSameDateOpen: extra
          .where((e) => _dayKey(e.submissionDate) == _dayKey(submissionDate))
          .fold(0, (s, e) => s + e.additionalOpen),
      package: package,
      maintenanceDay: maintenanceDay,
    );
  }

  bool get isCompleted => totalRows > 0 && completed >= totalRows;
  bool get hasOpenWork => pending + inProgress + onHold + rework + inReview > 0;

  /// Card ribbon, most urgent first.
  /// Submit date is today.
  bool get isDueToday {
    final d = dueDate;
    if (d == null) return false;
    final now = DateTime.now();
    return d == DateTime(now.year, now.month, now.day);
  }

  String? get ribbon {
    if (isCompleted) return 'COMPLETED';
    if (inProgress > 0) return 'PROCESSING';
    // Submit date today and still something to finish.
    if (isDueToday && pending + onHold + rework > 0) return 'CURRENT';
    if (onHold > 0) return 'HOLD';
    if (rework > 0) return 'REWORK';
    if (overdue > 0) return 'OVERDUE';
    if (inReview > 0) return 'IN REVIEW';
    final started = inProgress + onHold + inReview + completed + rework > 0;
    if (!started &&
        assignedAt != null &&
        DateTime.now().difference(assignedAt!).inDays < 3) {
      return 'NEW';
    }
    return null;
  }

  int _sum(int Function(_WorkspaceTask task) pick) =>
      tasks.fold(0, (sum, task) => sum + pick(task));

  int get totalRows => _sum((t) => t.total);
  int get pending => _sum((t) => t.pendingCount);
  int get inProgress => _sum((t) => t.inProgressCount);
  int get onHold => _sum((t) => t.onHoldCount);
  int get inReview => _sum((t) => t.inReviewCount);
  int get rework => _sum((t) => t.reworkCount);
  // Only manager-approved rows count as completed.
  int get completed => _sum((t) => t.completedCount);
  int get overdue {
    final date = DateTime.tryParse(submissionDate);
    if (date == null) return 0;
    final deadline = DateTime(date.year, date.month, date.day);
    final today = DateTime.now();
    if (!deadline.isBefore(DateTime(today.year, today.month, today.day))) {
      return 0;
    }
    return pending + inProgress + onHold + rework;
  }

  int get progress =>
      totalRows == 0 ? 0 : (completed * 100 / totalRows).round();
}

enum _WorkspaceTaskStatus {
  pending,
  inProgress,
  onHold,
  inReview,
  rework,
  completed,
}

class _WorkspaceTask {
  final String key;
  final String name;
  final String employee;
  final String role;
  final _WorkspaceTaskStatus status;
  final int total;
  final int completedCount;
  final int pendingCount;
  final int inProgressCount;
  final int onHoldCount;
  final int inReviewCount;
  final int reworkCount;
  final bool awaitingHandoff;
  final bool isAdditional;
  // Rows a Page / Ads Handler gave to this employee from the Content Calendar.
  final bool handlerAssigned;
  final String assignedBy;

  const _WorkspaceTask({
    required this.key,
    required this.name,
    required this.employee,
    required this.role,
    required this.status,
    this.total = 1,
    this.completedCount = 0,
    this.pendingCount = 0,
    this.inProgressCount = 0,
    this.onHoldCount = 0,
    this.inReviewCount = 0,
    this.reworkCount = 0,
    this.awaitingHandoff = false,
    this.isAdditional = false,
    this.handlerAssigned = false,
    this.assignedBy = '',
  });
}

class _ClientWorkspace extends StatefulWidget {
  final VoidCallback? onAddTask;
  final String employeeName;
  final EmployeeRole role;
  final bool showAssignedTasks;
  final bool showAdditionalTasks;
  final ValueChanged<List<_WorkspaceClient>> onClientsLoaded;
  final ValueChanged<_WorkspaceClient> onSelectClient;
  final String? openGroup;
  final ValueChanged<String?> onOpenGroup;
  final String searchQuery;

  const _ClientWorkspace({
    super.key,
    this.onAddTask,
    required this.employeeName,
    required this.role,
    required this.showAssignedTasks,
    required this.showAdditionalTasks,
    required this.onClientsLoaded,
    required this.onSelectClient,
    required this.openGroup,
    required this.onOpenGroup,
    this.searchQuery = '',
  });

  @override
  State<_ClientWorkspace> createState() => _ClientWorkspaceState();
}

class _ClientWorkspaceState extends State<_ClientWorkspace> {
  List<_WorkspaceClient> _clients = [];
  // Card filters
  String _sort = 'date_asc';
  String _ribbonFilter = 'ALL';
  bool _showOlder = false;
  bool _loading = true;
  bool _refreshing = false;
  String? _error;
  io.Socket? _socket;

  @override
  void initState() {
    super.initState();
    if (widget.employeeName.isNotEmpty) {
      _loadClients(showLoader: true);
      _initSocketListener();
    }
  }

  void _initSocketListener() {
    _socket = io.io(
      ApiConfig.socketUrl,
      io.OptionBuilder()
          .setTransports(['websocket'])
          .setAuthFn(authenticateSocket)
          .enableForceNew()
          .disableAutoConnect()
          .build(),
    );
    _socket!
      ..connect()
      ..on('task_updated', (data) {
        // Keep the visible workspace in place while socket updates arrive.
        if (mounted) _loadClients();
      })
      ..on('calendar:assigned', (_) {
        if (mounted) _loadClients();
      });
  }

  @override
  void didUpdateWidget(covariant _ClientWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.employeeName != widget.employeeName &&
        widget.employeeName.isNotEmpty) {
      _socket?.dispose();
      _loadClients(showLoader: true);
      _initSocketListener();
    }
  }

  @override
  void dispose() {
    _socket?.dispose();
    super.dispose();
  }

  // One card per client + submit date, built only from tasks where THIS
  // employee is the assigned person. Counts are per deadline (no carry-over
  // from other dates) and "complete" means manager-approved.
  Future<void> _loadClients({bool showLoader = false}) async {
    if (_refreshing) return;
    _refreshing = true;
    if (showLoader && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final uri = Uri.parse(
        '${ApiConfig.baseUrl}/workspace-tasks/cards',
      ).replace(queryParameters: {'employee': widget.employeeName});
      final response = await http.get(uri);
      if (response.statusCode != 200) {
        throw Exception('Request failed (${response.statusCode})');
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! Map || decoded['data'] is! List) {
        throw const FormatException(
          'Unexpected response from the task service.',
        );
      }
      int n(dynamic v) => v is int ? v : int.tryParse('${v ?? 0}') ?? 0;

      final loadedClients = <_WorkspaceClient>[];
      for (final raw in (decoded['data'] as List).whereType<Map>()) {
        final card = Map<String, dynamic>.from(raw);
        final tasks = <_WorkspaceTask>[];
        for (final rawTask in (card['tasks'] as List? ?? []).whereType<Map>()) {
          final t = Map<String, dynamic>.from(rawTask);
          final isAdditional = t['is_additional'] == true;
          // Work a Page / Ads Handler gave this employee from the Content
          // Calendar always shows; admin-only additional tasks follow the
          // "Additional Task" page permission.
          if (isAdditional &&
              !widget.showAdditionalTasks &&
              t['handler_assigned'] != true &&
              t['is_owned_additional'] != true) {
            continue;
          }
          if (!isAdditional && !widget.showAssignedTasks) continue;
          final counts = (
            total: n(t['total']),
            approved: n(t['approved']),
            pending: n(t['pending']),
            inProgress: n(t['in_progress']),
            onHold: n(t['on_hold']),
            inReview: n(t['in_review']),
            rework: n(t['rework']),
          );
          final status = counts.inProgress > 0
              ? _WorkspaceTaskStatus.inProgress
              : counts.rework > 0
              ? _WorkspaceTaskStatus.rework
              : counts.onHold > 0
              ? _WorkspaceTaskStatus.onHold
              : counts.inReview > 0
              ? _WorkspaceTaskStatus.inReview
              : (counts.total > 0 && counts.approved >= counts.total)
              ? _WorkspaceTaskStatus.completed
              : _WorkspaceTaskStatus.pending;
          tasks.add(
            _WorkspaceTask(
              key: '${t['key']}',
              name: '${t['name'] ?? ''}',
              employee: widget.employeeName,
              role: '${t['role'] ?? ''}',
              status: status,
              total: counts.total,
              completedCount: counts.approved,
              pendingCount: counts.pending,
              inProgressCount: counts.inProgress,
              onHoldCount: counts.onHold,
              inReviewCount: counts.inReview,
              reworkCount: counts.rework,
              awaitingHandoff: t['awaiting_handoff'] == true,
              isAdditional: isAdditional,
              handlerAssigned: t['handler_assigned'] == true,
              assignedBy: [
                '${t['assigned_by'] ?? ''}'.trim(),
                if ('${t['assigned_by_role'] ?? ''}'.trim().isNotEmpty)
                  '(${t['assigned_by_role']})',
              ].where((e) => e.isNotEmpty).join(' '),
            ),
          );
        }
        if (tasks.isEmpty) continue;
        tasks.sort(
          (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        );
        loadedClients.add(
          _WorkspaceClient(
            name: '${card['client_name'] ?? ''}',
            submissionDate: '${card['submission_date'] ?? ''}',
            employeeRole: widget.role,
            tasks: tasks,
            toReview: n(card['to_review']),
            assignedAt: DateTime.tryParse(
              '${card['assigned_at'] ?? ''}',
            )?.toLocal(),
            package: '${card['package'] ?? ''}'.trim(),
            maintenanceDay: '${card['maintenance_day'] ?? ''}'.trim(),
            team: (card['team'] as List? ?? [])
                .whereType<Map>()
                .map((t) => Map<String, dynamic>.from(t))
                .toList(),
            isAdditional:
                card['additional'] == true ||
                tasks.any((t) => t.isAdditional || t.handlerAssigned),
            additionalBy: (card['additional_by'] as List? ?? [])
                .map((e) => '$e'.trim())
                .where((e) => e.isNotEmpty)
                .toList(),
          ),
        );
      }

      final merged = _arrangeCards(loadedClients);
      if (!mounted) return;
      setState(() {
        _clients = merged;
        _loading = false;
        _error = null;
      });
      widget.onClientsLoaded(merged);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        // A transient socket/network failure must not replace the current
        // workspace with an error screen during a background refresh.
        if (_clients.isEmpty) {
          _error = 'Could not load your assigned clients: $error';
        }
        _loading = false;
      });
    } finally {
      _refreshing = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.employeeName.isEmpty) {
      return const Center(child: Text('Employee name is not available.'));
    }
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _clients.isEmpty) {
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.cloud_off_rounded,
                color: Color(0xFF64748B),
                size: 40,
              ),
              const SizedBox(height: 12),
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _loadClients,
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('Try again'),
              ),
            ],
          ),
        ),
      );
    }
    final groups = _buildGroups(_clients, includeHistoricalOnly: _showOlder);
    final openGroup = widget.openGroup == null
        ? null
        : groups.where((g) => g.key == widget.openGroup).firstOrNull;
    if (openGroup != null) return _buildGroupView(openGroup);

    final groupsByName = {for (final group in groups) group.key: group};
    // Always one card per client. Older Cards changes which cycle represents
    // a historical-only client; it never repeats the client name.
    final overviewCards = groups.map((group) => group.head).toList();
    final visible = _filtered(overviewCards);

    return LayoutBuilder(
      builder: (context, constraints) {
        // Measure the workspace after the sidebar, not the full browser.
        const inset = 16.0;
        const gap = 12.0;
        const trayPadding = 12.0;
        const minCardWidth = 242.0;
        final columns =
            ((constraints.maxWidth - (inset + trayPadding) * 2 + gap) /
                    (minCardWidth + gap))
                .floor()
                .clamp(1, 4)
                .toInt();
        final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;

        return DecoratedBox(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0xFFE7F3FF), Color(0xFFF4F9FF)],
            ),
          ),
          child: RefreshIndicator(
            onRefresh: _loadClients,
            child: CustomScrollView(
              key: const PageStorageKey('employee-client-overview'),
              physics: const AlwaysScrollableScrollPhysics(),
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              slivers: [
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(inset, 12, inset, 10),
                    child: _WorkspaceHeader(
                      clientCount: groups.length,
                      onAddTask: widget.onAddTask,
                    ),
                  ),
                ),
                SliverToBoxAdapter(child: _filterBar(overviewCards)),
                if (visible.isEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Center(
                        child: Text(
                          groups.isEmpty
                              ? 'No clients are currently assigned to you.'
                              : 'No client cards match these filters.',
                        ),
                      ),
                    ),
                  )
                else
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(inset, 6, inset, 24),
                    sliver: DecoratedSliver(
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: const Color(0xFFE2EAF7)),
                        boxShadow: const [
                          BoxShadow(
                            color: Color(0x141D4ED8),
                            blurRadius: 18,
                            offset: Offset(0, 6),
                          ),
                        ],
                      ),
                      sliver: SliverPadding(
                        padding: const EdgeInsets.all(trayPadding),
                        sliver: SliverGrid.builder(
                          gridDelegate:
                              SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: columns,
                                crossAxisSpacing: gap,
                                mainAxisSpacing: gap,
                                mainAxisExtent:
                                    282 +
                                    170 *
                                        (textScale - 1)
                                            .clamp(0.0, 3.0)
                                            .toDouble(),
                              ),
                          itemCount: visible.length,
                          itemBuilder: (context, index) {
                            final client = visible[index];
                            final key = _clientKey(client.name);
                            return _EmployeeCycleCard(
                              key: ValueKey('$key:${client.submissionDate}'),
                              client: client,
                              hasCurrentCycle:
                                  groupsByName[key]?.current != null,
                              onOpen: () => widget.onOpenGroup(key),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Default view keeps only this and next month's cycles.  The immediately
  /// preceding real cycle is retained for the client-detail comparison.  With
  /// Older Cards enabled, a client that only has historical work is included.
  List<_ClientGroup> _buildGroups(
    List<_WorkspaceClient> cards, {
    bool includeHistoricalOnly = false,
  }) {
    final t = DateTime.now();
    final currentMonth = DateTime(t.year, t.month);
    final afterNextMonth = DateTime(t.year, t.month + 2);
    DateTime due(_WorkspaceClient c) => c.dueDate ?? DateTime(2100);
    final byClient = <String, List<_WorkspaceClient>>{};
    for (final c in cards) {
      (byClient[_clientKey(c.name)] ??= []).add(c);
    }
    final out = <_ClientGroup>[];
    byClient.forEach((key, list) {
      final ordered = [...list]..sort((a, b) => due(a).compareTo(due(b)));
      final currentWindow = ordered.where((c) {
        final date = c.dueDate;
        return date != null &&
            !date.isBefore(currentMonth) &&
            date.isBefore(afterNextMonth);
      }).toList();
      // Completed submissions leave Current. A future/current open cycle is
      // the only one eligible to represent this client in the default view.
      final activeCycles = currentWindow.where((c) => !c.isCompleted).toList();
      final current = activeCycles.isEmpty ? null : activeCycles.first;
      if (current == null && !includeHistoricalOnly) return;
      final previousMonth = DateTime(currentMonth.year, currentMonth.month - 1);
      final previous = ordered.where((c) {
        final date = c.dueDate;
        return date != null &&
            date.year == previousMonth.year && date.month == previousMonth.month;
      }).toList();
      out.add(
        _ClientGroup(
          key,
          (current ?? ordered.last).name,
          previous.isEmpty ? null : previous.last,
          current,
          ordered.last,
        ),
      );
    });
    return out;
  }

  Widget _buildGroupView(_ClientGroup group) {
    return ListView(
      key: ValueKey(group.key),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFFDCE6F5)),
          ),
          child: Wrap(
            spacing: 14,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.tonalIcon(
                onPressed: () => widget.onOpenGroup(null),
                icon: const Icon(Icons.arrow_back_rounded, size: 16),
                label: const Text('All clients'),
              ),
              Text(group.name, style: Theme.of(context).textTheme.titleLarge),
              _WorkspaceMaintenanceStrip(day: group.head.maintenanceDay),
              if (group.head.package.isNotEmpty) Text(group.head.package),
            ],
          ),
        ),
        const SizedBox(height: 14),
        LayoutBuilder(
          builder: (context, constraints) {
            const gap = 14.0;
            final width = constraints.maxWidth < 510
                ? constraints.maxWidth
                : ((constraints.maxWidth - gap) / 2)
                      .clamp(0.0, 300.0)
                      .toDouble();
            final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
            final extraHeight = (scale - 1).clamp(0.0, 3.0).toDouble();
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final (label, client) in [
                  ('Current', group.current),
                  ('Previous', group.previous),
                ])
                  SizedBox(
                    width: width,
                    child: client == null
                        ? Container(
                            padding: const EdgeInsets.all(16),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: const Color(0xFFDCE6F5),
                              ),
                            ),
                            child: Text('$label card · No cycle assigned'),
                          )
                        : Column(
                            key: ValueKey((label, client.submissionDate)),
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                margin: const EdgeInsets.only(
                                  left: 3,
                                  bottom: 7,
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: label == 'Current'
                                      ? const Color(0xFFDCF4E8)
                                      : const Color(0xFFE4EAF3),
                                  borderRadius: BorderRadius.circular(18),
                                ),
                                child: Text(
                                  '${label.toUpperCase()} · ${_formatDate(client.submissionDate)}',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w800,
                                    color: label == 'Current'
                                        ? const Color(0xFF166534)
                                        : const Color(0xFF334155),
                                  ),
                                ),
                              ),
                              SizedBox(
                                height: 410 + 210 * extraHeight,
                                child: _RibbonedCard(
                                  ribbon:
                                      _employeeCardStatus(client) == 'CURRENT'
                                      ? null
                                      : _employeeCardStatus(client),
                                  additional: client.isAdditional,
                                  child: _ClientCard(
                                    client: client,
                                    showMeta: false,
                                    statusOverride: _employeeCardStatus(client),
                                    showCurrentCountdown: label == 'Current',
                                    taskTileHeight: 112 + 52 * extraHeight,
                                    onOpen: () => widget.onSelectClient(client),
                                  ),
                                ),
                              ),
                            ],
                          ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }

  List<_WorkspaceClient> _filtered(List<_WorkspaceClient> source) {
    final q = widget.searchQuery.trim().toLowerCase();
    final list = source.where((c) {
      if (q.isNotEmpty && !c.name.toLowerCase().contains(q)) return false;
      return _matchesStatus(c, _ribbonFilter);
    }).toList();
    int byDate(_WorkspaceClient a, _WorkspaceClient b) {
      final da = a.dueDate ?? DateTime(2100);
      final db = b.dueDate ?? DateTime(2100);
      return da.compareTo(db);
    }

    list.sort((a, b) {
      // Completed cards always go to the end.
      if (a.isCompleted != b.isCompleted) return a.isCompleted ? 1 : -1;
      switch (_sort) {
        case 'date_desc':
          return byDate(b, a);
        case 'name_asc':
          final r = a.name.toLowerCase().compareTo(b.name.toLowerCase());
          return r != 0 ? r : byDate(a, b);
        case 'name_desc':
          final r = b.name.toLowerCase().compareTo(a.name.toLowerCase());
          return r != 0 ? r : byDate(a, b);
        default:
          return byDate(a, b);
      }
    });
    return list;
  }

  static const _ribbonOrder = [
    'ALL',
    'NEW',
    'PROCESSING',
    'CURRENT',
    'HOLD',
    'REWORK',
    'OVERDUE',
    'IN REVIEW',
    'TO REVIEW',
    'ADDITIONAL',
    'PENDING',
    'COMPLETED',
  ];

  static const _primaryFilters = {
    'ALL',
    'NEW',
    'CURRENT',
    'IN REVIEW',
    'ADDITIONAL',
    'PENDING',
    'COMPLETED',
  };

  bool _matchesStatus(_WorkspaceClient client, String filter) =>
      switch (filter) {
        'ALL' => true,
        'TO REVIEW' => client.toReview > 0,
        'ADDITIONAL' => client.isAdditional,
        _ => _employeeCardStatus(client) == filter,
      };

  Widget _filterBar(List<_WorkspaceClient> clients) {
    final counts = {
      for (final filter in _ribbonOrder)
        filter: clients
            .where((client) => _matchesStatus(client, filter))
            .length,
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Colors.white, Color(0xFFF1F8FF)],
          ),
          borderRadius: BorderRadius.all(Radius.circular(14)),
          border: Border.fromBorderSide(BorderSide(color: Color(0xFFD5E7FC))),
          boxShadow: [
            BoxShadow(
              color: Color(0x142563EB),
              blurRadius: 12,
              offset: Offset(0, 4),
            ),
          ],
        ),
        child: Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: 166,
              child: DropdownButtonFormField<String>(
                initialValue: _sort,
                isExpanded: true,
                style: const TextStyle(
                  color: Color(0xFF122B60),
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
                decoration: const InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: Color(0xFFF8FBFF),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.all(Radius.circular(18)),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.all(Radius.circular(18)),
                    borderSide: BorderSide(color: Color(0xFFB9D5FD)),
                  ),
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 6,
                  ),
                ),
                items: const [
                  DropdownMenuItem(
                    value: 'date_asc',
                    child: Text('Sort by Submit Date'),
                  ),
                  DropdownMenuItem(
                    value: 'date_desc',
                    child: Text('Submit date ↓'),
                  ),
                  DropdownMenuItem(
                    value: 'name_asc',
                    child: Text('Client A–Z'),
                  ),
                  DropdownMenuItem(
                    value: 'name_desc',
                    child: Text('Client Z–A'),
                  ),
                ],
                onChanged: (value) =>
                    setState(() => _sort = value ?? 'date_asc'),
              ),
            ),
            for (final entry in counts.entries)
              if (_primaryFilters.contains(entry.key) ||
                  entry.key == _ribbonFilter ||
                  entry.value > 0)
                _WorkspaceStatusFilter(
                  label: _workspaceStatusLabel(entry.key),
                  count: entry.value,
                  selected: _ribbonFilter == entry.key,
                  onPressed: () => setState(() => _ribbonFilter = entry.key),
                ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(width: 4),
                const Text(
                  'Older Cards',
                  style: TextStyle(
                    color: Color(0xFF122B60),
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Semantics(
                  label: 'Older Cards',
                  child: Switch(
                    value: _showOlder,
                    activeThumbColor: const Color(0xFF2563EB),
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onChanged: (value) => setState(() => _showOlder = value),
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

class _WorkspaceStatusFilter extends StatelessWidget {
  final String label;
  final int count;
  final bool selected;
  final VoidCallback onPressed;

  const _WorkspaceStatusFilter({
    required this.label,
    required this.count,
    required this.selected,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final foreground = selected ? Colors.white : const Color(0xFF122B60);
    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        type: MaterialType.transparency,
        child: Ink(
          decoration: ShapeDecoration(
            color: selected ? null : Colors.white,
            gradient: selected
                ? const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0xFF2563EB), Color(0xFF063EBF)],
                  )
                : null,
            shape: StadiumBorder(
              side: BorderSide(
                color: selected
                    ? const Color(0xFF2563EB)
                    : const Color(0xFFC2DAFD),
              ),
            ),
          ),
          child: InkWell(
            onTap: onPressed,
            customBorder: const StadiumBorder(),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      color: foreground,
                      fontWeight: FontWeight.w700,
                      fontSize: 11,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: selected
                          ? Colors.white.withValues(alpha: .22)
                          : const Color(0xFFEAF3FF),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '$count',
                      style: TextStyle(
                        color: foreground,
                        fontWeight: FontWeight.w800,
                        fontSize: 10,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

int? _workspaceDaysLeft(_WorkspaceClient client) {
  final due = client.dueDate;
  if (due == null) return null;
  final now = DateTime.now();
  return DateTime.utc(
    due.year,
    due.month,
    due.day,
  ).difference(DateTime.utc(now.year, now.month, now.day)).inDays;
}

String _employeeCardStatus(_WorkspaceClient client) {
  if (client.isCompleted) return 'COMPLETED';
  if ((_workspaceDaysLeft(client) ?? 0) < 0 && client.hasOpenWork) {
    return 'OVERDUE';
  }
  if (client.inProgress > 0) return 'PROCESSING';
  if (client.onHold > 0) return 'HOLD';
  if (client.rework > 0) return 'REWORK';
  if (client.inReview > 0) return 'IN REVIEW';
  return client.ribbon ?? 'PENDING';
}

String _workspaceStatusLabel(String status) => switch (status) {
  'HOLD' => 'On hold',
  'TO REVIEW' => 'Review',
  _ => status[0] + status.substring(1).toLowerCase(),
};

class _WorkspaceMaintenanceStrip extends StatelessWidget {
  final String day;
  final bool expanded;

  const _WorkspaceMaintenanceStrip({required this.day, this.expanded = false});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
    decoration: BoxDecoration(
      gradient: LinearGradient(
        colors: expanded
            ? const [Color(0xFF063FB6), Color(0xFF007ADC)]
            : const [Color(0xFF123B99), Color(0xFF0869BD)],
      ),
      borderRadius: BorderRadius.circular(9),
    ),
    child: DefaultTextStyle(
      style: const TextStyle(color: Colors.white, fontSize: 12),
      child: Row(
        mainAxisSize: expanded ? MainAxisSize.max : MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          if (expanded) ...[
            const Icon(
              Icons.calendar_today_outlined,
              size: 14,
              color: Colors.white,
            ),
            const SizedBox(width: 7),
          ],
          if (expanded)
            const Expanded(child: Text('Maintenance date'))
          else
            const Flexible(child: Text('Maintenance date')),
          const SizedBox(width: 8),
          Text(
            day.isEmpty ? 'Not set' : day,
            style: const TextStyle(fontWeight: FontWeight.w800),
          ),
        ],
      ),
    ),
  );
}

class _WorkspaceRibbonPainter extends CustomPainter {
  final Color color;

  const _WorkspaceRibbonPainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final edge = size.width;
    final fold = size.height - 5;
    final ribbon = Path()
      ..moveTo(0, 0)
      ..lineTo(edge - 9, 0)
      ..quadraticBezierTo(edge - 4, 0, edge - 2, 6)
      ..lineTo(edge, fold)
      ..lineTo(16, fold)
      ..quadraticBezierTo(11, fold, 8, fold - 5)
      ..close();
    final shade = Color.lerp(color, Colors.black, .30)!;
    canvas.drawPath(
      ribbon,
      Paint()
        ..shader = LinearGradient(
          colors: [color, shade],
        ).createShader(Offset.zero & size),
    );
    canvas.drawPath(
      Path()
        ..moveTo(edge - 8, fold)
        ..lineTo(edge, fold)
        ..lineTo(edge - 4, size.height)
        ..close(),
      Paint()..color = Color.lerp(shade, Colors.black, .30)!,
    );
  }

  @override
  bool shouldRepaint(_WorkspaceRibbonPainter oldDelegate) =>
      color != oldDelegate.color;
}

class _EmployeeCycleCard extends StatefulWidget {
  final _WorkspaceClient client;
  final bool hasCurrentCycle;
  final VoidCallback onOpen;

  const _EmployeeCycleCard({
    super.key,
    required this.client,
    this.hasCurrentCycle = false,
    required this.onOpen,
  });

  @override
  State<_EmployeeCycleCard> createState() => _EmployeeCycleCardState();
}

class _EmployeeCycleCardState extends State<_EmployeeCycleCard> {
  bool _hovered = false;
  bool _focused = false;

  Widget _overview(
    BuildContext context, {
    required String status,
    required Color accent,
    required int? days,
    required Duration duration,
  }) {
    final client = widget.client;
    final dueText = switch (days) {
      _ when client.isCompleted => 'Completed',
      null => 'No deadline set',
      0 => 'Due today',
      1 => '1 day to complete',
      final int overdue when overdue < 0 =>
        '${-overdue} ${overdue == -1 ? 'day' : 'days'} overdue',
      _ => '$days days to complete',
    };
    final dueColor = !client.isCompleted && days != null && days <= 6
        ? const Color(0xFFDC2626)
        : Color.lerp(accent, Colors.black, .22)!;
    final memberCount = client.team.length;
    final ribbonHeight = MediaQuery.textScalerOf(context).scale(10) + 22;

    return Stack(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(12, ribbonHeight + 4, 12, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 37,
                    height: 37,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          Color.lerp(accent, Colors.white, .16)!,
                          Color.lerp(accent, const Color(0xFF0A1645), .42)!,
                        ],
                      ),
                    ),
                    child: Text(
                      _clientInitials(client.name),
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          client.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 15,
                            height: 1.15,
                            fontWeight: FontWeight.w800,
                            color: Color(0xFF0C1C46),
                          ),
                        ),
                        if (client.package.trim().isNotEmpty)
                          Text(
                            client.package,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11,
                              color: Color(0xFF41577E),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (client.isAdditional)
                    const Tooltip(
                      message: 'Additional task',
                      child: Padding(
                        padding: EdgeInsets.only(left: 6),
                        child: Icon(
                          Icons.add_task_rounded,
                          size: 16,
                          color: Color(0xFF4F46E5),
                        ),
                      ),
                    ),
                ],
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () => _ClientCard.showTeam(context, client),
                  style: TextButton.styleFrom(
                    foregroundColor: const Color(0xFF123D92),
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                  ),
                  icon: const Icon(Icons.groups_outlined, size: 16),
                  label: Text(
                    'Team: $memberCount ${memberCount == 1 ? 'member' : 'members'}',
                  ),
                ),
              ),
              _WorkspaceMaintenanceStrip(
                day: client.maintenanceDay,
                expanded: true,
              ),
              const SizedBox(height: 8),
              Text(
                widget.hasCurrentCycle
                    ? 'Current task submit date'
                    : 'Previous task submit date',
                style: const TextStyle(fontSize: 11, color: Color(0xFF425674)),
              ),
              Text(
                client.submissionDate.trim().isEmpty
                    ? 'Not set'
                    : _formatDate(client.submissionDate),
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF12203A),
                ),
              ),
              const Spacer(),
              const Divider(height: 5, color: Color(0xFFE0EAF9)),
              Row(
                children: [
                  Icon(
                    client.isCompleted
                        ? Icons.check_circle_outline
                        : Icons.schedule_rounded,
                    size: 16,
                    color: dueColor,
                  ),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(
                      dueText,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: dueColor,
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: widget.onOpen,
                    tooltip: 'Open client',
                    visualDensity: VisualDensity.compact,
                    style: IconButton.styleFrom(
                      foregroundColor: const Color(0xFF1456C0),
                      backgroundColor: const Color(0xFFEAF2FF),
                    ),
                    icon: AnimatedSlide(
                      offset: _hovered && duration != Duration.zero
                          ? const Offset(.16, 0)
                          : Offset.zero,
                      duration: duration,
                      curve: Curves.easeOutCubic,
                      child: const Icon(Icons.arrow_forward_rounded, size: 18),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        Positioned(
          bottom: 0,
          left: 13,
          right: 13,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: (client.progress / 100).clamp(0.0, 1.0).toDouble(),
              minHeight: 2,
              color: accent,
              backgroundColor: accent.withValues(alpha: .14),
              semanticsLabel: 'Tasks approved',
            ),
          ),
        ),
        Positioned(
          top: 0,
          right: 0,
          child: CustomPaint(
            painter: _WorkspaceRibbonPainter(accent),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 5, 12, 10),
              child: Text(
                _workspaceStatusLabel(status).toUpperCase(),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final client = widget.client;
    final status = _employeeCardStatus(client);
    final accent = switch (status) {
      'COMPLETED' => const Color(0xFF16A34A),
      'CURRENT' || 'PROCESSING' => const Color(0xFF2563EB),
      'PENDING' || 'HOLD' => const Color(0xFFD97706),
      'IN REVIEW' => const Color(0xFF7C3AED),
      'OVERDUE' => const Color(0xFFDC2626),
      'NEW' => const Color(0xFF0D9488),
      _ => _ribbonColor(status),
    };
    final highlighted = _hovered || _focused;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 180);
    final days = _workspaceDaysLeft(client);
    return AnimatedContainer(
      duration: duration,
      curve: Curves.easeOutCubic,
      transform: Matrix4.translationValues(
        0,
        _hovered && !reduceMotion ? -3 : 0,
        0,
      ),
      padding: const EdgeInsets.all(1.5),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color.lerp(accent, const Color(0xFF0F172A), .22)!,
            Color.lerp(accent, Colors.white, highlighted ? .56 : .38)!,
            accent,
          ],
        ),
        boxShadow: [
          const BoxShadow(
            color: Color(0x140F2448),
            blurRadius: 7,
            offset: Offset(0, 3),
          ),
          BoxShadow(
            color: accent.withValues(alpha: highlighted ? .37 : .19),
            blurRadius: highlighted ? 18 : 8,
            offset: Offset(0, highlighted ? 5 : 2),
          ),
        ],
      ),
      child: Material(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14.5),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: widget.onOpen,
          onHover: (value) => setState(() => _hovered = value),
          onFocusChange: (value) => setState(() => _focused = value),
          hoverColor: Colors.transparent,
          focusColor: Colors.transparent,
          splashColor: accent.withValues(alpha: .09),
          child: AnimatedContainer(
            duration: duration,
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: const Alignment(.35, -.2),
                radius: .95,
                colors: [
                  Color.lerp(Colors.white, accent, highlighted ? .16 : .055)!,
                  Colors.white,
                ],
              ),
            ),
            child: _overview(
              context,
              status: status,
              accent: accent,
              days: days,
              duration: duration,
            ),
          ),
        ),
      ),
    );
  }
}

Color _ribbonColor(String ribbon) => switch (ribbon) {
  'NEW' => const Color(0xFF2563EB),
  'PROCESSING' => const Color(0xFF0891B2),
  'CURRENT' => const Color(0xFF15803D),
  'HOLD' => const Color(0xFFD97706),
  'REWORK' => const Color(0xFFC2410C),
  'OVERDUE' => const Color(0xFFDC2626),
  'IN REVIEW' => const Color(0xFF7C3AED),
  'TO REVIEW' => const Color(0xFFDC2626),
  'COMPLETED' => const Color(0xFF16A34A),
  'LATE' => const Color(0xFFB91C1C),
  'ADDITIONAL' => const Color(0xFF7C3AED),
  _ => const Color(0xFF64748B),
};

/// Corner ribbon (NEW / PROCESSING / HOLD / …) on a client card, plus an
/// "ADDITIONAL TASK" tag on the top-left when the work came from a Page /
/// Ads Handler (Content Calendar) or is an additional task.
class _RibbonedCard extends StatelessWidget {
  final String? ribbon;
  final bool additional;
  final Widget child;

  const _RibbonedCard({
    required this.ribbon,
    required this.child,
    this.additional = false,
  });

  @override
  Widget build(BuildContext context) {
    if (!additional) return _corner();
    return Stack(
      clipBehavior: Clip.none,
      children: [
        _corner(),
        const Positioned(top: 0, left: 18, child: _AdditionalTag()),
      ],
    );
  }

  Widget _corner() {
    if (ribbon == null) return child;
    return ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: Banner(
        message: ribbon!,
        location: BannerLocation.topEnd,
        color: _ribbonColor(ribbon!),
        textStyle: const TextStyle(
          color: Colors.white,
          fontSize: 9.5,
          fontWeight: FontWeight.w900,
          letterSpacing: 0.6,
        ),
        child: child,
      ),
    );
  }
}

/// Purple bookmark tag hanging from the card's top edge.
class _AdditionalTag extends StatelessWidget {
  const _AdditionalTag();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(9, 3, 9, 4),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: [Color(0xFF7C3AED), Color(0xFF9333EA)],
        ),
        borderRadius: BorderRadius.only(
          bottomLeft: Radius.circular(8),
          bottomRight: Radius.circular(8),
        ),
        boxShadow: [
          BoxShadow(
            color: Color(0x337C3AED),
            blurRadius: 6,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.add_task_rounded, size: 11, color: Colors.white),
          SizedBox(width: 4),
          Text(
            'ADDITIONAL TASK',
            style: TextStyle(
              color: Colors.white,
              fontSize: 9,
              fontWeight: FontWeight.w900,
              letterSpacing: 0.6,
            ),
          ),
        ],
      ),
    );
  }
}

class _ClientCard extends StatelessWidget {
  final _WorkspaceClient client;
  final VoidCallback onOpen;

  // Show the maintain date + package line (client list); the opened client
  // already shows them in its header.
  final bool showMeta;
  final String? statusOverride;
  final bool showCurrentCountdown;
  final double taskTileHeight;

  const _ClientCard({
    required this.client,
    required this.onOpen,
    this.showMeta = true,
    this.statusOverride,
    this.showCurrentCountdown = false,
    this.taskTileHeight = 104,
  });

  static Widget _taskLine(
    String name,
    int done,
    int total, {
    double indent = 0,
  }) => Padding(
    padding: EdgeInsets.only(left: indent, top: 3, bottom: 3),
    child: Row(
      children: [
        Icon(
          Icons.circle,
          size: 7,
          color: total > 0 && done >= total
              ? const Color(0xFF16A34A)
              : done == 0
              ? const Color(0xFF94A3B8)
              : const Color(0xFF2563EB),
        ),

        Expanded(
          child: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Color(0xFF475569), fontSize: 12),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
          decoration: BoxDecoration(
            color: total > 0 && done >= total
                ? const Color(0xFFDCFCE7)
                : const Color(0xFFEFF5FF),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            '$done/$total',
            style: TextStyle(
              color: total > 0 && done >= total
                  ? const Color(0xFF15803D)
                  : const Color(0xFF1456C0),
              fontSize: 11,
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
      ],
    ),
  );

  /// Team · tasks (role, person, each category with completed/total) in a popup.
  // Restored Team actions: reuse the existing Chat widget and employee API.
  static Future<void> _teamWhatsApp(
    BuildContext context,
    Map<String, dynamic> member,
  ) async {
    final name = '${member['employee'] ?? ''}'.trim();
    String phone = '';
    for (final key in [
      'phone_number',
      'phone',
      'mobile',
      'mobile_number',
      'employee_phone',
    ]) {
      final value = '${member[key] ?? ''}'.trim();
      if (value.isNotEmpty && value.toLowerCase() != 'null') {
        phone = value;
        break;
      }
    }
    if (phone.isEmpty) {
      try {
        final token = context.read<AuthService>().token ?? '';
        final response = await http.get(
          Uri.parse('${ApiConfig.baseUrl}/employees'),
          headers: {if (token.isNotEmpty) 'Authorization': 'Bearer $token'},
        );
        if (response.statusCode == 200) {
          final decoded = jsonDecode(response.body);
          final employees =
              (decoded is Map ? decoded['data'] : decoded) as List? ?? [];
          for (final item in employees.whereType<Map>()) {
            final foundName = '${item['full_name'] ?? item['name'] ?? ''}'
                .trim();
            if (foundName.toLowerCase() == name.toLowerCase()) {
              phone =
                  '${item['phone_number'] ?? item['phone'] ?? item['mobile'] ?? ''}'
                      .trim();
              break;
            }
          }
        }
      } catch (e) {
        debugPrint('Team WhatsApp contact lookup error: $e');
      }
    }
    if (!context.mounted) return;
    var digits = phone.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.length == 11 && digits.startsWith('0')) {
      digits = '91${digits.substring(1)}';
    } else if (digits.length == 10) {
      digits = '91$digits';
    }
    if (digits.length < 10 || digits.length > 15) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Valid WhatsApp number unavailable for $name')),
      );
      return;
    }
    try {
      final url = Uri.https('wa.me', '/$digits', {'text': 'Hi $name'});
      if (!await launchUrl(url, mode: LaunchMode.externalApplication) &&
          context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Unable to open WhatsApp')),
        );
      }
    } catch (e) {
      debugPrint('Team WhatsApp launch error: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Unable to open WhatsApp')),
        );
      }
    }
  }

  // Dials the member's phone number if one is available.
  static Future<void> _teamCall(
    BuildContext context,
    Map<String, dynamic> member,
  ) async {
    final name = '${member['employee'] ?? ''}'.trim();
    String phone = '';
    for (final key in [
      'phone_number',
      'phone',
      'mobile',
      'mobile_number',
      'employee_phone',
    ]) {
      final value = '${member[key] ?? ''}'.trim();
      if (value.isNotEmpty && value.toLowerCase() != 'null') {
        phone = value;
        break;
      }
    }
    if (phone.isEmpty) {
      try {
        final token = context.read<AuthService>().token ?? '';
        final response = await http.get(
          Uri.parse('${ApiConfig.baseUrl}/employees'),
          headers: {if (token.isNotEmpty) 'Authorization': 'Bearer $token'},
        );
        if (response.statusCode == 200) {
          final decoded = jsonDecode(response.body);
          final employees =
              (decoded is Map ? decoded['data'] : decoded) as List? ?? [];
          for (final item in employees.whereType<Map>()) {
            final foundName = '${item['full_name'] ?? item['name'] ?? ''}'
                .trim();
            if (foundName.toLowerCase() == name.toLowerCase()) {
              phone =
                  '${item['phone_number'] ?? item['phone'] ?? item['mobile'] ?? ''}'
                      .trim();
              break;
            }
          }
        }
      } catch (e) {
        debugPrint('Team call contact lookup error: $e');
      }
    }
    if (!context.mounted) return;
    final digits = phone.replaceAll(RegExp(r'[^0-9+]'), '');
    if (digits.replaceAll('+', '').length < 7) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No phone number available for $name')),
      );
      return;
    }
    try {
      final url = Uri(scheme: 'tel', path: digits);
      if (!await launchUrl(url, mode: LaunchMode.externalApplication) &&
          context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Unable to start the call')),
        );
      }
    } catch (e) {
      debugPrint('Team call launch error: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Unable to start the call')),
        );
      }
    }
  }

  static Future<void> _teamDirectChat(
    BuildContext context,
    _WorkspaceClient client,
    Map<String, dynamic> member,
  ) async {
    final target = '${member['employee'] ?? ''}'.trim();
    final auth = context.read<AuthService>();
    final user = auth.user;
    final sender =
        '${user?['fullName'] ?? user?['full_name'] ?? user?['name'] ?? ''}'
            .trim();
    if (target.isEmpty || sender.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Employee identity is unavailable for Chat'),
        ),
      );
      return;
    }
    if (sender.toLowerCase() == target.toLowerCase()) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Select another employee to chat')),
      );
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: const Color(0xFFF4F7FC),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960, maxHeight: 650),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Chat · $target',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.pop(ctx),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: _WorkspaceTeamChat(
                  employeeName: sender,
                  clientName: client.name,
                  initialTarget: target,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static Future<void> showTeam(BuildContext context, _WorkspaceClient client) {
    final taskGroups = _workspaceTaskGroups(client);
    return showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460, maxHeight: 560),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              PremiumTheme.dialogHeader(
                'Team · tasks',
                icon: Icons.groups_2_rounded,
                subtitle:
                    '${client.name} · Submit ${_formatDate(client.submissionDate)}',
                onClose: () => Navigator.pop(dialogContext),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
                  children: [
                    if (client.team.isEmpty)
                      for (final group in taskGroups)
                        _taskLine(group.$1, group.$2, group.$3),
                    for (final member in client.team)
                      Container(
                        margin: const EdgeInsets.only(bottom: 10),
                        padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF8FBFF),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFDCE6F7)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                CircleAvatar(
                                  radius: 13,
                                  backgroundColor: const Color(0xFF0757D5),
                                  child: Text(
                                    _clientInitials(
                                      '${member['employee'] ?? ''}',
                                    ),
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                ),

                                Expanded(
                                  child: Text(
                                    '${member['employee'] ?? ''}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w800,
                                      color: Color(0xFF14213D),
                                    ),
                                  ),
                                ),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFEAF2FF),
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    '${member['role'] ?? ''}',
                                    style: const TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w800,
                                      color: Color(0xFF1456C0),
                                    ),
                                  ),
                                ),
                                // TEAM_COMMUNICATION_ACTIONS_V2
                                const SizedBox(width: 5),
                                Tooltip(
                                  message: 'Call',
                                  child: IconButton(
                                    onPressed: () =>
                                        _teamCall(dialogContext, member),
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(
                                      minWidth: 34,
                                      minHeight: 34,
                                    ),
                                    icon: const Icon(
                                      Icons.call_rounded,
                                      color: Color(0xFF2563EB),
                                      size: 22,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Tooltip(
                                  message: 'WhatsApp',
                                  child: IconButton(
                                    onPressed: () =>
                                        _teamWhatsApp(dialogContext, member),
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(
                                      minWidth: 34,
                                      minHeight: 34,
                                    ),
                                    icon: Image.asset(
                                      'assets/icons/godigital_whatsapp_chat.png',
                                      width: 23,
                                      height: 23,
                                      errorBuilder: (_, _, _) => const Icon(
                                        Icons.call_rounded,
                                        color: Color(0xFF25D366),
                                        size: 23,
                                      ),
                                    ),
                                  ),
                                ),
                                Tooltip(
                                  message: 'Chat',
                                  child: IconButton(
                                    onPressed: () => _teamDirectChat(
                                      dialogContext,
                                      client,
                                      member,
                                    ),
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(
                                      minWidth: 34,
                                      minHeight: 34,
                                    ),
                                    icon: const Icon(
                                      Icons.forum_rounded,
                                      color: Color(0xFF0757D5),
                                      size: 22,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            for (final task
                                in (member['tasks'] as List? ?? [])
                                    .whereType<Map>())
                              _taskLine(
                                '${task['name'] ?? ''}',
                                int.tryParse('${task['completed'] ?? 0}') ?? 0,
                                int.tryParse('${task['total'] ?? 0}') ?? 0,
                                indent: 4,
                              ),
                            if ((member['tasks'] as List? ?? []).isEmpty)
                              const Padding(
                                padding: EdgeInsets.only(left: 4, top: 2),
                                child: Text(
                                  'No categories',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Color(0xFF94A3B8),
                                  ),
                                ),
                              ),
                          ],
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

  // GODIGITAL_PORTRAIT_CARDS_V1
  // Portrait client card: header, fixed-size task boxes, and one merged
  // footer (progress + status counts + open button).
  @override
  Widget build(BuildContext context) {
    final teamCount = client.team.length;
    // GODIGITAL_CARD_BORDER_V1: every card gets a coloured border in its
    // status colour (blue when the card has no status ribbon).
    final status = statusOverride ?? client.ribbon;
    final borderColor = switch (status) {
      null => const Color(0xFF3B82F6),
      'CURRENT' when statusOverride != null => const Color(0xFF3B82F6),
      _ => _ribbonColor(status),
    };
    final days = showCurrentCountdown ? _workspaceDaysLeft(client) : null;
    return Card(
      margin: EdgeInsets.zero,
      color: Colors.white,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(
          color: borderColor.withValues(alpha: 0.65),
          width: 1.8,
        ),
      ),
      // Tapping anywhere on the card opens the client tasks, same as the
      // "Open client tasks" button.
      child: InkWell(
        onTap: onOpen,
        borderRadius: BorderRadius.circular(18),
        hoverColor: const Color(0xFF1456C0).withValues(alpha: 0.03),
        splashColor: const Color(0xFF1456C0).withValues(alpha: 0.08),
        child: Padding(
          // Extra top space for the "ADDITIONAL TASK" tag.
          padding: EdgeInsets.fromLTRB(
            14,
            client.isAdditional ? 26 : 16,
            14,
            14,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Everything above the footer fills the card's free height, so
              // the footer always sits on the same bottom line on every card.
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      // Leave room for the corner ribbon.
                      padding: const EdgeInsets.only(right: 30),
                      child: Row(
                        children: [
                          CircleAvatar(
                            radius: 20,
                            backgroundColor: const Color(0xFFEAF2FF),
                            foregroundColor: const Color(0xFF1456C0),
                            child: Text(
                              _clientInitials(client.name),
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 13,
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  client.name,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Color(0xFF14213D),
                                    fontSize: 15,
                                    height: 1.2,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                const SizedBox(height: 2),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFE0E7FF),
                                    borderRadius: BorderRadius.circular(20),
                                    border: Border.all(
                                      color: const Color(0xFFA5B4FC),
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(
                                        Icons.event_rounded,
                                        size: 12,
                                        color: Color(0xFF4338CA),
                                      ),
                                      const SizedBox(width: 4),
                                      Flexible(
                                        child: Text(
                                          'Submit: ${_formatDate(client.submissionDate)}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: Color(0xFF4338CA),
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.w800,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (days != null && days >= 0 && !client.isCompleted)
                      Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Text(
                          switch (days) {
                            0 => 'Due today',
                            1 => '1 day left',
                            _ => '$days days left',
                          },
                          style: TextStyle(
                            color: days <= 6
                                ? const Color(0xFFB91C1C)
                                : const Color(0xFF1456C0),
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Tooltip(
                          message: 'Team · tasks',
                          child: InkWell(
                            borderRadius: BorderRadius.circular(20),
                            onTap: () => showTeam(context, client),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                gradient: const LinearGradient(
                                  colors: [
                                    Color(0xFF2563EB),
                                    Color(0xFF0EA5E9),
                                  ],
                                ),
                                borderRadius: BorderRadius.circular(20),
                                boxShadow: const [
                                  BoxShadow(
                                    color: Color(0x332563EB),
                                    blurRadius: 5,
                                    offset: Offset(0, 2),
                                  ),
                                ],
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    Icons.groups_2_rounded,
                                    size: 14,
                                    color: Colors.white,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    teamCount > 0 ? 'Team $teamCount' : 'Team',
                                    style: const TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w800,
                                      color: Colors.white,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        if (client.additionalBy.isNotEmpty)
                          Tooltip(
                            message:
                                'Assigned by ${client.additionalBy.join(', ')}',
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 170),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  gradient: const LinearGradient(
                                    colors: [
                                      Color(0xFF7C3AED),
                                      Color(0xFFC026D3),
                                    ],
                                  ),
                                  borderRadius: BorderRadius.circular(20),
                                  boxShadow: const [
                                    BoxShadow(
                                      color: Color(0x337C3AED),
                                      blurRadius: 5,
                                      offset: Offset(0, 2),
                                    ),
                                  ],
                                ),
                                child: Text(
                                  'By ${client.additionalBy.join(', ')}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    if (showMeta &&
                        (client.package.isNotEmpty ||
                            client.maintenanceDay.isNotEmpty)) ...[
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final badge in [
                            if (client.maintenanceDay.isNotEmpty)
                              (
                                Icons.build_circle_rounded,
                                'Maintain: ${client.maintenanceDay}',
                                const Color(0xFF0F766E),
                                const Color(0xFFCCFBF1),
                              ),
                            if (client.package.isNotEmpty)
                              (
                                Icons.inventory_2_rounded,
                                client.package,
                                const Color(0xFFB45309),
                                const Color(0xFFFEF3C7),
                              ),
                          ])
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 180),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: badge.$4,
                                  borderRadius: BorderRadius.circular(20),
                                  border: Border.all(
                                    color: badge.$3.withValues(alpha: 0.45),
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(badge.$1, size: 12, color: badge.$3),
                                    const SizedBox(width: 4),
                                    Flexible(
                                      child: Text(
                                        badge.$2,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: badge.$3,
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w800,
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
                    const SizedBox(height: 12),
                    // Fixed-size portrait task boxes. Takes only the height
                    // left on the card (extra types become "+N more").
                    Flexible(
                      child: _ClientStatTiles(
                        client: client,
                        compact: true,
                        tileHeight: taskTileHeight,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              // Merged footer: progress, status counts and the open button
              // in one panel.
              Container(
                padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
                decoration: BoxDecoration(
                  color: const Color(0xFFF8FAFD),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: const Color(0xFFE6ECF5)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Text(
                          '${client.progress}% approved',
                          style: const TextStyle(
                            color: Color(0xFF1456C0),
                            fontWeight: FontWeight.w800,
                            fontSize: 11.5,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: LinearProgressIndicator(
                              value: client.progress / 100,
                              minHeight: 6,
                              backgroundColor: const Color(0xFFE2E8F0),
                              color: const Color(0xFF1A68D1),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 5,
                      runSpacing: 5,
                      children: [
                        if (client.inProgress > 0)
                          _CountChip(
                            'In progress',
                            client.inProgress,
                            const Color(0xFF2563EB),
                          ),
                        if (client.onHold > 0)
                          _CountChip(
                            'Hold',
                            client.onHold,
                            const Color(0xFFD97706),
                          ),
                        if (client.toReview > 0)
                          _CountChip(
                            'To review',
                            client.toReview,
                            const Color(0xFFDC2626),
                          ),
                        if (client.additionalRows > 0)
                          _CountChip(
                            'Additional',
                            client.additionalRows,
                            const Color(0xFF7C3AED),
                          ),
                        _CountChip(
                          'Complete',
                          client.completed,
                          const Color(0xFF15803D),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    FilledButton.icon(
                      onPressed: onOpen,
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFF1456C0),
                        minimumSize: const Size.fromHeight(38),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      icon: const Icon(Icons.arrow_forward_rounded, size: 17),
                      label: const Text('Open client tasks'),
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

List<(String, int, int)> _workspaceTaskGroups(_WorkspaceClient client) {
  final tasks = client.tasks.where((task) => !task.isAdditional).toList();

  (int, int) counts(Iterable<_WorkspaceTask> items) {
    var completed = 0;
    var total = 0;
    for (final task in items) {
      completed += task.completedCount;
      total += task.total;
    }
    return (completed, total);
  }

  (String, int, int) group(String label, Iterable<_WorkspaceTask> items) {
    final result = counts(items);
    return (label, result.$1, result.$2);
  }

  switch (client.employeeRole) {
    case EmployeeRole.adsHandler:
      return [
        group('All ads tasks', tasks),
        group(
          'Meta / Facebook Ads',
          tasks.where(
            (task) =>
                task.name.toLowerCase().contains('meta') ||
                task.name.toLowerCase().contains('facebook'),
          ),
        ),
        group(
          'Google Ads',
          tasks.where((task) => task.name.toLowerCase().contains('google')),
        ),
        group(
          'YouTube Ads',
          tasks.where((task) => task.name.toLowerCase().contains('youtube')),
        ),
      ];
    case EmployeeRole.pageHandler:
      return [
        group('All page tasks', tasks),
        group(
          'Instagram',
          tasks.where(
            (task) =>
                task.name.toLowerCase().contains('instagram') ||
                task.name.toLowerCase().contains('insta'),
          ),
        ),
        group(
          'Google Business Profile',
          tasks.where(
            (task) =>
                task.name.toLowerCase().contains('gmb') ||
                task.name.toLowerCase().contains('google business'),
          ),
        ),
      ];
    case EmployeeRole.designer:
      return [
        group('Creative / Design', tasks),
        for (final task in tasks) (task.name, task.completedCount, task.total),
      ];
    case EmployeeRole.videographer:
      return [
        group('Video Production', tasks),
        for (final task in tasks) (task.name, task.completedCount, task.total),
      ];
  }
}

class _CountChip extends StatelessWidget {
  final String label;
  final int count;
  final Color color;

  const _CountChip(this.label, this.count, this.color);

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 3, 3, 3),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [color, Color.lerp(color, Colors.white, 0.22)!],
        ),
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: color.withValues(alpha: 0.25),
            blurRadius: 4,
            offset: const Offset(0, 1),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 10,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(width: 5),
          Container(
            constraints: const BoxConstraints(minWidth: 18),
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              '$count',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: color,
                fontSize: 10,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _clientInitials(String name) {
  final words = name
      .trim()
      .split(RegExp(r'\s+'))
      .where((word) => word.isNotEmpty);
  final initials = words.take(2).map((word) => word.characters.first).join();
  return initials.isEmpty ? 'CL' : initials.toUpperCase();
}

String _workspaceRoleLabel(String role) {
  switch (role) {
    case 'designer':
      return 'Designer';
    case 'videographer':
      return 'Videographer';
    case 'video_editor':
      return 'Video Editor';
    case 'ads_handler':
      return 'Ads Handler';
    case 'page_handler':
      return 'Page Handler';
    case 'ui_ux_designer':
      return 'UI/UX Designer';
    case 'developer':
      return 'Developer';
    case 'website_designer':
      return 'Website Designer';
    default:
      return role;
  }
}

String _formatDate(String value) {
  if (value.trim().isEmpty) return 'Not provided';
  final parsed = DateTime.tryParse(value);
  if (parsed == null) return value;
  return DateFormat('d MMM yyyy').format(parsed.toLocal());
}

Color _statusColor(_WorkspaceTaskStatus status) {
  switch (status) {
    case _WorkspaceTaskStatus.pending:
      return const Color(0xFF64748B);
    case _WorkspaceTaskStatus.inProgress:
      return const Color(0xFF2563EB);
    case _WorkspaceTaskStatus.onHold:
      return const Color(0xFFD97706);
    case _WorkspaceTaskStatus.inReview:
      return const Color(0xFF7C3AED);
    case _WorkspaceTaskStatus.rework:
      return const Color(0xFFC2410C);
    case _WorkspaceTaskStatus.completed:
      return const Color(0xFF15803D);
  }
}

String _statusLabel(_WorkspaceTaskStatus status) {
  switch (status) {
    case _WorkspaceTaskStatus.pending:
      return 'Pending';
    case _WorkspaceTaskStatus.inProgress:
      return 'In progress';
    case _WorkspaceTaskStatus.onHold:
      return 'Hold';
    case _WorkspaceTaskStatus.inReview:
      return 'In review';
    case _WorkspaceTaskStatus.rework:
      return 'Rework';
    case _WorkspaceTaskStatus.completed:
      return 'Complete';
  }
}
