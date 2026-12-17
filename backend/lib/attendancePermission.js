'use strict';

// Permission must cover the start of the shift and the actual arrival.
async function reconcileArrival(db, employeeId, date, shiftStart) {
  await db.query(`UPDATE attendance_records a
    SET a.permission_covers_arrival = EXISTS (
      SELECT 1 FROM attendance_permission_requests p
      WHERE p.employee_id = a.employee_id AND p.request_date = a.attendance_date
        AND p.status = 'approved' AND p.request_type = 'permission'
        AND p.permission_start_time <= ? AND p.permission_end_time >= TIME(a.check_in_at)
        AND p.permission_start_time <= TIME(a.check_in_at)
    )
    WHERE a.employee_id = ? AND a.attendance_date = ? AND a.check_in_at IS NOT NULL`,
  [shiftStart, employeeId, date]);
  await db.query(`UPDATE attendance_records SET is_late = 0,
    attendance_status = CASE WHEN attendance_status = 'late' THEN 'present' ELSE attendance_status END
    WHERE employee_id = ? AND attendance_date = ? AND permission_covers_arrival = 1`, [employeeId, date]);
}
module.exports = { reconcileArrival };
