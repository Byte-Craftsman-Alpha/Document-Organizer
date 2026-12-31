//! Persistent versioned hardware capability cache with invalidation rules.

use crate::schema::DeviceProfile;

pub const CAPABILITY_CACHE_SCHEMA_VERSION: u32 = 1;
pub const STATIC_TTL_MS: u64 = 7 * 24 * 60 * 60 * 1000; // 7 days
pub const DYNAMIC_TTL_MS: u64 = 30 * 1000; // 30 seconds

#[derive(Debug, Clone)]
pub struct CachedProfile {
    pub schema_version: u32,
    pub app_version: String,
    pub os_version: String,
    pub cached_at_unix_ms: u64,
    pub profile: DeviceProfile,
}

impl CachedProfile {
    pub fn needs_static_refresh(
        &self,
        now_unix_ms: u64,
        current_app_version: &str,
        current_os_version: &str,
    ) -> bool {
        self.schema_version != CAPABILITY_CACHE_SCHEMA_VERSION
            || self.app_version != current_app_version
            || self.os_version != current_os_version
            || now_unix_ms.saturating_sub(self.cached_at_unix_ms) > STATIC_TTL_MS
    }

    pub fn needs_dynamic_refresh(&self, now_unix_ms: u64) -> bool {
        now_unix_ms.saturating_sub(self.cached_at_unix_ms) > DYNAMIC_TTL_MS
    }
}
