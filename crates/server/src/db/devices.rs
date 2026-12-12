//! Registered devices and their P2P addresses.

use super::*;

impl Database {
    pub fn upsert_device(
        &self,
        user_id: &str,
        device: &RegisterDeviceRequest,
    ) -> anyhow::Result<DeviceInfo> {
        let now = Utc::now();
        let app_version = device
            .app_version
            .as_deref()
            .map(str::trim)
            .filter(|v| !v.is_empty());
        let platform_str = serde_json::to_string(&device.platform)?;
        let addrs_json = serde_json::to_string(&device.direct_addrs)?;
        let conn = self.lock_conn();
        let requested_id = device.device_id.as_deref().filter(|id| !id.is_empty());
        let iroh_node_id = device.iroh_node_id.as_deref().filter(|id| !id.is_empty());
        let requested_owner: Option<String> = if let Some(id) = requested_id {
            conn.query_row("SELECT user_id FROM devices WHERE id = ?1", [id], |row| {
                row.get(0)
            })
            .optional()?
        } else {
            None
        };
        let id = if let Some(id) =
            requested_id.filter(|_| requested_owner.as_deref() == Some(user_id))
        {
            id.to_owned()
        } else {
            let matching_device: Option<String> = if let Some(node_id) = iroh_node_id {
                conn.query_row(
                    "SELECT id FROM devices WHERE user_id = ?1 AND platform = ?2 AND iroh_node_id = ?3
                     ORDER BY last_seen_at DESC, id LIMIT 1",
                    params![user_id, platform_str, node_id],
                    |row| row.get(0),
                )
                .optional()?
            } else {
                None
            };
            matching_device
                .or_else(|| {
                    requested_id
                        .filter(|_| requested_owner.is_none())
                        .map(str::to_owned)
                })
                .unwrap_or_else(|| uuid::Uuid::new_v4().to_string())
        };
        conn.execute(
            "INSERT INTO devices (id, user_id, name, platform, iroh_node_id, iroh_relay_url, direct_addrs_json, last_seen_at, app_version)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
             ON CONFLICT(id) DO UPDATE SET
                 name = excluded.name,
                 platform = excluded.platform,
                 iroh_node_id = COALESCE(excluded.iroh_node_id, devices.iroh_node_id),
                 iroh_relay_url = COALESCE(excluded.iroh_relay_url, devices.iroh_relay_url),
                 direct_addrs_json = excluded.direct_addrs_json,
                 last_seen_at = excluded.last_seen_at,
                 app_version = COALESCE(excluded.app_version, devices.app_version)
             WHERE devices.user_id = excluded.user_id",
            params![
                id,
                user_id,
                device.name,
                platform_str,
                iroh_node_id,
                device.iroh_relay_url,
                addrs_json,
                now.to_rfc3339(),
                app_version
            ],
        )?;
        conn.query_row(
            "SELECT id, user_id, name, platform, iroh_node_id, iroh_relay_url, direct_addrs_json, last_seen_at, app_version
             FROM devices WHERE id = ?1 AND user_id = ?2",
            params![id, user_id],
            Self::map_device_row,
        )
        .map_err(Into::into)
    }

    pub fn update_device_node_addr(
        &self,
        device_id: &str,
        user_id: &str,
        iroh_node_id: &str,
        iroh_relay_url: Option<&str>,
        direct_addrs: &[String],
    ) -> anyhow::Result<Option<DeviceInfo>> {
        let now = Utc::now();
        let addrs_json = serde_json::to_string(direct_addrs)?;
        let conn = self.lock_conn();
        conn.execute(
            "UPDATE devices SET iroh_node_id = ?1, iroh_relay_url = ?2, direct_addrs_json = ?3, last_seen_at = ?4
             WHERE id = ?5 AND user_id = ?6",
            params![
                iroh_node_id,
                iroh_relay_url,
                addrs_json,
                now.to_rfc3339(),
                device_id,
                user_id
            ],
        )?;
        drop(conn);
        self.get_device(device_id, user_id)
    }

    pub fn get_device(&self, device_id: &str, user_id: &str) -> anyhow::Result<Option<DeviceInfo>> {
        let conn = self.lock_conn();
        conn.query_row(
            "SELECT id, user_id, name, platform, iroh_node_id, iroh_relay_url, direct_addrs_json, last_seen_at, app_version
             FROM devices WHERE id = ?1 AND user_id = ?2",
            params![device_id, user_id],
            Self::map_device_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn list_devices(&self, user_id: &str) -> anyhow::Result<Vec<DeviceInfo>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT id, user_id, name, platform, iroh_node_id, iroh_relay_url, direct_addrs_json, last_seen_at, app_version
             FROM devices WHERE user_id = ?1 ORDER BY last_seen_at DESC",
        )?;
        let rows = stmt.query_map(params![user_id], Self::map_device_row)?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub(super) fn map_device_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<DeviceInfo> {
        let platform_str: String = row.get(3)?;
        let addrs_json: String = row.get(6)?;
        let last_seen: String = row.get(7)?;
        Ok(DeviceInfo {
            replica_items: Vec::new(),
            id: row.get(0)?,
            user_id: row.get(1)?,
            name: row.get(2)?,
            platform: serde_json::from_str(&platform_str).unwrap_or(DevicePlatform::Web),
            iroh_node_id: row.get(4)?,
            iroh_relay_url: row.get(5)?,
            direct_addrs: serde_json::from_str(&addrs_json).unwrap_or_default(),
            online: false,
            last_seen_at: DateTime::parse_from_rfc3339(&last_seen)
                .map(|d| d.with_timezone(&Utc))
                .unwrap_or_else(|_| Utc::now()),
            app_version: row.get(8)?,
        })
    }

    // ---- Storage Backends ----
}
