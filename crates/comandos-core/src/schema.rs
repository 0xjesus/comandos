//! Canonical ComandOS action schema (Single Source of Truth).
//!
//! Projected to:
//! - MCP hub (`initialize.instructions`, `search_tools`, `call_tool`, `resources/read`)
//! - HTTP API (`GET /api/schema`)
//! - CLI (`comandos schema`)
//!
//! Pure module: no I/O, clocks, environment, or subprocesses.

use serde::Serialize;
use serde_json::{Value, json};

pub const SCHEMA_VERSION: u32 = 1;
pub const SERVER_NAME: &str = "comandos";
pub const RESOURCE_INDEX_URI: &str = "comandos://schema";
pub const RESOURCE_ACTION_PREFIX: &str = "comandos://schema/";
pub const RESOURCE_ACTION_TEMPLATE: &str = "comandos://schema/{action}";

/// Keys accepted by `POST /key` (`comandos-server/src/dash/native/input.rs`).
pub const ALLOWED_KEYS: &[&str] = &[
    "Enter", "Escape", "Space", "Up", "Down", "Left", "Right", "Tab", "y", "n", "1", "2", "3",
    "4", "5", "6", "7", "8", "9",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Category {
    Sessions,
    Tabs,
    Input,
    Handoff,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Safety {
    ReadOnly,
    Mutating,
    Protected,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct HttpRoute {
    pub method: &'static str,
    pub path: &'static str,
}

#[derive(Debug, Clone, Copy)]
pub struct ActionSpec {
    pub name: &'static str,
    pub aliases: &'static [&'static str],
    pub category: Category,
    pub safety: Safety,
    pub title: &'static str,
    pub summary: &'static str,
    pub description: &'static str,
    pub compact_sig: &'static str,
    /// ASCII-folded bilingual (ES/EN) keywords for instant search discovery.
    pub keywords: &'static [&'static str],
    /// `cc-dash` HTTP routes backing this action (verified by contract tests in `comandos-server`).
    pub http_routes: &'static [HttpRoute],
    pub input_schema: fn() -> Value,
}

fn list_sessions_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "include_dead": {
                "type": "boolean",
                "description": "Include historical dead sessions (default: false)."
            }
        }
    })
}

fn open_session_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "cwd": {
                "type": "string",
                "description": "Absolute path of the working directory."
            },
            "agent": {
                "type": "string",
                "enum": ["claude", "agy", "codex", "gemini", "opencode", "shell"],
                "description": "Agent to launch (default: claude)."
            },
            "label": {
                "type": "string",
                "description": "Optional visible tab label (defaults to folder name)."
            },
            "model": {
                "type": "string",
                "description": "Optional agent model."
            },
            "effort": {
                "type": "string",
                "enum": ["low", "medium", "high", "max"],
                "description": "Optional reasoning effort level."
            },
            "account": {
                "type": "string",
                "description": "Optional account alias (e.g. main)."
            },
            "danger": {
                "type": "boolean",
                "description": "Enable bypass-permissions mode if supported by the agent."
            },
            "prompt": {
                "type": "string",
                "description": "Optional initial message sent once the session starts."
            },
            "launched_by": {
                "type": "string",
                "description": "Origin tag marking who launched the session (defaults to COMANDOS_AI_CONTROLLER or 'ai' so tabs clearly distinguish AI-launched sessions from user-launched ones)."
            }
        },
        "required": ["cwd"]
    })
}

fn send_to_session_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "session": {
                "type": "string",
                "description": "ComandOS tmux session name (e.g. term-r12345)."
            },
            "pane": {
                "type": "string",
                "description": "Optional pane ID (e.g. %42)."
            },
            "text": {
                "type": "string",
                "description": "Text or command to send."
            },
            "paste_only": {
                "type": "boolean",
                "description": "If true, uses /paste without pressing Enter (default: false)."
            }
        },
        "required": ["session", "text"]
    })
}

fn read_session_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "session": {
                "type": "string",
                "description": "ComandOS tmux session name."
            },
            "pane": {
                "type": "string",
                "description": "Optional pane ID (e.g. %42)."
            },
            "lines": {
                "type": "integer",
                "minimum": 10,
                "maximum": 200,
                "description": "Recent lines to capture (default: 80)."
            }
        },
        "required": ["session"]
    })
}

fn focus_session_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "session": {
                "type": "string",
                "description": "ComandOS tmux session name to focus."
            },
            "pane": {
                "type": "string",
                "description": "Optional pane ID (e.g. %42)."
            }
        },
        "required": ["session"]
    })
}

fn close_tab_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "session": {
                "type": "string",
                "description": "ComandOS tmux session name whose tab should be closed."
            },
            "ephemeral": {
                "type": "boolean",
                "description": "Optional hint when closing a temporary/ephemeral tab (default: false)."
            }
        },
        "required": ["session"]
    })
}

fn send_key_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "session": {
                "type": "string",
                "description": "ComandOS tmux session name."
            },
            "pane": {
                "type": "string",
                "description": "Optional pane ID (e.g. %42)."
            },
            "key": {
                "type": "string",
                "enum": ALLOWED_KEYS,
                "description": "Key to send to the session pane."
            }
        },
        "required": ["session", "key"]
    })
}

fn query_previous_session_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "handoff_id": {
                "type": "string",
                "description": "Handoff ID (without the .md extension)."
            },
            "question": {
                "type": "string",
                "description": "Question or keywords to search in the previous session."
            },
            "max_turns": {
                "type": "integer",
                "minimum": 1,
                "maximum": 10,
                "description": "Maximum matching turns to return (default: 6)."
            }
        },
        "required": ["handoff_id", "question"]
    })
}

const ACTIONS: &[ActionSpec] = &[
    ActionSpec {
        name: "list_sessions",
        aliases: &["listar_sesiones"],
        category: Category::Sessions,
        safety: Safety::ReadOnly,
        title: "List ComandOS sessions",
        summary: "list visible tabs & live agents",
        description: "Lists tabs visible in the ComandOS tab bar and sessions with live agents (session, label, pane, agent, status, cwd).",
        compact_sig: "list_sessions(include_dead?)",
        keywords: &[
            "list", "listar", "ver", "mostrar", "sessions", "sesiones", "sesion", "tabs",
            "pestanas", "pestana", "agentes", "agents", "activas", "estado", "status", "tmux",
        ],
        http_routes: &[
            HttpRoute { method: "GET", path: "/tabs" },
            HttpRoute { method: "GET", path: "/state" },
        ],
        input_schema: list_sessions_schema,
    },
    ActionSpec {
        name: "open_session",
        aliases: &["abrir_sesion", "lanzar_sesion", "launch_session"],
        category: Category::Sessions,
        safety: Safety::Mutating,
        title: "Open visible session in ComandOS",
        summary: "launch visible session/tab (claude|agy|codex|gemini|opencode|shell)",
        description: "Creates a new session in ComandOS via POST /session-new (automatically registered in Web, Desktop and Mobile tab bars) with working directory cwd, optional agent (claude, agy, codex, gemini, opencode, shell) and optional initial prompt.",
        compact_sig: "open_session(cwd, agent?, label?, model?, effort?, prompt?)",
        keywords: &[
            "open", "abrir", "abre", "abro", "lanza", "lanzo", "lanzar", "launch", "spawn",
            "start", "iniciar", "inicia", "crear", "crea", "create", "nueva", "nuevo", "new",
            "session", "sesion", "tab", "pestana", "agente", "agent", "terminal", "claude", "agy",
            "codex", "gemini", "opencode", "shell",
        ],
        http_routes: &[
            HttpRoute { method: "POST", path: "/session-new" },
            HttpRoute { method: "POST", path: "/send" },
        ],
        input_schema: open_session_schema,
    },
    ActionSpec {
        name: "send_to_session",
        aliases: &["enviar_a_sesion"],
        category: Category::Input,
        safety: Safety::Mutating,
        title: "Send message or command to a ComandOS session",
        summary: "send command/text to a session (or paste_only)",
        description: "Sends text and Enter (or pastes text only when paste_only=true) to an existing ComandOS session/pane.",
        compact_sig: "send_to_session(session, text, pane?, paste_only?)",
        keywords: &[
            "send", "enviar", "envia", "mandar", "manda", "escribir", "write", "type", "paste",
            "pegar", "prompt", "mensaje", "message", "comando", "command", "session", "sesion",
            "pane", "panel",
        ],
        http_routes: &[
            HttpRoute { method: "POST", path: "/send" },
            HttpRoute { method: "POST", path: "/paste" },
        ],
        input_schema: send_to_session_schema,
    },
    ActionSpec {
        name: "read_session",
        aliases: &["leer_sesion"],
        category: Category::Sessions,
        safety: Safety::ReadOnly,
        title: "Read status and recent output of a ComandOS session",
        summary: "read recent pane output & status (bounded <=6 KB)",
        description: "Reads the live status and recent visible lines of a ComandOS session/pane (bounded to <=6 KB to protect context tokens).",
        compact_sig: "read_session(session, pane?, lines?)",
        keywords: &[
            "read", "leer", "lee", "ver", "revisar", "inspeccionar", "inspect", "capture",
            "capturar", "output", "salida", "pantalla", "screen", "log", "logs", "session",
            "sesion", "pane", "panel", "status", "estado",
        ],
        http_routes: &[HttpRoute { method: "GET", path: "/state" }],
        input_schema: read_session_schema,
    },
    ActionSpec {
        name: "focus_session",
        aliases: &["enfocar_sesion"],
        category: Category::Tabs,
        safety: Safety::Mutating,
        title: "Focus a ComandOS session or tab",
        summary: "focus/switch to a session tab",
        description: "Switches focus in ComandOS to the given session (and optional pane) via POST /focus.",
        compact_sig: "focus_session(session, pane?)",
        keywords: &[
            "focus", "enfocar", "enfoca", "cambiar", "cambia", "switch", "ir", "activar",
            "seleccionar", "select", "session", "sesion", "tab", "pestana", "pane", "panel",
        ],
        http_routes: &[HttpRoute { method: "POST", path: "/focus" }],
        input_schema: focus_session_schema,
    },
    ActionSpec {
        name: "close_tab",
        aliases: &["cerrar_pestana"],
        category: Category::Tabs,
        safety: Safety::Mutating,
        title: "Close a ComandOS tab",
        summary: "close tab in tab bar (keeps tmux session)",
        description: "Removes a tab from the ComandOS tab bar registry via POST /tab-close without killing the underlying tmux session.",
        compact_sig: "close_tab(session, ephemeral?)",
        keywords: &[
            "close", "cerrar", "cierra", "quitar", "ocultar", "hide", "remove", "tab", "pestana",
            "session", "sesion",
        ],
        http_routes: &[HttpRoute { method: "POST", path: "/tab-close" }],
        input_schema: close_tab_schema,
    },
    ActionSpec {
        name: "send_key",
        aliases: &["enviar_tecla"],
        category: Category::Input,
        safety: Safety::Mutating,
        title: "Send a control/navigation key to a ComandOS session",
        summary: "press key (Enter|Escape|Space|Up|Down|Left|Right|Tab|y|n|1..9)",
        description: "Sends a single allowed key (Enter, Escape, Space, Up, Down, Left, Right, Tab, y, n, 1..9) to a ComandOS session/pane via POST /key.",
        compact_sig: "send_key(session, key, pane?)",
        keywords: &[
            "key", "tecla", "press", "presionar", "pulsar", "send", "enviar", "enter", "escape",
            "esc", "tab", "space", "espacio", "arrow", "flecha", "confirmar", "aprobar", "cancelar",
            "session", "sesion", "pane",
        ],
        http_routes: &[HttpRoute { method: "POST", path: "/key" }],
        input_schema: send_key_schema,
    },
    ActionSpec {
        name: "query_previous_session",
        aliases: &["consultar_sesion_anterior"],
        category: Category::Handoff,
        safety: Safety::ReadOnly,
        title: "Query previous session (handoff)",
        summary: "search prior handoff transcript (<=4.8 KB)",
        description: "Searches and extracts verified excerpts (<=4.8 KB / ~1.2k tokens) from a previous session transcript by handoff_id without loading the full JSONL into context. Includes post-match revision turns to avoid stale data.",
        compact_sig: "query_previous_session(handoff_id, question, max_turns?)",
        keywords: &[
            "query", "consultar", "buscar", "search", "previous", "anterior", "previa", "handoff",
            "transcript", "historial", "history", "session", "sesion", "contexto",
        ],
        http_routes: &[],
        input_schema: query_previous_session_schema,
    },
];

pub fn actions() -> &'static [ActionSpec] {
    ACTIONS
}

pub fn find_action(name_or_alias: &str) -> Option<&'static ActionSpec> {
    let needle = name_or_alias.trim();
    if needle.is_empty() {
        return None;
    }
    ACTIONS.iter().find(|a| {
        a.name.eq_ignore_ascii_case(needle)
            || a.aliases.iter().any(|al| al.eq_ignore_ascii_case(needle))
    })
}

pub fn is_allowed_key(key: &str) -> bool {
    ALLOWED_KEYS.contains(&key)
}

/// Compact instructions header injected in MCP `initialize.instructions` (Layer 0).
/// Kept ultra-lean (~540 bytes / ~135 tokens) so it fits alongside external MCP servers
/// inside the 2000-byte instructions budget while enabling 1-step built-in calls.
pub fn compact_instructions(search_tool: &str, call_tool: &str) -> String {
    let mut out = format!(
        "ComandOS built-in (server=\"{SERVER_NAME}\", call via {call_tool} directly):"
    );
    for a in ACTIONS {
        out.push_str("\n- ");
        out.push_str(a.compact_sig);
    }
    out.push_str(&format!(
        "\nSchema: resource {RESOURCE_INDEX_URI} (or {RESOURCE_ACTION_TEMPLATE}), {search_tool}(server=\"{SERVER_NAME}\", query=\"\"), or `comandos schema`."
    ));
    out
}

/// Compact human/agent readable summary for `comandos schema` and `GET /api/schema?compact=1`.
pub fn compact_text() -> String {
    let mut out = format!("ComandOS Schema v{SCHEMA_VERSION} (server=\"{SERVER_NAME}\")\n");
    out.push_str("Invoke via MCP: call_tool(server=\"comandos\", tool=\"<name>\", arguments={...})\n");
    out.push_str("Inspect full JSON Schema: `comandos schema <action> --json` or resource `comandos://schema/<action>`\n\nActions:");
    for a in ACTIONS {
        out.push_str(&format!("\n- {} — {}", a.compact_sig, a.summary));
        if !a.aliases.is_empty() {
            out.push_str(&format!(" [aliases: {}]", a.aliases.join(", ")));
        }
    }
    out
}

/// MCP tool representation used by `Hub::builtin_tools()` and `search_tools`.
pub fn to_mcp_tool(a: &ActionSpec) -> Value {
    json!({
        "name": a.name,
        "title": a.title,
        "description": a.description,
        "inputSchema": (a.input_schema)(),
    })
}

pub fn mcp_tools() -> Vec<Value> {
    ACTIONS.iter().map(to_mcp_tool).collect()
}

/// Canonical JSON representation of a single action.
pub fn action_json(a: &ActionSpec) -> Value {
    json!({
        "schema_version": SCHEMA_VERSION,
        "server": SERVER_NAME,
        "uri": format!("{RESOURCE_ACTION_PREFIX}{}", a.name),
        "name": a.name,
        "aliases": a.aliases,
        "category": a.category,
        "safety": a.safety,
        "title": a.title,
        "summary": a.summary,
        "description": a.description,
        "compact_sig": a.compact_sig,
        "keywords": a.keywords,
        "http_routes": a.http_routes,
        "inputSchema": (a.input_schema)(),
    })
}

/// Canonical JSON representation of the full ComandOS schema.
pub fn index_json() -> Value {
    let actions: Vec<Value> = ACTIONS.iter().map(action_json).collect();
    json!({
        "schema_version": SCHEMA_VERSION,
        "server": SERVER_NAME,
        "uri": RESOURCE_INDEX_URI,
        "action_uri_template": RESOURCE_ACTION_TEMPLATE,
        "total": actions.len(),
        "actions": actions,
    })
}

/// MCP `resources/list` payload.
pub fn mcp_resources() -> Value {
    let mut list = vec![json!({
        "uri": RESOURCE_INDEX_URI,
        "name": "comandos-schema",
        "title": "ComandOS canonical action schema",
        "description": "Full JSON Schema index of all built-in ComandOS actions (sessions, tabs, input, handoffs).",
        "mimeType": "application/json",
    })];
    for a in ACTIONS {
        list.push(json!({
            "uri": format!("{RESOURCE_ACTION_PREFIX}{}", a.name),
            "name": format!("comandos-schema-{}", a.name),
            "title": a.title,
            "description": format!("{} — {}", a.compact_sig, a.summary),
            "mimeType": "application/json",
        }));
    }
    Value::Array(list)
}

/// MCP `resources/templates/list` payload.
pub fn mcp_resource_templates() -> Value {
    json!([
        {
            "uriTemplate": RESOURCE_ACTION_TEMPLATE,
            "name": "comandos-action-schema",
            "title": "ComandOS action JSON Schema",
            "description": "Read the full JSON Schema, aliases, HTTP routes, and parameters for one ComandOS action.",
            "mimeType": "application/json",
        }
    ])
}

/// Resolves an MCP `resources/read` URI strictly against the canonical schema.
/// Rejects unknown URIs, empty action names, and path traversal attempts.
pub fn read_resource(uri: &str) -> Option<Value> {
    let trimmed = uri.trim();
    if trimmed == RESOURCE_INDEX_URI {
        return Some(json!({
            "uri": RESOURCE_INDEX_URI,
            "mimeType": "application/json",
            "text": index_json().to_string(),
        }));
    }
    let rest = trimmed.strip_prefix(RESOURCE_ACTION_PREFIX)?;
    if rest.is_empty() || rest.contains('/') || rest.contains('\\') || rest.contains("..") {
        return None;
    }
    let action = find_action(rest)?;
    Some(json!({
        "uri": format!("{RESOURCE_ACTION_PREFIX}{}", action.name),
        "mimeType": "application/json",
        "text": action_json(action).to_string(),
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn unique_names_and_aliases() {
        let mut seen = HashSet::new();
        for a in actions() {
            assert!(seen.insert(a.name), "duplicate action name {}", a.name);
            for al in a.aliases {
                assert!(seen.insert(*al), "duplicate alias {al}");
            }
            assert!(!a.keywords.is_empty(), "missing keywords on {}", a.name);
            assert!(a.compact_sig.starts_with(a.name), "sig must start with name: {}", a.compact_sig);
            let schema = (a.input_schema)();
            assert_eq!(schema["type"], "object", "inputSchema must be object for {}", a.name);
        }
    }

    #[test]
    fn find_action_resolves_canonical_and_aliases() {
        assert_eq!(find_action("open_session").map(|a| a.name), Some("open_session"));
        assert_eq!(find_action("abrir_sesion").map(|a| a.name), Some("open_session"));
        assert_eq!(find_action("  LANZAR_SESION ").map(|a| a.name), Some("open_session"));
        assert_eq!(find_action("cerrar_pestana").map(|a| a.name), Some("close_tab"));
        assert_eq!(find_action("enfocar_sesion").map(|a| a.name), Some("focus_session"));
        assert_eq!(find_action("enviar_tecla").map(|a| a.name), Some("send_key"));
        assert!(find_action("").is_none());
        assert!(find_action("nonexistent").is_none());
    }

    #[test]
    fn read_resource_handles_valid_and_invalid_uris() {
        let idx = read_resource("comandos://schema").expect("index");
        assert_eq!(idx["uri"], "comandos://schema");
        let parsed: Value = serde_json::from_str(idx["text"].as_str().unwrap()).unwrap();
        assert_eq!(parsed["total"], actions().len());

        let one = read_resource("comandos://schema/open_session").expect("action");
        assert_eq!(one["uri"], "comandos://schema/open_session");

        let by_alias = read_resource("comandos://schema/abrir_sesion").expect("alias");
        assert_eq!(by_alias["uri"], "comandos://schema/open_session");

        assert!(read_resource("").is_none());
        assert!(read_resource("comandos://schema/").is_none());
        assert!(read_resource("comandos://schema/../etc/passwd").is_none());
        assert!(read_resource("comandos://schema/open_session/extra").is_none());
        assert!(read_resource("file:///etc/passwd").is_none());
        assert!(read_resource("comandos://schema/unknown").is_none());
    }

    #[test]
    fn compact_instructions_stays_lean() {
        let text = compact_instructions("search_tools", "call_tool");
        assert!(text.contains("open_session("));
        assert!(text.contains("comandos://schema"));
        assert!(text.len() < 1400, "compact_instructions too large: {} bytes", text.len());
    }
}
