use futures_util::{pin_mut, StreamExt};
use rustls::{
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    pki_types::{CertificateDer, ServerName, UnixTime},
    DigitallySignedStruct, Error as TlsError, SignatureScheme,
};
use std::{
    time::{Duration, Instant},
    collections::HashMap,
    ffi::{CStr, CString},
    os::raw::c_char,
    sync::{mpsc::{self, Receiver, Sender}, Arc, Mutex, OnceLock},
    thread,
};
use tokio_postgres::SimpleQueryMessage;

/// Catalog queries read everything; user queries pass their own row limit.
const CATALOG_ROWS: usize = 1_000_000;
/// Memory budget per 500 rows requested.
const BYTES_PER_PAGE: usize = 2 * 1024 * 1024;

#[derive(Debug)]
struct EncryptionOnlyVerifier {
    provider: Arc<rustls::crypto::CryptoProvider>,
}

impl ServerCertVerifier for EncryptionOnlyVerifier {
    fn verify_server_cert(
        &self,
        _end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, TlsError> {
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider.signature_verification_algorithms.supported_schemes()
    }
}

enum Request {
    Connect(Connection),
    /// `id` comes back with the answer so the UI can route it. `guarded`
    /// runs inside a read-only transaction (used to re-run for more rows).
    Query { id: u64, sql: String, limit: usize, guarded: bool },
}

#[derive(Clone)]
struct Connection { url: String, read_only: bool }

/// What is needed to cancel the running statement from another thread; the
/// worker itself is blocked while a query runs.
static CANCEL: Mutex<Option<(tokio_postgres::CancelToken, tokio_postgres_rustls::MakeRustlsConnect)>> = Mutex::new(None);
enum Event { Status(String), Tables(Vec<String>), Schema(Vec<Vec<String>>), TableStats(Vec<Vec<String>>), Results { id: u64, total: usize, headers: Vec<String>, types: Vec<String>, foreign_keys: Vec<Vec<String>>, rows: Vec<Vec<String>>, note: String }, Error(String), QueryError { id: u64, text: String } }

fn json_quote(value: &str) -> String {
    let mut output = String::with_capacity(value.len() + 2);
    output.push('"');
    for ch in value.chars() {
        match ch {
            '"' => output.push_str("\\\""),
            '\\' => output.push_str("\\\\"),
            '\n' => output.push_str("\\n"),
            '\r' => output.push_str("\\r"),
            '\t' => output.push_str("\\t"),
            ch if ch.is_control() => output.push_str(&format!("\\u{:04x}", ch as u32)),
            ch => output.push(ch),
        }
    }
    output.push('"');
    output
}

fn json_strings(values: &[String]) -> String {
    format!("[{}]", values.iter().map(|value| json_quote(value)).collect::<Vec<_>>().join(","))
}

fn error_chain(error: &dyn std::error::Error) -> String {
    let mut parts = Vec::new();
    let mut current = Some(error);
    while let Some(item) = current {
        parts.push(item.to_string());
        current = item.source();
    }
    parts.join(": ")
}

fn postgres_error(error: &tokio_postgres::Error) -> String {
    if let Some(db) = error.as_db_error() {
        let mut message = format!("{} (SQLSTATE {})", db.message(), db.code().code());
        if let Some(detail) = db.detail() { message.push_str(&format!("\nDETALHE: {detail}")); }
        if let Some(hint) = db.hint() { message.push_str(&format!("\nDICA: {hint}")); }
        if let Some(position) = db.position() {
            match position {
                tokio_postgres::error::ErrorPosition::Original(position) => message.push_str(&format!("\nPosição na consulta: {position}")),
                tokio_postgres::error::ErrorPosition::Internal { position, .. } => message.push_str(&format!("\nPosição na consulta interna: {position}")),
            }
        }
        if let Some(context) = db.where_() { message.push_str(&format!("\nCONTEXTO: {context}")); }
        message
    } else {
        error_chain(error)
    }
}

/// Called from the worker thread after each event is queued, so the UI can
/// drain `pg_poll` right away instead of polling on a timer.
static NOTIFY: OnceLock<extern "C" fn()> = OnceLock::new();

fn emit(events: &Sender<Event>, event: Event) {
    let _ = events.send(event);
    if let Some(callback) = NOTIFY.get() { callback(); }
}

struct Backend { tx: Sender<Request>, rx: Mutex<Receiver<Event>> }
static BACKEND: OnceLock<Backend> = OnceLock::new();

fn backend() -> &'static Backend {
    BACKEND.get_or_init(|| {
        let (tx, requests) = mpsc::channel();
        let (events, rx) = mpsc::channel();
        thread::Builder::new().name("postgres-worker".into()).spawn(move || worker(requests, events)).expect("worker thread");
        Backend { tx, rx: Mutex::new(rx) }
    })
}

/// Opens a connection, loads the catalog and reports progress as events.
/// Returns whether the connection was established.
fn connect(runtime: &tokio::runtime::Runtime, target: &Connection, events: &Sender<Event>, client: &mut Option<tokio_postgres::Client>, foreign_keys: &mut ForeignKeys) -> bool {
        let connection_string = target.url.as_str();
        let result = runtime.block_on(async {
            let _ = rustls::crypto::ring::default_provider().install_default();
            let provider = Arc::new(rustls::crypto::ring::default_provider());
            // tokio-postgres only knows disable/prefer/require. Treat
            // verify-ca and verify-full as `require` plus validation of
            // the server certificate (rustls always checks the host
            // name, so both behave like verify-full).
            let verify = connection_string.contains("sslmode=verify-full") || connection_string.contains("sslmode=verify-ca");
            let normalized = connection_string.replace("sslmode=verify-full", "sslmode=require").replace("sslmode=verify-ca", "sslmode=require");
            let mut config: tokio_postgres::Config = normalized.parse()?;
                // TCP keepalives every 30 s of idle time keep NAT/firewall
                // entries alive while the app sits idle (the default is 2 h).
                config.keepalives(true).keepalives_idle(Duration::from_secs(30));
            let encryption_only = matches!(config.get_ssl_mode(), tokio_postgres::config::SslMode::Require) && !verify;
            // Root certificates are only needed when the server
            // certificate is validated; plain `require` skips
            // validation and `disable` never uses TLS.
            let validates = verify || matches!(config.get_ssl_mode(), tokio_postgres::config::SslMode::Prefer);
            let mut roots = rustls::RootCertStore { roots: if validates { webpki_roots::TLS_SERVER_ROOTS.to_vec() } else { Vec::new() } };
            if validates {
                let native_roots = rustls_native_certs::load_native_certs();
                let _ = roots.add_parsable_certificates(native_roots.certs);
            }
            let mut tls_config = rustls::ClientConfig::builder()
                .with_root_certificates(roots)
                .with_no_client_auth();
            if encryption_only {
                tls_config.dangerous().set_certificate_verifier(Arc::new(EncryptionOnlyVerifier { provider }));
            }
            let connector = tokio_postgres_rustls::MakeRustlsConnect::new(tls_config);
            let (client, connection) = config.connect(connector.clone()).await?;
            tokio::spawn(async move { if let Err(error) = connection.await { eprintln!("Postgres connection: {error}"); } });
            if target.read_only {
                // Set on the session (not as a startup option, which poolers
                // reject), so it also applies after an automatic reconnect.
                client.batch_execute("SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY").await?;
            }
            if let Ok(mut cancel) = CANCEL.lock() { *cancel = Some((client.cancel_token(), connector)); }
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>((client, encryption_only))
        });
        match result {
            Ok((connected, encryption_only)) => {
                *client = Some(connected);
                let status = if encryption_only {
                    "Conectado (TLS ativo; certificado do servidor não verificado). Carregando tabelas…"
                } else {
                    "Conectado. Carregando tabelas…"
                };
                emit(events, Event::Status(status.into()));
                match load_catalog(&runtime, client.as_ref().unwrap(), events) {
                    Ok(keys) => {
                        *foreign_keys = keys;
                        let connected_status = if encryption_only {
                            "Conectado · TLS ativo; certificado do servidor não verificado"
                        } else {
                            "Conectado"
                        };
                        emit(events, Event::Status(connected_status.into()));
                    }
                    Err(error) => { emit(events, Event::QueryError { id: 0, text: error }); }
                }
                true
            }
            Err(error) => {
                *client = None;
                let details = error.downcast_ref::<tokio_postgres::Error>()
                    .map(postgres_error)
                    .unwrap_or_else(|| error_chain(error.as_ref()));
                let lower_details = details.to_lowercase();
                let network_hint = if connection_string.contains(".supabase.co")
                    && ["network is unreachable", "no route to host", "connection timed out", "failed to lookup address"]
                        .iter().any(|marker| lower_details.contains(marker)) {
                    "\n\nDica: no Supabase, se a sua rede não tiver IPv6, use no painel Connect a URL do Session Pooler (porta 5432). O endereço direto db.<ref>.supabase.co é IPv6 na maioria dos projetos." 
                } else { "" };
                emit(events, Event::Error(format!("Conexão falhou: {details}{network_hint}")));
                false
            }
        }

}

/// Whether the connection can still be used. Lets the runtime process a
/// close that arrived while idle, and after a long idle (laptop sleep, NAT
/// timeout) pings the server, because a dead socket gives no close at all.
fn is_alive(runtime: &tokio::runtime::Runtime, client: &tokio_postgres::Client, last_used: Instant) -> bool {
    // Timers must be created inside the runtime, hence the async blocks.
    runtime.block_on(async { tokio::time::sleep(Duration::from_millis(1)).await });
    if client.is_closed() { return false; }
    last_used.elapsed() < Duration::from_secs(30)
        || matches!(runtime.block_on(async { tokio::time::timeout(Duration::from_secs(3), client.simple_query("SELECT 1")).await }), Ok(Ok(_)))
}

fn worker(requests: Receiver<Request>, events: Sender<Event>) {
    let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(runtime) => runtime,
        Err(error) => { emit(&events, Event::Error(format!("Falha ao iniciar runtime: {error}"))); return; }
    };
    let mut client: Option<tokio_postgres::Client> = None;
    // Remembered so a dropped connection can be reopened without the user.
    let mut last_connection: Option<Connection> = None;
    let mut last_used = Instant::now();
    // (table oid, column number) → [schema, table, column] it references.
    let mut foreign_keys: ForeignKeys = HashMap::new();
    while let Ok(request) = requests.recv() {
        match request {
            Request::Connect(target) => {
                if let Ok(mut cancel) = CANCEL.lock() { *cancel = None; }
                client = None;
                foreign_keys.clear();
                if target.url.is_empty() { last_connection = None; continue; }
                connect(&runtime, &target, &events, &mut client, &mut foreign_keys);
                last_connection = Some(target);
                last_used = Instant::now();
            }
            Request::Query { id, sql, limit, guarded } => {
                // The server may have closed an idle connection (or the Mac
                // slept): reopen it transparently before running the query.
                if let Some(target) = &last_connection {
                    let alive = client.as_ref().is_some_and(|open| is_alive(&runtime, open, last_used));
                    if !alive && !connect(&runtime, target, &events, &mut client, &mut foreign_keys) { continue; }
                }
                let Some(open) = client.as_ref() else { emit(&events, Event::Error("Conecte-se a um banco primeiro.".into())); continue; };
                if guarded {
                    if let Err(error) = runtime.block_on(open.batch_execute("BEGIN READ ONLY")) {
                        emit(&events, Event::QueryError { id, text: postgres_error(&error) });
                        continue;
                    }
                }
                // The describe round trip is pipelined with the query itself.
                let (outcome, statement) = runtime.block_on(futures_util::future::join(run_query(open, &sql, limit), describe(open, &sql)));
                if guarded { let _ = runtime.block_on(open.batch_execute("ROLLBACK")); }
                last_used = Instant::now();
                match outcome {
                    Ok(output) => {
                        let (types, fks) = column_metadata(statement, output.headers.len(), &foreign_keys);
                        emit(&events, Event::Results { id, total: output.total, headers: output.headers, types, foreign_keys: fks, rows: output.rows, note: output.command });
                        // Keep the sidebar and autocomplete in sync after DDL.
                        if changes_schema(&sql) {
                            match load_catalog(&runtime, open, &events) {
                                Ok(keys) => foreign_keys = keys,
                                Err(error) => eprintln!("Catalog reload: {error}"),
                            }
                        }
                    }
                    Err(error) => {
                        // The connection died while the query was running. It
                        // may or may not have been executed, so it is not
                        // retried: reconnect for the next one and say so.
                        if open.is_closed() {
                            emit(&events, Event::QueryError { id, text: format!("{error}\n\nA conexão com o banco caiu durante a consulta e foi restabelecida. Execute novamente se for seguro repetir.") });
                            if let Some(target) = &last_connection { connect(&runtime, target, &events, &mut client, &mut foreign_keys); }
                        } else {
                            emit(&events, Event::QueryError { id, text: error });
                        }
                    }
                }
            }
        }
    }
}

#[derive(Default)]
struct QueryOutput {
    headers: Vec<String>,
    rows: Vec<Vec<String>>,
    /// Rows the server returned, including the ones not kept.
    total: usize,
    /// "N linha(s) afetada(s)" for statements without a result set.
    command: String,
}

/// Runs a statement with the simple protocol (so every value arrives as
/// text), keeping at most `limit` rows (and a byte budget that grows with it)
/// in memory while still counting the rest.
async fn run_query(client: &tokio_postgres::Client, sql: &str, limit: usize) -> Result<QueryOutput, String> {
    let max_bytes = BYTES_PER_PAGE.saturating_mul(limit.div_ceil(500).max(1));
    let stream = client.simple_query_raw(sql).await.map_err(|e| postgres_error(&e))?;
    pin_mut!(stream);
    let mut headers = Vec::new();
    let mut rows = Vec::new();
    let mut bytes = 0usize;
    let mut total = 0usize;
    let mut command = String::new();
    while let Some(message) = stream.next().await {
        match message.map_err(|e| postgres_error(&e))? {
            SimpleQueryMessage::Row(row) => {
                if headers.is_empty() { headers = row.columns().iter().map(|column| column.name().to_owned()).collect(); }
                total += 1;
                if rows.len() < limit && bytes < max_bytes {
                    let values: Vec<String> = (0..row.len()).map(|i| row.get(i).unwrap_or("NULL").to_owned()).collect();
                    bytes += values.iter().map(String::len).sum::<usize>();
                    if bytes <= max_bytes { rows.push(values); }
                }
            }
            SimpleQueryMessage::CommandComplete(count) => command = format!("{count} linha(s) afetada(s)"),
            SimpleQueryMessage::RowDescription(columns) if headers.is_empty() => headers = columns.iter().map(|column| column.name().to_owned()).collect(),
            _ => {}
        }
    }
    if !headers.is_empty() { command.clear(); }
    Ok(QueryOutput { headers, rows, total, command })
}

/// Loads tables for the sidebar and the full column catalog (schema, relation,
/// column, type, relkind) used by the SQL editor's autocomplete.
fn load_catalog(runtime: &tokio::runtime::Runtime, client: &tokio_postgres::Client, events: &Sender<Event>) -> Result<ForeignKeys, String> {
    const TABLES: &str = "SELECT table_schema || '.' || table_name FROM information_schema.tables WHERE table_type = 'BASE TABLE' AND table_schema NOT IN ('pg_catalog', 'information_schema') ORDER BY table_schema, table_name";
    // Approximate row counts from planner statistics: instant even on huge
    // tables. reltuples is -1 before the first VACUUM/ANALYZE (PG 14+), so
    // fall back to the live-tuple counter.
    const ESTIMATES: &str = "SELECT n.nspname || '.' || c.relname, \
        (CASE WHEN c.reltuples >= 0 THEN c.reltuples::bigint ELSE coalesce(s.n_live_tup, -1) END)::text \
        FROM pg_catalog.pg_class c \
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace \
        LEFT JOIN pg_catalog.pg_stat_user_tables s ON s.relid = c.oid \
        WHERE c.relkind IN ('r', 'p', 'm', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema')";
    const COLUMNS: &str = "SELECT n.nspname, c.relname, a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), c.relkind::text \
        FROM pg_catalog.pg_attribute a \
        JOIN pg_catalog.pg_class c ON c.oid = a.attrelid \
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace \
        WHERE c.relkind IN ('r', 'v', 'm', 'f', 'p') AND a.attnum > 0 AND NOT a.attisdropped \
          AND n.nspname NOT IN ('pg_catalog', 'information_schema') \
          AND n.nspname NOT LIKE 'pg\\_toast%' AND n.nspname NOT LIKE 'pg\\_temp%' \
        ORDER BY n.nspname, c.relname, a.attnum";
    // Single-column foreign keys, used to jump from a value to the row it
    // references. Composite keys are skipped.
    const FOREIGN_KEYS: &str = "SELECT k.conrelid::oid::text, k.conkey[1]::text, n.nspname, c.relname, a.attname \
        FROM pg_catalog.pg_constraint k \
        JOIN pg_catalog.pg_class c ON c.oid = k.confrelid \
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace \
        JOIN pg_catalog.pg_attribute a ON a.attrelid = k.confrelid AND a.attnum = k.confkey[1] \
        WHERE k.contype = 'f' AND array_length(k.conkey, 1) = 1";

    // Pipelined on the one connection: one round trip instead of four,
    // which matters on remote databases.
    let (tables, estimates, columns, foreign_keys) = runtime.block_on(futures_util::future::join4(
        run_query(client, TABLES, CATALOG_ROWS), run_query(client, ESTIMATES, CATALOG_ROWS), run_query(client, COLUMNS, CATALOG_ROWS), run_query(client, FOREIGN_KEYS, CATALOG_ROWS),
    ));
    let rows = tables?.rows;
    emit(events, Event::Tables(rows.into_iter().filter_map(|mut row| row.pop()).collect()));
    if let Ok(output) = estimates { emit(events, Event::TableStats(output.rows)); }
    let rows = columns?.rows;
    emit(events, Event::Schema(rows));

    let mut keys = ForeignKeys::new();
    if let Ok(output) = foreign_keys {
        for row in output.rows {
            if let [relid, attnum, schema, table, column] = row.as_slice() {
                if let (Ok(relid), Ok(attnum)) = (relid.parse::<u32>(), attnum.parse::<i16>()) {
                    keys.insert((relid, attnum), vec![schema.clone(), table.clone(), column.clone()]);
                }
            }
        }
    }
    Ok(keys)
}

type ForeignKeys = HashMap<(u32, i16), Vec<String>>;

/// Whether a statement is worth describing (it can return rows). Writes and
/// DDL are not parsed a second time.
fn returns_rows(sql: &str) -> bool {
    let mut rest = sql.trim_start();
    loop {
        if let Some(after) = rest.strip_prefix("--") { rest = after.split_once('\n').map_or("", |(_, tail)| tail).trim_start(); }
        else if let Some(after) = rest.strip_prefix("/*") { rest = after.split_once("*/").map_or("", |(_, tail)| tail).trim_start(); }
        else { break; }
    }
    let word: String = rest.chars().take_while(|c| c.is_ascii_alphabetic()).collect::<String>().to_ascii_uppercase();
    matches!(word.as_str(), "SELECT" | "WITH" | "TABLE" | "VALUES" | "SHOW" | "EXPLAIN" | "FETCH")
}

/// Prepares the statement (parse only, nothing runs) to learn each result
/// column's type and source column. Multi-statement scripts cannot be
/// prepared; they simply get no metadata.
async fn describe(client: &tokio_postgres::Client, sql: &str) -> Option<tokio_postgres::Statement> {
    if !returns_rows(sql) { return None; }
    client.prepare(sql).await.ok()
}

fn column_metadata(statement: Option<tokio_postgres::Statement>, count: usize, keys: &ForeignKeys) -> (Vec<String>, Vec<Vec<String>>) {
    let Some(statement) = statement else { return (Vec::new(), Vec::new()); };
    let columns = statement.columns();
    if count == 0 || columns.len() != count { return (Vec::new(), Vec::new()); }
    let types = columns.iter().map(|column| column.type_().name().to_owned()).collect();
    let fks = columns.iter().map(|column| match (column.table_oid(), column.column_id()) {
        (Some(table), Some(id)) => keys.get(&(table, id)).cloned().unwrap_or_default(),
        _ => Vec::new(),
    }).collect();
    (types, fks)
}

fn changes_schema(sql: &str) -> bool {
    let upper = sql.to_ascii_uppercase();
    ["CREATE ", "ALTER ", "DROP ", "RENAME ", "TRUNCATE ", "COMMENT "].iter().any(|word| upper.contains(word))
}

unsafe fn read_string(value: *const c_char) -> Option<String> {
    if value.is_null() { None } else { CStr::from_ptr(value).to_str().ok().map(str::to_owned) }
}

/// Registers a callback invoked (on the worker thread) whenever an event is
/// ready to be read with `pg_poll`. Only the first registration is kept.
#[no_mangle]
pub extern "C" fn pg_set_notify(callback: Option<extern "C" fn()>) {
    if let Some(callback) = callback { let _ = NOTIFY.set(callback); }
}

#[no_mangle]
pub extern "C" fn pg_connect(value: *const c_char, read_only: bool) {
    let Some(url) = (unsafe { read_string(value) }) else { return; };
    let _ = backend().tx.send(Request::Connect(Connection { url, read_only }));
}

#[no_mangle]
pub extern "C" fn pg_query(id: u64, value: *const c_char, limit: usize, guarded: bool) {
    let Some(sql) = (unsafe { read_string(value) }) else { return; };
    let _ = backend().tx.send(Request::Query { id, sql, limit, guarded });
}

/// Asks the server to cancel the statement being run, if any.
#[no_mangle]
pub extern "C" fn pg_cancel() {
    let Some((token, connector)) = CANCEL.lock().ok().and_then(|cancel| cancel.clone()) else { return; };
    thread::spawn(move || {
        let Ok(runtime) = tokio::runtime::Builder::new_current_thread().enable_all().build() else { return; };
        if let Err(error) = runtime.block_on(token.cancel_query(connector)) { eprintln!("Cancel: {error}"); }
    });
}

#[no_mangle]
pub extern "C" fn pg_poll() -> *mut c_char {
    let Ok(receiver) = backend().rx.lock() else { return std::ptr::null_mut(); };
    let Ok(event) = receiver.try_recv() else { return std::ptr::null_mut(); };
    let message = match event {
        Event::Status(text) => format!("{{\"kind\":\"status\",\"text\":{}}}", json_quote(&text)),
        Event::Tables(items) => format!("{{\"kind\":\"tables\",\"items\":{}}}", json_strings(&items)),
        Event::TableStats(rows) => {
            let items = rows.iter().map(|row| json_strings(row)).collect::<Vec<_>>().join(",");
            format!("{{\"kind\":\"table_stats\",\"items\":[{}]}}", items)
        }
        Event::Schema(rows) => {
            let items = rows.iter().map(|row| json_strings(row)).collect::<Vec<_>>().join(",");
            format!("{{\"kind\":\"schema\",\"items\":[{}]}}", items)
        }
        Event::Error(text) => format!("{{\"kind\":\"error\",\"text\":{}}}", json_quote(&text)),
        Event::QueryError { id, text } => format!("{{\"kind\":\"query_error\",\"id\":{id},\"text\":{}}}", json_quote(&text)),
        Event::Results { id, total, headers, types, foreign_keys, rows, note } => {
            let json_rows = rows.iter().map(|row| json_strings(row)).collect::<Vec<_>>().join(",");
            let json_keys = foreign_keys.iter().map(|key| json_strings(key)).collect::<Vec<_>>().join(",");
            format!("{{\"kind\":\"results\",\"id\":{id},\"total\":{total},\"headers\":{},\"types\":{},\"foreign_keys\":[{}],\"rows\":[{}],\"note\":{}}}", json_strings(&headers), json_strings(&types), json_keys, json_rows, json_quote(&note))
        }
    };
    CString::new(message).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn pg_string_free(value: *mut c_char) {
    if !value.is_null() { drop(CString::from_raw(value)); }
}
