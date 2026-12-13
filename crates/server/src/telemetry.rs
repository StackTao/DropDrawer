//! Transfer counters reported by clients, exposed in Prometheus text format.
//!
//! Counters live in memory (Prometheus handles restarts); daily totals are
//! also kept in SQLite for the admin console.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::sync::Mutex;

use protocol::TransferReport;

pub const DIRECTIONS: [&str; 2] = ["send", "receive"];
pub const PATHS: [&str; 4] = ["p2p_direct", "p2p_relay", "cloud", "browser_lan"];
pub const OUTCOMES: [&str; 3] = ["ok", "failed", "cancelled"];
/// Reports accepted in one request.
pub const MAX_BATCH: usize = 50;

/// Why a report was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InvalidReport {
    Direction,
    Path,
    Outcome,
    Error,
    Platform,
}

const ERRORS: &[&str] = &[
    "network", "timeout", "file_system", "relay", "integrity", "disk_full",
    "unauthorized", "other", "relay_timeout", "user_cancel",
];
const PLATFORMS: &[&str] = &["macos", "windows", "linux", "android", "ios"];

/// Checks that every field is one of the known values, so labels stay
/// bounded and no file name or message can reach the metrics.
pub fn validate(report: &TransferReport) -> Result<(), InvalidReport> {
    if !DIRECTIONS.contains(&report.direction.as_str()) {
        return Err(InvalidReport::Direction);
    }
    if !PATHS.contains(&report.path.as_str()) {
        return Err(InvalidReport::Path);
    }
    if !OUTCOMES.contains(&report.outcome.as_str()) {
        return Err(InvalidReport::Outcome);
    }
    if report.error.as_deref().is_some_and(|e| !ERRORS.contains(&e)) {
        return Err(InvalidReport::Error);
    }
    if report.platform.as_deref().is_some_and(|p| !PLATFORMS.contains(&p)) {
        return Err(InvalidReport::Platform);
    }
    Ok(())
}

#[derive(Default)]
struct Totals {
    /// (direction, path, outcome) -> count
    counts: BTreeMap<(String, String, String), u64>,
    /// (direction, path) -> (bytes, milliseconds) of successful transfers
    volume: BTreeMap<(String, String), (u64, u64)>,
}

#[derive(Default)]
pub struct TransferMetrics {
    totals: Mutex<Totals>,
}

impl TransferMetrics {
    pub fn record(&self, report: &TransferReport) {
        let mut totals = self.totals.lock().unwrap_or_else(|p| p.into_inner());
        let key = (report.direction.clone(), report.path.clone(), report.outcome.clone());
        *totals.counts.entry(key).or_default() += 1;
        if report.outcome == "ok" {
            let volume = totals.volume.entry((report.direction.clone(), report.path.clone())).or_default();
            volume.0 = volume.0.saturating_add(report.bytes);
            volume.1 = volume.1.saturating_add(report.duration_ms);
        }
    }

    /// Prometheus text exposition of the counters plus `websocket_connections`.
    pub fn render(&self, websocket_connections: usize) -> String {
        let totals = self.totals.lock().unwrap_or_else(|p| p.into_inner());
        let mut out = String::new();
        out.push_str("# HELP dropdrawer_transfers_total Transfers reported by clients.\n");
        out.push_str("# TYPE dropdrawer_transfers_total counter\n");
        for ((direction, path, outcome), count) in &totals.counts {
            let _ = writeln!(out, r#"dropdrawer_transfers_total{{direction="{direction}",path="{path}",outcome="{outcome}"}} {count}"#);
        }
        out.push_str("# HELP dropdrawer_transfer_bytes_total Bytes moved by successful transfers.\n");
        out.push_str("# TYPE dropdrawer_transfer_bytes_total counter\n");
        for ((direction, path), (bytes, _)) in &totals.volume {
            let _ = writeln!(out, r#"dropdrawer_transfer_bytes_total{{direction="{direction}",path="{path}"}} {bytes}"#);
        }
        out.push_str("# HELP dropdrawer_transfer_duration_seconds_sum Time spent in successful transfers.\n");
        out.push_str("# TYPE dropdrawer_transfer_duration_seconds_sum counter\n");
        for ((direction, path), (_, ms)) in &totals.volume {
            let seconds = *ms as f64 / 1000.0;
            let _ = writeln!(out, r#"dropdrawer_transfer_duration_seconds_sum{{direction="{direction}",path="{path}"}} {seconds}"#);
        }
        out.push_str("# HELP dropdrawer_websocket_connections Open client WebSocket connections.\n");
        out.push_str("# TYPE dropdrawer_websocket_connections gauge\n");
        let _ = writeln!(out, "dropdrawer_websocket_connections {websocket_connections}");
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn report(error: Option<&str>) -> TransferReport {
        TransferReport {
            direction: "send".into(),
            path: "cloud".into(),
            outcome: "failed".into(),
            bytes: 0,
            duration_ms: 1,
            error: error.map(str::to_owned),
            platform: Some("windows".into()),
        }
    }

    #[test]
    fn report_fields_use_known_codes() {
        assert_eq!(validate(&report(Some("custom_label"))), Err(InvalidReport::Error));
        let mut unknown = report(None);
        unknown.platform = Some("custom_label".into());
        assert_eq!(validate(&unknown), Err(InvalidReport::Platform));
        assert!(validate(&report(Some("relay_timeout"))).is_ok());
        assert_eq!(validate(&report(Some("Timeout"))), Err(InvalidReport::Error));
        assert_eq!(validate(&report(Some("/home/a"))), Err(InvalidReport::Error));
        assert_eq!(validate(&report(Some(&"a".repeat(49)))), Err(InvalidReport::Error));
    }

    #[test]
    fn failed_transfers_add_no_volume() {
        let metrics = TransferMetrics::default();
        metrics.record(&report(None));
        let text = metrics.render(2);
        assert!(text.contains(r#"outcome="failed"} 1"#));
        assert!(!text.contains("dropdrawer_transfer_bytes_total{"));
        assert!(text.contains("dropdrawer_websocket_connections 2"));
    }
}
