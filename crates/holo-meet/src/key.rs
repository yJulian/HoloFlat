//! A server for one app only. The app that is built with `app.json` knows the certificate of the server, so nobody can get in
//! between, and shows a token, without which the server does not talk to anybody. Both are made by `holo-meet new-key`.

use anyhow::Context;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::ServerConfig;
use serde_json::json;
use std::path::Path;
use std::sync::Arc;

/// The name in the certificate. It is the same wherever the server moves.
pub const NAME: &str = "holoflat";

/// What the server needs, as one line for MEET_KEY.
pub struct Key {
    private: Vec<u8>,
    certificate: Vec<u8>,
    pub token: String,
}

impl Key {
    pub fn new() -> anyhow::Result<Key> {
        let mut about = rcgen::CertificateParams::new([NAME.to_owned()])?;
        about.distinguished_name.push(rcgen::DnType::CommonName, NAME);
        about.not_before = rcgen::date_time_ymd(2026, 1, 1);
        about.not_after = rcgen::date_time_ymd(2049, 1, 1);
        let private = rcgen::KeyPair::generate()?;
        let certificate = about.self_signed(&private)?.der().to_vec();
        Ok(Key { private: private.serialize_der(), certificate, token: URL_SAFE_NO_PAD.encode(crate::random::<32>()) })
    }

    pub fn from_line(line: &str) -> anyhow::Result<Key> {
        let parts: Vec<_> = line.trim().split('.').collect();
        let [private, certificate, token] = parts[..] else { anyhow::bail!("this is not a key from holo-meet new-key") };
        let read = |part| URL_SAFE_NO_PAD.decode(part).context("the key is damaged");
        anyhow::ensure!(token.len() >= 40, "the key is not complete");
        Ok(Key { private: read(private)?, certificate: read(certificate)?, token: token.into() })
    }

    pub fn line(&self) -> String {
        format!("{}.{}.{}", URL_SAFE_NO_PAD.encode(&self.private), URL_SAFE_NO_PAD.encode(&self.certificate), self.token)
    }

    pub fn certificate(&self) -> CertificateDer<'static> {
        self.certificate.clone().into()
    }

    /// What is built into the app. `address` is how the headsets reach the server.
    pub fn app(&self, address: &str) -> String {
        let text = base64::engine::general_purpose::STANDARD.encode(&self.certificate);
        let lines: Vec<_> = text.as_bytes().chunks(64).map(|l| std::str::from_utf8(l).expect("only ASCII")).collect();
        let pem = format!("-----BEGIN CERTIFICATE-----\n{}\n-----END CERTIFICATE-----\n", lines.join("\n"));
        serde_json::to_string_pretty(&json!({ "server": address, "certificate": pem, "token": self.token })).expect("plain values")
    }

    // Godot cannot do the newer methods that this library misses, and the other one makes it hard to build for ARM.
    #[allow(deprecated)]
    pub fn tls(&self) -> anyhow::Result<Arc<ServerConfig>> {
        let private = PrivateKeyDer::try_from(self.private.clone()).map_err(|e| anyhow::anyhow!("the key is damaged: {e}"))?;
        let mut tls = ServerConfig::builder_with_provider(rustls::crypto::ring::default_provider().into())
            .with_safe_default_protocol_versions()?
            .with_no_client_auth()
            .with_single_cert(vec![self.certificate()], private)?;
        tls.alpn_protocols = vec![b"http/1.1".to_vec()];
        Ok(tls.into())
    }

    /// Writes `server.env` and `app.json`. Never over others, because the apps with them could not connect any more.
    pub fn save(&self, dir: &Path, address: &str) -> anyhow::Result<()> {
        std::fs::create_dir_all(dir)?;
        for (name, text) in [("server.env", format!("MEET_KEY={}\n", self.line())), ("app.json", self.app(address) + "\n")] {
            let file = dir.join(name);
            let mut new = std::fs::OpenOptions::new();
            #[cfg(unix)]
            std::os::unix::fs::OpenOptionsExt::mode(&mut new, 0o600);
            let mut f = new.write(true).create_new(true).open(&file).with_context(|| format!("cannot write {}", file.display()))?;
            std::io::Write::write_all(&mut f, text.as_bytes())?;
        }
        Ok(())
    }
}
