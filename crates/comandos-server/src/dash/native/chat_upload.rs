//! Subida de archivos desde la app móvil (y clientes) vía Cloudflare R2:
//!
//! 1. `POST /chat/upload/presign` `{"name", "contentType"?, "size"?}`:
//!    Firma una URL `PUT` de AWS SigV4 contra R2 (bucket privado `envios-privados`
//!    bajo `comandos-uploads/YYYY-MM-DD/<rand>-<nombre>`). Si el host no tiene
//!    credenciales R2 configuradas, responde `mode: "direct"` como respaldo.
//! 2. `POST /chat/upload/complete` `{"key", "name"?}`:
//!    Descarga el objeto recién subido desde R2 al directorio local
//!    `~/.cache/comandos/uploads/YYYY-MM-DD/...` para que el agente (Claude/Codex/AGY)
//!    pueda leerlo de inmediato y `/chat/media?path=...` lo previsualice, devolviendo
//!    tanto `path` (ruta local en el host) como `url` (liga firmada de R2 por 7 días).
//! 3. `POST /chat/upload/direct` `{"name", "dataBase64"}`:
//!    Respaldo cuando el host emparejado no tiene credenciales R2.

use super::{Answer, Native, reply};
use crate::Request;
use base64::Engine as _;
use chrono::Utc;
use http::StatusCode;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    time::Duration,
};
use url::Url;

const MAX_UPLOAD_BYTES: u64 = 100 * 1024 * 1024;
const DEFAULT_R2_BUCKET: &str = "envios-privados";
const UPLOAD_KEY_PREFIX: &str = "comandos-uploads/";
const PUT_EXPIRES_SECS: u64 = 15 * 60;
const GET_EXPIRES_SECS: u64 = 7 * 24 * 60 * 60;

#[derive(Debug, Clone, PartialEq, Eq)]
struct R2Config {
    endpoint: String,
    access_key_id: String,
    secret_access_key: String,
    bucket: String,
}

fn error(status: StatusCode, message: &str) -> Answer {
    reply(status, &json!({"error": message}))
}

fn parse_body(request: &Request) -> Result<Value, Answer> {
    if request.body.is_empty() {
        return Ok(json!({}));
    }
    serde_json::from_slice::<Value>(&request.body)
        .map_err(|_| error(StatusCode::BAD_REQUEST, "JSON inválido"))
}

fn parse_env_file(contents: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    for raw_line in contents.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let line = line.strip_prefix("export ").map(str::trim).unwrap_or(line);
        let Some((k, v)) = line.split_once('=') else {
            continue;
        };
        let key = k.trim();
        let mut val = v.trim();
        if val.len() >= 2
            && ((val.starts_with('"') && val.ends_with('"'))
                || (val.starts_with('\'') && val.ends_with('\'')))
        {
            val = &val[1..val.len() - 1];
        }
        if !key.is_empty() && !val.is_empty() {
            out.insert(key.to_owned(), val.to_owned());
        }
    }
    out
}

fn load_r2_config(home: &Path) -> Option<R2Config> {
    let mut file_vars: HashMap<String, String> = HashMap::new();
    for rel in [".config/cloudflare/r2.env", ".config/dopa/r2.env"] {
        let p = home.join(rel);
        if let Ok(raw) = std::fs::read_to_string(&p) {
            for (k, v) in parse_env_file(&raw) {
                file_vars.entry(k).or_insert(v);
            }
        }
    }

    let get = |primary: &str, secondary: &str| -> Option<String> {
        std::env::var(primary)
            .ok()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| std::env::var(secondary).ok().filter(|s| !s.trim().is_empty()))
            .or_else(|| file_vars.get(primary).cloned())
            .or_else(|| file_vars.get(secondary).cloned())
    };

    let endpoint = get("COMANDOS_R2_ENDPOINT", "R2_ENDPOINT")?;
    let access_key_id = get("COMANDOS_R2_ACCESS_KEY_ID", "R2_ACCESS_KEY_ID")?;
    let secret_access_key = get("COMANDOS_R2_SECRET_ACCESS_KEY", "R2_SECRET_ACCESS_KEY")?;
    let bucket = std::env::var("COMANDOS_R2_BUCKET")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| file_vars.get("COMANDOS_R2_BUCKET").cloned())
        .unwrap_or_else(|| DEFAULT_R2_BUCKET.to_owned());

    Some(R2Config {
        endpoint: endpoint.trim_end_matches('/').to_owned(),
        access_key_id,
        secret_access_key,
        bucket,
    })
}

fn sanitize_filename(raw: &str) -> String {
    let base = raw
        .trim()
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("")
        .trim_start_matches('.');
    let mut cleaned = String::with_capacity(base.len().min(120));
    for ch in base.chars() {
        if cleaned.len() >= 120 {
            break;
        }
        if ch.is_ascii_alphanumeric() || matches!(ch, '.' | '-' | '_') {
            cleaned.push(ch);
        } else if ch.is_whitespace() {
            cleaned.push('_');
        }
    }
    let cleaned = cleaned.trim_matches(['_', '.']).to_owned();
    if cleaned.is_empty() {
        "archivo".to_owned()
    } else {
        cleaned
    }
}

fn validate_object_key(key: &str) -> bool {
    if !key.starts_with(UPLOAD_KEY_PREFIX)
        || key.len() <= UPLOAD_KEY_PREFIX.len()
        || key.len() > 256
        || key.contains("..")
        || key.contains("//")
    {
        return false;
    }
    key.bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'/' | b'-' | b'_' | b'.'))
}

fn random_hex_8() -> String {
    let mut bytes = [0u8; 4];
    let _ = getrandom::fill(&mut bytes);
    hex_lower(&bytes)
}

fn hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

fn hmac_sha256(key: &[u8], data: &[u8]) -> [u8; 32] {
    const BLOCK: usize = 64;
    let mut k_block = [0u8; BLOCK];
    if key.len() > BLOCK {
        let hashed = Sha256::digest(key);
        k_block[..32].copy_from_slice(&hashed);
    } else {
        k_block[..key.len()].copy_from_slice(key);
    }
    let mut o_key_pad = [0x5cu8; BLOCK];
    let mut i_key_pad = [0x36u8; BLOCK];
    for i in 0..BLOCK {
        o_key_pad[i] ^= k_block[i];
        i_key_pad[i] ^= k_block[i];
    }
    let mut inner = Sha256::new();
    inner.update(i_key_pad);
    inner.update(data);
    let inner_hash = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(o_key_pad);
    outer.update(inner_hash);
    outer.finalize().into()
}

fn aws_uri_encode(input: &str, encode_slash: bool) -> String {
    let mut out = String::with_capacity(input.len());
    for &b in input.as_bytes() {
        let unreserved = b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~');
        if unreserved || (!encode_slash && b == b'/') {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(char::from(b"0123456789ABCDEF"[(b >> 4) as usize]));
            out.push(char::from(b"0123456789ABCDEF"[(b & 0x0f) as usize]));
        }
    }
    out
}

fn presign_s3_url(
    cfg: &R2Config,
    method: &str,
    key: &str,
    expires_secs: u64,
    now: chrono::DateTime<Utc>,
) -> Result<String, String> {
    let parsed = Url::parse(&cfg.endpoint).map_err(|e| format!("endpoint R2 inválido: {e}"))?;
    let host = parsed
        .host_str()
        .ok_or_else(|| "endpoint R2 sin host".to_owned())?;
    let host_header = match parsed.port() {
        Some(port) => format!("{host}:{port}"),
        None => host.to_owned(),
    };
    let scheme = parsed.scheme();

    let date_stamp = now.format("%Y%m%d").to_string();
    let amz_date = now.format("%Y%m%dT%H%M%SZ").to_string();
    let credential_scope = format!("{date_stamp}/auto/s3/aws4_request");
    let credential = format!("{}/{credential_scope}", cfg.access_key_id);

    let canonical_uri = format!(
        "/{}/{}",
        aws_uri_encode(&cfg.bucket, true),
        aws_uri_encode(key.trim_start_matches('/'), false),
    );

    let query_params = [
        ("X-Amz-Algorithm", "AWS4-HMAC-SHA256".to_owned()),
        ("X-Amz-Credential", credential),
        ("X-Amz-Date", amz_date.clone()),
        ("X-Amz-Expires", expires_secs.to_string()),
        ("X-Amz-SignedHeaders", "host".to_owned()),
    ];
    let canonical_query = query_params
        .iter()
        .map(|(k, v)| format!("{}={}", aws_uri_encode(k, true), aws_uri_encode(v, true)))
        .collect::<Vec<_>>()
        .join("&");

    let canonical_request = format!(
        "{method}\n{canonical_uri}\n{canonical_query}\nhost:{host_header}\n\nhost\nUNSIGNED-PAYLOAD"
    );
    let canonical_hash = hex_lower(&Sha256::digest(canonical_request.as_bytes()));
    let string_to_sign =
        format!("AWS4-HMAC-SHA256\n{amz_date}\n{credential_scope}\n{canonical_hash}");

    let k_secret = format!("AWS4{}", cfg.secret_access_key);
    let k_date = hmac_sha256(k_secret.as_bytes(), date_stamp.as_bytes());
    let k_region = hmac_sha256(&k_date, b"auto");
    let k_service = hmac_sha256(&k_region, b"s3");
    let k_signing = hmac_sha256(&k_service, b"aws4_request");
    let signature = hex_lower(&hmac_sha256(&k_signing, string_to_sign.as_bytes()));

    Ok(format!(
        "{scheme}://{host_header}{canonical_uri}?{canonical_query}&X-Amz-Signature={signature}"
    ))
}

fn upload_dest_path(home: &Path, safe_name: &str) -> Result<PathBuf, std::io::Error> {
    let day = Utc::now().format("%Y-%m-%d").to_string();
    let dir = home.join(".cache/comandos/uploads").join(day);
    std::fs::create_dir_all(&dir)?;
    Ok(dir.join(format!("{}-{safe_name}", random_hex_8())))
}

/// `POST /chat/upload/presign`
pub async fn presign_answer(native: &Native, request: &Request) -> Answer {
    let body = match parse_body(request) {
        Ok(v) => v,
        Err(ans) => return ans,
    };
    let raw_name = body
        .get("name")
        .and_then(Value::as_str)
        .unwrap_or("archivo");
    let safe_name = sanitize_filename(raw_name);
    let content_type = body
        .get("contentType")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty() && s.len() <= 128 && !s.chars().any(char::is_control))
        .unwrap_or("application/octet-stream");
    let size = body.get("size").and_then(Value::as_u64).unwrap_or(0);
    if size > MAX_UPLOAD_BYTES {
        return error(
            StatusCode::PAYLOAD_TOO_LARGE,
            "el archivo rebasa el límite de 100 MB",
        );
    }

    let Some(cfg) = load_r2_config(&native.opts.home) else {
        return reply(
            StatusCode::OK,
            &json!({
                "ok": true,
                "mode": "direct",
                "uploadPath": "/chat/upload/direct",
                "name": safe_name,
                "contentType": content_type,
                "maxBytes": MAX_UPLOAD_BYTES,
            }),
        );
    };

    let now = Utc::now();
    let day = now.format("%Y-%m-%d").to_string();
    let key = format!("{UPLOAD_KEY_PREFIX}{day}/{}-{safe_name}", random_hex_8());
    let put_url = match presign_s3_url(&cfg, "PUT", &key, PUT_EXPIRES_SECS, now) {
        Ok(u) => u,
        Err(e) => return error(StatusCode::INTERNAL_SERVER_ERROR, &e),
    };
    let get_url = match presign_s3_url(&cfg, "GET", &key, GET_EXPIRES_SECS, now) {
        Ok(u) => u,
        Err(e) => return error(StatusCode::INTERNAL_SERVER_ERROR, &e),
    };

    reply(
        StatusCode::OK,
        &json!({
            "ok": true,
            "mode": "r2",
            "bucket": cfg.bucket,
            "key": key,
            "putUrl": put_url,
            "getUrl": get_url,
            "name": safe_name,
            "contentType": content_type,
            "maxBytes": MAX_UPLOAD_BYTES,
        }),
    )
}

/// `POST /chat/upload/complete`
pub async fn complete_answer(native: &Native, request: &Request) -> Answer {
    let body = match parse_body(request) {
        Ok(v) => v,
        Err(ans) => return ans,
    };
    let key = body.get("key").and_then(Value::as_str).unwrap_or("").trim();
    if !validate_object_key(key) {
        return error(StatusCode::BAD_REQUEST, "key de R2 inválida");
    }
    let Some(cfg) = load_r2_config(&native.opts.home) else {
        return error(
            StatusCode::SERVICE_UNAVAILABLE,
            "R2 no configurado en este host",
        );
    };

    let now = Utc::now();
    let get_url = match presign_s3_url(&cfg, "GET", key, GET_EXPIRES_SECS, now) {
        Ok(u) => u,
        Err(e) => return error(StatusCode::INTERNAL_SERVER_ERROR, &e),
    };

    let client = match reqwest::Client::builder()
        .timeout(Duration::from_secs(120))
        .build()
    {
        Ok(c) => c,
        Err(_) => {
            return error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "no se pudo inicializar el cliente HTTP",
            );
        }
    };

    let resp = match client.get(&get_url).send().await {
        Ok(r) => r,
        Err(_) => {
            return error(
                StatusCode::BAD_GATEWAY,
                "no se pudo descargar el archivo desde R2",
            );
        }
    };
    if !resp.status().is_success() {
        return error(
            StatusCode::BAD_GATEWAY,
            "R2 no devolvió el objeto recién subido",
        );
    }
    if let Some(len) = resp.content_length()
        && len > MAX_UPLOAD_BYTES
    {
        return error(
            StatusCode::PAYLOAD_TOO_LARGE,
            "el archivo rebasa el límite de 100 MB",
        );
    }
    let bytes = match resp.bytes().await {
        Ok(b) => b,
        Err(_) => {
            return error(
                StatusCode::BAD_GATEWAY,
                "falló la lectura del archivo desde R2",
            );
        }
    };
    if bytes.len() as u64 > MAX_UPLOAD_BYTES {
        return error(
            StatusCode::PAYLOAD_TOO_LARGE,
            "el archivo rebasa el límite de 100 MB",
        );
    }

    let fallback_name = key.rsplit('/').next().unwrap_or("archivo");
    let safe_name = sanitize_filename(
        body.get("name")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(fallback_name),
    );
    let dest = match upload_dest_path(&native.opts.home, &safe_name) {
        Ok(p) => p,
        Err(_) => {
            return error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "no se pudo preparar la carpeta de subidas",
            );
        }
    };
    if tokio::fs::write(&dest, &bytes).await.is_err() {
        return error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "no se pudo guardar el archivo descargado",
        );
    }

    reply(
        StatusCode::OK,
        &json!({
            "ok": true,
            "storage": "r2",
            "bucket": cfg.bucket,
            "key": key,
            "name": safe_name,
            "size": bytes.len(),
            "path": dest.to_string_lossy(),
            "url": get_url,
        }),
    )
}

/// `POST /chat/upload/direct` (respaldo si el host no tiene R2).
pub async fn direct_answer(native: &Native, request: &Request) -> Answer {
    let body = match parse_body(request) {
        Ok(v) => v,
        Err(ans) => return ans,
    };
    let safe_name = sanitize_filename(
        body.get("name")
            .and_then(Value::as_str)
            .unwrap_or("archivo"),
    );
    let Some(b64) = body.get("dataBase64").and_then(Value::as_str) else {
        return error(StatusCode::BAD_REQUEST, "dataBase64 requerido");
    };
    let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(b64.trim()) else {
        return error(StatusCode::BAD_REQUEST, "dataBase64 inválido");
    };
    if bytes.is_empty() {
        return error(StatusCode::BAD_REQUEST, "archivo vacío");
    }
    if bytes.len() as u64 > MAX_UPLOAD_BYTES {
        return error(
            StatusCode::PAYLOAD_TOO_LARGE,
            "el archivo rebasa el límite de 100 MB",
        );
    }
    let dest = match upload_dest_path(&native.opts.home, &safe_name) {
        Ok(p) => p,
        Err(_) => {
            return error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "no se pudo preparar la carpeta de subidas",
            );
        }
    };
    if tokio::fs::write(&dest, &bytes).await.is_err() {
        return error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "no se pudo guardar el archivo",
        );
    }

    reply(
        StatusCode::OK,
        &json!({
            "ok": true,
            "storage": "direct",
            "name": safe_name,
            "size": bytes.len(),
            "path": dest.to_string_lossy(),
        }),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    #[test]
    fn sanitize_filename_strips_paths_and_specials() {
        assert_eq!(sanitize_filename("../../etc/passwd"), "passwd");
        assert_eq!(sanitize_filename("mi foto (1).png"), "mi_foto_1.png");
        assert_eq!(sanitize_filename("..."), "archivo");
        assert_eq!(sanitize_filename(""), "archivo");
    }

    #[test]
    fn validate_object_key_blocks_traversal_and_foreign_prefixes() {
        assert!(validate_object_key(
            "comandos-uploads/2026-12-31/a1b2c3d4-foto.png"
        ));
        assert!(!validate_object_key("other-prefix/2026-12-31/a.png"));
        assert!(!validate_object_key("comandos-uploads/../secret.txt"));
        assert!(!validate_object_key("comandos-uploads//double.txt"));
        assert!(!validate_object_key("comandos-uploads/bad space.png"));
    }

    #[test]
    fn parse_env_file_handles_quotes_and_export() {
        let parsed = parse_env_file(
            "# comment\nexport R2_ENDPOINT=\"https://acct.r2.cloudflarestorage.com\"\nR2_ACCESS_KEY_ID='key123'\nR2_SECRET_ACCESS_KEY=sec456\n",
        );
        assert_eq!(
            parsed.get("R2_ENDPOINT").map(String::as_str),
            Some("https://acct.r2.cloudflarestorage.com")
        );
        assert_eq!(
            parsed.get("R2_ACCESS_KEY_ID").map(String::as_str),
            Some("key123")
        );
        assert_eq!(
            parsed.get("R2_SECRET_ACCESS_KEY").map(String::as_str),
            Some("sec456")
        );
    }

    #[test]
    fn hmac_sha256_matches_rfc4231_case_2() {
        let mac = hmac_sha256(b"Jefe", b"what do ya want for nothing?");
        assert_eq!(
            hex_lower(&mac),
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
        );
    }

    #[test]
    fn presign_s3_url_generates_valid_sigv4_structure() {
        let cfg = R2Config {
            endpoint: "https://6409a911e6fece04416d9bfccf849d1c.r2.cloudflarestorage.com"
                .to_owned(),
            access_key_id: "AKIAEXAMPLE".to_owned(),
            secret_access_key: "SECRETEXAMPLE".to_owned(),
            bucket: "envios-privados".to_owned(),
        };
        let ts = Utc.with_ymd_and_hms(2026, 12, 31, 6, 0, 0).unwrap();
        let url = presign_s3_url(
            &cfg,
            "PUT",
            "comandos-uploads/2026-12-31/deadbeef-captura.png",
            900,
            ts,
        )
        .expect("presign");
        assert!(url.starts_with(
            "https://6409a911e6fece04416d9bfccf849d1c.r2.cloudflarestorage.com/envios-privados/comandos-uploads/2026-12-31/deadbeef-captura.png?"
        ));
        assert!(url.contains("X-Amz-Algorithm=AWS4-HMAC-SHA256"));
        assert!(url.contains("X-Amz-Credential=AKIAEXAMPLE%2F20261231%2Fauto%2Fs3%2Faws4_request"));
        assert!(url.contains("X-Amz-Date=20261231T060000Z"));
        assert!(url.contains("X-Amz-Expires=900"));
        assert!(url.contains("X-Amz-SignedHeaders=host"));
        assert!(url.contains("&X-Amz-Signature="));
        let sig = url.rsplit("&X-Amz-Signature=").next().unwrap();
        assert_eq!(sig.len(), 64);
    }
}
