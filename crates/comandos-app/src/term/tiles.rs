//! "Losas": each tmux pane is painted as a tile behind its text. tmux draws
//! its borders in colors no program uses (set in config/tmux.conf), so the
//! panes are found on the very screen tmux sends: tiles never lag behind
//! the text and need no tmux query while the window resizes.

/// Visual presets for the native tmux terminal view (Linear default).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum TmuxStyle {
    #[default]
    Linear,
    Studio,
    Editorial,
    Bloques,
    Zen,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TmuxStyleSpec {
    pub line_scale: f64,
    pub padding_bonus: f64,
    pub corner_radius: f64,
    pub active_mix: f64,
    pub inactive_mix: f64,
    pub border_alpha_active: f64,
    pub border_alpha_inactive: f64,
    pub border_width: f64,
    pub focus_glow_alpha: f64,
    pub top_accent_px: f64,
    pub bottom_strip: bool,
    pub warm_surface: bool,
    pub soften_ansi: f64,
    pub prefer_beam_cursor: bool,
}

impl TmuxStyle {
    pub const ALL: [Self; 5] = [
        Self::Linear,
        Self::Studio,
        Self::Editorial,
        Self::Bloques,
        Self::Zen,
    ];

    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "studio" => Self::Studio,
            "editorial" => Self::Editorial,
            "bloques" => Self::Bloques,
            "zen" => Self::Zen,
            _ => Self::Linear,
        }
    }

    pub fn key(self) -> &'static str {
        match self {
            Self::Linear => "linear",
            Self::Studio => "studio",
            Self::Editorial => "editorial",
            Self::Bloques => "bloques",
            Self::Zen => "zen",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Linear => "Linear",
            Self::Studio => "Studio",
            Self::Editorial => "Editorial",
            Self::Bloques => "Bloques",
            Self::Zen => "Zen",
        }
    }

    pub fn description(self, english: bool) -> &'static str {
        match (self, english) {
            (Self::Linear, false) => "Tarjetas nitidas de 10px, resplandor sutil en el foco",
            (Self::Linear, true) => "Crisp 10px pane cards with subtle active focus glow",
            (Self::Studio, false) => "Respiro amplio, interlineado comodo y cursor barra",
            (Self::Studio, true) => "Generous padding, spacious line-height and bar cursor",
            (Self::Editorial, false) => "Carbon calido a juego con Lectura y filo superior",
            (Self::Editorial, true) => "Warm charcoal matching Lectura with top focus accent",
            (Self::Bloques, false) => "Marco estructurado con barra discreta al pie",
            (Self::Bloques, true) => "Structured frame with discreet bottom status strip",
            (Self::Zen, false) => "Superficie continua minimal sin bordes pesados",
            (Self::Zen, true) => "Minimal continuous surface with subtle tone shift",
        }
    }

    pub fn spec(self) -> TmuxStyleSpec {
        match self {
            Self::Linear => TmuxStyleSpec {
                line_scale: 1.26,
                padding_bonus: 2.0,
                corner_radius: 10.0,
                active_mix: 0.075,
                inactive_mix: 0.030,
                border_alpha_active: 0.62,
                border_alpha_inactive: 0.16,
                border_width: 1.0,
                focus_glow_alpha: 0.14,
                top_accent_px: 0.0,
                bottom_strip: false,
                warm_surface: false,
                soften_ansi: 0.0,
                prefer_beam_cursor: true,
            },
            Self::Studio => TmuxStyleSpec {
                line_scale: 1.36,
                padding_bonus: 5.0,
                corner_radius: 12.0,
                active_mix: 0.095,
                inactive_mix: 0.036,
                border_alpha_active: 0.56,
                border_alpha_inactive: 0.22,
                border_width: 1.0,
                focus_glow_alpha: 0.12,
                top_accent_px: 0.0,
                bottom_strip: false,
                warm_surface: false,
                soften_ansi: 0.0,
                prefer_beam_cursor: true,
            },
            Self::Editorial => TmuxStyleSpec {
                line_scale: 1.34,
                padding_bonus: 4.0,
                corner_radius: 8.0,
                active_mix: 0.085,
                inactive_mix: 0.028,
                border_alpha_active: 0.18,
                border_alpha_inactive: 0.10,
                border_width: 1.0,
                focus_glow_alpha: 0.0,
                top_accent_px: 2.0,
                bottom_strip: false,
                warm_surface: true,
                soften_ansi: 0.14,
                prefer_beam_cursor: true,
            },
            Self::Bloques => TmuxStyleSpec {
                line_scale: 1.26,
                padding_bonus: 2.0,
                corner_radius: 10.0,
                active_mix: 0.070,
                inactive_mix: 0.032,
                border_alpha_active: 0.36,
                border_alpha_inactive: 0.18,
                border_width: 1.0,
                focus_glow_alpha: 0.0,
                top_accent_px: 0.0,
                bottom_strip: true,
                warm_surface: false,
                soften_ansi: 0.0,
                prefer_beam_cursor: false,
            },
            Self::Zen => TmuxStyleSpec {
                line_scale: 1.24,
                padding_bonus: 1.0,
                corner_radius: 6.0,
                active_mix: 0.055,
                inactive_mix: 0.016,
                border_alpha_active: 0.0,
                border_alpha_inactive: 0.0,
                border_width: 0.0,
                focus_glow_alpha: 0.0,
                top_accent_px: 0.0,
                bottom_strip: false,
                warm_surface: false,
                soften_ansi: 0.0,
                prefer_beam_cursor: false,
            },
        }
    }

    /// Computes tile background RGB from theme `bg` and `fg`.
    pub fn tile_rgb(self, bg: [u8; 3], fg: [u8; 3], active: bool) -> [u8; 3] {
        let spec = self.spec();
        let amount = if active { spec.active_mix } else { spec.inactive_mix };
        let base = if spec.warm_surface && u16::from(bg[0]) + u16::from(bg[1]) + u16::from(bg[2]) < 160 {
            // Subtle warm charcoal shift on dark themes to pair with 1D Lectura.
            blend(bg, [0x1b, 0x1a, 0x1f], 0.55)
        } else {
            bg
        };
        blend(base, fg, amount)
    }

    /// Softens vivid ANSI foreground colors slightly in Editorial mode.
    pub fn adjust_fg(self, rgb: [u8; 3], fg: [u8; 3]) -> [u8; 3] {
        let factor = self.spec().soften_ansi;
        if factor <= 0.0 || rgb == fg {
            return rgb;
        }
        blend(rgb, fg, factor)
    }
}

fn blend([ar, ag, ab]: [u8; 3], [br, bg, bb]: [u8; 3], t: f64) -> [u8; 3] {
    let ch = |x: u8, y: u8| {
        (f64::from(x) + (f64::from(y) - f64::from(x)) * t)
            .round()
            .clamp(0.0, 255.0) as u8
    };
    [ch(ar, br), ch(ag, bg), ch(ab, bb)]
}

/// `pane-border-style`.
pub const LINE: [u8; 3] = [0x2B, 0x35, 0x48];
/// `pane-active-border-style`: normal, copy mode, synchronized panes.
pub const ACTIVE: [[u8; 3]; 3] = [[0x8B, 0x7C, 0xF7], [0xF5, 0xB5, 0x45], [0xF2, 0x5F, 0x5D]];

/// A tmux border color: never painted as text.
pub fn is_border(rgb: [u8; 3]) -> bool {
    rgb == LINE || ACTIVE.contains(&rgb)
}

/// What one cell holds, for finding panes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Cell {
    #[default]
    Other,
    /// Border `─` (or a blank inside a border row).
    Rule { active: bool },
    /// Border `│` or a junction.
    Post,
}

pub fn classify(ch: char, rgb: [u8; 3]) -> Cell {
    if !is_border(rgb) {
        return Cell::Other;
    }
    match ch {
        '│' | '┃' | '├' | '┤' | '┼' | '┬' | '┴' | '┌' | '┐' | '└' | '┘' => Cell::Post,
        _ => Cell::Rule { active: ACTIVE.contains(&rgb) },
    }
}

/// A pane in cells: its title row is `top`, its text runs to `top + height`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Tile {
    pub left: u16,
    pub top: u16,
    pub width: u16,
    pub height: u16,
    pub active: bool,
}

/// Panes from a screen of classified cells (`rows × cols`, row-major). Each
/// pane opens with a title row of border cells (`pane-border-status top`);
/// it ends at the next title row below it or at `bottom` (above tmux's
/// status line).
pub fn detect(cells: &[Cell], cols: u16, bottom: u16) -> Vec<Tile> {
    let at = |row: u16, col: u16| {
        cells
            .get(usize::from(row) * usize::from(cols) + usize::from(col))
            .copied()
            .unwrap_or_default()
    };
    let rule = |row: u16, col: u16| matches!(at(row, col), Cell::Rule { .. });
    let mut tiles = Vec::new();
    for row in 0..bottom {
        let mut col = 0;
        while col < cols {
            if !rule(row, col) {
                col += 1;
                continue;
            }
            let start = col;
            let mut active = false;
            let mut end = col;
            // A title row: border cells, with short blanks for the title text.
            while col < cols {
                match at(row, col) {
                    Cell::Rule { active: a } => {
                        active |= a;
                        end = col + 1;
                    }
                    Cell::Post => break,
                    Cell::Other if col - end < 3 => {}
                    Cell::Other => break,
                }
                col += 1;
            }
            let width = end - start;
            if width < 4 {
                continue;
            }
            let mut last = row + 1;
            while last < bottom && !rule(last, start) && at(last, start) != Cell::Post {
                last += 1;
            }
            if last > row + 1 {
                tiles.push(Tile { left: start, top: row, width, height: last - row, active });
            }
        }
    }
    tiles
}

#[cfg(test)]
mod tests {
    use super::*;
    /// `-` rule, `=` active rule, `|` post, anything else plain text.
    fn screen(lines: &[&str]) -> (Vec<Cell>, u16) {
        let cols = lines[0].chars().count() as u16;
        let cells = lines
            .iter()
            .flat_map(|l| {
                l.chars().map(|c| match c {
                    '-' => Cell::Rule { active: false },
                    '=' => Cell::Rule { active: true },
                    '|' => Cell::Post,
                    _ => Cell::Other,
                })
            })
            .collect();
        (cells, cols)
    }
    #[test]
    fn finds_a_left_pane_and_two_stacked_on_the_right() {
        let (cells, cols) = screen(&[
            "== ======|--- -----",
            "hola     |text     ",
            "─────    |more     ",
            "abc      |-- ------",
            "         |x        ",
            "status line here   ",
        ]);
        let tiles = detect(&cells, cols, 5);
        assert_eq!(
            tiles,
            vec![
                Tile { left: 0, top: 0, width: 9, height: 5, active: true },
                Tile { left: 10, top: 0, width: 9, height: 3, active: false },
                Tile { left: 10, top: 3, width: 9, height: 2, active: false },
            ]
        );
    }
    #[test]
    fn program_rules_are_not_borders() {
        assert_eq!(classify('─', [0x88, 0x88, 0x88]), Cell::Other);
        assert_eq!(classify('─', LINE), Cell::Rule { active: false });
        assert_eq!(classify('┬', ACTIVE[0]), Cell::Post);
    }

    #[test]
    fn tmux_style_defaults_to_linear_and_exposes_all_five_emoji_free_presets() {
        assert_eq!(TmuxStyle::default(), TmuxStyle::Linear);
        assert_eq!(TmuxStyle::parse(""), TmuxStyle::Linear);
        assert_eq!(TmuxStyle::parse("bogus"), TmuxStyle::Linear);
        assert_eq!(TmuxStyle::ALL.len(), 5);
        for style in TmuxStyle::ALL {
            assert_eq!(TmuxStyle::parse(style.key()), style);
            assert!(!style.label().is_empty());
            for desc in [style.description(false), style.description(true)] {
                assert!(!desc.is_empty());
                for emoji in ["⚡", "⚠", "🔴", "✅", "🎨"] {
                    assert!(!desc.contains(emoji));
                }
            }
            let active = style.tile_rgb([10, 13, 19], [234, 240, 251], true);
            let inactive = style.tile_rgb([10, 13, 19], [234, 240, 251], false);
            assert!(active[0] > inactive[0], "active tile lighter than inactive for {style:?}");
        }
        assert!(TmuxStyle::Editorial.spec().top_accent_px > 0.0);
        assert!(TmuxStyle::Bloques.spec().bottom_strip);
        assert_eq!(TmuxStyle::Zen.spec().border_width, 0.0);
        assert!(TmuxStyle::Studio.spec().padding_bonus > TmuxStyle::Linear.spec().padding_bonus);
    }
}
