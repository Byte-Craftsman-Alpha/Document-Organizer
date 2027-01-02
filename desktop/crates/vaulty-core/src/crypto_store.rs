use crate::models::{VaultError, VaultResult};
use aes_gcm::aead::{Aead, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce};
use rand::RngCore;
use serde::de::DeserializeOwned;
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::fs;
use std::path::{Path, PathBuf};

/// AES-256-GCM encrypted, owner-isolated, tamper-detecting local vault cache.
/// Zero plaintext documents, tokens, or metadata are ever written to disk.
pub struct EncryptedVaultStore {
    root: PathBuf,
    master_key: [u8; 32],
}

impl EncryptedVaultStore {
    pub fn open(root: PathBuf) -> VaultResult<Self> {
        fs::create_dir_all(&root)?;
        let key_path = root.join(".vaulty_master.key");
        let master_key = if key_path.exists() {
            let raw = fs::read(&key_path)?;
            if raw.len() == 32 {
                let mut k = [0u8; 32];
                k.copy_from_slice(&raw);
                k
            } else {
                Self::generate_and_store_key(&key_path)?
            }
        } else {
            Self::generate_and_store_key(&key_path)?
        };
        Ok(Self { root, master_key })
    }

    fn generate_and_store_key(path: &Path) -> VaultResult<[u8; 32]> {
        let mut key = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut key);
        fs::write(path, key)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
        }
        Ok(key)
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    fn slot_path(&self, owner: &str, key: &str) -> PathBuf {
        let owner_hash = hex::encode(Sha256::digest(owner.as_bytes()));
        let key_hash = hex::encode(Sha256::digest(key.as_bytes()));
        self.root.join(&owner_hash[..24]).join(format!("{key_hash}.enc"))
    }

    fn derive_aad(owner: &str, key: &str) -> Vec<u8> {
        format!("vaulty-cache-v1|{owner}|{key}").into_bytes()
    }

    pub fn write_bytes(&self, owner: &str, key: &str, plaintext: &[u8]) -> VaultResult<()> {
        let path = self.slot_path(owner, key);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let cipher = Aes256Gcm::new_from_slice(&self.master_key)
            .map_err(|_| VaultError::Message("Failed to initialize cache cipher.".into()))?;
        let mut nonce_bytes = [0u8; 12];
        rand::thread_rng().fill_bytes(&mut nonce_bytes);
        let nonce = Nonce::from_slice(&nonce_bytes);
        let aad = Self::derive_aad(owner, key);
        let ct = cipher
            .encrypt(
                nonce,
                aes_gcm::aead::Payload {
                    msg: plaintext,
                    aad: &aad,
                },
            )
            .map_err(|_| VaultError::Message("Failed to encrypt cache record.".into()))?;
        let mut envelope = Vec::with_capacity(4 + 12 + ct.len());
        envelope.extend_from_slice(b"VC01");
        envelope.extend_from_slice(&nonce_bytes);
        envelope.extend_from_slice(&ct);
        let tmp = path.with_extension("tmp");
        fs::write(&tmp, &envelope)?;
        fs::rename(&tmp, &path)?;
        Ok(())
    }

    pub fn read_bytes(&self, owner: &str, key: &str) -> Option<Vec<u8>> {
        let path = self.slot_path(owner, key);
        let raw = fs::read(path).ok()?;
        if raw.len() < 4 + 12 + 16 || &raw[..4] != b"VC01" {
            return None;
        }
        let cipher = Aes256Gcm::new_from_slice(&self.master_key).ok()?;
        let nonce = Nonce::from_slice(&raw[4..16]);
        let aad = Self::derive_aad(owner, key);
        cipher
            .decrypt(
                nonce,
                aes_gcm::aead::Payload {
                    msg: &raw[16..],
                    aad: &aad,
                },
            )
            .ok()
    }

    pub fn remove(&self, owner: &str, key: &str) {
        let _ = fs::remove_file(self.slot_path(owner, key));
    }

    pub fn clear_owner(&self, owner: &str) {
        let owner_hash = hex::encode(Sha256::digest(owner.as_bytes()));
        let dir = self.root.join(&owner_hash[..24]);
        let _ = fs::remove_dir_all(dir);
    }

    pub fn put_json<T: Serialize>(&self, owner: &str, key: &str, val: &T) -> VaultResult<()> {
        let bytes = serde_json::to_vec(val)?;
        self.write_bytes(owner, key, &bytes)
    }

    pub fn get_json<T: DeserializeOwned>(&self, owner: &str, key: &str) -> Option<T> {
        let bytes = self.read_bytes(owner, key)?;
        serde_json::from_slice(&bytes).ok()
    }

    pub fn owner_cache_bytes(&self, owner: &str) -> u64 {
        let owner_hash = hex::encode(Sha256::digest(owner.as_bytes()));
        let dir = self.root.join(&owner_hash[..24]);
        let mut total = 0u64;
        if let Ok(entries) = fs::read_dir(dir) {
            for e in entries.flatten() {
                if let Ok(m) = e.metadata() {
                    if m.is_file() {
                        total += m.len();
                    }
                }
            }
        }
        total
    }

    /// Salted SHA-256 hash for optional Desktop App Lock PIN/passphrase.
    pub fn hash_pin(pin: &str, salt: &[u8; 16]) -> String {
        let mut hasher = Sha256::new();
        hasher.update(salt);
        hasher.update(pin.as_bytes());
        format!("{}:{}", hex::encode(salt), hex::encode(hasher.finalize()))
    }

    pub fn verify_pin(pin: &str, stored: &str) -> bool {
        let Some((salt_hex, expected_hex)) = stored.split_once(':') else {
            return false;
        };
        let Ok(salt_vec) = hex::decode(salt_hex) else {
            return false;
        };
        if salt_vec.len() != 16 {
            return false;
        }
        let mut salt = [0u8; 16];
        salt.copy_from_slice(&salt_vec);
        let computed = Self::hash_pin(pin, &salt);
        computed.split_once(':').map(|(_, h)| h) == Some(expected_hex)
    }
}
