import ComparatorChallenges.ReparentReportModel

theorem early_delivery_is_seen :
    (enter (deliverEarly armed)).phase = Phase.seen := by
  decide

theorem early_delivery_reports :
    (report (enter (deliverEarly armed))).reported = true := by
  decide

theorem delivery_during_poll_reports :
    (report (deliverDuring (enter armed))).reported = true := by
  decide

theorem armed_wait_is_not_lost :
    (lost (enter (deliverEarly armed))).phase = Phase.seen := by
  decide
