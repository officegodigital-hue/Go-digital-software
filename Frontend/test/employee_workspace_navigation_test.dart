import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:godigital_portal/core/constants/employee_role.dart';
import 'package:godigital_portal/screens/employee_dashboard/employee_workspace_page.dart';
import 'package:godigital_portal/services/auth_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _WorkspaceSession extends AuthService {
  @override
  Map<String, dynamic> get user => {'id': 7, 'fullName': 'Subha S'};
}

void main() {
  for (final width in [1100.0, 390.0]) {
    testWidgets('client navigation destinations at ${width.toInt()} px', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = Size(width, 768);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final now = DateTime.now();
      String date(int offset) => DateTime(
        now.year,
        now.month,
        now.day + offset,
      ).toIso8601String().substring(0, 10);
      final current = date(5);
      final previous = date(-5);
      final reviewDates = <String?>[];
      final mock = MockClient((request) async {
        final path = request.url.path;
        final Object payload;
        if (path.endsWith('/workspace-tasks/cards')) {
          payload = {
            'data': [
              for (final due in [current, previous])
                {
                  'client_name': 'Teerex',
                  'submission_date': due,
                  'maintenance_day': '01',
                  'tasks': [
                    {
                      'key': 'website',
                      'name': 'Website',
                      'role': 'Ads Handler',
                      'total': 1,
                      if (due == current) 'pending': 1 else 'approved': 1,
                    },
                  ],
                },
            ],
          };
        } else if (path.endsWith('/workspace-tasks/counts')) {
          payload = {
            'data': {
              'my_tasks': {'pending': 1},
              'review': {'to_review': 4},
            },
          };
        } else {
          if (path.endsWith('/workspace-tasks/review')) {
            reviewDates.add(request.url.queryParameters['date']);
          }
          payload = {'data': []};
        }
        return http.Response(jsonEncode(payload), 200);
      });

      await http.runWithClient(() async {
        await tester.pumpWidget(
          ChangeNotifierProvider<AuthService>(
            create: (_) => _WorkspaceSession(),
            child: const MaterialApp(
              home: Scaffold(
                body: EmployeeWorkspacePage(
                  role: EmployeeRole.adsHandler,
                  allowedPages: ['Additional Task', 'Chat'],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Open client'));
        await tester.pumpAndSettle();
        expect(find.textContaining('CURRENT ·'), findsOneWidget);
        expect(find.textContaining('PREVIOUS ·'), findsOneWidget);

        final previousTasks = find.text('Open client tasks').last;
        await tester.ensureVisible(previousTasks);
        await tester.pumpAndSettle();
        await tester.tap(previousTasks);
        await tester.pumpAndSettle();
        final tabBar = find.byType(TabBar);
        for (final tab in [
          'My Tasks',
          'Additional Tasks',
          'Content Calendar',
          'Task Review',
          'Team Chat',
          'Live Tracking',
        ]) {
          expect(
            find.descendant(of: tabBar, matching: find.text(tab)),
            findsOneWidget,
          );
        }
        final review = find.descendant(
          of: tabBar,
          matching: find.text('Task Review'),
        );
        await tester.ensureVisible(review);
        await tester.pumpAndSettle();
        await tester.tap(review);
        await tester.pumpAndSettle();
        expect(reviewDates, contains(previous));

        await tester.tap(find.widgetWithText(OutlinedButton, 'Back'));
        await tester.pumpAndSettle();
        expect(find.textContaining('CURRENT ·'), findsOneWidget);
        expect(find.textContaining('PREVIOUS ·'), findsOneWidget);
        final currentTasks = find.text('Open client tasks').first;
        await tester.ensureVisible(currentTasks);
        await tester.pumpAndSettle();
        await tester.tap(currentTasks);
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(OutlinedButton, 'All Clients'));
        await tester.pumpAndSettle();
        expect(find.text('My Clients'), findsOneWidget);
        expect(find.textContaining('PREVIOUS ·'), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      }, () => mock);
    });
  }
}
