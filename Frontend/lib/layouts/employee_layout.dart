import 'package:flutter/material.dart';
import 'package:godigital_portal/core/constants/employee_role.dart';
import 'package:godigital_portal/core/widgets/employee_sidebar.dart';
import 'package:godigital_portal/core/widgets/employee_topbar.dart';

class EmployeeLayout extends StatelessWidget {
  final String selectedMenu;
  final EmployeeRole role;
  final Widget child;
  final Function(String) onMenuTap;

  const EmployeeLayout({
    super.key,
    required this.selectedMenu,
    required this.role,
    required this.child,
    required this.onMenuTap,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        // Keep the full content width on phones. The EmployeeTopbar already
        // exposes a hamburger button below this breakpoint.
        final mobile = constraints.maxWidth < 900;
        final sidebar = EmployeeSidebar(
          selectedMenu: selectedMenu,
          menuItems: role.menuItems,
          onMenuTap: onMenuTap,
          isMobileDrawer: mobile,
        );
        return Scaffold(
          backgroundColor: const Color(0xFFF4F6FA),
          drawer: mobile ? sidebar : null,
          body: SafeArea(
            child: Row(
              children: [
                if (!mobile) sidebar,
                Expanded(
                  child: Column(
                    children: [
                      EmployeeTopbar(role: role),
                      Expanded(
                        child: Padding(
                          padding: EdgeInsets.all(mobile ? 12 : 28),
                          child: child,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
