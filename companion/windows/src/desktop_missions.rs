//! The upstream mission index is bundled at compile time. Browsing and drafting
//! a request never contacts GitHub or starts a build without the user's send.
use super::{card, palette};
use eframe::egui::{self, RichText};
use serde::Deserialize;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum Category {
    #[default]
    All,
    App,
    Os,
    Security,
}
impl Category {
    fn label(self) -> &'static str {
        match self {
            Self::All => "All",
            Self::App => "Apps",
            Self::Os => "OS",
            Self::Security => "Security",
        }
    }
}

#[derive(Deserialize)]
struct Mission {
    number: u32,
    title: String,
    state: String,
    labels: Vec<String>,
    body: String,
}
impl Mission {
    fn category(&self) -> Category {
        for label in &self.labels {
            match label.as_str() {
                "mission:app" => return Category::App,
                "mission:os" => return Category::Os,
                "mission:security" => return Category::Security,
                _ => {}
            }
        }
        Category::All
    }
    fn section(&self, heading: &str) -> Option<&str> {
        let (_, rest) = self.body.split_once(heading)?;
        let text = rest.trim().split("\n## ").next()?.trim();
        (!text.is_empty()).then_some(text)
    }
    fn points(&self) -> Option<u32> {
        self.section("## Points")?
            .split_whitespace()
            .next()?
            .parse()
            .ok()
    }
    fn brief(&self) -> Option<String> {
        if self.category() != Category::App || self.state != "open" {
            return None;
        }
        let prompt = format!("Build me an app: {}\n\n{}", self.title, self.body);
        (prompt.len() <= 4096).then_some(prompt)
    }
}

#[derive(Deserialize)]
struct Catalog {
    generated_at: String,
    missions: Vec<Mission>,
}

pub(super) struct MissionPage {
    catalog: Result<Catalog, serde_json::Error>,
    filter: Category,
    selected: Option<u32>,
    show_closed: bool,
}
impl MissionPage {
    pub(super) fn new() -> Self {
        Self {
            catalog: serde_json::from_str(include_str!("../../../docs/missions.json")),
            filter: Category::All,
            selected: None,
            show_closed: false,
        }
    }

    pub(super) fn show(&mut self, ui: &mut egui::Ui) -> Option<String> {
        ui.heading("Missions");
        let colors = palette(ui);
        let catalog = match &self.catalog {
            Ok(catalog) => catalog,
            Err(error) => {
                ui.label(
                    RichText::new(format!("Mission index could not be read: {error}"))
                        .color(colors.danger),
                );
                return None;
            }
        };
        ui.label(
            RichText::new(format!(
                "Community mission catalog · {}",
                catalog
                    .generated_at
                    .split('T')
                    .next()
                    .unwrap_or(&catalog.generated_at)
            ))
            .small()
            .color(colors.muted),
        );
        ui.horizontal_wrapped(|ui| {
            for filter in [
                Category::All,
                Category::App,
                Category::Os,
                Category::Security,
            ] {
                if ui
                    .selectable_value(&mut self.filter, filter, filter.label())
                    .changed()
                {
                    self.selected = None;
                }
            }
            if ui
                .checkbox(&mut self.show_closed, "Include closed")
                .changed()
            {
                self.selected = None;
            }
        });
        let mut brief = None;
        for mission in &catalog.missions {
            if (!self.show_closed && mission.state != "open")
                || (self.filter != Category::All && mission.category() != self.filter)
            {
                continue;
            }
            card(ui).show(ui, |ui| {
                ui.horizontal_wrapped(|ui| {
                    ui.label(RichText::new(&mission.title).strong().size(17.0));
                    if let Some(points) = mission.points() {
                        ui.label(
                            RichText::new(format!("{points} points"))
                                .small()
                                .color(colors.accent),
                        );
                    }
                    ui.label(
                        RichText::new(mission.category().label())
                            .small()
                            .color(colors.muted),
                    );
                    if mission.state != "open" {
                        ui.label(RichText::new("Closed").small().color(colors.muted));
                    }
                });
                if let Some(summary) = mission.section("## Summary") {
                    ui.label(summary);
                }
                let expanded = self.selected == Some(mission.number);
                ui.horizontal_wrapped(|ui| {
                    if ui
                        .button(if expanded { "Hide details" } else { "Details" })
                        .clicked()
                    {
                        self.selected = (!expanded).then_some(mission.number);
                    }
                    if let Some(prompt) = mission.brief() {
                        if ui.button("Draft app request").clicked() {
                            brief = Some(prompt);
                        }
                    }
                    ui.hyperlink_to(
                        "GitHub issue",
                        format!(
                            "https://github.com/Immortal-Protocols/VioletOS/issues/{}",
                            mission.number
                        ),
                    );
                });
                if expanded {
                    ui.separator();
                    for line in mission.body.lines() {
                        if let Some(heading) = line.strip_prefix("## ") {
                            ui.label(RichText::new(heading).strong());
                        } else if !line.trim().is_empty() {
                            ui.label(line);
                        }
                    }
                }
            });
        }
        brief
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bundled_catalog_contains_real_open_app_briefs() {
        let page = MissionPage::new();
        let catalog = page.catalog.unwrap();
        assert!(!catalog.missions.is_empty());
        let apps: Vec<_> = catalog
            .missions
            .iter()
            .filter(|mission| mission.brief().is_some())
            .collect();
        assert!(!apps.is_empty());
        for mission in apps {
            let brief = mission.brief().unwrap();
            assert!(brief.starts_with("Build me an app: "));
            assert!(brief.len() <= 4096);
            assert_eq!(mission.state, "open");
            assert_eq!(mission.category(), Category::App);
        }
        assert!(catalog
            .missions
            .iter()
            .filter(|mission| mission.category() != Category::App || mission.state != "open")
            .all(|mission| mission.brief().is_none()));
    }
}
