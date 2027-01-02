pub mod crypto_store;
pub mod drive;
pub mod hardware;
pub mod models;
pub mod oauth;
pub mod transfer;
pub mod vault_ops;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::crypto_store::EncryptedVaultStore;
    use crate::models::{FileKind, SearchFilter, TransferConfig};
    use crate::oauth::{build_auth_url, parse_oauth_callback_query, PkcePair};
    use crate::transfer::{build_pairing_info, parse_pairing_uri, SessionCrypto, TransferEvent, TransferManager};
    use crate::vault_ops::VaultService;
    use std::fs;
    use std::sync::{Arc, Mutex};

    #[test]
    fn encrypted_cache_isolates_owners_and_detects_tampering() {
        let dir = std::env::temp_dir().join(format!("vaulty-core-test-{}", uuid::Uuid::new_v4()));
        let store = EncryptedVaultStore::open(dir.clone()).unwrap();
        let secret = b"TOP-SECRET-PASSPORT-BYTES";
        store.write_bytes("alice", "file:1", secret).unwrap();
        assert_eq!(store.read_bytes("alice", "file:1").unwrap(), secret);
        assert!(store.read_bytes("bob", "file:1").is_none());

        // Ensure zero plaintext anywhere inside cache dir
        for entry in walk_files(&dir) {
            if entry.extension().and_then(|s| s.to_str()) == Some("enc") {
                let mut raw = fs::read(&entry).unwrap();
                assert!(!String::from_utf8_lossy(&raw).contains("TOP-SECRET"));
                // Tamper last byte -> decryption must reject
                *raw.last_mut().unwrap() ^= 1;
                fs::write(&entry, raw).unwrap();
            }
        }
        assert!(store.read_bytes("alice", "file:1").is_none());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn magic_byte_sniffing_matches_android_rules() {
        assert_eq!(FileKind::detect(b"%PDF-1.7 test").unwrap(), FileKind::Pdf);
        assert_eq!(FileKind::detect(&[0xFF, 0xD8, 0xFF, 0xE0]).unwrap(), FileKind::Jpg);
        assert_eq!(
            FileKind::detect(&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).unwrap(),
            FileKind::Png
        );
        assert!(FileKind::detect(b"").is_err());
        assert!(FileKind::detect(b"MZ_FAKE_EXE").is_err());
    }

    #[test]
    fn pkce_oauth_url_and_callback_validation() {
        let pkce = PkcePair::generate();
        let url = build_auth_url(
            "12345.apps.googleusercontent.com",
            "http://127.0.0.1:50000/callback",
            &pkce,
        )
        .unwrap();
        assert!(url.contains("code_challenge_method=S256"));
        assert!(url.contains("drive.appdata"));
        let code = parse_oauth_callback_query(
            &format!("GET /callback?code=AUTH123&state={} HTTP/1.1", pkce.state),
            &pkce.state,
        )
        .unwrap();
        assert_eq!(code, "AUTH123");
        assert!(parse_oauth_callback_query(
            "GET /callback?code=AUTH123&state=wrong HTTP/1.1",
            &pkce.state
        )
        .is_err());
        assert!(build_auth_url("bad-id", "http://127.0.0.1/cb", &pkce).is_err());
    }

    #[test]
    fn local_vault_crud_search_alerts_backup_and_lock() {
        let dir = std::env::temp_dir().join(format!("vaulty-ops-test-{}", uuid::Uuid::new_v4()));
        let svc = VaultService::open(dir.clone()).unwrap();
        let acc = svc.open_local_vault().unwrap();
        assert_eq!(acc.mode, "local");

        // Lock PIN hash + verify
        let locked = svc.set_app_lock(Some("2468".into())).unwrap();
        assert!(locked.lock_enabled);
        assert!(svc.unlock("2468").unwrap());
        assert!(!svc.unlock("0000").unwrap());

        // Upload real PDF bytes
        let pdf = dir.join("insurance.pdf");
        fs::write(&pdf, b"%PDF-1.7 policy body").unwrap();
        let doc = svc
            .upload_file(
                pdf.to_str().unwrap(),
                Some("Car Insurance".into()),
                "Aditya".into(),
                vec!["Auto".into(), "Renewal".into()],
                true,
                Some((chrono::Utc::now() + chrono::Duration::days(5)).format("%Y-%m-%d").to_string()),
            )
            .unwrap();
        assert_eq!(doc.kind, FileKind::Pdf);
        assert_eq!(svc.search("insurance", &SearchFilter::default()).unwrap().len(), 1);
        assert_eq!(svc.renewal_alerts().unwrap().len(), 1);

        // Edit, trash, restore, export ZIP
        let mut edited = doc.clone();
        edited.title = "Car Insurance 2027".into();
        svc.update_document(edited).unwrap();
        svc.set_trashed(&doc.id, true).unwrap();
        assert!(svc.search("insurance", &SearchFilter::default()).unwrap().is_empty());
        svc.set_trashed(&doc.id, false).unwrap();
        assert_eq!(svc.search("2027", &SearchFilter::default()).unwrap().len(), 1);

        let zip_path = dir.join("backup.zip");
        assert!(svc.export_backup_zip(zip_path.to_str().unwrap()).unwrap() > 100);
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn pairing_qr_svg_and_hardware_detection() {
        let info = build_pairing_info("Zorin-Test", 45789, Some("192.168.1.10"));
        assert!(info.uri.starts_with("vaulty://ds1?"));
        assert!(info.qr_svg.contains("<svg"));
        let (ip, port, name) = parse_pairing_uri(&info.uri).unwrap();
        assert_eq!(ip, "192.168.1.10");
        assert_eq!(port, 45789);
        assert_eq!(name.as_deref(), Some("Zorin-Test"));

        let caps = hardware::detect_capabilities();
        assert!(caps.cpu_cores >= 1);
        assert!(caps.total_ram_mb >= 512);
        assert!(!caps.gpu_name.is_empty());
    }

    #[test]
    fn session_crypto_matches_android_sas_and_aes_gcm() {
        let shared = [0x42u8; 32];
        let c1 = SessionCrypto::derive(&shared, b"vaulty-transfer-v1");
        let c2 = SessionCrypto::derive(&shared, b"vaulty-transfer-v1");
        assert_eq!(c1.pairing_pin, c2.pairing_pin);
        assert_eq!(c1.pairing_pin.len(), 6);
        let nonce = SessionCrypto::build_nonce(1, 7, true);
        let ct = c1.seal(b"hello vaulty", &nonce, 0x03).unwrap();
        let pt = c2.open(&ct, &nonce, 0x03).unwrap();
        assert_eq!(pt, b"hello vaulty");
        assert!(c2.open(&ct, &nonce, 0x04).is_err()); // AAD mismatch rejected
    }

    #[tokio::test]
    async fn direct_share_loopback_dp_v31_round_trip() {
        let dir = std::env::temp_dir().join(format!("vaulty-ds-test-{}", uuid::Uuid::new_v4()));
        let recv_dir = dir.join("recv");
        fs::create_dir_all(&recv_dir).unwrap();
        let src_path = dir.join("payload_8mb.bin");
        let data: Vec<u8> = (0..(8 * 1024 * 1024)).map(|i| (i * 31 % 251) as u8).collect();
        fs::write(&src_path, &data).unwrap();

        let rx_mgr = Arc::new(TransferManager::new());
        let tx_mgr = Arc::new(TransferManager::new());
        let rx_mgr_cb = Arc::clone(&rx_mgr);
        let rx_done = Arc::new(Mutex::new(None));
        let rx_done_cb = Arc::clone(&rx_done);

        let rx_evt = Arc::new(move |evt: TransferEvent| match evt {
            TransferEvent::IncomingApproval(req) => {
                rx_mgr_cb.respond_approval(&req.transfer_id, true);
            }
            TransferEvent::Snapshot(s) if s.state == "completed" || s.state == "failed" => {
                *rx_done_cb.lock().unwrap() = Some(s);
            }
            _ => {}
        });

        let info = rx_mgr
            .start_receiving("TestRX".into(), 0, Some(recv_dir.clone()), rx_evt)
            .await
            .unwrap();
        let tx_snap = tx_mgr
            .send_file(
                src_path.to_string_lossy().into_owned(),
                "127.0.0.1".into(),
                info.port,
                "TestTX".into(),
                TransferConfig::default(),
                Arc::new(|_| {}),
            )
            .await
            .unwrap();
        assert_eq!(tx_snap.state, "completed", "err={:?}", tx_snap.error);
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
        rx_mgr.stop_receiving();
        let rx_path = rx_done
            .lock()
            .unwrap()
            .clone()
            .and_then(|s| s.output_path)
            .expect("receiver output path");
        assert_eq!(fs::read(rx_path).unwrap(), data);
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn direct_share_receiver_cancel_attributes_sender() {
        let dir = std::env::temp_dir().join(format!("vaulty-cancel-test-{}", uuid::Uuid::new_v4()));
        let recv_dir = dir.join("recv");
        fs::create_dir_all(&recv_dir).unwrap();
        let src_path = dir.join("cancel_16mb.bin");
        let data: Vec<u8> = (0..(16 * 1024 * 1024)).map(|i| (i * 17 % 253) as u8).collect();
        fs::write(&src_path, &data).unwrap();

        let rx_mgr = Arc::new(TransferManager::new());
        let tx_mgr = Arc::new(TransferManager::new());
        let rx_mgr_cb = Arc::clone(&rx_mgr);
        let rx_evt = Arc::new(move |evt: TransferEvent| {
            if let TransferEvent::IncomingApproval(req) = evt {
                // Approve then immediately cancel from receiver while waiting/transferring.
                let m = Arc::clone(&rx_mgr_cb);
                let tid = req.transfer_id.clone();
                std::thread::spawn(move || {
                    m.cancel_active();
                    m.respond_approval(&tid, false);
                });
            }
        });

        let info = rx_mgr
            .start_receiving("Vaulty-RX".into(), 0, Some(recv_dir), rx_evt)
            .await
            .unwrap();
        let tx_snap = tx_mgr
            .send_file(
                src_path.to_string_lossy().into_owned(),
                "127.0.0.1".into(),
                info.port,
                "Vaulty-TX".into(),
                TransferConfig::default(),
                Arc::new(|_| {}),
            )
            .await
            .unwrap();
        rx_mgr.stop_receiving();
        assert_eq!(tx_snap.state, "cancelled", "got {} err={:?}", tx_snap.state, tx_snap.error);
        assert!(
            tx_snap.error.as_deref().unwrap_or("").contains("Vaulty-RX"),
            "missing receiver attribution: {:?}",
            tx_snap.error
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn direct_share_auto_fastcdc_delta_sync_reuses_blocks() {
        let dir = std::env::temp_dir().join(format!("vaulty-delta-test-{}", uuid::Uuid::new_v4()));
        let recv_dir = dir.join("recv");
        fs::create_dir_all(&recv_dir).unwrap();

        // Build a 10 MB base file and an updated version with +128 KB inserted in the middle.
        let mut base = vec![0u8; 10 * 1024 * 1024];
        for (i, b) in base.iter_mut().enumerate() {
            *b = ((i.wrapping_mul(2654435761)) >> 24) as u8;
        }
        let mut updated = Vec::with_capacity(base.len() + 128 * 1024);
        updated.extend_from_slice(&base[..5 * 1024 * 1024]);
        updated.extend((0..(128 * 1024)).map(|i| ((i * 97) % 251) as u8));
        updated.extend_from_slice(&base[5 * 1024 * 1024..]);

        fs::write(recv_dir.join("archive.bin"), &base).unwrap();
        let src_path = dir.join("archive.bin");
        fs::write(&src_path, &updated).unwrap();

        let rx_mgr = Arc::new(TransferManager::new());
        let tx_mgr = Arc::new(TransferManager::new());
        let rx_mgr_cb = Arc::clone(&rx_mgr);
        let rx_done = Arc::new(Mutex::new(None));
        let rx_done_cb = Arc::clone(&rx_done);
        let rx_evt = Arc::new(move |evt: TransferEvent| match evt {
            TransferEvent::IncomingApproval(req) => rx_mgr_cb.respond_approval(&req.transfer_id, true),
            TransferEvent::Snapshot(s) if s.state == "completed" || s.state == "failed" => {
                *rx_done_cb.lock().unwrap() = Some(s);
            }
            _ => {}
        });

        let info = rx_mgr
            .start_receiving("DeltaRX".into(), 0, Some(recv_dir), rx_evt)
            .await
            .unwrap();
        let tx_snap = tx_mgr
            .send_file(
                src_path.to_string_lossy().into_owned(),
                "127.0.0.1".into(),
                info.port,
                "DeltaTX".into(),
                TransferConfig::default(),
                Arc::new(|_| {}),
            )
            .await
            .unwrap();
        assert_eq!(tx_snap.state, "completed", "err={:?}", tx_snap.error);
        let reused = tx_snap.delta_reused_pct.unwrap_or(0.0);
        assert!(reused > 80.0, "expected >80% FastCDC reuse, got {reused}%");
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
        rx_mgr.stop_receiving();
        let out_path = rx_done.lock().unwrap().clone().and_then(|s| s.output_path).unwrap();
        assert_eq!(fs::read(out_path).unwrap(), updated);
        let _ = fs::remove_dir_all(dir);
    }

    fn walk_files(dir: &std::path::Path) -> Vec<std::path::PathBuf> {
        let mut out = Vec::new();
        if let Ok(rd) = fs::read_dir(dir) {
            for e in rd.flatten() {
                let p = e.path();
                if p.is_dir() {
                    out.extend(walk_files(&p));
                } else {
                    out.push(p);
                }
            }
        }
        out
    }
}
