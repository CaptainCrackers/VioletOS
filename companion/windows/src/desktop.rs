#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]
mod desktop_community;
mod desktop_frame;
mod desktop_missions;
use eframe::egui;
use egui::{Color32, RichText, Vec2};
use qrcodegen::{QrCode, QrCodeEcc};
use serde_json::Value;
use std::path::PathBuf;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    mpsc, Arc,
};
use std::time::Duration;
use violet_windows_companion::{
    chat::{Outcome, Turn},
    client::Client,
    install,
    pairing::{self, Invitation},
    profile::{ArchiveSummary, ArchivedConversation, Profile, Store},
    service::{self, Provider, ServiceCommand, ServiceUpdate},
    voice::VoiceChoice,
    Result,
};

#[derive(Clone, Copy)]
struct Palette {
    background: Color32,
    rail: Color32,
    surface: Color32,
    border: Color32,
    text: Color32,
    muted: Color32,
    accent: Color32,
    success: Color32,
    danger: Color32,
    primary: Color32,
    hover: Color32,
}
impl Palette {
    fn new(dark: bool) -> Self {
        if dark {
            Self {
                background: Color32::from_rgb(24, 24, 29),
                rail: Color32::from_rgb(20, 20, 25),
                surface: Color32::from_rgb(36, 35, 43),
                border: Color32::from_rgb(57, 56, 66),
                text: Color32::from_rgb(242, 240, 247),
                muted: Color32::from_rgb(170, 166, 181),
                accent: Color32::from_rgb(191, 170, 255),
                success: Color32::from_rgb(132, 204, 165),
                danger: Color32::from_rgb(255, 151, 167),
                primary: Color32::from_rgb(110, 78, 175),
                hover: Color32::from_rgb(48, 45, 57),
            }
        } else {
            Self {
                background: Color32::from_rgb(248, 247, 251),
                rail: Color32::from_rgb(241, 239, 245),
                surface: Color32::WHITE,
                border: Color32::from_rgb(222, 219, 229),
                text: Color32::from_rgb(30, 28, 39),
                muted: Color32::from_rgb(101, 94, 112),
                accent: Color32::from_rgb(99, 63, 167),
                success: Color32::from_rgb(27, 116, 81),
                danger: Color32::from_rgb(174, 45, 67),
                primary: Color32::from_rgb(102, 68, 166),
                hover: Color32::from_rgb(232, 228, 241),
            }
        }
    }
}

fn palette(ui: &egui::Ui) -> Palette {
    Palette::new(ui.visuals().dark_mode)
}

fn primary<'a>(ui: &egui::Ui, label: &'a str) -> egui::Button<'a> {
    egui::Button::new(RichText::new(label).color(Color32::WHITE)).fill(palette(ui).primary)
}

fn card(ui: &egui::Ui) -> egui::Frame {
    let colors = palette(ui);
    egui::Frame::new()
        .fill(colors.surface)
        .stroke(egui::Stroke::new(1.0_f32, colors.border))
        .corner_radius(12)
        .inner_margin(14)
}

fn configure_theme(ctx: &egui::Context) {
    for theme in [egui::Theme::Light, egui::Theme::Dark] {
        let dark = theme == egui::Theme::Dark;
        let p = Palette::new(dark);
        let mut visuals = if dark {
            egui::Visuals::dark()
        } else {
            egui::Visuals::light()
        };
        visuals.panel_fill = p.background;
        visuals.override_text_color = Some(p.text);
        visuals.window_fill = p.surface;
        visuals.extreme_bg_color = p.surface;
        visuals.faint_bg_color = p.rail;
        visuals.selection.bg_fill = p.hover;
        visuals.selection.stroke = egui::Stroke::new(1.0_f32, p.accent);
        visuals.widgets.noninteractive.bg_stroke = egui::Stroke::new(1.0_f32, p.border);
        visuals.widgets.inactive.bg_fill = p.surface;
        visuals.widgets.inactive.weak_bg_fill = p.surface;
        visuals.widgets.inactive.bg_stroke = egui::Stroke::new(1.0_f32, p.border);
        visuals.widgets.hovered.bg_fill = p.hover;
        visuals.widgets.active.bg_fill = p.hover;
        for widget in [
            &mut visuals.widgets.inactive,
            &mut visuals.widgets.hovered,
            &mut visuals.widgets.active,
            &mut visuals.widgets.open,
        ] {
            widget.corner_radius = egui::CornerRadius::same(8);
            widget.fg_stroke.color = p.text;
        }
        let mut style = (*ctx.style_of(theme)).clone();
        style.visuals = visuals;
        style.spacing.item_spacing = Vec2::new(9.0, 10.0);
        style.spacing.button_padding = Vec2::new(12.0, 7.0);
        for (kind, size) in [
            (egui::TextStyle::Heading, 27.0),
            (egui::TextStyle::Body, 15.0),
            (egui::TextStyle::Button, 14.0),
            (egui::TextStyle::Small, 12.0),
            (egui::TextStyle::Monospace, 13.0),
        ] {
            let family = if kind == egui::TextStyle::Monospace {
                egui::FontFamily::Monospace
            } else {
                egui::FontFamily::Proportional
            };
            style
                .text_styles
                .insert(kind, egui::FontId::new(size, family));
        }
        ctx.set_style_of(theme, style);
    }
}

fn take_send_key(events: &mut Vec<egui::Event>) -> bool {
    let mut send = false;
    events.retain(|event| {
        if let egui::Event::Key {
            key: egui::Key::Enter,
            pressed: true,
            repeat,
            modifiers,
            ..
        } = event
        {
            if *modifiers == egui::Modifiers::NONE {
                send |= !repeat;
                return false;
            }
        }
        true
    });
    send
}
fn read_appearance(root: &std::path::Path) -> egui::ThemePreference {
    match std::fs::read_to_string(root.join("appearance.txt")).as_deref() {
        Ok("light") => egui::ThemePreference::Light,
        Ok("dark") => egui::ThemePreference::Dark,
        _ => egui::ThemePreference::System,
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Page {
    Connection,
    Phone,
    Missions,
    Community,
    Chat,
    History,
    Apps,
}

struct ViewProfile {
    name: Option<String>,
    confirmed: bool,
    history: Vec<Turn>,
}
impl ViewProfile {
    fn from_profile(profile: &Profile) -> Self {
        Self {
            name: profile.peer.as_ref().map(|p| p.name.clone()),
            confirmed: profile.peer.as_ref().is_some_and(|p| p.confirmed),
            history: profile
                .chat
                .turns
                .iter()
                .rev()
                .take(48)
                .cloned()
                .collect::<Vec<_>>()
                .into_iter()
                .rev()
                .collect(),
        }
    }
}

enum ProviderSelection {
    OpenAi,
    Echo,
    Ollama(String),
}

enum Update {
    Status(String, bool),
    Profile(ViewProfile),
    Qr(String),
    History(Vec<Turn>),
    Partial(String, String),
    BuildProgress(String, service::BuildStage),
    BuildArtifact(service::BuildArtifact),
    Voice(violet_windows_companion::voice::VoiceStatus),
    Archives(Vec<ArchiveSummary>),
    Archived(ArchivedConversation),
    ArchiveError(String),
    Apps(Value),
    PackageProgress(bool),
    BuiltPackage(PathBuf),
    Models(Vec<String>),
    Done(std::result::Result<(), String>),
}

enum BuildCardAction {
    Retry(String),
    Stage(service::BuildArtifact),
}

struct EmbeddedPhone {
    directory: PathBuf,
    texture: Option<egui::TextureHandle>,
    reader: Option<desktop_frame::FrameReader>,
    pressed: bool,
    audio: bool,
    muted: bool,
    error: Option<String>,
}

impl EmbeddedPhone {
    fn new(directory: PathBuf) -> Self {
        Self {
            directory,
            texture: None,
            reader: None,
            pressed: false,
            audio: false,
            muted: false,
            error: None,
        }
    }

    fn send(&mut self, event: Value) {
        use std::io::Write;
        match std::fs::OpenOptions::new()
            .append(true)
            .open(self.directory.join("input.jsonl"))
            .and_then(|mut file| writeln!(file, "{event}"))
        {
            Ok(()) => self.error = None,
            Err(error) => self.error = Some(format!("Phone input unavailable: {error}")),
        }
    }

    fn release_touch(&mut self) {
        if self.pressed {
            self.send(serde_json::json!({"kind":"touch","x":0,"y":0,"down":false}));
            self.pressed = false;
        }
    }
    fn show(&mut self, ui: &mut egui::Ui) {
        ui.horizontal(|ui| {
            ui.label(RichText::new("Violet phone").strong().size(19.0));
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.label(RichText::new("Live").small().color(palette(ui).success));
            });
        });
        if self.reader.is_none() && self.directory.is_dir() {
            self.reader = Some(desktop_frame::FrameReader::start(
                self.directory.clone(),
                ui.ctx().clone(),
            ));
        }
        if let Some(reader) = self.reader.as_ref() {
            reader.visible(true);
            if let Some(frame) = reader.take() {
                if let Some(texture) = self.texture.as_mut() {
                    texture.set(frame, egui::TextureOptions::LINEAR);
                } else {
                    self.texture = Some(ui.ctx().load_texture(
                        "violet-embedded-screen",
                        frame,
                        egui::TextureOptions::LINEAR,
                    ));
                }
            }
        }
        if let Some(texture) = self.texture.as_ref() {
            let width = ui
                .available_width()
                .min((ui.available_height() - 95.0).max(150.0) * 720.0 / 1600.0)
                .max(80.0)
                - 12.0;
            let size = egui::vec2(width, width * 1600.0 / 720.0);
            let response = ui
                .vertical_centered(|ui| {
                    egui::Frame::new()
                        .fill(Color32::from_rgb(17, 17, 21))
                        .corner_radius(14)
                        .inner_margin(6)
                        .show(ui, |ui| {
                            ui.add(
                                egui::Image::new((texture.id(), size))
                                    .sense(egui::Sense::click_and_drag()),
                            )
                        })
                        .inner
                })
                .inner;
            let down = ui.input(|input| input.pointer.primary_down());
            if down && (self.pressed || response.hovered()) {
                if let Some(position) = ui.input(|input| input.pointer.interact_pos()) {
                    if !self.pressed {
                        response.request_focus();
                    }
                    let x = ((position.x - response.rect.left()) / response.rect.width() * 720.0)
                        .clamp(0.0, 719.0) as u32;
                    let y = ((position.y - response.rect.top()) / response.rect.height() * 1600.0)
                        .clamp(0.0, 1599.0) as u32;
                    self.send(serde_json::json!({"kind":"touch","x":x,"y":y,"down":true}));
                    self.pressed = true;
                }
            } else if self.pressed {
                self.release_touch();
            }
            if response.has_focus() {
                for event in ui.input(|input| input.events.clone()) {
                    match event {
                        egui::Event::Text(text) | egui::Event::Paste(text) => self.send(serde_json::json!({"kind":"text","text":text.chars().take(4096).collect::<String>()})),
                        egui::Event::Key { key, pressed: true, modifiers, .. } => {
                            let symbol = match key {
                                egui::Key::Backspace => Some("BackSpace"), egui::Key::Enter => Some("Return"),
                                egui::Key::Escape => Some("Escape"), egui::Key::Tab => Some("Tab"),
                                egui::Key::ArrowLeft => Some("Left"), egui::Key::ArrowRight => Some("Right"),
                                egui::Key::ArrowUp => Some("Up"), egui::Key::ArrowDown => Some("Down"),
                                egui::Key::Home => Some("Home"), egui::Key::End => Some("End"),
                                _ => None,
                            };
                            if key == egui::Key::H && modifiers.ctrl { self.send(serde_json::json!({"kind":"home"})); }
                            else if let Some(symbol) = symbol { self.send(serde_json::json!({"kind":"key","key":symbol})); }
                        }
                        _ => {}
                    }
                }
            }
        } else {
            ui.spinner();
            ui.label("Waiting for the guest framebuffer…");
        }
        ui.add_space(6.0);
        ui.horizontal(|ui| {
            if ui.button("Home").clicked() {
                self.send(serde_json::json!({"kind":"home"}));
            }
            if ui.checkbox(&mut self.audio, "Host audio").changed() {
                self.send(serde_json::json!({"kind":"audio","enabled":self.audio}));
            }
        });
        if let Ok(status) = std::fs::read_to_string(self.directory.join("audio-status.txt")) {
            ui.small(status);
        }
        if let Some(error) = &self.error {
            ui.colored_label(palette(ui).danger, error);
        }
    }
}
struct Desktop {
    root: PathBuf,
    page: Page,
    profile: ViewProfile,
    partial: Option<(String, String)>,
    build_progress: Option<(String, service::BuildStage)>,
    build_artifacts: std::collections::HashMap<String, service::BuildArtifact>,
    appearance: egui::ThemePreference,
    sidebar_visible: bool,
    phone_visible: bool,
    active_provider: Option<String>,
    desktop_session: bool,
    missions: desktop_missions::MissionPage,
    community: desktop_community::CommunityPage,
    archives: Vec<ArchiveSummary>,
    selected_archive: Option<String>,
    archive: Option<ArchivedConversation>,
    local_models: Vec<String>,
    enable_voice: bool,
    voice_status: violet_windows_companion::voice::VoiceStatus,
    allow_app_model: bool,
    voice_choice: VoiceChoice,
    selected_model: String,
    emulator: Option<std::process::Child>,
    embedded_phone: Option<EmbeddedPhone>,
    status: String,
    online: bool,
    busy: bool,
    error: Option<String>,
    cancel: Arc<AtomicBool>,
    tx: mpsc::Sender<Update>,
    rx: mpsc::Receiver<Update>,
    service: Option<mpsc::Sender<ServiceCommand>>,
    qr: Option<egui::TextureHandle>,
    relay: String,
    invitation: String,
    message: String,
    inventory: Option<Value>,
    package_installing: bool,
    app_name: String,
    app_title: String,
    app_file: String,
    app_prompt: String,
}

impl Desktop {
    fn new(ctx: &egui::Context, root: PathBuf, emulator_session: Option<PathBuf>) -> Self {
        let loaded = Store::open(root.clone()).and_then(|store| {
            let profile = store.load()?;
            let archives = store.list_archives(&profile).unwrap_or_default();
            Ok((profile, archives))
        });
        let (profile, archives, error) = match loaded {
            Ok((p, archives)) => (ViewProfile::from_profile(&p), archives, None),
            Err(e) => (
                ViewProfile {
                    name: None,
                    confirmed: false,
                    history: Vec::new(),
                },
                Vec::new(),
                Some(e.to_string()),
            ),
        };
        Self::from_profile(ctx, root, emulator_session, profile, archives, error)
    }

    fn from_profile(
        ctx: &egui::Context,
        root: PathBuf,
        emulator_session: Option<PathBuf>,
        profile: ViewProfile,
        archives: Vec<ArchiveSummary>,
        error: Option<String>,
    ) -> Self {
        configure_theme(ctx);
        let appearance = read_appearance(&root);
        ctx.set_theme(appearance);
        let (tx, rx) = mpsc::channel();
        let status = if profile.name.is_some() {
            "Saved phone · companion stopped"
        } else {
            "No phone paired"
        }
        .into();
        Self {
            root,
            page: if emulator_session.is_some() {
                Page::Chat
            } else {
                Page::Connection
            },
            profile,
            partial: None,
            build_progress: None,
            build_artifacts: Default::default(),
            appearance,
            sidebar_visible: true,
            phone_visible: true,
            active_provider: None,
            desktop_session: false,
            missions: desktop_missions::MissionPage::new(),
            community: desktop_community::CommunityPage::new(),
            archives,
            selected_archive: None,
            archive: None,
            local_models: Vec::new(),
            enable_voice: false,
            voice_status: violet_windows_companion::voice::VoiceStatus::DISABLED,
            allow_app_model: false,
            voice_choice: VoiceChoice::Automatic,
            selected_model: String::new(),
            emulator: None,
            embedded_phone: emulator_session.map(EmbeddedPhone::new),
            status,
            online: false,
            busy: false,
            error,
            cancel: Arc::new(AtomicBool::new(false)),
            tx,
            rx,
            service: None,
            qr: None,
            relay: pairing::DEFAULT_RELAY.into(),
            invitation: String::new(),
            message: String::new(),
            inventory: None,
            package_installing: false,
            app_name: String::new(),
            app_title: String::new(),
            app_file: String::new(),
            app_prompt: String::new(),
        }
    }

    fn start(
        &mut self,
        task: impl FnOnce(&Store, &mut Profile, &mpsc::Sender<Update>, &AtomicBool) -> Result<()>
            + Send
            + 'static,
    ) {
        if self.busy {
            return;
        }
        self.busy = true;
        self.online = false;
        self.error = None;
        self.qr = None;
        self.cancel = Arc::new(AtomicBool::new(false));
        let cancel = self.cancel.clone();
        let tx = self.tx.clone();
        let root = self.root.clone();
        std::thread::spawn(move || {
            let result = (|| -> Result<()> {
                let store = Store::open(root)?;
                let mut profile = store.load()?;
                let result = task(&store, &mut profile, &tx, &cancel);
                let _ = tx.send(Update::Profile(ViewProfile::from_profile(&profile)));
                result
            })()
            .map_err(|e| e.to_string());
            let _ = tx.send(Update::Done(result));
        });
    }

    fn start_pair(&mut self, from_phone: bool) {
        let relay = self.relay.clone();
        let code = std::mem::take(&mut self.invitation);
        self.start(move |store, profile, tx, cancel| {
            let invite = if from_phone {
                Invitation::phone(&code)?
            } else {
                Invitation::desktop(&relay)?
            };
            if let Some(code) = invite.code(&profile.identity()) {
                let _ = tx.send(Update::Qr(code));
            }
            notify(tx, "Waiting for Violet to complete pairing…", false);
            let (mut client, _) = pairing::pair_controlled(
                profile,
                &invite,
                Duration::from_secs(120),
                cancel,
                |profile| store.save(profile),
            )?;
            client.announce(false)?;
            notify(
                tx,
                "Phone paired successfully. Start your companion to chat.",
                false,
            );
            Ok(())
        });
    }

    fn start_service(&mut self, selection: ProviderSelection) {
        self.start_chat_service(selection, false);
    }

    fn start_chat_service(&mut self, selection: ProviderSelection, desktop: bool) {
        if self.busy {
            return;
        }
        self.desktop_session = desktop;
        self.profile.history.clear();
        self.build_artifacts.clear();
        self.archives.clear();
        self.archive = None;
        self.selected_archive = None;
        if desktop {
            self.phone_visible = false;
        }
        let (command_tx, command_rx) = mpsc::channel();
        self.service = Some(command_tx);
        self.active_provider = Some(match &selection {
            ProviderSelection::Ollama(model) => model.clone(),
            ProviderSelection::OpenAi => "OpenAI".into(),
            ProviderSelection::Echo => "Echo test".into(),
        });
        let voice_choice = self.enable_voice.then_some(self.voice_choice);
        let allow_app_model =
            self.allow_app_model && matches!(&selection, ProviderSelection::Ollama(_));
        self.start(move |store, profile, tx, cancel| {
            let provider = match selection {
                ProviderSelection::Echo => Provider::EchoTest,
                ProviderSelection::Ollama(model) => Provider::Ollama { model },
                ProviderSelection::OpenAi => service::openai_provider()?,
            };
            let updates = |event| match event {
                ServiceUpdate::Status { text, online } => notify(tx, &text, online),
                ServiceUpdate::History(turns) => {
                    let _ = tx.send(Update::History(turns));
                }
                ServiceUpdate::Inventory(value) => {
                    let _ = tx.send(Update::Apps(value));
                }
                ServiceUpdate::PackageProgress(active) => {
                    let _ = tx.send(Update::PackageProgress(active));
                }
                ServiceUpdate::Voice(status) => {
                    let _ = tx.send(Update::Voice(status));
                }
                ServiceUpdate::BuildProgress { id, stage } => {
                    let _ = tx.send(Update::BuildProgress(id, stage));
                }
                ServiceUpdate::BuildArtifact(artifact) => {
                    let _ = tx.send(Update::BuildArtifact(artifact));
                }
                ServiceUpdate::Partial { id, text } => {
                    let _ = tx.send(Update::Partial(id, text));
                }
                ServiceUpdate::Archives(archives) => {
                    let _ = tx.send(Update::Archives(archives));
                }
                ServiceUpdate::Archived(archive) => {
                    let _ = tx.send(Update::Archived(archive));
                }
                ServiceUpdate::ArchiveError(error) => {
                    let _ = tx.send(Update::ArchiveError(error));
                }
            };
            if desktop {
                let local_store = Store::open(store.root().join("standalone"))?;
                let mut local_profile = local_store.load()?;
                service::serve_desktop(
                    &local_store,
                    &mut local_profile,
                    provider,
                    cancel,
                    &command_rx,
                    updates,
                    voice_choice,
                )
            } else {
                let peer = profile.peer.as_ref().ok_or("Pair a Violet phone first")?;
                let client = Client::connect(profile.identity(), peer);
                service::serve_with_voice(
                    client,
                    profile,
                    store,
                    provider,
                    cancel,
                    Some(&command_rx),
                    updates,
                    voice_choice,
                    allow_app_model,
                )
            }
        });
        self.page = Page::Chat;
    }

    fn launch_emulator(&mut self) {
        if self.emulator.is_some() {
            return;
        }
        let result = (|| -> Result<std::process::Child> {
            let executable = std::env::current_exe()?;
            let script=executable.ancestors().map(|p|p.join("emulator.py")).find(|p|p.is_file()).ok_or("The emulator launcher is not present. Run the companion from the VioletOS source checkout.")?;
            let directory = script.parent().ok_or("Invalid emulator directory")?;
            if !directory
                .join("target/emulator-cache/qemu/qemu-system-aarch64.exe")
                .is_file()
            {
                return Err("Run python companion/windows/prepare_emulator.py first to download the verified guest and QEMU.".into());
            }
            let environment = directory.join("target/host-runtime/Scripts/python.exe");
            let python = if environment.is_file() {
                environment
            } else {
                PathBuf::from("python")
            };
            let mut command = std::process::Command::new(python);
            command.args(["-B"]).arg(script).arg("--launch-companion");
            #[cfg(windows)]
            {
                use std::os::windows::process::CommandExt;
                command.creation_flags(0x08000000);
            }
            let state = std::env::var_os("LOCALAPPDATA").ok_or("LOCALAPPDATA unavailable")?;
            let logs = PathBuf::from(state).join("Violet Agent Windows Emulator");
            std::fs::create_dir_all(&logs)?;
            let log = std::fs::File::create(logs.join("launcher.log"))?;
            command
                .stdout(log.try_clone()?)
                .stderr(log)
                .spawn()
                .map_err(Into::into)
        })();
        match result {
            Ok(child) => {
                self.emulator = Some(child);
                self.status = "Starting separate Violet emulator and companion…".into();
                self.error = None;
            }
            Err(error) => self.error = Some(error.to_string()),
        }
    }

    fn refresh_apps(&mut self) {
        if let Some(service) = &self.service {
            let _ = service.send(ServiceCommand::ListApps);
            return;
        }
        self.start(|store, profile, tx, cancel| {
            let (mut client, _) = connect(store, profile, tx, cancel)?;
            let packet = install::inventory(&mut client, cancel)?;
            let _ = tx.send(Update::Apps(packet));
            notify(tx, "App inventory received.", false);
            Ok(())
        });
    }

    fn app_action(&mut self, action: install::AppAction, name: String) {
        self.start(move |store, profile, tx, cancel| {
            let (mut client, _) = connect(store, profile, tx, cancel)?;
            install::app_action(&mut client, action, &name, cancel)?;
            if matches!(action, install::AppAction::Uninstall) {
                let inventory = install::inventory(&mut client, cancel)?;
                let _ = tx.send(Update::Apps(inventory));
            }
            let verb = if matches!(action, install::AppAction::Open) {
                "opened"
            } else {
                "uninstalled"
            };
            notify(tx, &format!("Phone {verb} {name}."), false);
            Ok(())
        });
    }

    fn build_app_package(&mut self, native_arch: Option<&'static str>) {
        let (language, script_name, extension, default_name) = if native_arch.is_some() {
            ("Native", "build_native.py", "pkg", "app.pkg")
        } else {
            ("Python", "build_python.py", "vbdl", "app.vbdl")
        };
        let Some(source) = rfd::FileDialog::new()
            .set_title(format!("Choose {language} app source folder"))
            .pick_folder()
        else {
            return;
        };
        let Some(output) = rfd::FileDialog::new()
            .set_title("Save Violet app package")
            .add_filter("Violet app package", &[extension])
            .set_file_name(default_name)
            .save_file()
        else {
            return;
        };
        self.start(move |_, _, tx, cancel| {
            let executable = std::env::current_exe()?;
            let script = executable
                .ancestors()
                .map(|dir| dir.join(script_name))
                .find(|path| path.is_file())
                .ok_or("App builder is missing from this companion install")?;
            let directory = script.parent().ok_or("Invalid app builder directory")?;
            let host_python = directory.join("target/host-runtime/Scripts/python.exe");
            let python = if host_python.is_file() {
                host_python
            } else {
                PathBuf::from("python")
            };
            if cancel.load(Ordering::Relaxed) {
                return Err("App build cancelled".into());
            }
            notify(tx, &format!("Building the {language} app package…"), false);
            let mut command = std::process::Command::new(python);
            command.arg("-B").arg(script).arg(source).arg(&output);
            if let Some(arch) = native_arch {
                command.args(["--arch", arch]);
            } else {
                command.arg("--bundle");
            }
            #[cfg(windows)]
            {
                use std::os::windows::process::CommandExt;
                command.creation_flags(0x08000000);
            }
            let result = command.output()?;
            if !result.status.success() {
                return Err(format!(
                    "{language} app build failed: {}",
                    String::from_utf8_lossy(&result.stderr).trim()
                )
                .into());
            }
            let _ = tx.send(Update::BuiltPackage(output));
            notify(
                tx,
                &format!("{language} app package is ready to install."),
                false,
            );
            Ok(())
        });
    }

    fn generate_app_package(&mut self) {
        let model = self.selected_model.clone();
        let prompt = self.app_prompt.clone();
        let Some(output) = rfd::FileDialog::new()
            .set_title("Save generated app and editable source")
            .add_filter("Violet app bundle", &["vbdl"])
            .set_file_name("generated.vbdl")
            .save_file()
        else {
            return;
        };
        self.start(move |_, _, tx, cancel| {
            let executable = std::env::current_exe()?;
            let script = executable
                .ancestors()
                .map(|dir| dir.join("generate_app.py"))
                .find(|path| path.is_file())
                .ok_or("App generator is missing from this install")?;
            let host_python = script
                .parent()
                .ok_or("Invalid generator directory")?
                .join("target/host-runtime/Scripts/python.exe");
            let python = if host_python.is_file() {
                host_python
            } else {
                PathBuf::from("python")
            };
            if cancel.load(Ordering::Relaxed) {
                return Err("App generation cancelled".into());
            }
            notify(tx, "Generating the app using local Ollama…", false);
            let mut command = std::process::Command::new(python);
            command
                .arg("-B")
                .arg(script)
                .arg(&output)
                .arg("--model")
                .arg(model);
            #[cfg(windows)]
            {
                use std::os::windows::process::CommandExt;
                command.creation_flags(0x08000000);
            }
            run_app_generator(command, prompt, cancel)?;
            let _ = tx.send(Update::BuiltPackage(output));
            notify(
                tx,
                "Generated app is ready. Review its .source folder before installing.",
                false,
            );
            Ok(())
        });
    }

    fn install_python_runtime(&mut self) {
        self.start(|store, profile, tx, cancel| {
            let (mut client, hello) = connect(store, profile, tx, cancel)?;
            notify(
                tx,
                "Installing Python runtime. Waiting for the phone receipt…",
                true,
            );
            let receipt = install::install_python(&mut client, &hello, cancel)?;
            let status = if receipt["restart"] == true {
                "Python runtime installed. Restart the phone before using Python apps."
            } else {
                "Python runtime installed."
            };
            notify(tx, status, false);
            Ok(())
        });
    }

    fn start_install(&mut self) {
        let name = self.app_name.clone();
        let title = self.app_title.clone();
        let path = PathBuf::from(&self.app_file);
        if let Some(service) = &self.service {
            if self.online
                && !self.package_installing
                && service
                    .send(ServiceCommand::InstallPackage { name, title, path })
                    .is_ok()
            {
                self.package_installing = true;
                self.status = "Preparing app installation…".into();
            }
            return;
        }
        self.start(move |store, profile, tx, cancel| {
            if std::fs::metadata(&path)?.len() > 8 << 20 {
                return Err("App exceeds 8 MiB".into());
            }
            let data = std::fs::read(path)?;
            let (mut client, hello) = connect(store, profile, tx, cancel)?;
            notify(
                tx,
                "Sending app to Violet. Waiting for its install receipt…",
                true,
            );
            let receipt = install::install_controlled(&mut client, &hello, &name, &title, &data, cancel)?;
            let status = if receipt["restart"] == true {
                format!("{title} installed. Restart the phone before opening it: the new Python runtime needs a reboot.")
            } else { format!("{title} successfully installed on the phone.") };
            notify(tx, &status, false);
            Ok(())
        });
    }

    fn forget(&mut self) {
        self.start(|store, profile, tx, _| {
            store.forget_peer(profile)?;
            notify(
                tx,
                "Local pairing removed. Unpair in the phone's Settings as well.",
                false,
            );
            Ok(())
        });
        self.inventory = None;
    }

    fn process_updates(&mut self, ctx: &egui::Context) {
        while let Ok(update) = self.rx.try_recv() {
            match update {
                Update::Status(status, online) => {
                    self.status = status;
                    self.online = online;
                }
                Update::Profile(profile) => {
                    if self.desktop_session {
                        self.profile.name = profile.name;
                        self.profile.confirmed = profile.confirmed;
                        continue;
                    }
                    if profile.name.is_none() {
                        self.archives.clear();
                        self.archive = None;
                        self.selected_archive = None;
                    }
                    self.profile = profile;
                }
                Update::Qr(code) => {
                    self.qr = qr_texture(ctx, &code).ok();
                }
                Update::History(turns) => {
                    if self.partial.as_ref().is_some_and(|(id, _)| {
                        !turns
                            .iter()
                            .any(|turn| turn.id == *id && turn.outcome == Outcome::Running)
                    }) {
                        self.partial = None;
                    }
                    if self.build_progress.as_ref().is_some_and(|(id, _)| {
                        !turns
                            .iter()
                            .any(|turn| turn.id == *id && turn.outcome == Outcome::Running)
                    }) {
                        self.build_progress = None;
                    }
                    let changed_conversation = !self.profile.history.is_empty() && turns.is_empty();
                    self.build_artifacts
                        .retain(|id, _| turns.iter().any(|turn| &turn.id == id));
                    self.profile.history = turns;
                    if changed_conversation {
                        if let Some(service) = &self.service {
                            let _ = service.send(ServiceCommand::ListArchives);
                        }
                    }
                }
                Update::Partial(id, text) => self.partial = Some((id, text)),
                Update::Voice(status) => self.voice_status = status,
                Update::BuildProgress(id, stage) => {
                    self.build_progress = Some((id, stage));
                    if !self.desktop_session {
                        self.phone_visible = true;
                    }
                }
                Update::BuildArtifact(artifact) => {
                    self.build_artifacts.insert(artifact.id.clone(), artifact);
                }
                Update::Archives(archives) => {
                    if self
                        .selected_archive
                        .as_ref()
                        .is_some_and(|scope| !archives.iter().any(|a| &a.scope == scope))
                    {
                        self.selected_archive = None;
                        self.archive = None;
                    }
                    self.archives = archives;
                }
                Update::Archived(archive) => {
                    if self.selected_archive.as_ref() == Some(&archive.scope) {
                        self.archive = Some(archive);
                    }
                }
                Update::ArchiveError(error) => self.error = Some(error),
                Update::Apps(value) => self.inventory = Some(value),
                Update::PackageProgress(active) => self.package_installing = active,
                Update::BuiltPackage(path) => self.app_file = path.to_string_lossy().into_owned(),
                Update::Models(models) => {
                    if !models.contains(&self.selected_model) {
                        self.selected_model = models
                            .iter()
                            .find(|model| model.to_ascii_lowercase().contains("obliterated"))
                            .or_else(|| {
                                models
                                    .iter()
                                    .find(|model| model.to_ascii_lowercase().contains("uncensored"))
                            })
                            .or_else(|| models.first())
                            .cloned()
                            .unwrap_or_default();
                    }
                    self.local_models = models;
                }
                Update::Done(result) => {
                    self.busy = false;
                    self.online = false;
                    self.qr = None;
                    self.service = None;
                    self.package_installing = false;
                    self.active_provider = None;
                    self.voice_status = violet_windows_companion::voice::VoiceStatus::DISABLED;
                    self.build_progress = None;
                    if let Err(e) = result {
                        self.error = Some(e);
                        self.status = "Operation stopped".into();
                    }
                }
            }
        }
    }

    fn connection(&mut self, ui: &mut egui::Ui) {
        let colors = palette(ui);
        if self.embedded_phone.is_none() {
            ui.heading("PC chat");
            card(ui).show(ui, |ui| {
                ui.label(
                    "Talk to Violet directly on this PC. No paired handset or emulator is needed.",
                );
                ui.horizontal_wrapped(|ui| {
                    if ui
                        .add_enabled(!self.busy, egui::Button::new("Discover models"))
                        .clicked()
                    {
                        self.start(|_, _, tx, _| {
                            let models = service::local_models()?;
                            notify(
                                tx,
                                &format!("Found {} installed local models", models.len()),
                                false,
                            );
                            let _ = tx.send(Update::Models(models));
                            Ok(())
                        });
                    }
                    ui.add_enabled_ui(!self.busy, |ui| {
                        egui::ComboBox::from_id_salt("pc-model")
                            .selected_text(if self.selected_model.is_empty() {
                                "Choose model"
                            } else {
                                &self.selected_model
                            })
                            .show_ui(ui, |ui| {
                                for model in &self.local_models {
                                    ui.selectable_value(
                                        &mut self.selected_model,
                                        model.clone(),
                                        model,
                                    );
                                }
                            });
                    });
                });
                ui.add_enabled(
                    !self.busy,
                    egui::Checkbox::new(&mut self.enable_voice, "Start with hands-free PC voice"),
                );
                ui.add_enabled_ui(!self.busy, |ui| {
                    egui::ComboBox::from_id_salt("pc-voice")
                        .selected_text(self.voice_choice.label())
                        .show_ui(ui, |ui| {
                            for choice in VoiceChoice::ALL {
                                ui.selectable_value(&mut self.voice_choice, choice, choice.label());
                            }
                        });
                });
                if ui
                    .add_enabled(
                        !self.busy && !self.selected_model.is_empty(),
                        primary(ui, "Start PC chat"),
                    )
                    .clicked()
                {
                    self.start_chat_service(
                        ProviderSelection::Ollama(self.selected_model.clone()),
                        true,
                    );
                }
                ui.collapsing("Other providers", |ui| {
                    if ui
                        .add_enabled(!self.busy, egui::Button::new("Start PC OpenAI API chat"))
                        .clicked()
                    {
                        self.start_chat_service(ProviderSelection::OpenAi, true);
                    }
                    if ui
                        .add_enabled(!self.busy, egui::Button::new("Start PC echo test"))
                        .clicked()
                    {
                        self.start_chat_service(ProviderSelection::Echo, true);
                    }
                });
            });
            ui.add_space(16.0);
        }
        ui.heading("Your Violet phone");
        ui.add_space(8.0);
        if let Some(name) = &self.profile.name {
            card(ui).show(ui, |ui| {
                ui.horizontal(|ui| {
                    ui.label(RichText::new(name).strong().size(20.0));
                    ui.label(
                        RichText::new(if self.online && !self.desktop_session {
                            "Connected"
                        } else if self.profile.confirmed {
                            "Paired"
                        } else {
                            "Pending"
                        })
                        .small()
                        .color(if self.online && !self.desktop_session {
                            colors.success
                        } else {
                            colors.muted
                        }),
                    );
                });
                ui.label(
                    RichText::new("Pairing is stored securely in this Windows profile.")
                        .small()
                        .color(colors.muted),
                );
                if self.online {
                    ui.label(
                        RichText::new("Stop the companion to change its model or speech settings.")
                            .small()
                            .color(colors.muted),
                    );
                }
            });
            ui.add_space(10.0);
            card(ui).show(ui, |ui| {
                ui.label(RichText::new("Local AI").strong().size(18.0));
                ui.label(
                    RichText::new("Use an installed Ollama model to chat and build apps.")
                        .small()
                        .color(colors.muted),
                );
                ui.horizontal_wrapped(|ui| {
                    if ui
                        .add_enabled(!self.busy, egui::Button::new("Discover models"))
                        .clicked()
                    {
                        self.start(|_, _, tx, _| {
                            let models = service::local_models()?;
                            notify(
                                tx,
                                &format!("Found {} installed local models", models.len()),
                                false,
                            );
                            let _ = tx.send(Update::Models(models));
                            Ok(())
                        });
                    }
                    ui.add_enabled_ui(!self.busy, |ui| {
                        egui::ComboBox::from_id_salt("ollama-model")
                            .width(ui.available_width().min(260.0).max(100.0))
                            .selected_text(if self.selected_model.is_empty() {
                                "Choose model"
                            } else {
                                &self.selected_model
                            })
                            .show_ui(ui, |ui| {
                                for model in &self.local_models {
                                    ui.selectable_value(
                                        &mut self.selected_model,
                                        model.clone(),
                                        model,
                                    );
                                }
                            });
                    });
                });
                ui.add_enabled(
                    !self.busy,
                    egui::Checkbox::new(
                        &mut self.allow_app_model,
                        "Allow phone apps to use this local model",
                    ),
                );
                if ui
                    .add_enabled(
                        !self.busy && !self.selected_model.is_empty(),
                        primary(ui, "Start local companion"),
                    )
                    .clicked()
                {
                    self.start_service(ProviderSelection::Ollama(self.selected_model.clone()));
                }
            });
            ui.add_space(10.0);
            card(ui).show(ui, |ui| {
                ui.label(RichText::new("Voice").strong().size(18.0));
                ui.add_enabled(
                    !self.busy,
                    egui::Checkbox::new(&mut self.enable_voice, "Enable local speech (English)"),
                );
                if self.enable_voice {
                    ui.add_enabled_ui(!self.busy, |ui| {
                        egui::ComboBox::from_id_salt("voice-choice")
                            .selected_text(self.voice_choice.label())
                            .show_ui(ui, |ui| {
                                for choice in VoiceChoice::ALL {
                                    ui.selectable_value(
                                        &mut self.voice_choice,
                                        choice,
                                        choice.label(),
                                    );
                                }
                            });
                    });
                }
            });
            ui.add_space(10.0);
            card(ui).show(ui, |ui| {
                ui.label(RichText::new("Other providers").strong().size(18.0));
                if ui.add_enabled(!self.busy, egui::Button::new("Start OpenAI API chat")).clicked() { self.start_service(ProviderSelection::OpenAi); }
                ui.label(RichText::new("Requires OPENAI_API_KEY and OPENAI_MODEL. Conversation text goes to the configured API account; usage may incur charges.").small().color(colors.muted));
                ui.collapsing("Developer tools", |ui| { if ui.add_enabled(!self.busy, egui::Button::new("Start local echo test")).clicked() { self.start_service(ProviderSelection::Echo); } });
            });
            ui.add_space(10.0);
            ui.collapsing("Pairing management", |ui| {
                ui.label("Forget the saved pairing and local conversation history. Also unpair on the phone if it remembers this computer.");
                if ui.add_enabled(!self.busy, egui::Button::new("Forget local pairing")).clicked() { self.forget(); }
            });
        } else {
            card(ui).show(ui, |ui| {
                ui.label(RichText::new("Pair a phone").strong().size(20.0));
                ui.label(RichText::new("Connect through Violet's encrypted relay over Wi-Fi or cellular.").color(colors.muted));
                if let Some(qr) = &self.qr {
                    ui.label("On the phone, open Agent and choose Scan the Mac's code. Scan this QR code.");
                    let side = (qr.size()[0] as f32 * 5.0).min(340.0).min(ui.available_width());
                    ui.image((qr.id(), Vec2::splat(side)));
                } else {
                    if ui.add_enabled(!self.busy, primary(ui, "Show pairing QR code")).clicked() { self.start_pair(false); }
                    ui.collapsing("Advanced pairing", |ui| {
                        ui.label("Relay URL");
                        ui.add_enabled(!self.busy, egui::TextEdit::singleline(&mut self.relay).desired_width(ui.available_width()));
                        ui.label("Or paste the invitation shown on your phone");
                        ui.add_enabled(!self.busy, egui::TextEdit::singleline(&mut self.invitation).password(true).desired_width(ui.available_width()));
                        if ui.add_enabled(!self.busy && !self.invitation.is_empty(), egui::Button::new("Pair using phone invitation")).clicked() { self.start_pair(true); }
                    });
                }
                if self.embedded_phone.is_none() && ui.add_enabled(self.emulator.is_none(), egui::Button::new("Open phone emulator")).clicked() { self.launch_emulator(); }
            });
        }
    }

    fn draft_mission(&mut self, draft: String) {
        if self.message.trim().is_empty() {
            self.message = draft;
        } else {
            self.status =
                "Your existing draft was kept. Send or clear it before drafting a mission.".into();
        }
        self.page = Page::Chat;
    }
    fn new_chat(&mut self) {
        if let Some(service) = &self.service {
            let _ = service.send(ServiceCommand::NewConversation);
            self.page = Page::Chat;
        }
    }

    fn send_message(&mut self) {
        if self.online && !self.message.trim().is_empty() && self.message.len() <= 4096 {
            if let Some(service) = &self.service {
                let message = std::mem::take(&mut self.message);
                if let Err(error) = service.send(ServiceCommand::Text(message)) {
                    if let ServiceCommand::Text(text) = error.0 {
                        self.message = text;
                    }
                }
            }
        }
    }

    fn voice_controls(&mut self, ui: &mut egui::Ui, connected: bool) {
        use violet_windows_companion::voice::VoicePhase;
        let colors = palette(ui);
        let phase = self.voice_status.phase;
        if phase == VoicePhase::Disabled {
            if ui
                .add_enabled(connected, egui::Button::new("Voice chat"))
                .clicked()
            {
                if let Some(service) = &self.service {
                    let _ = service.send(ServiceCommand::StartVoice(self.voice_choice));
                    if let Some(phone) = self.embedded_phone.as_mut() {
                        if !phone.audio {
                            phone.audio = true;
                            phone.send(serde_json::json!({"kind":"audio","enabled":true}));
                        }
                        phone.muted = false;
                        phone.send(serde_json::json!({"kind":"mute","enabled":false}));
                        self.phone_visible = true;
                    }
                }
            }
            return;
        }
        card(ui).show(ui, |ui| {
            ui.horizontal_wrapped(|ui| {
                let text = match phase {
                    VoicePhase::Ready => {
                        if self.desktop_session {
                            "Starting microphone…"
                        } else {
                            "Tap the phone microphone to talk"
                        }
                    }
                    VoicePhase::Listening => "Listening",
                    VoicePhase::Capturing => "Hearing you",
                    VoicePhase::Recognizing => "Transcribing",
                    VoicePhase::Thinking => "Thinking",
                    VoicePhase::Speaking => "Speaking",
                    VoicePhase::Interrupted => "Listening to your interruption",
                    VoicePhase::Dictating => "Dictating",
                    VoicePhase::Disabled => unreachable!(),
                };
                let (rect, _) =
                    ui.allocate_exact_size(egui::vec2(52.0, 26.0), egui::Sense::hover());
                let level = f32::from(self.voice_status.level) / 10.0;
                for (index, magnitude) in [0.35_f32, 0.68, 1.0, 0.68, 0.35].iter().enumerate() {
                    let h = 4.0 + 20.0 * magnitude * level;
                    let x = rect.left() + 5.0 + index as f32 * 10.0;
                    let bar = egui::Rect::from_center_size(
                        egui::pos2(x, rect.center().y),
                        egui::vec2(5.0, h),
                    );
                    ui.painter().rect_filled(
                        bar,
                        3.0,
                        if level > 0.0 {
                            colors.accent
                        } else {
                            colors.muted
                        },
                    );
                }
                ui.label(RichText::new(text).strong());
                if let Some(phone) = self.embedded_phone.as_mut() {
                    if ui
                        .button(if phone.muted {
                            "Unmute mic"
                        } else {
                            "Mute mic"
                        })
                        .clicked()
                    {
                        phone.muted = !phone.muted;
                        phone.send(serde_json::json!({"kind":"mute","enabled":phone.muted}));
                    }
                }
                if ui
                    .add_enabled(connected, egui::Button::new("Interrupt"))
                    .clicked()
                {
                    if let Some(service) = &self.service {
                        let _ = service.send(ServiceCommand::InterruptVoice);
                    }
                }
                if ui
                    .add_enabled(connected, egui::Button::new("End voice"))
                    .clicked()
                {
                    if let Some(service) = &self.service {
                        let _ = service.send(ServiceCommand::EndVoice);
                    }
                    if let Some(phone) = self.embedded_phone.as_mut() {
                        phone.muted = true;
                        phone.send(serde_json::json!({"kind":"mute","enabled":true}));
                    }
                }
            });
            if phase == VoicePhase::Ready && !self.desktop_session {
                ui.label(
                    RichText::new("Open Agent on the paired phone or emulator to start listening.")
                        .small()
                        .color(colors.muted),
                );
            }
        });
    }
    fn chat(&mut self, ui: &mut egui::Ui) {
        let colors = palette(ui);
        let connected = self.online && self.service.is_some();
        let pending_build = self.profile.history.iter().any(|turn| {
            service::is_app_build_request(&turn.text)
                && matches!(turn.outcome, Outcome::Queued | Outcome::Running)
        });
        ui.horizontal(|ui| {
            ui.heading(if self.profile.history.is_empty() {
                "Ask Violet"
            } else {
                "Conversation"
            });
            if let Some(provider) = &self.active_provider {
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    ui.small(RichText::new(provider).color(colors.muted));
                });
            }
        });
        let available = (ui.available_height()
            - if self.voice_status.phase == violet_windows_companion::voice::VoicePhase::Disabled {
                154.0
            } else {
                212.0
            })
        .max(80.0);
        let mut retry = None;
        egui::ScrollArea::vertical()
            .id_salt("conversation-timeline")
            .max_height(available)
            .auto_shrink([false, false])
            .stick_to_bottom(true)
            .show(ui, |ui| {
                if self.profile.history.is_empty() {
                    ui.add_space((ui.available_height() * 0.18).min(60.0));
                    ui.vertical_centered(|ui| {
                        ui.label(
                            RichText::new("Violet")
                                .size(36.0)
                                .strong()
                                .color(colors.accent),
                        );
                        ui.add_space(5.0);
                        ui.label(RichText::new("What would you like to do?").size(20.0));
                        ui.add_space(14.0);
                        ui.label(
                            RichText::new("Talk with your agent or create an app for your phone.")
                                .color(colors.muted),
                        );
                        if connected && ui.button("Build a focus timer").clicked() {
                            self.message = "Build me an app: a simple focus timer".into();
                        }
                        if !connected && ui.button("Connect an AI model").clicked() {
                            self.page = Page::Connection;
                        }
                    });
                }
                for turn in &self.profile.history {
                    ui.with_layout(egui::Layout::top_down(egui::Align::RIGHT), |ui| {
                        egui::Frame::new()
                            .fill(colors.hover)
                            .corner_radius(14)
                            .inner_margin(13)
                            .show(ui, |ui| {
                                ui.set_max_width((ui.available_width() * 0.77).max(110.0));
                                ui.label(&turn.text);
                            });
                    });
                    ui.add_space(7.0);
                    if service::is_app_build_request(&turn.text) {
                        if let Some(action) = self.build_card(ui, turn, connected) {
                            retry = Some(action);
                        }
                    } else {
                        ui.label(
                            RichText::new("Violet")
                                .strong()
                                .small()
                                .color(colors.accent),
                        );
                        match &turn.outcome {
                            Outcome::Queued => {
                                ui.label(RichText::new("Waiting to send").color(colors.muted));
                            }
                            Outcome::Running => {
                                if let Some((_, text)) =
                                    self.partial.as_ref().filter(|(id, _)| *id == turn.id)
                                {
                                    ui.label(text);
                                } else {
                                    ui.horizontal(|ui| {
                                        ui.spinner();
                                        ui.label("Thinking…");
                                    });
                                }
                            }
                            Outcome::Done(text) => {
                                ui.label(text);
                            }
                            Outcome::Failed(error) => {
                                ui.label(RichText::new(error).color(colors.danger));
                            }
                        }
                    }
                    ui.add_space(17.0);
                }
            });
        if let Some(action) = retry {
            self.build_action(action);
        }
        ui.add_space(6.0);
        self.voice_controls(ui, connected);
        card(ui).show(ui, |ui| {
            let id = ui.make_persistent_id("message-composer");
            let focused = ui.ctx().memory(|memory| memory.has_focus(id));
            let enter =
                connected && focused && ui.input_mut(|input| take_send_key(&mut input.events));
            ui.add_enabled(
                connected,
                egui::TextEdit::multiline(&mut self.message)
                    .id(id)
                    .hint_text("Ask Violet, or describe an app…")
                    .desired_rows(2)
                    .desired_width(f32::INFINITY)
                    .frame(false),
            );
            ui.horizontal(|ui| {
                let label = self.active_provider.as_deref().unwrap_or("Choose model");
                if ui.button(label).clicked() {
                    self.page = Page::Connection;
                }
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let valid =
                        connected && !self.message.trim().is_empty() && self.message.len() <= 4096;
                    if ui.add_enabled(valid, primary(ui, "Send")).clicked() || (valid && enter) {
                        self.send_message();
                    }
                    if self.message.len() > 4096 {
                        ui.label(RichText::new("Message too long").color(colors.danger));
                    } else if pending_build {
                        ui.label(
                            RichText::new("Build in progress")
                                .small()
                                .color(colors.muted),
                        );
                    }
                });
            });
        });
    }

    fn build_action(&mut self, action: BuildCardAction) {
        match action {
            BuildCardAction::Retry(text) => {
                self.message = text;
                self.send_message();
                self.page = Page::Chat;
            }
            BuildCardAction::Stage(artifact) => {
                self.app_name = artifact.name;
                self.app_title = artifact.title;
                self.app_file = artifact.path.to_string_lossy().into_owned();
                self.page = Page::Apps;
            }
        }
    }

    fn build_card(
        &self,
        ui: &mut egui::Ui,
        turn: &Turn,
        connected: bool,
    ) -> Option<BuildCardAction> {
        let colors = palette(ui);
        let stage = self
            .build_progress
            .as_ref()
            .filter(|(id, _)| *id == turn.id)
            .map(|(_, stage)| *stage);
        let artifact = self.build_artifacts.get(&turn.id);
        let mut action = None;
        card(ui).show(ui, |ui| {
            ui.horizontal(|ui| {
                ui.label(RichText::new("App build").strong().color(colors.accent));
                ui.with_layout(
                    egui::Layout::right_to_left(egui::Align::Center),
                    |ui| match turn.outcome {
                        Outcome::Running => {
                            ui.spinner();
                        }
                        Outcome::Done(_) => {
                            ui.label(
                                RichText::new(if self.desktop_session {
                                    "Package ready"
                                } else {
                                    "Installed"
                                })
                                .small()
                                .color(colors.success),
                            );
                        }
                        Outcome::Failed(_) => {
                            ui.label(
                                RichText::new("Needs attention")
                                    .small()
                                    .color(colors.danger),
                            );
                        }
                        Outcome::Queued => {
                            ui.label(RichText::new("Queued").small().color(colors.muted));
                        }
                    },
                );
            });
            match &turn.outcome {
                Outcome::Queued => {
                    ui.label("Waiting for the agent");
                }
                Outcome::Running => {
                    let text = if stage == Some(service::BuildStage::Installing) {
                        "Installing the checked app on the phone…"
                    } else {
                        "Writing and checking the app with local AI…"
                    };
                    ui.label(text);
                    ui.label(
                        RichText::new(if self.desktop_session {
                            "Generate  ·  Validate  ·  Review"
                        } else {
                            "Generate  ·  Validate  ·  Install"
                        })
                        .small()
                        .color(colors.muted),
                    );
                }
                Outcome::Done(text) => {
                    ui.label(text);
                }
                Outcome::Failed(error) => {
                    ui.label(RichText::new(error).color(colors.danger));
                    if ui
                        .add_enabled(connected, egui::Button::new("Try again"))
                        .clicked()
                    {
                        action = Some(BuildCardAction::Retry(turn.text.clone()));
                    }
                }
            }
            if let Some(artifact) = artifact {
                ui.collapsing("Review generated Python source", |ui| {
                    egui::ScrollArea::both()
                        .id_salt(&turn.id)
                        .max_height(200.0)
                        .show(ui, |ui| {
                            ui.monospace(&artifact.source);
                        });
                });
                if ui.button("Use package in Your apps").clicked() {
                    action = Some(BuildCardAction::Stage(artifact.clone()));
                }
            }
        });
        action
    }

    fn sidebar(&mut self, ui: &mut egui::Ui) {
        let colors = palette(ui);
        ui.horizontal(|ui| {
            ui.label(
                RichText::new("Violet")
                    .strong()
                    .size(23.0)
                    .color(colors.accent),
            );
            ui.label(RichText::new("Windows").small().color(colors.muted));
        });
        ui.add_space(12.0);
        if ui
            .add_enabled(
                self.online && self.service.is_some(),
                egui::Button::new("+  New chat").min_size(egui::vec2(ui.available_width(), 34.0)),
            )
            .clicked()
        {
            self.new_chat();
        }
        if ui
            .add_sized(
                [ui.available_width(), 33.0],
                egui::Button::new("Missions").selected(self.page == Page::Missions),
            )
            .clicked()
        {
            self.page = Page::Missions;
        }
        if ui
            .add_sized(
                [ui.available_width(), 33.0],
                egui::Button::new("Your apps").selected(self.page == Page::Apps),
            )
            .clicked()
        {
            self.page = Page::Apps;
        }
        if ui
            .add_sized(
                [ui.available_width(), 33.0],
                egui::Button::new("Community apps").selected(self.page == Page::Community),
            )
            .clicked()
        {
            self.page = Page::Community;
        }
        let builds = self
            .profile
            .history
            .iter()
            .rev()
            .filter(|turn| service::is_app_build_request(&turn.text))
            .take(3);
        for build in builds {
            let label = build.text.chars().take(34).collect::<String>();
            ui.label(RichText::new(label).small().color(colors.text));
            let status = match build.outcome {
                Outcome::Queued => "Queued",
                Outcome::Running => "Building",
                Outcome::Done(_) => "Installed",
                Outcome::Failed(_) => "Needs attention",
            };
            ui.label(RichText::new(status).small().color(
                if matches!(build.outcome, Outcome::Done(_)) {
                    colors.success
                } else {
                    colors.muted
                },
            ));
        }
        ui.add_space(12.0);
        ui.label(RichText::new("Chats").small().strong().color(colors.muted));
        let title = self
            .profile
            .history
            .first()
            .map(|turn| turn.text.chars().take(34).collect::<String>())
            .unwrap_or_else(|| "Current conversation".into());
        if ui
            .add_sized(
                [ui.available_width(), 32.0],
                egui::Button::new(title).selected(self.page == Page::Chat),
            )
            .clicked()
        {
            self.page = Page::Chat;
        }
        let mut archive_choice = None;
        egui::ScrollArea::vertical()
            .id_salt("sidebar-archives")
            .max_height((ui.available_height() - 100.0).max(70.0))
            .show(ui, |ui| {
                for archive in self.archives.iter().take(18) {
                    if ui
                        .add_sized(
                            [ui.available_width(), 31.0],
                            egui::Button::new(archive.title.chars().take(36).collect::<String>())
                                .selected(
                                    self.page == Page::History
                                        && self.selected_archive.as_ref() == Some(&archive.scope),
                                ),
                        )
                        .clicked()
                    {
                        archive_choice = Some(archive.scope.clone());
                    }
                }
            });
        if let Some(scope) = archive_choice {
            self.page = Page::History;
            self.select_archive(scope);
        }
        if ui.button("All conversations").clicked() {
            self.page = Page::History;
            self.refresh_archives();
        }
        ui.with_layout(egui::Layout::bottom_up(egui::Align::LEFT), |ui| {
            if ui.button("Connection & models").clicked() {
                self.page = Page::Connection;
            }
            if self.embedded_phone.is_none()
                && ui
                    .add_enabled(
                        self.emulator.is_none(),
                        egui::Button::new("Open phone emulator"),
                    )
                    .clicked()
            {
                self.launch_emulator();
            }
        });
    }

    fn phone_workspace(&mut self, ui: &mut egui::Ui) {
        let colors = palette(ui);
        if let Some(phone) = self.embedded_phone.as_mut() {
            ui.heading("Violet phone");
            ui.columns(2, |columns| {
                phone.show(&mut columns[0]);
                card(&columns[1]).show(&mut columns[1], |ui| {
                    ui.heading("Connection");
                    ui.label(
                        self.profile
                            .name
                            .as_deref()
                            .unwrap_or("Virtual Violet phone"),
                    );
                    ui.label(
                        RichText::new(if self.online {
                            "Agent connected"
                        } else {
                            "Start a model to connect the agent"
                        })
                        .color(if self.online {
                            colors.success
                        } else {
                            colors.muted
                        }),
                    );
                    ui.label("ARM64 emulator");
                    if let Some(provider) = &self.active_provider {
                        ui.label(format!("Model: {provider}"));
                    }
                });
                columns[1].add_space(14.0);
                if columns[1].button("Connection & models").clicked() {
                    self.page = Page::Connection;
                }
                if columns[1].button("Your apps").clicked() {
                    self.page = Page::Apps;
                }
            });
        } else {
            ui.heading("Violet phone");
            ui.add_space(12.0);
            card(ui).show(ui, |ui| {
                ui.label(
                    RichText::new(self.profile.name.as_deref().unwrap_or("No phone paired"))
                        .strong(),
                );
                ui.label(if self.online && !self.desktop_session {
                    "Connected to your phone"
                } else {
                    "Connect to your phone or start the emulator."
                });
                if ui
                    .add_enabled(self.emulator.is_none(), primary(ui, "Open phone emulator"))
                    .clicked()
                {
                    self.launch_emulator();
                }
                if ui.button("Pair or configure phone").clicked() {
                    self.page = Page::Connection;
                }
            });
        }
    }

    fn refresh_archives(&mut self) {
        if let Some(service) = self.service.as_ref() {
            let _ = service.send(ServiceCommand::ListArchives);
        } else if !self.busy {
            let desktop = self.desktop_session;
            self.start(move |store, profile, tx, _| {
                let archives = if desktop {
                    let local = Store::open(store.root().join("standalone"))?;
                    local.list_archives(&local.load()?)?
                } else {
                    store.list_archives(profile)?
                };
                let _ = tx.send(Update::Archives(archives));
                Ok(())
            });
        }
    }

    fn select_archive(&mut self, scope: String) {
        self.selected_archive = Some(scope.clone());
        self.archive = None;
        if let Some(service) = self.service.as_ref() {
            let _ = service.send(ServiceCommand::ReadArchive(scope));
        } else if !self.busy {
            let desktop = self.desktop_session;
            self.start(move |store, profile, tx, _| {
                let archive = if desktop {
                    let local = Store::open(store.root().join("standalone"))?;
                    local.read_archive(&local.load()?, &scope)?
                } else {
                    store.read_archive(profile, &scope)?
                };
                let _ = tx.send(Update::Archived(archive));
                Ok(())
            });
        }
    }

    fn history(&mut self, ui: &mut egui::Ui) {
        let colors = palette(ui);
        ui.horizontal(|ui| {
            ui.heading("Chats");
            if self.selected_archive.is_some() && ui.button("All chats").clicked() {
                self.selected_archive = None;
                self.archive = None;
            }
            if ui
                .add_enabled(
                    !self.busy || self.service.is_some(),
                    egui::Button::new("Refresh"),
                )
                .clicked()
            {
                self.refresh_archives();
            }
        });
        if let Some(archive) = &self.archive {
            if let Some(summary) = self
                .archives
                .iter()
                .find(|item| item.scope == archive.scope)
            {
                ui.label(RichText::new(&summary.title).size(20.0).strong());
            }
            egui::ScrollArea::vertical()
                .id_salt("archive-turns")
                .show(ui, |ui| {
                    for turn in &archive.turns {
                        ui.with_layout(egui::Layout::top_down(egui::Align::RIGHT), |ui| {
                            egui::Frame::new()
                                .fill(colors.hover)
                                .corner_radius(12)
                                .inner_margin(12)
                                .show(ui, |ui| {
                                    ui.set_max_width((ui.available_width() * 0.8).max(100.0));
                                    ui.label(&turn.text);
                                });
                        });
                        ui.add_space(8.0);
                        ui.label(
                            RichText::new("Violet")
                                .small()
                                .strong()
                                .color(colors.accent),
                        );
                        match &turn.outcome {
                            Outcome::Done(text) => {
                                ui.label(text);
                            }
                            Outcome::Failed(error) => {
                                ui.label(RichText::new(error).color(colors.danger));
                            }
                            Outcome::Queued | Outcome::Running => {
                                ui.label(RichText::new("Conversation ended").color(colors.muted));
                            }
                        }
                        ui.add_space(15.0);
                    }
                });
        } else if self.selected_archive.is_some() {
            ui.spinner();
            ui.label("Loading conversation…");
        } else if self.archives.is_empty() {
            ui.label(
                RichText::new("Previous conversations will appear here when you start a new chat.")
                    .color(colors.muted),
            );
        } else {
            let mut selected = None;
            egui::ScrollArea::vertical()
                .id_salt("archive-list")
                .show(ui, |ui| {
                    for archive in &self.archives {
                        card(ui).show(ui, |ui| {
                            if ui
                                .add_enabled(
                                    !self.busy || self.service.is_some(),
                                    egui::Button::new(RichText::new(&archive.title).strong())
                                        .frame(false),
                                )
                                .clicked()
                            {
                                selected = Some(archive.scope.clone());
                            }
                            ui.label(
                                RichText::new(format!("{} turns", archive.turns))
                                    .small()
                                    .color(colors.muted),
                            );
                        });
                    }
                });
            if let Some(scope) = selected {
                self.select_archive(scope);
            }
        }
    }

    fn apps(&mut self, ui: &mut egui::Ui) {
        let colors = palette(ui);
        ui.heading("Your apps");
        let mut retry = None;
        let connected = self.online && self.service.is_some();
        let builds = self
            .profile
            .history
            .iter()
            .rev()
            .filter(|turn| service::is_app_build_request(&turn.text))
            .take(6);
        for turn in builds {
            if let Some(action) = self.build_card(ui, turn, connected) {
                retry = Some(action);
            }
        }
        if let Some(action) = retry {
            self.build_action(action);
        }
        if !self
            .profile
            .history
            .iter()
            .any(|turn| service::is_app_build_request(&turn.text))
        {
            card(ui).show(ui, |ui| {
                ui.label(RichText::new("Build something for your phone").strong());
                ui.label(
                    RichText::new(
                        "Describe an app in a conversation and follow its progress here.",
                    )
                    .small()
                    .color(colors.muted),
                );
                if ui.button("Go to agent").clicked() {
                    self.page = Page::Chat;
                }
            });
        }
        ui.add_space(12.0);
        let available = self.profile.name.is_some() && !self.busy;
        let install_available = self.profile.name.is_some()
            && (!self.busy || self.online && self.service.is_some() && !self.desktop_session)
            && !self.package_installing;
        if !self.app_file.is_empty() {
            card(ui).show(ui, |ui| {
                ui.label(RichText::new("Package ready").strong());
                ui.label(format!("{} · {}", self.app_title, self.app_name));
                if self.package_installing {
                    ui.spinner();
                } else if ui
                    .add_enabled(
                        install_available
                            && !self.app_name.is_empty()
                            && !self.app_title.is_empty(),
                        primary(ui, "Install on phone"),
                    )
                    .clicked()
                {
                    self.start_install();
                }
            });
        }
        ui.horizontal_wrapped(|ui| {
            ui.label(RichText::new("Installed on the phone").strong().size(18.0));
            if ui
                .add_enabled(
                    available || self.online && self.service.is_some(),
                    egui::Button::new("Refresh"),
                )
                .clicked()
            {
                self.refresh_apps();
            }
        });
        if self.busy {
            ui.label(
                RichText::new("Stop the companion before managing installed packages.")
                    .small()
                    .color(colors.muted),
            );
        }
        let mut action = None;
        if let Some(apps) = self
            .inventory
            .as_ref()
            .and_then(|inventory| inventory["apps"].as_array())
        {
            if apps.is_empty() {
                ui.label(RichText::new("No installed apps reported.").color(colors.muted));
            }
            for app in apps {
                let name = app["name"].as_str().unwrap_or("");
                let title = app["title"].as_str().unwrap_or(name);
                if name.is_empty() {
                    continue;
                }
                card(ui).show(ui, |ui| {
                    ui.horizontal_wrapped(|ui| {
                        ui.vertical(|ui| {
                            ui.label(RichText::new(title).strong());
                            ui.label(RichText::new(name).small().color(colors.muted));
                        });
                        if ui
                            .add_enabled(available, egui::Button::new("Open"))
                            .clicked()
                        {
                            action = Some((install::AppAction::Open, name.to_owned()));
                        }
                        if ui
                            .add_enabled(
                                available && name != "agent",
                                egui::Button::new("Uninstall"),
                            )
                            .clicked()
                        {
                            action = Some((install::AppAction::Uninstall, name.to_owned()));
                        }
                    });
                });
            }
        } else {
            ui.label(
                RichText::new("Refresh to see the apps installed on this phone.")
                    .color(colors.muted),
            );
        }
        if let Some((action, name)) = action {
            let confirmed = matches!(action, install::AppAction::Open)
                || rfd::MessageDialog::new()
                    .set_title("Uninstall phone app?")
                    .set_description(format!(
                        "Remove {name} and its app data from the paired phone?"
                    ))
                    .set_buttons(rfd::MessageButtons::YesNo)
                    .show()
                    == rfd::MessageDialogResult::Yes;
            if confirmed {
                self.app_action(action, name);
            }
        }
        ui.add_space(12.0);
        egui::CollapsingHeader::new("Build and install manually")
            .default_open(false)
            .show(ui, |ui| {
                card(ui).show(ui, |ui| {
                    ui.label("Prepare a Python bundle or a native ARM package.");
                    ui.horizontal_wrapped(|ui| {
                        if ui
                            .add_enabled(!self.busy, egui::Button::new("Build Python bundle…"))
                            .clicked()
                        {
                            self.build_app_package(None);
                        }
                        for (architecture, label) in
                            [("aarch64", "Build ARM64…"), ("aarch32", "Build ARM32…")]
                        {
                            if ui
                                .add_enabled(!self.busy, egui::Button::new(label))
                                .clicked()
                            {
                                self.build_app_package(Some(architecture));
                            }
                        }
                        if ui
                            .add_enabled(available, egui::Button::new("Install Python runtime"))
                            .clicked()
                        {
                            self.install_python_runtime();
                        }
                    });
                    ui.collapsing("Generate a package with local AI", |ui| {
                        ui.label("Choose a local model in Settings and describe the app.");
                        ui.add(
                            egui::TextEdit::multiline(&mut self.app_prompt)
                                .hint_text("A touchscreen stopwatch with start and reset buttons")
                                .desired_rows(3)
                                .desired_width(f32::INFINITY),
                        );
                        if ui
                            .add_enabled(
                                !self.busy
                                    && !self.selected_model.trim().is_empty()
                                    && !self.app_prompt.trim().is_empty(),
                                egui::Button::new("Generate app…"),
                            )
                            .clicked()
                        {
                            self.generate_app_package();
                        }
                    });
                    ui.label("App name");
                    ui.add(
                        egui::TextEdit::singleline(&mut self.app_name)
                            .hint_text("hello")
                            .desired_width(f32::INFINITY),
                    );
                    ui.label("Title");
                    ui.add(
                        egui::TextEdit::singleline(&mut self.app_title)
                            .hint_text("Hello Violet")
                            .desired_width(f32::INFINITY),
                    );
                    ui.label("Package");
                    ui.horizontal(|ui| {
                        let width = (ui.available_width() - 92.0).max(80.0);
                        ui.add(egui::TextEdit::singleline(&mut self.app_file).desired_width(width));
                        if ui
                            .add_enabled(!self.busy, egui::Button::new("Browse…"))
                            .clicked()
                        {
                            if let Some(path) = rfd::FileDialog::new().pick_file() {
                                self.app_file = path.to_string_lossy().into_owned();
                            }
                        }
                    });
                    let valid = available
                        && !self.app_name.is_empty()
                        && !self.app_title.is_empty()
                        && !self.app_file.is_empty();
                    if ui
                        .add_enabled(valid, primary(ui, "Send and install"))
                        .clicked()
                    {
                        self.start_install();
                    }
                });
            });
    }
}

impl Drop for Desktop {
    fn drop(&mut self) {
        self.cancel.store(true, Ordering::Relaxed);
    }
}

impl Desktop {
    fn sidebar_shown(&self, compact: bool) -> bool {
        self.sidebar_visible
            && !(compact
                && self.embedded_phone.is_some()
                && self.phone_visible
                && self.page != Page::Phone)
    }

    fn render(&mut self, ctx: &egui::Context) {
        self.process_updates(ctx);
        if self.busy || self.emulator.is_some() {
            ctx.request_repaint_after(Duration::from_millis(100));
        }
        if let Some(child) = self.emulator.as_mut() {
            if let Ok(Some(status)) = child.try_wait() {
                self.emulator = None;
                if status.success() {
                    self.status = "Emulator stopped".into();
                } else {
                    self.error = Some(
                        "Emulator failed. See Windows Emulator/launcher.log in LocalAppData."
                            .into(),
                    );
                }
            }
        }
        let colors = Palette::new(ctx.style().visuals.dark_mode);
        let previous_page = self.page;
        let compact = ctx.input(|input| input.screen_rect().width() < 960.0);
        egui::TopBottomPanel::top("workspace-toolbar")
            .frame(
                egui::Frame::new()
                    .fill(colors.background)
                    .inner_margin(12)
                    .stroke(egui::Stroke::new(1.0_f32, colors.border)),
            )
            .show(ctx, |ui| {
                ui.horizontal(|ui| {
                    if ui
                        .button(if self.sidebar_shown(compact) {
                            "Hide sidebar"
                        } else {
                            "Show sidebar"
                        })
                        .clicked()
                    {
                        if self.sidebar_shown(compact) {
                            self.sidebar_visible = false;
                        } else {
                            self.sidebar_visible = true;
                            if compact && self.page != Page::Phone && self.embedded_phone.is_some()
                            {
                                self.phone_visible = false;
                                if let Some(phone) = self.embedded_phone.as_mut() {
                                    phone.release_touch();
                                }
                            }
                        }
                    }
                    if ui
                        .selectable_label(self.page == Page::Chat, "Agent")
                        .clicked()
                    {
                        self.page = Page::Chat;
                    }
                    if ui
                        .selectable_label(self.page == Page::Phone, "Violet phone")
                        .clicked()
                    {
                        self.page = Page::Phone;
                    }
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        let previous = self.appearance;
                        egui::ComboBox::from_id_salt("appearance")
                            .selected_text(match self.appearance {
                                egui::ThemePreference::System => "System",
                                egui::ThemePreference::Light => "Light",
                                egui::ThemePreference::Dark => "Dark",
                            })
                            .width(80.0)
                            .show_ui(ui, |ui| {
                                for (mode, label) in [
                                    (egui::ThemePreference::System, "System"),
                                    (egui::ThemePreference::Light, "Light"),
                                    (egui::ThemePreference::Dark, "Dark"),
                                ] {
                                    ui.selectable_value(&mut self.appearance, mode, label);
                                }
                            });
                        if previous != self.appearance {
                            ctx.set_theme(self.appearance);
                            let text = match self.appearance {
                                egui::ThemePreference::System => "system",
                                egui::ThemePreference::Light => "light",
                                egui::ThemePreference::Dark => "dark",
                            };
                            if let Err(error) =
                                std::fs::write(self.root.join("appearance.txt"), text)
                            {
                                self.error = Some(format!("Could not save appearance: {error}"));
                            }
                        }
                        if ui
                            .selectable_label(self.page == Page::Connection, "Settings")
                            .clicked()
                        {
                            self.page = Page::Connection;
                        }
                        if self.embedded_phone.is_some() && self.page != Page::Phone {
                            if ui
                                .selectable_label(self.phone_visible, "Phone panel")
                                .clicked()
                            {
                                self.phone_visible = !self.phone_visible;
                                if !self.phone_visible {
                                    if let Some(phone) = self.embedded_phone.as_mut() {
                                        phone.release_touch();
                                    }
                                }
                            }
                        }
                    });
                });
            });
        if self.sidebar_shown(compact) {
            egui::SidePanel::left("navigation")
                .resizable(true)
                .default_width(218.0)
                .min_width(170.0)
                .max_width(285.0)
                .frame(egui::Frame::new().fill(colors.rail).inner_margin(14))
                .show(ctx, |ui| self.sidebar(ui));
        }
        if previous_page != self.page && (previous_page == Page::Phone || self.page == Page::Phone)
        {
            if let Some(phone) = self.embedded_phone.as_mut() {
                phone.release_touch();
            }
        }
        if self.page != Page::Phone && self.phone_visible {
            if let Some(phone) = self.embedded_phone.as_mut() {
                egui::SidePanel::right("embedded_phone")
                    .resizable(true)
                    .default_width(310.0)
                    .min_width(220.0)
                    .max_width(440.0)
                    .frame(egui::Frame::new().fill(colors.rail).inner_margin(12))
                    .show(ctx, |ui| phone.show(ui));
            }
        }
        if let Some(phone) = self.embedded_phone.as_ref() {
            if let Some(reader) = phone.reader.as_ref() {
                reader.visible(self.page == Page::Phone || self.phone_visible);
            }
            if phone.pressed {
                ctx.request_repaint_after(Duration::from_millis(16));
            }
        }
        egui::TopBottomPanel::bottom("workspace-status")
            .frame(egui::Frame::new().fill(colors.rail).inner_margin(8))
            .show(ctx, |ui| {
                ui.horizontal(|ui| {
                    ui.label(RichText::new(if self.online { "●" } else { "○" }).color(
                        if self.online {
                            colors.success
                        } else {
                            colors.muted
                        },
                    ));
                    ui.label(RichText::new(&self.status).small().color(colors.muted));
                    if self.busy {
                        ui.spinner();
                        if ui.small_button("Stop").clicked() {
                            self.cancel.store(true, Ordering::Relaxed);
                        }
                    }
                });
                if let Some(error) = &self.error {
                    ui.label(RichText::new(error).small().color(colors.danger));
                }
            });
        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(colors.background).inner_margin(22))
            .show(ctx, |ui| match self.page {
                Page::Chat => self.chat(ui),
                Page::Phone => self.phone_workspace(ui),
                Page::History => self.history(ui),
                Page::Community => {
                    let prepared = egui::ScrollArea::vertical()
                        .id_salt("community-catalog")
                        .show(ui, |ui| self.community.show(ui, &self.root))
                        .inner;
                    if let Some(app) = prepared {
                        self.app_name = app.name;
                        self.app_title = app.title;
                        self.app_file = app.path.to_string_lossy().into_owned();
                        self.page = Page::Apps;
                        self.status = "Community package ready to review and install".into();
                    }
                }
                Page::Missions => {
                    let draft = egui::ScrollArea::vertical()
                        .id_salt("missions-page")
                        .show(ui, |ui| self.missions.show(ui))
                        .inner;
                    if let Some(draft) = draft {
                        self.draft_mission(draft);
                    }
                }
                Page::Connection => {
                    egui::ScrollArea::vertical()
                        .id_salt("connection-settings")
                        .show(ui, |ui| self.connection(ui));
                }
                Page::Apps => {
                    egui::ScrollArea::vertical()
                        .id_salt("apps-page")
                        .show(ui, |ui| self.apps(ui));
                }
            });
    }
}

impl eframe::App for Desktop {
    fn update(&mut self, ctx: &egui::Context, _: &mut eframe::Frame) {
        self.render(ctx);
    }
}
fn notify(tx: &mpsc::Sender<Update>, text: &str, online: bool) {
    let _ = tx.send(Update::Status(text.to_owned(), online));
}

fn connect(
    store: &Store,
    profile: &mut Profile,
    tx: &mpsc::Sender<Update>,
    cancel: &AtomicBool,
) -> Result<(Client, Value)> {
    let peer = profile.peer.as_ref().ok_or("Pair a Violet phone first")?;
    notify(tx, "Connecting to the paired phone…", false);
    let mut client = Client::connect(profile.identity(), peer);
    let hello = client.wait_hello_controlled(Duration::from_secs(45), cancel)?;
    if let Some(peer) = profile.peer.as_mut() {
        peer.confirmed = true;
        if let Some(name) = hello["name"].as_str() {
            peer.name = name.chars().take(64).collect();
        }
    }
    store.save(profile)?;
    client.announce(false)?;
    Ok((client, hello))
}

fn qr_texture(ctx: &egui::Context, code: &str) -> Result<egui::TextureHandle> {
    let qr = QrCode::encode_text(code, QrCodeEcc::Low).map_err(|_| "Invitation is too large")?;
    let side = (qr.size() + 8) as usize;
    let mut rgba = Vec::with_capacity(side * side * 4);
    for y in -4..qr.size() + 4 {
        for x in -4..qr.size() + 4 {
            let value = if qr.get_module(x, y) { 0 } else { 255 };
            rgba.extend_from_slice(&[value, value, value, 255]);
        }
    }
    let image = egui::ColorImage::from_rgba_unmultiplied([side, side], &rgba);
    Ok(ctx.load_texture("pairing-qr", image, egui::TextureOptions::NEAREST))
}

fn run_app_generator(
    mut command: std::process::Command,
    prompt: String,
    cancel: &AtomicBool,
) -> Result<()> {
    use std::io::{Read, Write};
    use std::process::Stdio;
    let mut child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()?;
    let mut stdin = child
        .stdin
        .take()
        .ok_or("App generator input unavailable")?;
    let mut stderr = child
        .stderr
        .take()
        .ok_or("App generator error stream unavailable")?;
    let writer = std::thread::spawn(move || stdin.write_all(prompt.as_bytes()));
    let reader = std::thread::spawn(move || -> std::io::Result<Vec<u8>> {
        let mut diagnostic = Vec::new();
        stderr.by_ref().take(8192).read_to_end(&mut diagnostic)?;
        // Keep draining after the diagnostic limit so the process can exit.
        std::io::copy(&mut stderr, &mut std::io::sink())?;
        Ok(diagnostic)
    });
    let status: Result<_> = loop {
        if cancel.load(Ordering::Relaxed) {
            break Err("App generation cancelled".into());
        }
        match child.try_wait() {
            Ok(Some(status)) => break Ok(status),
            Ok(None) => std::thread::sleep(Duration::from_millis(50)),
            Err(error) => break Err(error.into()),
        }
    };
    if status.is_err() {
        let _ = child.kill();
        let _ = child.wait();
    }
    let written = writer
        .join()
        .map_err(|_| "App generator input writer stopped");
    let diagnostic = reader
        .join()
        .map_err(|_| "App generator diagnostic reader stopped");
    if !status?.success() {
        return Err(format!(
            "App generation failed: {}",
            String::from_utf8_lossy(&diagnostic??).trim()
        )
        .into());
    }
    written??;
    diagnostic??;
    Ok(())
}

#[cfg(test)]
mod generator_tests {
    use super::*;
    #[test]
    fn large_diagnostic_does_not_block_generator_exit() {
        let mut command = std::process::Command::new("python");
        command.args([
            "-c",
            "import sys; sys.stdin.read(); sys.stderr.write('x' * 50000); sys.exit(1)",
        ]);
        let error = run_app_generator(command, "test".into(), &AtomicBool::new(false))
            .unwrap_err()
            .to_string();
        assert!(error.starts_with("App generation failed:"));
        assert!(error.len() < 8300);
    }
}

#[cfg(test)]
mod workspace_tests {
    use super::*;

    fn fixture(ctx: &egui::Context) -> Desktop {
        let root = std::env::temp_dir().join(format!(
            "violet-layout-{}",
            violet_windows_companion::secure::hex(&violet_windows_companion::secure::random::<8>())
        ));
        let profile = ViewProfile {
            name: Some("Preview phone".into()),
            confirmed: true,
            history: vec![
                Turn {
                    id: "chat".into(),
                    text: "Hello Violet".into(),
                    outcome: Outcome::Done("Hello. What should we build?".into()),
                },
                Turn {
                    id: "build".into(),
                    text: "Build me an app: a focus timer".into(),
                    outcome: Outcome::Running,
                },
            ],
        };
        let archives = vec![ArchiveSummary {
            scope: "old".into(),
            title: "Earlier chat".into(),
            ended_at: 0,
            turns: 2,
        }];
        let mut desktop = Desktop::from_profile(
            ctx,
            root.clone(),
            Some(root.join("emulator")),
            profile,
            archives,
            None,
        );
        desktop.online = true;
        desktop.embedded_phone.as_mut().unwrap().texture = Some(ctx.load_texture(
            "preview-guest-frame",
            egui::ColorImage::new([72, 160], Color32::from_rgb(54, 65, 80)),
            egui::TextureOptions::LINEAR,
        ));
        desktop
    }

    fn painted_text(shape: &egui::epaint::Shape, text: &mut String) {
        match shape {
            egui::epaint::Shape::Text(shape) => {
                text.push_str(shape.galley.text());
                text.push('\n');
            }
            egui::epaint::Shape::Vec(shapes) => {
                for shape in shapes {
                    painted_text(shape, text);
                }
            }
            _ => {}
        }
    }

    #[test]
    fn renders_workspace_in_both_themes_at_supported_sizes() {
        let ctx = egui::Context::default();
        let mut desktop = fixture(&ctx);
        desktop.build_progress = Some(("build".into(), service::BuildStage::Installing));
        for theme in [egui::ThemePreference::Light, egui::ThemePreference::Dark] {
            ctx.set_theme(theme);
            desktop.appearance = theme;
            for size in [[1280.0, 760.0], [980.0, 680.0], [760.0, 540.0]] {
                for (page, expected) in [
                    (Page::Chat, "Conversation"),
                    (Page::Phone, "Violet phone"),
                    (Page::Missions, "Missions"),
                    (Page::Community, "Community apps"),
                    (Page::Apps, "Your apps"),
                    (Page::History, "Chats"),
                    (Page::Connection, "Your Violet phone"),
                ] {
                    desktop.page = page;
                    let output = ctx.run(
                        egui::RawInput {
                            screen_rect: Some(egui::Rect::from_min_size(
                                egui::Pos2::ZERO,
                                egui::vec2(size[0], size[1]),
                            )),
                            ..Default::default()
                        },
                        |ctx| desktop.render(ctx),
                    );
                    let mut text = String::new();
                    for clipped in &output.shapes {
                        painted_text(&clipped.shape, &mut text);
                    }
                    assert!(
                        text.contains(expected),
                        "missing {expected} at {size:?} ({theme:?}); painted: {text}"
                    );
                    if page == Page::Chat && size[0] >= 980.0 {
                        assert!(
                            text.contains("Installing the checked app"),
                            "missing active build state"
                        );
                    }
                    let primitives = ctx.tessellate(output.shapes, output.pixels_per_point);
                    assert!(!primitives.is_empty());
                }
            }
        }
    }

    #[test]
    fn plain_enter_sends_but_shift_enter_remains_for_multiline_input() {
        let key = |modifiers| egui::Event::Key {
            key: egui::Key::Enter,
            physical_key: None,
            pressed: true,
            repeat: false,
            modifiers,
        };
        let mut events = vec![
            key(egui::Modifiers::SHIFT),
            key(egui::Modifiers::ALT),
            key(egui::Modifiers::NONE),
        ];
        assert!(take_send_key(&mut events));
        assert_eq!(events.len(), 2);
        assert!(!take_send_key(&mut events));
    }

    #[test]
    fn reviewed_build_stages_package_without_contacting_phone() {
        let ctx = egui::Context::default();
        let mut desktop = fixture(&ctx);
        desktop.desktop_session = true;
        desktop.build_action(BuildCardAction::Stage(service::BuildArtifact {
            id: "turn".into(),
            name: "app123".into(),
            title: "Counter".into(),
            path: PathBuf::from("counter.vbdl"),
            source: "import violet".into(),
        }));
        assert!(desktop.page == Page::Apps);
        assert_eq!(desktop.app_name, "app123");
        assert_eq!(desktop.app_title, "Counter");
        assert_eq!(desktop.app_file, "counter.vbdl");
        assert!(!desktop.package_installing);
    }

    #[test]
    fn mission_draft_does_not_overwrite_unsent_message() {
        let ctx = egui::Context::default();
        let mut desktop = fixture(&ctx);
        desktop.message = "my existing message".into();
        desktop.draft_mission("Build me an app: Timer".into());
        assert_eq!(desktop.message, "my existing message");
        desktop.message.clear();
        desktop.draft_mission("Build me an app: Timer".into());
        assert_eq!(desktop.message, "Build me an app: Timer");
        assert!(desktop.page == Page::Chat);
    }
    #[test]
    fn message_is_preserved_when_service_disappears() {
        let ctx = egui::Context::default();
        let mut desktop = fixture(&ctx);
        let (tx, rx) = mpsc::channel();
        desktop.service = Some(tx);
        desktop.message = "hello".into();
        desktop.send_message();
        assert!(matches!(rx.try_recv(), Ok(ServiceCommand::Text(text)) if text == "hello"));
        assert!(desktop.message.is_empty());
        drop(rx);
        desktop.message = "retain this".into();
        desktop.send_message();
        assert_eq!(desktop.message, "retain this");
    }
}
fn main() -> eframe::Result {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let root = if args.len() >= 2 && args[0] == "--profile" {
        PathBuf::from(&args[1])
    } else {
        Store::default_path().expect("Local application data directory unavailable")
    };
    let emulator_session =
        (args.len() == 4 && args[2] == "--emulator-session").then(|| PathBuf::from(&args[3]));
    let pc_model = args
        .windows(2)
        .find(|pair| pair[0] == "--pc-chat")
        .map(|pair| pair[1].to_string_lossy().into_owned());
    let window_width = if emulator_session.is_some() {
        1280.0
    } else {
        980.0
    };
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_inner_size([window_width, 760.0])
            .with_min_inner_size([760.0, 540.0]),
        ..Default::default()
    };
    eframe::run_native(
        if emulator_session.is_some() {
            "Violet for Windows — Emulator"
        } else {
            "Violet for Windows"
        },
        options,
        Box::new(move |cc| {
            let mut desktop = Desktop::new(&cc.egui_ctx, root, emulator_session);
            if let Some(model) = pc_model {
                desktop.selected_model = model.clone();
                desktop.local_models.push(model.clone());
                desktop.start_chat_service(ProviderSelection::Ollama(model), true);
            }
            Ok(Box::new(desktop))
        }),
    )
}
