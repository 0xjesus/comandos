use comandos_web_view::news::{
    blocks_html, inline_text, model_name, note_command, status_label, story_kicker,
};
use serde_json::json;
#[test]
fn captured_sources_escape_text_and_only_name_local_media() {
    assert_eq!(inline_text("<x> `code`"), "&lt;x&gt; <code>code</code>");
    let html = blocks_html(
        &json!([{ "type":"li", "text":"a" }, { "type":"li", "text":"b" }, { "type":"img", "media":"https://evil/p.png" }, { "type":"img", "media":"0123456789abcdef0123456789abcdef.png", "alt":"<x>" }]),
    );
    assert!(html.starts_with("<ul><li>a</li><li>b</li></ul>"));
    assert!(!html.contains("src="));
    assert!(html.contains("data-media=\"0123456789abcdef0123456789abcdef.png\""));
    assert!(html.contains("alt=\"&lt;x&gt;\""));
}
#[test]
fn live_reader_labels_and_explicit_note_command() {
    assert_eq!(status_label("not_published"), "No se generó");
    assert_eq!(
        model_name("opencode:opencode/longcat-2.5-preview-free"),
        "longcat-2.5-preview-free"
    );
    assert_eq!(
        story_kicker(&json!({"category":"hot","meta":{"lab":"Comunidad"}})),
        ("Hot · comunidad".into(), true)
    );
    assert_eq!(note_command(" /NoTa a\nb "), Some("a\nb".into()));
    assert_eq!(note_command("nota a"), None);
}
#[test]
fn days_read_as_today_yesterday_or_a_short_date() {
    use comandos_web_view::news::day_label;
    assert_eq!(day_label("2026-12-05", "2026-12-05"), "Hoy");
    assert_eq!(day_label("2026-12-04", "2026-12-05"), "Ayer");
    assert_eq!(day_label("2026-12-06", "2026-12-05"), "Mañana");
    assert_eq!(day_label("2026-12-03", "2026-12-05"), "jue 3 dic");
    assert_eq!(day_label("2026-11-29", "2026-12-05"), "dom 29 nov");
    assert_eq!(day_label("2026-03-01", "2026-03-03"), "dom 1 mar");
    assert_eq!(day_label("2026-12-03", ""), "jue 3 dic");
}
#[test]
fn earlier_days_are_reachable_from_the_reader() {
    use comandos_web_view::news::{Render, day_line, day_list};
    let ed = |id: &str, status: &str| {
        let (date, slot) = id.split_once('@').unwrap();
        json!({"id":id,"localDate":date,"slot":slot,"status":status,"storyCount":6,"notes":[]})
    };
    let list = json!({
        "editions":[
            ed("2026-12-05@09:00","partial"),
            ed("2026-12-04@21:00","failed"),
            ed("2026-12-04@15:00","published"),
            ed("2026-12-04@09:00","partial"),
            ed("2026-12-03@09:00","partial"),
        ],
        "next": {"id":"2026-12-05@15:00","localDate":"2026-12-05","slot":"15:00","status":"scheduled"}
    });
    // Each day opens its latest readable edition.
    let days: Vec<_> = day_list(&list)
        .into_iter()
        .map(|(d, e)| (d, e["id"].as_str().unwrap().to_owned()))
        .collect();
    assert_eq!(
        days,
        [
            ("2026-12-05".into(), "2026-12-05@09:00".into()),
            ("2026-12-04".into(), "2026-12-04@15:00".into()),
            ("2026-12-03".into(), "2026-12-03@09:00".into()),
        ]
    );
    // An earlier day shows its own three slots and no scheduled one.
    let yesterday = day_line(&list, "2026-12-04", "2026-12-05");
    let ids: Vec<_> = yesterday.as_array().unwrap().iter().map(|c| c["id"].as_str().unwrap()).collect();
    assert_eq!(ids, ["2026-12-04@09:00", "2026-12-04@15:00", "2026-12-04@21:00"]);
    assert!(yesterday.as_array().unwrap().iter().all(|c| c["day"] == "Ayer"));
    // Today still lists the next scheduled slot.
    let today = day_line(&list, "2026-12-05", "2026-12-05");
    assert_eq!(today.as_array().unwrap().last().unwrap()["id"], "2026-12-05@15:00");

    let state = json!({
        "list": list,
        "current": {"edition": ed("2026-12-04@15:00","published"), "stories": []},
        "view": "edition",
        "today": "2026-12-05"
    });
    let md = |t: &str| t.to_owned();
    let date = |_: f64, _: &str| String::new();
    let href = |_: &str| None;
    let host = |h: &str| h.to_owned();
    let groups = |v: &serde_json::Value| v.clone();
    let html = Render { state: &state, markdown: &md, date: &date, href: &href, host: &host, groups: &groups }.picker();
    // One bar: ‹ previous day · the date (opens the calendar) · next day ›.
    assert!(html.starts_with("<div class=\"nr-bar\">"));
    assert!(html.contains("data-step=\"prev\" data-edition=\"2026-12-03@09:00\""));
    assert!(html.contains("data-step=\"next\" data-edition=\"2026-12-05@09:00\""));
    assert!(html.contains("data-cal aria-haspopup=\"dialog\" aria-expanded=\"false\" title=\"Elegir día\"><b>Ayer</b><small>vie 4 dic</small>"));
    // The day's slots; the failed one carries a red dot, none is scheduled.
    assert!(html.contains("data-flat class=\"nr-seg-b on\" data-edition=\"2026-12-04@15:00\" aria-pressed=\"true\""));
    assert!(html.contains(">9:00</button>"));
    assert!(html.contains(">21:00<i class=\"nr-dot st-failed\""));
    assert!(!html.contains("2026-12-05@15:00"));
    // The calendar: December first, Monday first; 1 Dec 2026 is a Tuesday.
    assert!(html.contains("<div class=\"nr-cal\" role=\"dialog\" aria-label=\"Elegir día\" hidden>"));
    assert!(html.contains("<h3>diciembre 2026</h3><div class=\"nr-cal-g\"><b>lu</b><b>ma</b><b>mi</b><b>ju</b><b>vi</b><b>sá</b><b>do</b><span></span><span class=\"nr-cal-x\">1</span>"));
    assert!(html.contains("class=\"nr-cal-d on\" data-edition=\"2026-12-04@15:00\""));
    assert!(html.contains("class=\"nr-cal-d today\" data-edition=\"2026-12-05@09:00\""));
    assert!(html.contains("<span class=\"nr-cal-x\">6</span>"));
    assert!(html.contains("data-edition=\"2026-12-05@09:00\">Ir a lo más reciente</button>"));
}
