//! Writes a `/chat/transcript` answer with every kind of markdown and an open
//! question, to look at how the chat draws them (`comandos-app` `chat_shot`, the
//! web chat with a stubbed fetch, the phone's tests).
//! chat_fixture <out.json>
use comandos_core::chat_markdown::to_html;
use serde_json::json;

const REPLY: &str = r#"## Listo: el despliegue quedó en producción

Subí la versión **2.4.7** y revisé que el sitio responda. Lo importante:

1. El *build* pasó en 3 min 12 s.
2. Las migraciones corrieron sin errores:
   - `users` agregó la columna `last_seen`.
   - `orders` cambió su índice.
3. El caché quedó limpio.

### Qué cambió

| Archivo | Cambio | Líneas |
|---|---|---:|
| `src/api/pagos.ts` | Reintento con espera | +42 |
| `src/web/carrito.vue` | Botón deshabilitado al pagar | +8 |
| `migrations/0042.sql` | Índice compuesto | +3 |

```ts
export async function pagar(orden: Orden): Promise<Recibo> {
  const r = await api.post("/pagos", { id: orden.id, total: orden.total });
  if (!r.ok) throw new Error(`Pago rechazado: ${r.status}`);
  return r.json();
}
```

> Ojo: el webhook de Stripe tarda hasta 30 s en llegar; no lo marques como fallido antes.

- [x] Pruebas en verde (418)
- [ ] Avisarle al equipo

Más detalle en [el tablero de despliegues](https://example.com/deploys) y en `docs/deploy.md`.

---

¿Sigo con la limpieza de las ramas viejas?"#;

fn bubble(role: &str, text: &str) -> String {
    const COPY: &str = "<button type=\"button\" class=\"cv-act\" data-cv-act=\"copy\" aria-label=\"Copiar\"></button>";
    match role {
        "a" => format!(
            "<div class=\"cv-ai\"><div class=\"cv-body\">{}</div><div class=\"cv-acts\" contenteditable=\"false\">{COPY}<button type=\"button\" class=\"cv-act\" data-cv-act=\"edit\" aria-label=\"Editar para copiar\"></button><button type=\"button\" class=\"cv-act\" data-cv-act=\"done\" aria-label=\"Listo\"></button><button type=\"button\" class=\"cv-act\" data-cv-act=\"undo\" aria-label=\"Deshacer cambios\"></button></div></div>",
            to_html(text)
        ),
        _ => format!("<div class=\"cv-me\"><div class=\"cv-body\">{}</div><div class=\"cv-acts\">{COPY}</div></div>", to_html(text)),
    }
}

fn main() {
    let out = std::env::args().nth(1).expect("chat_fixture <out.json>");
    let me = "Sube la versión nueva y dime qué cambió, porfa";
    let doc = json!({
        "ok": true, "agent": "claude", "pane": "%1", "token": "fixture", "age": 1,
        "messages": [
            {"r": "u", "t": me, "h": bubble("u", me)},
            {"r": "t", "t": "Bash", "h": "<div class=\"cv-tool\"><span>Bash · npm run build</span><span>Bash · npm run migrate</span></div>"},
            {"r": "a", "t": REPLY, "h": bubble("a", REPLY)},
        ],
        "ask": {
            "question": "¿Borro las 14 ramas que ya están fusionadas en main?",
            "detail": [],
            "tabs": [],
            "multi": false,
            "sig": "fixture",
            "opened": false,
            "across": false,
            "panel": [],
            "options": [
                {"key": "1", "label": "Sí, bórralas", "desc": ["Las locales y las de origin."], "on": true, "checked": null, "kind": "option"},
                {"key": "2", "label": "Sí, y no vuelvas a preguntar en este proyecto", "desc": [], "on": false, "checked": null, "kind": "option"},
                {"key": "3", "label": "No, déjalas", "desc": [], "on": false, "checked": null, "kind": "option"},
                {"key": "4", "label": "", "desc": [], "on": false, "checked": null, "kind": "free"}
            ]
        }
    });
    std::fs::write(out, serde_json::to_string_pretty(&doc).unwrap()).unwrap();
}
