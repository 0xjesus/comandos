//! Posición de la pila: la aritmética de `reposition` y `_sync_clear_all`, el
//! ancla del arrastre (`_on_configure`, `_release`) y `notifyd-pos.json`
//! (`_anchor_load`, `_anchor_save`).
use crate::markup::py_strip;
use crate::stack::{MARGIN, TOP, WIDTH};
use serde_json::Value;
use std::io;
use std::path::Path;

/// Separación vertical entre popups de la pila.
pub const GAP: i64 = 10;
/// Distancia desde el borde superior en modo centrado (`tc`, debajo de la barra
/// superior de Ubuntu/GNOME, donde salen las notificaciones nativas de Telegram).
pub const TOP_CENTER: i64 = 40;
/// Altura mínima que se reserva para «Cerrar todas».
pub const CLEAR_ALL_MIN_HEIGHT: i64 = 38;
/// Segundos tras un arrastre en los que un `configure` cuenta como del usuario.
pub const DRAG_WINDOW_SECS: f64 = 6.0;
/// Reasientos máximos por ventana cuando el gestor la recoloca.
pub const MAX_FIXES: u32 = 5;

/// Geometría del monitor (`mon.get_geometry()`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Geometry {
    pub x: i64,
    pub y: i64,
    pub width: i64,
    pub height: i64,
}

/// Resultado de `reposition`: dónde va cada popup y desde dónde sigue la pila
/// (`x`, `y`, `up` que recibe `_sync_clear_all`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Layout {
    pub positions: Vec<(i64, i64)>,
    pub end: (i64, i64),
    pub up: bool,
}

/// La parte aritmética de `reposition()`. `mode` es `notif_pos` de `/prefs`
/// (`tl`, `tc`, `tr`, `bl`, `br`; cualquier otra cosa es «libre»), `anchor` el
/// último arrastre y `heights` la altura asignada de cada popup, en orden.
pub fn layout(
    geo: Geometry,
    mode: Option<&str>,
    anchor: Option<(i64, i64)>,
    heights: &[i64],
) -> Layout {
    let width = i64::from(WIDTH);
    let preset = mode.filter(|m| matches!(*m, "tl" | "tc" | "tr" | "bl" | "br"));
    let mut up = false;
    let (x, mut y) = match (preset, anchor) {
        (Some("tc"), _) => (
            geo.x + ((geo.width - width) / 2).max(MARGIN),
            geo.y + TOP_CENTER,
        ),
        (Some(m), _) => {
            let x = if m.ends_with('l') {
                geo.x + MARGIN
            } else {
                geo.x + geo.width - width - MARGIN
            };
            let y = if m.starts_with('t') {
                geo.y + TOP
            } else {
                up = true;
                // borde inferior EXACTO; el bucle resta cada altura
                geo.y + geo.height - MARGIN
            };
            (x, y)
        }
        // «Libre»: la pila nace donde el usuario dejó el último arrastre.
        (None, Some((ax, ay))) => (
            geo.x.max(ax.min(geo.x + geo.width - width - 4)),
            geo.y.max(ay.min(geo.y + geo.height - 120)),
        ),
        (None, None) => (geo.x + geo.width - width - MARGIN, geo.y + TOP),
    };
    let mut positions = Vec::with_capacity(heights.len());
    for &h in heights {
        if up {
            y -= h;
        }
        positions.push((x, y));
        y = if up { y - GAP } else { y + h + GAP };
    }
    Layout {
        positions,
        end: (x, y),
        up,
    }
}

/// Variación de [`layout`] que respeta el ancho real de cada popup (`(w, h)`),
/// evitando que popups anchos (420 px de aprobaciones/espera/límite) sobresalgan
/// o se corten por los bordes derecho, izquierdo, superior o inferior del monitor.
pub fn layout_sized(
    geo: Geometry,
    mode: Option<&str>,
    anchor: Option<(i64, i64)>,
    sizes: &[(i64, i64)],
) -> Layout {
    let default_w = i64::from(WIDTH);
    let preset = mode.filter(|m| matches!(*m, "tl" | "tc" | "tr" | "bl" | "br"));
    let mut up = false;
    let x_for = |w: i64| -> i64 {
        let min_x = geo.x + MARGIN;
        let max_x = (geo.x + geo.width - w - MARGIN).max(min_x);
        match (preset, anchor) {
            (Some("tc"), _) => (geo.x + (geo.width - w) / 2).clamp(min_x, max_x),
            (Some(m), _) if m.ends_with('l') => min_x,
            (Some(_), _) => max_x,
            (None, Some((ax, _))) => ax.clamp(geo.x + 4, (geo.x + geo.width - w - 4).max(geo.x + 4)),
            (None, None) => max_x,
        }
    };
    let mut y = match (preset, anchor) {
        (Some("tc"), _) => geo.y + TOP_CENTER,
        (Some(m), _) => {
            if m.starts_with('t') {
                geo.y + TOP
            } else {
                up = true;
                geo.y + geo.height - MARGIN
            }
        }
        (None, Some((_, ay))) => geo.y.max(ay.min(geo.y + geo.height - 120)),
        (None, None) => geo.y + TOP,
    };
    let mut positions = Vec::with_capacity(sizes.len());
    let mut end_x = x_for(default_w);
    let min_y = geo.y + TOP;
    for &(raw_w, raw_h) in sizes {
        let w = raw_w.max(default_w);
        let h = raw_h.max(1);
        let x = x_for(w);
        end_x = x;
        if up {
            y -= h;
        }
        let max_y = (geo.y + geo.height - h - MARGIN).max(min_y);
        let clamped_y = y.clamp(min_y, max_y);
        positions.push((x, clamped_y));
        y = if up { clamped_y - GAP } else { clamped_y + h + GAP };
    }
    Layout {
        positions,
        end: (end_x, y),
        up,
    }
}

/// `_sync_clear_all`: la pastilla, pegada al final de la pila (arriba si crece
/// hacia arriba). `height` es su altura asignada (mínimo 38).
pub fn clear_all_position(end: (i64, i64), up: bool, height: i64) -> (i64, i64) {
    let h = height.max(CLEAR_ALL_MIN_HEIGHT);
    (end.0, if up { end.1 - h } else { end.1 })
}

/// Nueva ancla tras un arrastre: la posición de la ventana menos su desplazamiento
/// en la pila (alturas de las de arriba + 10 cada una).
pub fn anchor_from(position: (i64, i64), heights_above: &[i64]) -> (i64, i64) {
    let offset: i64 = heights_above.iter().map(|h| h + GAP).sum();
    (position.0, position.1 - offset)
}

/// Qué hacer con un `configure-event` (`_on_configure`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Configure {
    /// Nada que hacer.
    Ignore,
    /// El gestor movió la ventana (mapa inicial, restack): re-asentar en 60 ms.
    Reassert,
    /// Arrastre del usuario: nueva ancla desde esta posición, guardarla y re-asentar.
    Anchor,
}

/// `_on_configure`: `want` es donde la pusimos, `dragging` si hay arrastre en
/// curso, `since_drag` segundos desde el último movimiento de arrastre
/// (`None` si nunca), `event` la posición del evento y `fixes` los reasientos ya hechos.
pub fn on_configure(
    want: Option<(i64, i64)>,
    dragging: bool,
    since_drag: Option<f64>,
    event: (i64, i64),
    fixes: u32,
) -> Configure {
    let Some(want) = want else {
        return Configure::Ignore;
    };
    if dragging {
        return Configure::Ignore;
    }
    let moved = (event.0 - want.0).abs() > 2 || (event.1 - want.1).abs() > 2;
    if since_drag.is_none_or(|s| s > DRAG_WINDOW_SECS) {
        if moved && fixes < MAX_FIXES {
            return Configure::Reassert;
        }
        return Configure::Ignore;
    }
    if moved {
        Configure::Anchor
    } else {
        Configure::Ignore
    }
}

/// `int(valor)` de Python para lo que guarda `notifyd-pos.json`: enteros,
/// flotantes finitos (truncados), booleanos y cadenas decimales ASCII.
fn py_int(value: &Value) -> Option<i64> {
    match value {
        Value::Bool(b) => Some(i64::from(*b)),
        Value::Number(n) => n
            .as_i64()
            .or_else(|| n.as_u64().map(|_| i64::MAX))
            .or_else(|| {
                n.as_f64()
                    .filter(|f| f.is_finite())
                    .map(|f| f.trunc().clamp(i64::MIN as f64, i64::MAX as f64) as i64)
            }),
        Value::String(s) => py_int_str(s),
        _ => None,
    }
}

/// `int(cadena)`: espacios a los lados, signo y guiones bajos entre dígitos.
fn py_int_str(text: &str) -> Option<i64> {
    let text = py_strip(text);
    let (negative, digits) = match text.as_bytes().first() {
        Some(b'-') => (true, text.get(1..)?),
        Some(b'+') => (false, text.get(1..)?),
        _ => (false, text),
    };
    if digits.is_empty()
        || digits.starts_with('_')
        || digits.ends_with('_')
        || digits.contains("__")
        || !digits.bytes().all(|b| b.is_ascii_digit() || b == b'_')
    {
        return None;
    }
    let mut value: i64 = 0;
    for b in digits.bytes().filter(u8::is_ascii_digit) {
        value = value.saturating_mul(10).saturating_add(i64::from(b - b'0'));
    }
    Some(if negative { -value } else { value })
}

/// `_anchor_load()`: `(int(d["x"]), int(d["y"]))` o `None` ante cualquier fallo.
pub fn load_anchor(path: &Path) -> Option<(i64, i64)> {
    let raw = std::fs::read(path).ok()?;
    let value = comandos_core::json::workspace_loads_bytes(&raw)?;
    let object = value.as_object()?;
    Some((py_int(object.get("x")?)?, py_int(object.get("y")?)?))
}

/// `_anchor_save(x, y)`: `{"x": x, "y": y}` en `<ruta>.tmp` y `rename`.
/// Se llama fuera del hilo de GTK.
pub fn save_anchor(path: &Path, anchor: (i64, i64)) -> io::Result<()> {
    let mut tmp = path.as_os_str().to_owned();
    tmp.push(".tmp");
    let tmp = std::path::PathBuf::from(tmp);
    std::fs::write(
        &tmp,
        format!("{{\"x\": {}, \"y\": {}}}", anchor.0, anchor.1),
    )?;
    std::fs::rename(&tmp, path)
}

/// Un solo hilo escribe `notifyd-pos.json`: nunca dos `.tmp` a la vez. Si
/// llegan varias posiciones seguidas (un arrastre), se guarda la última.
pub struct AnchorWriter {
    tx: std::sync::mpsc::Sender<(i64, i64)>,
}

impl AnchorWriter {
    /// Arranca el hilo escritor; `None` si no se pudo crear.
    pub fn spawn(path: std::path::PathBuf) -> Option<AnchorWriter> {
        let (tx, rx) = std::sync::mpsc::channel::<(i64, i64)>();
        std::thread::Builder::new()
            .name("notifyd-anchor".into())
            .spawn(move || {
                while let Ok(mut anchor) = rx.recv() {
                    for later in rx.try_iter() {
                        anchor = later;
                    }
                    // Como el `except: pass` del Python: si no se puede guardar, sigue en memoria.
                    let _ = save_anchor(&path, anchor);
                }
            })
            .ok()?;
        Some(AnchorWriter { tx })
    }

    /// Encola la posición (no bloquea).
    pub fn store(&self, anchor: (i64, i64)) {
        let _ = self.tx.send(anchor);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn layout_sized_keeps_wide_approval_popups_inside_monitor_bounds() {
        let geo = Geometry {
            x: 0,
            y: 0,
            width: 1920,
            height: 1080,
        };
        let plan = layout_sized(geo, Some("br"), None, &[(420, 360), (420, 220)]);
        for (&(x, y), &(w, h)) in plan.positions.iter().zip(&[(420i64, 360i64), (420, 220)]) {
            assert!(x >= MARGIN, "left clipped: x={x}");
            assert!(x + w <= geo.width - MARGIN, "right clipped: x={x}, w={w}");
            assert!(y >= TOP, "top clipped: y={y}");
            assert!(y + h <= geo.height - MARGIN, "bottom clipped: y={y}, h={h}");
        }
    }
}
