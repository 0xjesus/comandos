//! `POST /notify`: el `Handler` de `cc-notifyd` sobre la semántica de
//! `BaseHTTPRequestHandler` (HTTP/1.0, una petición por conexión, un hilo por
//! conexión como `ThreadingTCPServer`). Sin `Server` ni `Date` (ruling 1).
use crate::notice::{Notice, conf_value};
use serde_json::Value;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{IpAddr, Ipv4Addr, Shutdown, SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::mpsc::Sender;
use std::time::Duration;

/// `_MAXLINE` de `http.client` y del `readline(65537)` de la línea de petición.
const MAX_LINE: usize = 65_536;
/// `_MAXHEADERS` de `http.client` (cuenta también la línea en blanco final).
const MAX_HEADERS: usize = 100;
/// Tope de `Content-Length` del `Handler`.
const MAX_BODY: i64 = 200_000;
/// `sys.get_int_max_str_digits()` por omisión de Python 3.10.12.
const MAX_INT_DIGITS: usize = 4_300;
/// El Python no pone plazo; este solo evita que un cliente colgado retenga un hilo.
const READ_TIMEOUT: Duration = Duration::from_secs(60);
/// Pausa tras un `accept` fallido por falta de descriptores o memoria.
const ACCEPT_BACKOFF: Duration = Duration::from_millis(100);

/// `DEFAULT_ERROR_MESSAGE` de `http.server`, con un solo `format!` (un mensaje
/// que contenga `{explain}` no se vuelve a sustituir).
fn error_body(code: u16, message: &str, status: &str, explain: &str) -> String {
    format!(
        "<!DOCTYPE HTML PUBLIC \"-//W3C//DTD HTML 4.01//EN\"\n        \"http://www.w3.org/TR/html4/strict.dtd\">\n<html>\n    <head>\n        <meta http-equiv=\"Content-Type\" content=\"text/html;charset=utf-8\">\n        <title>Error response</title>\n    </head>\n    <body>\n        <h1>Error response</h1>\n        <p>Error code: {code}</p>\n        <p>Message: {message}.</p>\n        <p>Error code explanation: {status} - {explain}.</p>\n    </body>\n</html>\n"
    )
}

/// Request payload accepted by `POST /dismiss` to close already-resolved popups
/// (e.g. when a user approves a MCP hub request or permission prompt inside the
/// conversation instead of clicking the floating popup).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DismissRequest {
    pub event_id: String,
    pub session: String,
    pub pane: String,
    pub kind: String,
}

impl DismissRequest {
    pub fn from_payload(payload: &Value) -> Option<Self> {
        let obj = payload.as_object()?;
        let field = |key: &str| {
            obj.get(key)
                .and_then(Value::as_str)
                .map(str::trim)
                .unwrap_or("")
                .chars()
                .take(160)
                .collect::<String>()
        };
        Some(Self {
            event_id: field("eventId"),
            session: field("session"),
            pane: field("pane"),
            kind: field("kind"),
        })
    }

    pub fn is_empty(&self) -> bool {
        self.event_id.is_empty()
            && self.session.is_empty()
            && self.pane.is_empty()
            && self.kind.is_empty()
    }
}

/// Incoming HTTP event accepted by `comandos-notifyd`.
#[derive(Clone, Debug)]
pub enum HttpEvent {
    Notify(Notice),
    Dismiss(DismissRequest),
}

/// Atiende conexiones para siempre, como `serve_forever`: un error de `accept`
/// (p. ej. `EMFILE` con muchas conexiones colgadas o `ECONNABORTED`) se anota
/// y el bucle sigue. Cada aviso aceptado se envía por `sink` (el hilo de GTK,
/// o la salida de `--headless`). Si este hilo terminara, quien lo lanzó lo
/// detecta porque `sink` se suelta y sale con error.
pub fn serve(listener: TcpListener, sink: Sender<Notice>, hooks: PathBuf) {
    let (tx, rx) = std::sync::mpsc::channel::<HttpEvent>();
    std::thread::spawn(move || {
        for ev in rx {
            if let HttpEvent::Notify(n) = ev
                && sink.send(n).is_err()
            {
                break;
            }
        }
    });
    serve_events(listener, tx, hooks);
}

/// Like [`serve`], forwarding both `POST /notify` and `POST /dismiss`.
pub fn serve_events(listener: TcpListener, sink: Sender<HttpEvent>, hooks: PathBuf) {
    let conf = hooks.join("cc-notify.conf");
    accept_loop(
        || Some(listener.accept()),
        |stream, peer| {
            let sink = sink.clone();
            let conf = conf.clone();
            let spawned = std::thread::Builder::new()
                .name("notifyd-http".into())
                .spawn(move || handle_event(stream, peer, &sink, &conf));
            if let Err(err) = spawned {
                eprintln!("comandos-notifyd: no se pudo atender una conexión: {err}");
            }
        },
    );
}

/// `EMFILE`/`ENFILE`/`ENOBUFS`/`ENOMEM`: faltan recursos; se espera un poco
/// para no girar en vacío mientras se liberan descriptores.
fn accept_backoff(err: &io::Error) -> Option<Duration> {
    matches!(err.raw_os_error(), Some(23 | 24 | 105 | 12)).then_some(ACCEPT_BACKOFF)
}

/// Bucle de `accept`. `accept` devuelve `None` solo en pruebas, para terminar.
fn accept_loop<A, C>(mut accept: A, mut on_connection: C)
where
    A: FnMut() -> Option<io::Result<(TcpStream, SocketAddr)>>,
    C: FnMut(TcpStream, IpAddr),
{
    while let Some(accepted) = accept() {
        match accepted {
            Ok((stream, peer)) => on_connection(stream, peer.ip()),
            Err(err) => {
                eprintln!("comandos-notifyd: accept falló ({err}); se sigue escuchando");
                if let Some(pause) = accept_backoff(&err) {
                    std::thread::sleep(pause);
                }
            }
        }
    }
}

fn handle_event(stream: TcpStream, peer: IpAddr, sink: &Sender<HttpEvent>, conf: &Path) {
    let _ = stream.set_read_timeout(Some(READ_TIMEOUT));
    let mut reader = BufReader::new(&stream);
    let reply = respond_event(&mut reader, peer, sink, conf);
    let mut writer = &stream;
    if let Some(bytes) = reply {
        let _ = writer.write_all(&bytes);
        let _ = writer.flush();
    }
    // Cierre ordenado: FIN y se descarta lo que el cliente aún envíe, para que el
    // cierre no se convierta en un RST que se coma la respuesta.
    let _ = stream.shutdown(Shutdown::Write);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(1)));
    let mut sink_bytes = [0u8; 8192];
    let mut drained = 0usize;
    while drained < 1 << 20 {
        match reader.read(&mut sink_bytes) {
            Ok(0) | Err(_) => break,
            Ok(n) => drained += n,
        }
    }
}

/// Estado de la petición que condiciona las respuestas de error, como los
/// atributos `request_version` y `command` del `BaseHTTPRequestHandler`.
struct Request {
    version: String,
    command: Option<String>,
}

impl Request {
    /// `send_response` + cabeceras + `end_headers` + cuerpo; en HTTP/0.9 solo el cuerpo.
    fn reply(&self, code: u16, reason: &str, headers: &[(&str, String)], body: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        if self.version != "HTTP/0.9" {
            out.extend(latin1_bytes(&format!("HTTP/1.0 {code} {reason}\r\n")));
            for (name, value) in headers {
                out.extend(latin1_bytes(&format!("{name}: {value}\r\n")));
            }
            out.extend_from_slice(b"\r\n");
        }
        out.extend_from_slice(body);
        out
    }

    /// `send_response(code); end_headers()` sin cuerpo.
    fn status(&self, code: u16) -> Vec<u8> {
        self.reply(code, phrases(code).0, &[], b"")
    }

    /// `send_error(code, message, explain)`.
    fn error(&self, code: u16, message: Option<&str>, explain: Option<&str>) -> Vec<u8> {
        let (short, long) = phrases(code);
        let message = message.unwrap_or(short);
        let explain = explain.unwrap_or(long);
        let body = error_body(
            code,
            &html_escape(message),
            status_name(code),
            &html_escape(explain),
        );
        let headers = [
            ("Connection", "close".to_string()),
            ("Content-Type", "text/html;charset=utf-8".to_string()),
            ("Content-Length", body.len().to_string()),
        ];
        let body = if self.command.as_deref() == Some("HEAD") {
            &b""[..]
        } else {
            body.as_bytes()
        };
        self.reply(code, message, &headers, body)
    }

    /// Respuesta JSON del `Handler` (`Content-Type` y `Content-Length`).
    fn json(&self, body: &[u8]) -> Vec<u8> {
        let headers = [
            ("Content-Type", "application/json".to_string()),
            ("Content-Length", body.len().to_string()),
        ];
        self.reply(200, "OK", &headers, body)
    }
}

fn respond_event<R: BufRead>(
    reader: &mut R,
    peer: IpAddr,
    sink: &Sender<HttpEvent>,
    conf: &Path,
) -> Option<Vec<u8>> {
    let mut request = Request {
        version: "HTTP/0.9".into(),
        command: None,
    };
    let raw = read_line(reader, MAX_LINE + 1).ok()?;
    if raw.len() > MAX_LINE {
        request.version = String::new();
        request.command = Some(String::new());
        return Some(request.error(414, None, None));
    }
    if raw.is_empty() {
        return None;
    }
    let line = latin1(&raw);
    let line = line.trim_end_matches(['\r', '\n']);
    let words: Vec<&str> = line
        .split(is_split_space)
        .filter(|w| !w.is_empty())
        .collect();
    if words.is_empty() {
        return None;
    }
    if words.len() >= 3 {
        let version = words.last().copied().unwrap_or_default();
        let Some((base, numbers)) = parse_version(version) else {
            let message = format!("Bad request version ({})", py_repr(version));
            return Some(request.error(400, Some(&message), None));
        };
        if numbers >= (2, 0) {
            let message = format!("Invalid HTTP version ({base})");
            return Some(request.error(505, Some(&message), None));
        }
        request.version = version.to_string();
    }
    let (command, path) = match words.as_slice() {
        [command, path] | [command, path, _] => (*command, *path),
        _ => {
            let message = format!("Bad request syntax ({})", py_repr(line));
            return Some(request.error(400, Some(&message), None));
        }
    };
    if words.len() == 2 && command != "GET" {
        let message = format!("Bad HTTP/0.9 request type ({})", py_repr(command));
        return Some(request.error(400, Some(&message), None));
    }
    request.command = Some(command.to_string());
    // gh-87389: `//ruta` se reduce a una sola barra.
    let path = if path.starts_with("//") {
        format!("/{}", path.trim_start_matches('/'))
    } else {
        path.to_string()
    };
    let headers = match read_headers(reader) {
        Ok(headers) => headers,
        Err(HeaderError::LineTooLong) => {
            return Some(request.error(
                431,
                Some("Line too long"),
                Some("got more than 65536 bytes when reading header line"),
            ));
        }
        Err(HeaderError::TooMany) => {
            return Some(request.error(
                431,
                Some("Too many headers"),
                Some("got more than 100 headers"),
            ));
        }
        Err(HeaderError::Io) => return None,
    };
    if command != "POST" {
        let message = format!("Unsupported method ({})", py_repr(command));
        return Some(request.error(501, Some(&message), None));
    }
    do_post(&request, reader, peer, &path, &headers, sink, conf)
}

fn do_post<R: BufRead>(
    request: &Request,
    reader: &mut R,
    peer: IpAddr,
    path: &str,
    headers: &Headers,
    sink: &Sender<HttpEvent>,
    conf: &Path,
) -> Option<Vec<u8>> {
    // Solo loopback y sin Origin cross-site: cc-notify.sh (curl, sin Origin)
    // pasa; un sitio web con fetch cross-origin (CSRF de popups) se rechaza.
    if !is_loopback_peer(peer) {
        return Some(request.status(403));
    }
    let origin = headers.get("Origin").unwrap_or_default();
    if !origin.is_empty() && !origin_allowed(origin) {
        return Some(request.status(403));
    }
    if path != "/notify" && path != "/dismiss" {
        return Some(request.status(404));
    }
    let Some(length) = py_int(headers.get("Content-Length").unwrap_or("0")) else {
        return Some(request.status(400));
    };
    if length > MAX_BODY {
        return Some(request.status(413));
    }
    let body = match read_body(reader, length) {
        Ok(Some(body)) => body,
        Ok(None) => return Some(request.status(413)),
        Err(_) => return Some(request.status(400)),
    };
    let payload = if body.is_empty() {
        Some(Value::Object(serde_json::Map::new()))
    } else {
        python_json_loads(&body)
    };
    let Some(payload) = payload else {
        return Some(request.status(400));
    };
    if path == "/dismiss" {
        let Some(req) = DismissRequest::from_payload(&payload) else {
            return Some(request.status(400));
        };
        if !req.is_empty() {
            let _ = sink.send(HttpEvent::Dismiss(req));
        }
        return Some(request.json(br#"{"ok": true}"#));
    }
    // Popups flotantes: SOLO si se piden (POPUPS=1). Por defecto los avisos
    // viven dentro del tablero (pila superior derecha + campana).
    if conf_value(conf, "POPUPS", "0") != "1" {
        return Some(request.json(br#"{"ok": true, "popup": false}"#));
    }
    let Some(notice) = Notice::from_payload(&payload) else {
        // El Python lanza `AttributeError` (`d.get` sobre algo que no es un
        // objeto) y `socketserver` cierra la conexión sin respuesta.
        eprintln!("comandos-notifyd: cuerpo JSON que no es un objeto; conexión cerrada");
        return None;
    };
    let _ = sink.send(HttpEvent::Notify(notice));
    Some(request.json(br#"{"ok": true}"#))
}

/// `client_address[0] in ("127.0.0.1", "::1", "::ffff:127.0.0.1")`.
fn is_loopback_peer(peer: IpAddr) -> bool {
    match peer {
        IpAddr::V4(ip) => ip == Ipv4Addr::LOCALHOST,
        IpAddr::V6(ip) => ip.is_loopback() || ip.to_ipv4_mapped() == Some(Ipv4Addr::LOCALHOST),
    }
}

/// `re.match(r"^https?://(localhost|127\.0\.0\.1)(:\d+)?$", origin)`.
fn origin_allowed(origin: &str) -> bool {
    let Some(rest) = origin
        .strip_prefix("http://")
        .or_else(|| origin.strip_prefix("https://"))
    else {
        return false;
    };
    let Some(rest) = rest
        .strip_prefix("localhost")
        .or_else(|| rest.strip_prefix("127.0.0.1"))
    else {
        return false;
    };
    // `$` también casa antes de un `\n` final.
    let rest = rest.strip_suffix('\n').unwrap_or(rest);
    rest.is_empty()
        || rest
            .strip_prefix(':')
            .is_some_and(|port| !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit()))
}

/// `json.loads(bytes)` de Python: detección de codificación, `NaN`/`Infinity`,
/// claves repetidas (gana la última) y el límite de 4300 dígitos de los enteros.
fn python_json_loads(body: &[u8]) -> Option<Value> {
    let value = comandos_core::json::workspace_loads_bytes(body)?;
    let mut stack = vec![&value];
    while let Some(current) = stack.pop() {
        match current {
            Value::Number(number) => {
                let raw = number.as_str();
                if !raw.contains(['.', 'e', 'E', 'N', 'I'])
                    && raw.bytes().filter(u8::is_ascii_digit).count() > MAX_INT_DIGITS
                {
                    return None;
                }
            }
            Value::Array(values) => stack.extend(values.iter()),
            Value::Object(values) => stack.extend(values.values()),
            _ => {}
        }
    }
    Some(value)
}

/// `int(texto)` de Python para un valor de cabecera (latin-1): espacios a los
/// lados, signo, guiones bajos entre dígitos y el límite de 4300 dígitos.
/// El valor se satura a `i64`, que basta para comparar con los topes.
fn py_int(text: &str) -> Option<i64> {
    let text = text.trim_matches(|c| {
        matches!(
            c,
            '\t' | '\n' | '\u{b}' | '\u{c}' | '\r' | ' ' | '\u{85}' | '\u{a0}'
        )
    });
    let (negative, digits) = match text.as_bytes().first() {
        Some(b'-') => (true, text.get(1..)?),
        Some(b'+') => (false, text.get(1..)?),
        _ => (false, text),
    };
    let mut value: i64 = 0;
    let mut count = 0usize;
    let mut previous_digit = false;
    for byte in digits.bytes() {
        match byte {
            b'0'..=b'9' => {
                value = value
                    .saturating_mul(10)
                    .saturating_add(i64::from(byte - b'0'));
                count += 1;
                previous_digit = true;
            }
            b'_' if previous_digit => previous_digit = false,
            _ => return None,
        }
    }
    if count == 0 || !previous_digit || count > MAX_INT_DIGITS {
        return None;
    }
    Some(if negative { -value } else { value })
}

/// `HTTP/<mayor>.<menor>` con `int()` de cada parte; devuelve el texto tras `/`.
fn parse_version(version: &str) -> Option<(&str, (i64, i64))> {
    let base = version.strip_prefix("HTTP/")?;
    let mut parts = base.split('.');
    let (Some(major), Some(minor), None) = (parts.next(), parts.next(), parts.next()) else {
        return None;
    };
    Some((base, (py_int(major)?, py_int(minor)?)))
}

/// Separadores de `str.split()` sobre texto latin-1 (`str.isspace`).
fn is_split_space(c: char) -> bool {
    matches!(
        c,
        '\t' | '\n' | '\u{b}' | '\u{c}' | '\r' | '\u{1c}'..='\u{1f}' | ' ' | '\u{85}' | '\u{a0}'
    )
}

fn latin1(bytes: &[u8]) -> String {
    bytes.iter().map(|&b| char::from(b)).collect()
}

/// `str.encode("latin-1")`; los textos vienen de latin-1 o de `repr` (ASCII).
fn latin1_bytes(text: &str) -> Vec<u8> {
    text.chars()
        .map(|c| u8::try_from(u32::from(c)).unwrap_or(b'?'))
        .collect()
}

fn py_repr(text: &str) -> String {
    comandos_core::pomodoro::python_repr(&Value::String(text.to_string()))
}

/// `html.escape(texto, quote=False)`.
fn html_escape(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

/// `%(code)s` de la plantilla: en Python 3.10 el `str()` de `HTTPStatus` es el
/// nombre del miembro (`HTTPStatus.NOT_IMPLEMENTED`), no el número.
fn status_name(code: u16) -> &'static str {
    match code {
        400 => "HTTPStatus.BAD_REQUEST",
        414 => "HTTPStatus.REQUEST_URI_TOO_LONG",
        431 => "HTTPStatus.REQUEST_HEADER_FIELDS_TOO_LARGE",
        501 => "HTTPStatus.NOT_IMPLEMENTED",
        505 => "HTTPStatus.HTTP_VERSION_NOT_SUPPORTED",
        _ => "???",
    }
}

/// `BaseHTTPRequestHandler.responses` de los códigos que se usan.
fn phrases(code: u16) -> (&'static str, &'static str) {
    match code {
        200 => ("OK", "Request fulfilled, document follows"),
        400 => ("Bad Request", "Bad request syntax or unsupported method"),
        403 => (
            "Forbidden",
            "Request forbidden -- authorization will not help",
        ),
        404 => ("Not Found", "Nothing matches the given URI"),
        413 => ("Request Entity Too Large", "Entity is too large"),
        414 => ("Request-URI Too Long", "URI is too long"),
        431 => (
            "Request Header Fields Too Large",
            "The server is unwilling to process the request because its header fields are too large",
        ),
        501 => ("Not Implemented", "Server does not support this operation"),
        505 => ("HTTP Version Not Supported", "Cannot fulfill request"),
        _ => ("???", "???"),
    }
}

/// `readline(limit)`: hasta `\n` incluido o `limit` bytes.
fn read_line<R: BufRead>(reader: &mut R, limit: usize) -> io::Result<Vec<u8>> {
    let mut line = Vec::new();
    while line.len() < limit {
        let available = reader.fill_buf()?;
        if available.is_empty() {
            break;
        }
        let room = limit - line.len();
        let window = available.get(..room).unwrap_or(available);
        if let Some(end) = window.iter().position(|&b| b == b'\n') {
            line.extend_from_slice(window.get(..=end).unwrap_or(window));
            reader.consume(end + 1);
            return Ok(line);
        }
        let taken = window.len();
        line.extend_from_slice(window);
        reader.consume(taken);
    }
    Ok(line)
}

/// `rfile.read(n)`: exactamente `n` bytes o hasta EOF. Con `n < 0` el Python
/// lee hasta EOF sin límite; aquí se lee como mucho `MAX_BODY + 1` bytes y
/// `None` indica que el cuerpo pasa del tope (diferencia aceptada: 413 en vez
/// de aceptar un cuerpo sin límite).
fn read_body<R: Read>(reader: &mut R, length: i64) -> io::Result<Option<Vec<u8>>> {
    let mut body = Vec::new();
    match u64::try_from(length) {
        Ok(length) => {
            reader.take(length).read_to_end(&mut body)?;
        }
        Err(_) => {
            reader
                .take(MAX_BODY.unsigned_abs() + 1)
                .read_to_end(&mut body)?;
            if body.len() as u64 > MAX_BODY.unsigned_abs() {
                return Ok(None);
            }
        }
    }
    Ok(Some(body))
}

enum HeaderError {
    LineTooLong,
    TooMany,
    Io,
}

/// Cabeceras en orden, como las guarda `email.message.Message`.
struct Headers(Vec<(String, String)>);

impl Headers {
    /// `Message.get(nombre)`: la primera, sin distinguir mayúsculas.
    fn get(&self, name: &str) -> Option<&str> {
        self.0
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str())
    }
}

/// `http.client.parse_headers`: lee líneas hasta la vacía y las interpreta con
/// el `FeedParser` de `email` (política `compat32`).
fn read_headers<R: BufRead>(reader: &mut R) -> Result<Headers, HeaderError> {
    let mut raw = Vec::new();
    let mut count = 0usize;
    loop {
        let line = read_line(reader, MAX_LINE + 1).map_err(|_| HeaderError::Io)?;
        if line.len() > MAX_LINE {
            return Err(HeaderError::LineTooLong);
        }
        count += 1;
        let end = matches!(line.as_slice(), b"\r\n" | b"\n" | b"");
        raw.extend_from_slice(&line);
        if count > MAX_HEADERS {
            return Err(HeaderError::TooMany);
        }
        if end {
            break;
        }
    }
    Ok(parse_header_block(&latin1(&raw)))
}

/// Líneas con su terminador (`\r\n`, `\r` o `\n`), como `NLCRE_crack`.
fn split_lines(text: &str) -> Vec<&str> {
    let mut lines = Vec::new();
    let mut start = 0;
    let bytes = text.as_bytes();
    let mut i = 0;
    while let Some(&byte) = bytes.get(i) {
        let end = match byte {
            b'\r' if bytes.get(i + 1) == Some(&b'\n') => Some(i + 2),
            b'\r' | b'\n' => Some(i + 1),
            _ => None,
        };
        match end {
            Some(end) => {
                lines.push(text.get(start..end).unwrap_or_default());
                start = end;
                i = end;
            }
            None => i += 1,
        }
    }
    if start < text.len() {
        lines.push(text.get(start..).unwrap_or_default());
    }
    lines
}

/// `headerRE = ^(From |[\041-\071\073-\176]*:|[\t ])`.
fn is_header_line(line: &str) -> bool {
    if line.starts_with("From ") || line.starts_with([' ', '\t']) {
        return true;
    }
    let name_len = line
        .bytes()
        .take_while(|b| matches!(b, 0x21..=0x39 | 0x3b..=0x7e))
        .count();
    line.as_bytes().get(name_len) == Some(&b':')
}

/// `FeedParser._parsegen` (solo cabeceras) + `_parse_headers` + `header_source_parse`.
fn parse_header_block(text: &str) -> Headers {
    let lines: Vec<&str> = split_lines(text)
        .into_iter()
        .take_while(|line| is_header_line(line))
        .collect();
    let mut headers = Vec::new();
    let mut last: Vec<&str> = Vec::new();
    let flush = |last: &mut Vec<&str>, headers: &mut Vec<(String, String)>| {
        if let Some((first, rest)) = last.split_first()
            && let Some((name, value)) = first.split_once(':')
        {
            let mut value = value.trim_start_matches([' ', '\t']).to_string();
            for continuation in rest {
                value.push_str(continuation);
            }
            let value = value.trim_end_matches(['\r', '\n']).to_string();
            headers.push((name.to_string(), value));
        }
        last.clear();
    };
    let total = lines.len();
    for (number, line) in lines.iter().enumerate() {
        if line.starts_with([' ', '\t']) {
            // Continuación; sin cabecera previa es un defecto y se ignora.
            if !last.is_empty() {
                last.push(line);
            }
            continue;
        }
        flush(&mut last, &mut headers);
        if line.starts_with("From ") {
            if number != 0 && number + 1 == total {
                // Parece el comienzo del cuerpo: se deja de leer cabeceras.
                return Headers(headers);
            }
            continue;
        }
        if line.find(':').is_some_and(|i| i > 0) {
            last.push(line);
        }
    }
    flush(&mut last, &mut headers);
    Headers(headers)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    /// Un `accept` que falla (`EMFILE`, `ECONNABORTED`) no termina el servidor:
    /// la conexión siguiente se atiende.
    #[test]
    fn accept_errors_do_not_stop_the_loop() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let client = std::thread::spawn(move || TcpStream::connect(("127.0.0.1", port)).unwrap());
        let calls = Cell::new(0);
        let served = Cell::new(0);
        accept_loop(
            || {
                calls.set(calls.get() + 1);
                match calls.get() {
                    1 => Some(Err(io::Error::from_raw_os_error(24))),
                    2 => Some(Err(io::Error::from_raw_os_error(103))),
                    3 => Some(listener.accept()),
                    _ => None,
                }
            },
            |_stream, peer| {
                assert!(peer.is_loopback());
                served.set(served.get() + 1);
            },
        );
        let _ = client.join();
        assert_eq!(calls.get(), 4);
        assert_eq!(served.get(), 1);
    }

    #[test]
    fn backoff_only_when_resources_run_out() {
        assert_eq!(
            accept_backoff(&io::Error::from_raw_os_error(24)),
            Some(ACCEPT_BACKOFF)
        );
        assert_eq!(
            accept_backoff(&io::Error::from_raw_os_error(23)),
            Some(ACCEPT_BACKOFF)
        );
        assert_eq!(accept_backoff(&io::Error::from_raw_os_error(103)), None);
    }

    /// Un mensaje con `{explain}` literal no se sustituye dos veces.
    #[test]
    fn error_body_substitutes_once() {
        let body = error_body(400, "{explain}", "BAD_REQUEST", "x");
        assert!(body.contains("<p>Message: {explain}.</p>"));
        assert!(body.contains("BAD_REQUEST - x."));
    }

    /// `Content-Length` negativo: hasta EOF pero con el mismo tope de 200 000 bytes.
    #[test]
    fn negative_length_is_capped() {
        let small = b"{}".to_vec();
        assert_eq!(read_body(&mut &small[..], -1).unwrap(), Some(small.clone()));
        let exact = vec![b' '; 200_000];
        assert_eq!(
            read_body(&mut &exact[..], -1).unwrap().map(|b| b.len()),
            Some(200_000)
        );
        let big = vec![b' '; 200_001];
        assert_eq!(read_body(&mut &big[..], -5).unwrap(), None);
    }

    #[test]
    fn post_dismiss_forwards_event_and_enforces_loopback_origin_guard() {
        let (tx, rx) = std::sync::mpsc::channel::<HttpEvent>();
        let conf = Path::new("/nonexistent/cc-notify.conf");
        let payload = br#"{"eventId":"ha-42","session":"demo","pane":"%7","kind":"hub_approval"}"#;
        let raw = format!(
            "POST /dismiss HTTP/1.1\r\nHost: 127.0.0.1:4778\r\nContent-Length: {}\r\n\r\n{}",
            payload.len(),
            std::str::from_utf8(payload).unwrap()
        );
        let mut reader = io::Cursor::new(raw.as_bytes());
        let resp = respond_event(&mut reader, IpAddr::V4(Ipv4Addr::LOCALHOST), &tx, conf).unwrap();
        let text = String::from_utf8_lossy(&resp);
        assert!(text.starts_with("HTTP/1.0 200 OK"), "{text}");
        match rx.try_recv().unwrap() {
            HttpEvent::Dismiss(req) => {
                assert_eq!(req.event_id, "ha-42");
                assert_eq!(req.session, "demo");
                assert_eq!(req.pane, "%7");
                assert_eq!(req.kind, "hub_approval");
            }
            other => panic!("expected Dismiss, got {other:?}"),
        }

        // Cross-site Origin is rejected with 403.
        let evil = format!(
            "POST /dismiss HTTP/1.1\r\nHost: 127.0.0.1:4778\r\nOrigin: https://evil.example\r\nContent-Length: {}\r\n\r\n{}",
            payload.len(),
            std::str::from_utf8(payload).unwrap()
        );
        let mut reader2 = io::Cursor::new(evil.as_bytes());
        let resp2 = respond_event(&mut reader2, IpAddr::V4(Ipv4Addr::LOCALHOST), &tx, conf).unwrap();
        assert!(String::from_utf8_lossy(&resp2).starts_with("HTTP/1.0 403"));
        assert!(rx.try_recv().is_err());
    }
}
