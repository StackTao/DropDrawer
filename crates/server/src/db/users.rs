//! Accounts, Google links and email verification codes.

use super::*;

impl Database {
    pub fn create_user(
        &self,
        id: &str,
        username: &str,
        password_hash: &str,
    ) -> anyhow::Result<UserProfile> {
        self.create_user_with_email(id, username, password_hash, None, false)
    }

    pub fn create_user_with_email(
        &self,
        id: &str,
        username: &str,
        password_hash: &str,
        email: Option<&str>,
        email_verified: bool,
    ) -> anyhow::Result<UserProfile> {
        let now = Utc::now();
        let norm_email = email
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.to_ascii_lowercase());
        let conn = self.lock_conn();
        conn.execute(
            "INSERT INTO users (id, username, password_hash, email, email_verified, disabled, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, 0, ?6)",
            params![
                id,
                username,
                password_hash,
                norm_email,
                email_verified as i32,
                now.to_rfc3339()
            ],
        )?;
        Ok(UserProfile {
            id: id.to_string(),
            username: username.to_string(),
            email: norm_email,
            created_at: now,
        })
    }

    pub fn resolve_google_user(
        &self,
        subject: &str,
        email: &str,
        registration_open: bool,
    ) -> anyhow::Result<Option<UserProfile>> {
        let policy = if registration_open {
            GoogleSignupPolicy::Open
        } else {
            GoogleSignupPolicy::Closed
        };
        match self.resolve_google_user_with_policy(subject, email, policy)? {
            Ok(profile) => Ok(Some(profile)),
            Err(_) => Ok(None),
        }
    }

    pub fn resolve_google_user_with_policy(
        &self,
        subject: &str,
        email: &str,
        signup_policy: GoogleSignupPolicy<'_>,
    ) -> anyhow::Result<Result<UserProfile, GoogleResolveError>> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let existing = tx.query_row(
            "SELECT u.id, u.username, u.email, u.created_at FROM google_accounts g
             JOIN users u ON u.id = g.user_id WHERE g.subject = ?1",
            [subject],
            |row| {
                let created: String = row.get(3)?;
                Ok(UserProfile {
                    id: row.get(0)?,
                    username: row.get(1)?,
                    email: row.get(2)?,
                    created_at: DateTime::parse_from_rfc3339(&created)
                        .map(|d| d.with_timezone(&Utc))
                        .unwrap_or_else(|_| Utc::now()),
                })
            },
        ).optional()?;
        if let Some(profile) = existing {
            return Ok(Ok(profile));
        }

        match signup_policy {
            GoogleSignupPolicy::Closed => return Ok(Err(GoogleResolveError::RegistrationClosed)),
            GoogleSignupPolicy::Open => {}
            GoogleSignupPolicy::InviteOnly(raw_code) => {
                let code = raw_code.map(str::trim).unwrap_or("");
                if code.is_empty() {
                    return Ok(Err(GoogleResolveError::InviteRequired));
                }
                let rec: Option<(String, i64, i64, Option<String>)> = tx
                    .query_row(
                        "SELECT code, max_uses, used_count, expires_at FROM invite_codes WHERE UPPER(code) = UPPER(?1)",
                        params![code],
                        |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
                    )
                    .optional()?;
                let Some((exact_code, max_uses, used_count, expires_raw)) = rec else {
                    return Ok(Err(GoogleResolveError::InviteInvalid));
                };
                if used_count >= max_uses {
                    return Ok(Err(GoogleResolveError::InviteInvalid));
                }
                if let Some(exp_str) = expires_raw
                    && let Ok(exp) = DateTime::parse_from_rfc3339(&exp_str)
                    && exp.with_timezone(&Utc) <= Utc::now()
                {
                    return Ok(Err(GoogleResolveError::InviteInvalid));
                }
                tx.execute(
                    "UPDATE invite_codes SET used_count = used_count + 1 WHERE code = ?1",
                    params![exact_code],
                )?;
            }
        }

        let id = uuid::Uuid::new_v4().to_string();
        let created_at = Utc::now();
        let username_taken: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM users WHERE username = ?1)",
            [email],
            |row| row.get(0),
        )?;
        let username = if username_taken { format!("{email} ({id})") } else { email.to_owned() };
        let norm_email = email.trim().to_ascii_lowercase();
        let email_taken: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM users WHERE LOWER(email) = ?1)",
            [&norm_email],
            |row| row.get(0),
        )?;
        let stored_email = (!email_taken && !norm_email.is_empty()).then_some(norm_email);
        tx.execute(
            "INSERT INTO users (id, username, password_hash, email, email_verified, disabled, created_at)
             VALUES (?1, ?2, '', ?3, ?4, 0, ?5)",
            params![
                id,
                username,
                stored_email,
                stored_email.is_some() as i32,
                created_at.to_rfc3339()
            ],
        )?;
        tx.execute(
            "INSERT INTO google_accounts (subject, user_id) VALUES (?1, ?2)",
            params![subject, id],
        )?;
        tx.commit()?;
        Ok(Ok(UserProfile {
            id,
            username,
            email: stored_email,
            created_at,
        }))
    }

    pub(super) fn map_user_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<UserRecord> {
        let email_verified: i32 = row.get(4)?;
        let disabled: i32 = row.get(5)?;
        let created: String = row.get(6)?;
        Ok(UserRecord {
            id: row.get(0)?,
            username: row.get(1)?,
            password_hash: row.get(2)?,
            email: row.get(3)?,
            email_verified: email_verified != 0,
            disabled: disabled != 0,
            created_at: DateTime::parse_from_rfc3339(&created)
                .map(|d| d.with_timezone(&Utc))
                .unwrap_or_else(|_| Utc::now()),
            token_version: row.get::<_, i64>(7)?.max(0) as u64,
        })
    }

    pub fn find_user_by_username(&self, username: &str) -> anyhow::Result<Option<UserRecord>> {
        let conn = self.lock_conn();
        conn.query_row(
            "SELECT id, username, password_hash, email, email_verified, disabled, created_at, token_version
             FROM users WHERE username = ?1",
            params![username],
            Self::map_user_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn find_user_by_id(&self, id: &str) -> anyhow::Result<Option<UserRecord>> {
        let conn = self.lock_conn();
        conn.query_row(
            "SELECT id, username, password_hash, email, email_verified, disabled, created_at, token_version
             FROM users WHERE id = ?1",
            params![id],
            Self::map_user_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn find_user_by_email(&self, email: &str) -> anyhow::Result<Option<UserRecord>> {
        let norm = email.trim().to_ascii_lowercase();
        let conn = self.lock_conn();
        conn.query_row(
            "SELECT id, username, password_hash, email, email_verified, disabled, created_at, token_version
             FROM users WHERE LOWER(email) = ?1",
            params![norm],
            Self::map_user_row,
        )
        .optional()
        .map_err(Into::into)
    }

    /// Look up by exact username first, then fall back to verified email (case-insensitive).
    pub fn find_user_by_identifier(&self, identifier: &str) -> anyhow::Result<Option<UserRecord>> {
        let trimmed = identifier.trim();
        if let Some(u) = self.find_user_by_username(trimmed)? {
            return Ok(Some(u));
        }
        let norm = trimmed.to_ascii_lowercase();
        let conn = self.lock_conn();
        conn.query_row(
            "SELECT id, username, password_hash, email, email_verified, disabled, created_at, token_version
             FROM users WHERE LOWER(email) = ?1 AND email_verified = 1",
            params![norm],
            Self::map_user_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn is_user_disabled_or_missing(&self, user_id: &str) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        let disabled: Option<i32> = conn
            .query_row(
                "SELECT disabled FROM users WHERE id = ?1",
                params![user_id],
                |row| row.get(0),
            )
            .optional()?;
        Ok(match disabled {
            None => true,
            Some(d) => d != 0,
        })
    }

    pub fn account_relay(&self, user_id: &str) -> anyhow::Result<Option<String>> {
        Ok(self.lock_conn().query_row(
            "SELECT relay_url FROM user_relay_preferences WHERE user_id = ?1",
            [user_id], |row| row.get(0),
        ).optional()?)
    }

    pub fn set_account_relay(&self, user_id: &str, relay: &str) -> anyhow::Result<()> {
        self.lock_conn().execute(
            "INSERT INTO user_relay_preferences (user_id, relay_url) VALUES (?1, ?2)
             ON CONFLICT(user_id) DO UPDATE SET relay_url = excluded.relay_url",
            [user_id, relay],
        )?;
        Ok(())
    }

    pub fn set_user_disabled(&self, user_id: &str, disabled: bool) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        let affected = conn.execute(
            "UPDATE users SET disabled = ?1 WHERE id = ?2",
            params![disabled as i32, user_id],
        )?;
        Ok(affected > 0)
    }

    pub fn update_user_password(&self, user_id: &str, password_hash: &str) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        let affected = conn.execute(
            "UPDATE users SET password_hash = ?1 WHERE id = ?2",
            params![password_hash, user_id],
        )?;
        Ok(affected > 0)
    }

    pub fn user_has_google_link(&self, user_id: &str) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM google_accounts WHERE user_id = ?1)",
            params![user_id],
            |row| row.get(0),
        )
        .map_err(Into::into)
    }

    pub fn set_user_verified_email(&self, user_id: &str, email: &str) -> anyhow::Result<bool> {
        let norm = email.trim().to_ascii_lowercase();
        let conn = self.lock_conn();
        let affected = conn.execute(
            "UPDATE users SET email = ?1, email_verified = 1 WHERE id = ?2",
            params![norm, user_id],
        )?;
        Ok(affected > 0)
    }

    pub fn delete_user(&self, user_id: &str) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        let affected = conn.execute("DELETE FROM users WHERE id = ?1", params![user_id])?;
        Ok(affected > 0)
    }

    // ---- Email Verification Codes ----

    pub fn last_email_verification_at(
        &self,
        email: &str,
        purpose: &str,
    ) -> anyhow::Result<Option<DateTime<Utc>>> {
        let norm = email.trim().to_ascii_lowercase();
        let conn = self.lock_conn();
        let raw: Option<String> = conn
            .query_row(
                "SELECT created_at FROM email_verifications
                 WHERE email = ?1 AND purpose = ?2
                 ORDER BY created_at DESC LIMIT 1",
                params![norm, purpose],
                |row| row.get(0),
            )
            .optional()?;
        Ok(raw.and_then(|s| {
            DateTime::parse_from_rfc3339(&s)
                .ok()
                .map(|d| d.with_timezone(&Utc))
        }))
    }

    pub fn create_email_verification(
        &self,
        email: &str,
        purpose: &str,
        code_hash: &str,
        expires_at: DateTime<Utc>,
    ) -> anyhow::Result<()> {
        let norm = email.trim().to_ascii_lowercase();
        let now = Utc::now();
        let id = uuid::Uuid::new_v4().to_string();
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        // Invalidate previous active codes for the same (email, purpose).
        tx.execute(
            "UPDATE email_verifications SET consumed = 1
             WHERE email = ?1 AND purpose = ?2 AND consumed = 0",
            params![norm, purpose],
        )?;
        tx.execute(
            "INSERT INTO email_verifications (id, email, purpose, code_hash, attempts, expires_at, consumed, created_at)
             VALUES (?1, ?2, ?3, ?4, 0, ?5, 0, ?6)",
            params![
                id,
                norm,
                purpose,
                code_hash,
                expires_at.to_rfc3339(),
                now.to_rfc3339()
            ],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// Verify a 6-digit email verification code hash (max 5 attempts, 10-minute TTL).
    pub fn verify_and_consume_email_code(
        &self,
        email: &str,
        purpose: &str,
        code_hash: &str,
    ) -> anyhow::Result<bool> {
        const MAX_ATTEMPTS: i64 = 5;
        let norm = email.trim().to_ascii_lowercase();
        let mut conn = self.lock_conn();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let row: Option<(String, String, i64, String)> = tx
            .query_row(
                "SELECT id, code_hash, attempts, expires_at
                 FROM email_verifications
                 WHERE email = ?1 AND purpose = ?2 AND consumed = 0
                 ORDER BY created_at DESC LIMIT 1",
                params![norm, purpose],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        let Some((id, stored_hash, attempts, expires_raw)) = row else {
            return Ok(false);
        };
        let expired = DateTime::parse_from_rfc3339(&expires_raw)
            .map(|d| d.with_timezone(&Utc) <= Utc::now())
            .unwrap_or(true);
        if expired || attempts >= MAX_ATTEMPTS {
            tx.execute(
                "UPDATE email_verifications SET consumed = 1 WHERE id = ?1",
                params![id],
            )?;
            tx.commit()?;
            return Ok(false);
        }
        let matches = stored_hash.len() == code_hash.len()
            && stored_hash
                .bytes()
                .zip(code_hash.bytes())
                .fold(0u8, |acc, (a, b)| acc | (a ^ b))
                == 0;
        if matches {
            tx.execute(
                "UPDATE email_verifications SET consumed = 1 WHERE id = ?1",
                params![id],
            )?;
            tx.commit()?;
            Ok(true)
        } else {
            let next_attempts = attempts + 1;
            tx.execute(
                "UPDATE email_verifications
                 SET attempts = ?1, consumed = CASE WHEN ?1 >= ?2 THEN 1 ELSE 0 END
                 WHERE id = ?3",
                params![next_attempts, MAX_ATTEMPTS, id],
            )?;
            tx.commit()?;
            Ok(false)
        }
    }
}
