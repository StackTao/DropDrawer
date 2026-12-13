//! Drawer items and teams on [`AppState`]: per-item locks, deletion with
//! stored objects, hydration for clients, and WebSocket delivery.

use protocol::{DeviceInfo, DrawerItem, WsEvent};
use std::sync::Arc;

use tokio::sync::{mpsc, Mutex, OwnedMutexGuard};

use super::AppState;
use crate::db::hydrate_drawer_item;

impl AppState {
    pub(crate) async fn lock_drawer_item(&self, item_id: &str) -> OwnedMutexGuard<()> {
        if self.item_mutations.len() > 1024 {
            self.item_mutations
                .retain(|_, lock| lock.strong_count() != 0);
        }
        let lock = {
            let mut entry = self.item_mutations.entry(item_id.to_owned()).or_default();
            match entry.upgrade() {
                Some(lock) => lock,
                None => {
                    let lock = Arc::new(Mutex::new(()));
                    *entry = Arc::downgrade(&lock);
                    lock
                }
            }
        };
        lock.lock_owned().await
    }

    pub(crate) async fn lock_storage_object(
        &self,
        backend_id: &str,
        storage_path: &str,
    ) -> OwnedMutexGuard<()> {
        if self.storage_locks.len() > 1024 {
            self.storage_locks
                .retain(|_, lock| lock.strong_count() != 0);
        }
        let lock = {
            let mut entry = self
                .storage_locks
                .entry((backend_id.to_owned(), storage_path.to_owned()))
                .or_default();
            match entry.upgrade() {
                Some(lock) => lock,
                None => {
                    let lock = Arc::new(Mutex::new(()));
                    *entry = Arc::downgrade(&lock);
                    lock
                }
            }
        };
        lock.lock_owned().await
    }

    /// Deletes an object the server recorded once nothing refers to it.
    pub(crate) async fn delete_unreferenced_object(&self, backend: &str, key: &str) -> anyhow::Result<()> {
        let _lock = self.lock_storage_object(backend, key).await;
        if self.db.count_other_storage_refs(backend, key, "")? == 0 {
            let backend = self
                .db
                .get_storage_backend_by_id(backend)?
                .ok_or_else(|| anyhow::anyhow!("storage backend '{backend}' not found"))?;
            crate::policy::ensure_endpoints_allowed(&self.runtime_settings(), &backend.config)
                .await?;
            self.build_storage_provider(&backend)?.delete(key).await?;
        }
        Ok(())
    }

    pub(crate) async fn delete_drawer_item(
        &self,
        user_id: &str,
        item_id: &str,
    ) -> anyhow::Result<bool> {
        self.delete_drawer_item_with_storage_policy(user_id, item_id, false).await
    }

    pub(super) async fn delete_drawer_item_with_storage_policy(
        &self,
        user_id: &str,
        item_id: &str,
        require_storage_delete: bool,
    ) -> anyhow::Result<bool> {
        let _item_lock = self.lock_drawer_item(item_id).await;
        let Some(item) = self.db.get_drawer_item(item_id, user_id)? else {
            return Ok(false);
        };
        if let Some(storage_path) = item.storage_path.as_deref() {
            let backend_id = item
                .storage_backend_id
                .as_deref()
                .ok_or_else(|| anyhow::anyhow!("missing storage backend for drawer file"))?;
            let _storage_lock = self.lock_storage_object(backend_id, storage_path).await;
            let other_refs = self.db.count_other_storage_refs(backend_id, storage_path, item_id)?;
            if other_refs == 0 {
                let backend = self
                    .db
                    .get_item_backend(backend_id, &item)?
                    .ok_or_else(|| anyhow::anyhow!("storage backend '{backend_id}' not found"))?;
                let settings = self.runtime_settings();
                if let Err(err) =
                    crate::policy::ensure_endpoints_allowed(&settings, &backend.config).await
                {
                    if require_storage_delete {
                        return Err(err);
                    }
                    // Explicit item removal and TTL cleanup may drop the record
                    // without contacting a blocked endpoint.
                    tracing::warn!(item_id, "skipping remote blob deletion: {err}");
                } else {
                    self.build_storage_provider(&backend)?
                        .delete(storage_path)
                        .await?;
                }
            }
            self.db.delete_drawer_item(item_id, user_id)?;
        } else {
            self.db.delete_drawer_item(item_id, user_id)?;
        }
        self.broadcast_space(
            item.team_id.as_deref(),
            user_id,
            WsEvent::ItemDeleted {
                item_id: item_id.to_owned(),
            },
        );
        Ok(true)
    }

    /// Deletes a team: its items first, through the normal path so their
    /// stored objects are removed, then the team with its members and log.
    pub(crate) async fn delete_team(&self, team_id: &str) -> anyhow::Result<()> {
        for item in self.db.list_all_team_items(team_id)? {
            self.delete_drawer_item_with_storage_policy(&item.user_id, &item.id, true)
                .await?;
        }
        self.db.delete_team(team_id)?;
        Ok(())
    }

    /// Deletes every drawer item of a user, storage files included: the teams
    /// they own with all their items, and what they put in other teams. Returns
    /// how many could not be removed; those keep their records so cleanup can retry.
    pub(crate) async fn delete_all_drawer_items(&self, user_id: &str) -> anyhow::Result<usize> {
        let mut failed = 0;
        for team in self.db.list_teams_for_user(user_id)? {
            if team.role != crate::db::TeamRole::Owner {
                continue;
            }
            let members = self.db.team_member_ids(&team.id)?;
            match self.delete_team(&team.id).await {
                Ok(()) => members.iter().for_each(|m| self.broadcast_user(m, WsEvent::TeamsChanged)),
                Err(err) => {
                    tracing::warn!(team_id = %team.id, "could not delete team: {err:#}");
                    failed += 1;
                }
            }
        }
        for item in self.db.list_all_items_put_by(user_id)? {
            if let Err(err) = self
                .delete_drawer_item_with_storage_policy(user_id, &item.id, true)
                .await
            {
                tracing::warn!(item_id = %item.id, "could not delete drawer item: {err:#}");
                failed += 1;
            }
        }
        Ok(failed)
    }

    pub fn list_hydrated_items(&self, user_id: &str) -> anyhow::Result<Vec<DrawerItem>> {
        let devices = self.list_devices_with_presence(user_id)?;
        let backends = self.db.list_storage_backends(user_id)?;
        let rows = self.db.list_drawer_items(user_id)?;
        Ok(rows
            .iter()
            .map(|r| hydrate_drawer_item(r, &devices, &backends))
            .collect())
    }

    /// An item put by `user_id`, in their drawer or a team's.
    pub fn hydrate_single_item(
        &self,
        user_id: &str,
        item_id: &str,
    ) -> anyhow::Result<Option<DrawerItem>> {
        let Some(row) = self.db.get_drawer_item(item_id, user_id)? else {
            return Ok(None);
        };
        Ok(self.hydrate_rows(vec![row])?.pop())
    }

    /// The newest items of a team drawer. Each item's source device and
    /// storage belong to the member who put it there.
    pub fn list_hydrated_team_items(&self, team_id: &str) -> anyhow::Result<Vec<DrawerItem>> {
        self.hydrate_rows(self.db.list_team_items(team_id)?)
    }

    pub(super) fn hydrate_rows(&self, rows: Vec<crate::db::DrawerItemRow>) -> anyhow::Result<Vec<DrawerItem>> {
        // Keyed by putter and space: a team item may sit on the team's storage
        // or (from before team storage) on the putter's own.
        type Putter = (Vec<DeviceInfo>, Vec<crate::db::StorageBackendRecord>, Option<String>);
        let mut putters: std::collections::HashMap<(String, Option<String>), Putter> = Default::default();
        let mut out = Vec::with_capacity(rows.len());
        for row in rows {
            let key = (row.user_id.clone(), row.team_id.clone());
            if !putters.contains_key(&key) {
                let name = match row.team_id {
                    Some(_) => self.db.find_user_by_id(&row.user_id)?.map(|u| u.username),
                    None => None,
                };
                let mut backends = self.db.list_storage_backends(&row.user_id)?;
                if let Some(team) = &row.team_id {
                    backends.extend(self.db.list_storage_backends(&crate::db::team_owner(team))?);
                }
                putters.insert(key.clone(), (self.list_devices_with_presence(&row.user_id)?, backends, name));
            }
            let (devices, backends, name) = &putters[&key];
            let mut item = hydrate_drawer_item(&row, devices, backends);
            if item.team_id.is_some() {
                item.added_by = name.clone();
            }
            out.push(item);
        }
        Ok(out)
    }

    pub fn broadcast_user(&self, user_id: &str, event: WsEvent) {
        self.deliver(|key| key.0 == user_id, &event);
    }

    /// Sends `event` to every device of the drawer's people: the account for
    /// a personal item, every member for a team item.
    pub(crate) fn broadcast_space(&self, team_id: Option<&str>, user_id: &str, event: WsEvent) {
        match team_id {
            None => self.broadcast_user(user_id, event),
            Some(team_id) => match self.db.team_member_ids(team_id) {
                Ok(members) => {
                    self.deliver(|key| members.contains(&key.0), &event);
                }
                Err(err) => tracing::warn!(team_id, "cannot list team members: {err}"),
            },
        }
    }

    /// Sends `event` to every connection of `user_id` except `device_id`.
    pub fn broadcast_user_except(&self, user_id: &str, device_id: &str, event: WsEvent) {
        self.deliver(|key| key.0 == user_id && key.1 != device_id, &event);
    }

    /// Sends an item event only to the devices the item is meant for: chosen
    /// devices of the account, or every member's devices for a team item.
    pub fn broadcast_item(&self, item: &protocol::DrawerItem, event: WsEvent) {
        if item.team_id.is_some() {
            self.broadcast_space(item.team_id.as_deref(), &item.user_id, event);
            return;
        }
        self.deliver(|key| key.0 == item.user_id && item.is_for_device(&key.1), &event);
    }

    pub fn broadcast_all(&self, event: WsEvent) {
        self.deliver(|_| true, &event);
    }

    pub fn send_to_device(&self, user_id: &str, device_id: &str, event: WsEvent) -> bool {
        let key = (user_id.to_string(), device_id.to_string());
        self.deliver(|k| *k == key, &event) > 0
    }

    /// Queues `event` for every connection whose key matches; returns how many
    /// took it. Connections whose queue is full are dropped (see
    /// [`WS_QUEUE_CAPACITY`]), after the map is no longer being iterated.
    pub(crate) fn deliver(&self, matches: impl Fn(&(String, String)) -> bool, event: &WsEvent) -> usize {
        let mut delivered = 0;
        let mut stuck = Vec::new();
        for entry in self.connections.iter().filter(|e| matches(e.key())) {
            match entry.value().try_send(event.clone()) {
                Ok(()) => delivered += 1,
                Err(mpsc::error::TrySendError::Full(_)) => {
                    stuck.push((entry.key().clone(), entry.value().clone()));
                }
                Err(mpsc::error::TrySendError::Closed(_)) => {}
            }
        }
        for (key, tx) in stuck {
            tracing::warn!(user_id = %key.0, device_id = %key.1, "dropping a WebSocket that stopped reading");
            // Its queue is full, so the receiver would not see the sender go
            // away until thousands of events drained. Signal the handler to end
            // now; it clears the presence maps and broadcasts offline.
            if let Some((_, connection)) = self
                .connections
                .remove_if(&key, |_, current| current.same_channel(&tx))
            {
                connection.close();
            }
        }
        delivered
    }
}
