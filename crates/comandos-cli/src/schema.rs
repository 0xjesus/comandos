//! `comandos schema`: prints the canonical ComandOS action schema (compact or JSON).
use comandos_core::schema;

const USAGE: &str = "\
uso: comandos schema [<action>] [--json] [--compact] [--help]

Muestra el schema canónico de acciones integradas de ComandOS (server=\"comandos\"):
  comandos schema                Resumen compacto de todas las acciones
  comandos schema --json         Índice completo en JSON Schema
  comandos schema <action>       Detalle de una acción (acepta alias ES/EN)
  comandos schema <action> --json  JSON Schema completo de una acción";

pub fn render(args: &[String]) -> Result<String, (i32, String)> {
    let mut as_json = false;
    let mut as_compact = false;
    let mut action_arg: Option<&str> = None;

    for arg in args {
        match arg.as_str() {
            "-h" | "--help" => return Ok(USAGE.to_owned()),
            "--json" => as_json = true,
            "--compact" => as_compact = true,
            flag if flag.starts_with('-') => {
                return Err((2, format!("comandos schema: flag desconocido: {flag}\n{USAGE}")));
            }
            positional => {
                if action_arg.is_some() {
                    return Err((
                        2,
                        format!("comandos schema: argumento extra inesperado: {positional}\n{USAGE}"),
                    ));
                }
                action_arg = Some(positional);
            }
        }
    }

    if let Some(name) = action_arg {
        let Some(action) = schema::find_action(name) else {
            let available = schema::actions()
                .iter()
                .map(|a| a.name)
                .collect::<Vec<_>>()
                .join(", ");
            return Err((
                2,
                format!("comandos schema: acción desconocida '{name}'. Disponibles: {available}"),
            ));
        };
        if as_json {
            return serde_json::to_string_pretty(&schema::action_json(action))
                .map_err(|e| (1, format!("comandos schema: error serializando JSON: {e}")));
        }
        let routes = if action.http_routes.is_empty() {
            "(local)".to_owned()
        } else {
            action
                .http_routes
                .iter()
                .map(|r| format!("{} {}", r.method, r.path))
                .collect::<Vec<_>>()
                .join(", ")
        };
        let input_schema = serde_json::to_string_pretty(&(action.input_schema)())
            .unwrap_or_else(|_| "{}".to_owned());
        return Ok(format!(
            "{}\n{}\nMCP: call_tool(server=\"{}\", tool=\"{}\", arguments={{...}})\nResource: {}{}\nAliases: {}\nHTTP: {}\ninputSchema:\n{}",
            action.compact_sig,
            action.description,
            schema::SERVER_NAME,
            action.name,
            schema::RESOURCE_ACTION_PREFIX,
            action.name,
            action.aliases.join(", "),
            routes,
            input_schema,
        ));
    }

    if as_json && !as_compact {
        return serde_json::to_string_pretty(&schema::index_json())
            .map_err(|e| (1, format!("comandos schema: error serializando JSON: {e}")));
    }
    Ok(schema::compact_text())
}

pub fn main(args: &[String]) -> i32 {
    match render(args) {
        Ok(out) => {
            println!("{out}");
            0
        }
        Err((code, msg)) => {
            eprintln!("{msg}");
            code
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(items: &[&str]) -> Vec<String> {
        items.iter().map(|v| (*v).to_owned()).collect()
    }

    #[test]
    fn renders_compact_index_and_json() {
        let compact = render(&[]).unwrap();
        assert!(compact.contains("open_session("));
        assert!(compact.contains("comandos://schema"));

        let json_out = render(&s(&["--json"])).unwrap();
        let doc: serde_json::Value = serde_json::from_str(&json_out).unwrap();
        assert_eq!(doc["total"], schema::actions().len());
    }

    #[test]
    fn resolves_action_and_spanish_alias() {
        let out = render(&s(&["abrir_sesion", "--json"])).unwrap();
        let doc: serde_json::Value = serde_json::from_str(&out).unwrap();
        assert_eq!(doc["name"], "open_session");

        let human = render(&s(&["send_key"])).unwrap();
        assert!(human.contains("POST /key"));
    }

    #[test]
    fn rejects_unknown_action_or_flag() {
        let (code, msg) = render(&s(&["no_existe"])).unwrap_err();
        assert_eq!(code, 2);
        assert!(msg.contains("acción desconocida"));

        let (code, _) = render(&s(&["--nope"])).unwrap_err();
        assert_eq!(code, 2);
    }
}
