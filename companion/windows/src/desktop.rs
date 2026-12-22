#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]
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

const ACCENT: Color32 = Color32::from_rgb(181, 156, 252);
const GREEN: Color32 = Color32::from_rgb(124, 211, 166);
const MUTED: Color32 = Color32::from_rgb(183, 175, 203);
const BACKGROUND: Color32 = Color32::from_rgb(21, 18, 32);
const TEXT: Color32 = Color32::from_rgb(239, 235, 248);
const PANEL: Color32 = Color32::from_rgb(29, 25, 41);

#[derive(Clone, Copy, PartialEq)]
enum Page {
    Connection,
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
    Archives(Vec<ArchiveSummary>),
    Archived(ArchivedConversation),
    ArchiveError(String),
    Apps(Value),
    BuiltPackage(PathBuf),
    Models(Vec<String>),
    Done(std::result::Result<(), String>),
}

struct EmbeddedPhone {
    directory: PathBuf,
    texture: Option<egui::TextureHandle>,
    frame_time: Option<std::time::SystemTime>,
    pressed: bool,
    audio: bool,
    error: Option<String>,
}

impl EmbeddedPhone {
    fn new(directory: PathBuf) -> Self {
        Self {
            directory,
            texture: None,
            frame_time: None,
            pressed: false,
            audio: false,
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

    fn show(&mut self, ui: &mut egui::Ui) {
        ui.label(RichText::new("Violet phone").strong().size(22.0));
        let path = self.directory.join("frame.png");
        if let Ok(modified) = std::fs::metadata(&path).and_then(|meta| meta.modified()) {
            if self.frame_time != Some(modified) {
                if let Ok(image) = image::open(&path) {
                    let rgba = image.into_rgba8();
                    let size = [rgba.width() as usize, rgba.height() as usize];
                    let frame = egui::ColorImage::from_rgba_unmultiplied(size, rgba.as_raw());
                    if let Some(texture) = self.texture.as_mut() {
                        texture.set(frame, egui::TextureOptions::LINEAR);
                    } else {
                        self.texture = Some(ui.ctx().load_texture(
                            "violet-embedded-screen",
                            frame,
                            egui::TextureOptions::LINEAR,
                        ));
                    }
                    self.frame_time = Some(modified);
                }
            }
        }
        if let Some(texture) = self.texture.as_ref() {
            let width = ui
                .available_width()
                .min((ui.available_height() - 86.0).max(180.0) * 720.0 / 1600.0);
            let size = egui::vec2(width, width * 1600.0 / 720.0);
            let response =
                ui.add(egui::Image::new((texture.id(), size)).sense(egui::Sense::click_and_drag()));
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
                self.send(serde_json::json!({"kind":"touch","x":0,"y":0,"down":false}));
                self.pressed = false;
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
            ui.colored_label(Color32::LIGHT_RED, error);
        }
    }
}
struct Desktop {
    root: PathBuf,
    page: Page,
    profile: ViewProfile,
    partial: Option<(String, String)>,
    archives: Vec<ArchiveSummary>,
    selected_archive: Option<String>,
    archive: Option<ArchivedConversation>,
    local_models: Vec<String>,
    enable_voice: bool,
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
    app_name: String,
    app_title: String,
    app_file: String,
    app_prompt: String,
}

impl Desktop {
    fn new(
        cc: &eframe::CreationContext<'_>,
        root: PathBuf,
        emulator_session: Option<PathBuf>,
    ) -> Self {
        let mut visuals = egui::Visuals::dark();
        visuals.panel_fill = BACKGROUND;
        visuals.override_text_color = Some(TEXT);
        visuals.window_fill = PANEL;
        visuals.extreme_bg_color = Color32::from_rgb(14, 12, 24);
        visuals.selection.bg_fill = Color32::from_rgb(92, 64, 155);
        visuals.widgets.active.bg_fill = Color32::from_rgb(88, 60, 142);
        visuals.widgets.hovered.bg_fill = Color32::from_rgb(62, 46, 94);
        visuals.widgets.inactive.bg_fill = PANEL;
        cc.egui_ctx.set_visuals(visuals);
        let mut style = (*cc.egui_ctx.style()).clone();
        style.spacing.item_spacing = Vec2::new(10.0, 10.0);
        style.spacing.button_padding = Vec2::new(15.0, 10.0);
        for (style_type, size) in [
            (egui::TextStyle::Heading, 28.0),
            (egui::TextStyle::Body, 16.0),
            (egui::TextStyle::Button, 15.0),
            (egui::TextStyle::Small, 13.0),
            (egui::TextStyle::Monospace, 14.0),
        ] {
            let family = if style_type == egui::TextStyle::Monospace {
                egui::FontFamily::Monospace
            } else {
                egui::FontFamily::Proportional
            };
            style
                .text_styles
                .insert(style_type, egui::FontId::new(size, family));
        }
        cc.egui_ctx.set_style(style);
        let (tx, rx) = mpsc::channel();
        let loaded = Store::open(root.clone()).and_then(|store| store.load());
        let (profile, error) = match loaded {
            Ok(p) => (ViewProfile::from_profile(&p), None),
            Err(e) => (
                ViewProfile {
                    name: None,
                    confirmed: false,
                    history: Vec::new(),
                },
                Some(e.to_string()),
            ),
        };
        let status = if profile.name.is_some() {
            "Saved phone · companion stopped"
        } else {
            "No phone paired"
        }
        .into();
        Self {
            root,
            page: Page::Connection,
            profile,
            partial: None,
            archives: Vec::new(),
            selected_archive: None,
            archive: None,
            local_models: Vec::new(),
            enable_voice: false,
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
        if self.busy {
            return;
        }
        let (command_tx, command_rx) = mpsc::channel();
        self.service = Some(command_tx);
        let voice_choice = self.enable_voice.then_some(self.voice_choice);
        let allow_app_model =
            self.allow_app_model && matches!(&selection, ProviderSelection::Ollama(_));
        self.start(move |store, profile, tx, cancel| {
            let peer = profile.peer.as_ref().ok_or("Pair a Violet phone first")?;
            let client = Client::connect(profile.identity(), peer);
            let provider = match selection {
                ProviderSelection::Echo => Provider::EchoTest,
                ProviderSelection::Ollama(model) => Provider::Ollama { model },
                ProviderSelection::OpenAi => service::openai_provider()?,
            };
            service::serve_with_voice(
                client,
                profile,
                store,
                provider,
                cancel,
                Some(&command_rx),
                |event| match event {
                    ServiceUpdate::Status { text, online } => notify(tx, &text, online),
                    ServiceUpdate::History(turns) => {
                        let _ = tx.send(Update::History(turns));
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
                },
                voice_choice,
                allow_app_model,
            )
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
                    self.profile.history = turns;
                }
                Update::Partial(id, text) => self.partial = Some((id, text)),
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
                Update::BuiltPackage(path) => self.app_file = path.to_string_lossy().into_owned(),
                Update::Models(models) => {
                    if !models.contains(&self.selected_model) {
                        self.selected_model = models.first().cloned().unwrap_or_default();
                    }
                    self.local_models = models;
                }
                Update::Done(result) => {
                    self.busy = false;
                    self.online = false;
                    self.qr = None;
                    self.service = None;
                    if let Err(e) = result {
                        self.error = Some(e);
                        self.status = "Operation stopped".into();
                    }
                }
            }
        }
    }

    fn connection(&mut self, ui: &mut egui::Ui) {
        ui.heading("Your Violet phone");
        ui.add_space(6.0);
        if let Some(name) = &self.profile.name {
            ui.label(RichText::new(name).size(24.0).strong());
            ui.label(
                RichText::new(if self.profile.confirmed {
                    "Pairing saved securely on this Windows account"
                } else {
                    "Pending pairing confirmation"
                })
                .color(MUTED),
            );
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
                                ui.selectable_value(&mut self.voice_choice, choice, choice.label());
                            }
                        });
                });
            }
            ui.horizontal(|ui| {
                if ui
                    .add_enabled(
                        !self.busy,
                        egui::Button::new("Start OpenAI API chat")
                            .fill(Color32::from_rgb(83, 58, 142)),
                    )
                    .clicked()
                {
                    self.start_service(ProviderSelection::OpenAi);
                }
                if ui
                    .add_enabled(!self.busy, egui::Button::new("Start local echo test"))
                    .clicked()
                {
                    self.start_service(ProviderSelection::Echo);
                }
            });
            ui.label(RichText::new("OpenAI API mode requires OPENAI_API_KEY and OPENAI_MODEL and sends conversation text to the configured API account. API usage may incur charges. The echo test keeps it local.").small().color(MUTED));
            ui.separator();
            ui.label(RichText::new("Local AI · Ollama").strong());
            ui.horizontal(|ui| {
                if ui
                    .add_enabled(!self.busy, egui::Button::new("Discover installed models"))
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
                egui::ComboBox::from_id_salt("ollama-model")
                    .selected_text(if self.selected_model.is_empty() {
                        "Choose local model"
                    } else {
                        &self.selected_model
                    })
                    .show_ui(ui, |ui| {
                        for model in &self.local_models {
                            ui.selectable_value(&mut self.selected_model, model.clone(), model);
                        }
                    });
            });
            ui.add_enabled(
                !self.busy,
                egui::Checkbox::new(
                    &mut self.allow_app_model,
                    "Allow phone apps to use the local model",
                ),
            );
            if ui
                .add_enabled(
                    !self.busy && !self.selected_model.is_empty(),
                    egui::Button::new("Start local AI companion"),
                )
                .clicked()
            {
                self.start_service(ProviderSelection::Ollama(self.selected_model.clone()));
            }

            ui.separator();
            ui.collapsing("Pairing management",|ui|{
                ui.label("Forget the saved pairing and local conversation history. Also unpair on your Violet phone if it still remembers this computer.");
                if ui.add_enabled(!self.busy,egui::Button::new("Forget local pairing")).clicked(){self.forget();}
            });
        } else {
            ui.label(
                RichText::new("Pair over Wi-Fi or cellular through Violet's encrypted relay.")
                    .color(MUTED),
            );
            ui.add_space(16.0);
            if let Some(qr) = &self.qr {
                ui.label(
                    "On the phone, open Agent and choose Scan the Mac's code. Scan this QR code.",
                );
                let side = (qr.size()[0] as f32 * 5.0).min(340.0);
                ui.image((qr.id(), Vec2::splat(side)));
            } else {
                if ui
                    .add_enabled(
                        !self.busy,
                        egui::Button::new("Show pairing QR code")
                            .fill(Color32::from_rgb(83, 58, 142)),
                    )
                    .clicked()
                {
                    self.start_pair(false);
                }
                ui.collapsing("Advanced pairing", |ui| {
                    ui.label("Relay URL");
                    ui.add_enabled(
                        !self.busy,
                        egui::TextEdit::singleline(&mut self.relay).desired_width(350.0),
                    );
                    ui.label("Or paste the invitation shown on your phone");
                    ui.add_enabled(
                        !self.busy,
                        egui::TextEdit::singleline(&mut self.invitation)
                            .password(true)
                            .desired_width(350.0),
                    );
                    if ui
                        .add_enabled(
                            !self.busy && !self.invitation.is_empty(),
                            egui::Button::new("Pair using phone invitation"),
                        )
                        .clicked()
                    {
                        self.start_pair(true);
                    }
                });
            }
        }
    }

    fn chat(&mut self, ui: &mut egui::Ui) {
        ui.horizontal(|ui| {
            ui.heading("Conversation");
            if ui
                .add_enabled(
                    self.online && self.service.is_some(),
                    egui::Button::new("New conversation"),
                )
                .clicked()
            {
                if let Some(service) = &self.service {
                    let _ = service.send(ServiceCommand::NewConversation);
                }
            }
        });
        if self.profile.history.is_empty() {
            ui.label(RichText::new("Messages appear here and on the paired phone.").color(MUTED));
        }
        let available = (ui.available_height() - 88.0).max(100.0);
        egui::ScrollArea::vertical()
            .max_height(available)
            .auto_shrink([false, false])
            .stick_to_bottom(true)
            .show(ui, |ui| {
                for turn in &self.profile.history {
                    ui.label(RichText::new("You").color(ACCENT).strong());
                    ui.label(&turn.text);
                    ui.add_space(5.0);
                    ui.label(RichText::new("Violet").color(GREEN).strong());
                    match &turn.outcome {
                        Outcome::Queued => {
                            ui.label(RichText::new("Queued").color(MUTED));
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
                            ui.label(RichText::new(error).color(Color32::LIGHT_RED));
                        }
                    }
                    ui.separator();
                }
            });
        ui.horizontal(|ui| {
            let enabled = self.online && self.service.is_some();
            let width = (ui.available_width() - 95.0).max(120.0);
            let input = ui.add_enabled(
                enabled,
                egui::TextEdit::singleline(&mut self.message)
                    .hint_text("Message Violet…")
                    .desired_width(width),
            );
            let enter = input.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter));
            if (ui
                .add_enabled(
                    enabled && !self.message.trim().is_empty() && self.message.len() <= 4096,
                    egui::Button::new("Send").fill(Color32::from_rgb(83, 58, 142)),
                )
                .clicked()
                || enter)
                && enabled
                && !self.message.trim().is_empty()
            {
                if let Some(service) = &self.service {
                    let _ = service.send(ServiceCommand::Text(std::mem::take(&mut self.message)));
                }
            }
        });
        if !self.online && !self.busy {
            ui.label(
                RichText::new("Start a companion from Connection to send messages.")
                    .small()
                    .color(MUTED),
            );
        }
    }

    fn refresh_archives(&mut self) {
        if let Some(service) = self.service.as_ref() {
            let _ = service.send(ServiceCommand::ListArchives);
        } else if !self.busy {
            self.start(|store, profile, tx, _| {
                let _ = tx.send(Update::Archives(store.list_archives(profile)?));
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
            self.start(move |store, profile, tx, _| {
                let _ = tx.send(Update::Archived(store.read_archive(profile, &scope)?));
                Ok(())
            });
        }
    }

    fn history(&mut self, ui: &mut egui::Ui) {
        ui.horizontal(|ui| {
            ui.heading("Conversation history");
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
        if self.archives.is_empty() {
            ui.label(RichText::new("Ended conversations will appear here.").color(MUTED));
            return;
        }
        ui.columns(2, |columns| {
            let mut selection = None;
            egui::ScrollArea::vertical()
                .id_salt("archive-list")
                .show(&mut columns[0], |ui| {
                    for archive in &self.archives {
                        if ui
                            .add_enabled(
                                !self.busy || self.service.is_some(),
                                egui::Button::new(&archive.title).selected(
                                    self.selected_archive.as_ref() == Some(&archive.scope),
                                ),
                            )
                            .clicked()
                        {
                            selection = Some(archive.scope.clone());
                        }
                        ui.label(
                            RichText::new(format!("{} turns", archive.turns))
                                .small()
                                .color(MUTED),
                        );
                        ui.separator();
                    }
                });
            if let Some(scope) = selection {
                self.select_archive(scope);
            }
            egui::ScrollArea::vertical()
                .id_salt("archive-turns")
                .show(&mut columns[1], |ui| {
                    if let Some(archive) = &self.archive {
                        for turn in &archive.turns {
                            ui.label(RichText::new("You").color(ACCENT).strong());
                            ui.label(&turn.text);
                            match &turn.outcome {
                                Outcome::Done(text) => {
                                    ui.label(RichText::new("Violet").color(GREEN).strong());
                                    ui.label(text);
                                }
                                Outcome::Failed(error) => {
                                    ui.label(RichText::new(error).color(MUTED));
                                }
                                Outcome::Queued | Outcome::Running => {
                                    ui.label(RichText::new("Conversation ended").color(MUTED));
                                }
                            }
                            ui.separator();
                        }
                    } else {
                        ui.label(RichText::new("Select a conversation to read it.").color(MUTED));
                    }
                });
        });
    }

    fn apps(&mut self, ui: &mut egui::Ui) {
        ui.heading("Phone apps");
        ui.label(RichText::new("Stop the chat companion before managing apps.").color(MUTED));
        let available = self.profile.name.is_some() && !self.busy;
        if ui
            .add_enabled(available, egui::Button::new("Refresh installed apps"))
            .clicked()
        {
            self.refresh_apps();
        }
        if ui
            .add_enabled(available, egui::Button::new("Install Python runtime"))
            .clicked()
        {
            self.install_python_runtime();
        }
        let mut action = None;
        if let Some(inventory) = &self.inventory {
            if let Some(apps) = inventory["apps"].as_array() {
                egui::ScrollArea::vertical()
                    .max_height(220.0)
                    .show(ui, |ui| {
                        for app in apps {
                            let name = app["name"].as_str().unwrap_or("");
                            let title = app["title"].as_str().unwrap_or(name);
                            ui.horizontal(|ui| {
                                ui.vertical(|ui| {
                                    ui.label(RichText::new(title).strong());
                                    ui.label(RichText::new(name).small().color(MUTED));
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
                        }
                    });
            }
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
        ui.separator();
        ui.heading("Install an app");
        ui.label("Select a packaged ARM ELF or Violet Python app.");
        if ui
            .add_enabled(!self.busy, egui::Button::new("Build Python bundle…"))
            .clicked()
        {
            self.build_app_package(None);
        }
        ui.horizontal(|ui| {
            for (architecture, label) in [
                ("aarch64", "Build native ARM64…"),
                ("aarch32", "Build native ARM32…"),
            ] {
                if ui
                    .add_enabled(!self.busy, egui::Button::new(label))
                    .clicked()
                {
                    self.build_app_package(Some(architecture));
                }
            }
        });
        ui.collapsing("Generate with local AI", |ui| {
            ui.label("Describe the app. Select a local Ollama model on the Connection page first.");
            ui.add(
                egui::TextEdit::multiline(&mut self.app_prompt)
                    .hint_text("A touchscreen stopwatch with start and reset buttons")
                    .desired_rows(3)
                    .desired_width(460.0),
            );
            let can_generate = !self.busy
                && !self.selected_model.trim().is_empty()
                && !self.app_prompt.trim().is_empty();
            if ui
                .add_enabled(can_generate, egui::Button::new("Generate app…"))
                .clicked()
            {
                self.generate_app_package();
            }
        });
        egui::Grid::new("install-fields")
            .num_columns(2)
            .spacing(Vec2::new(18.0, 10.0))
            .show(ui, |ui| {
                ui.label("App name");
                ui.add(
                    egui::TextEdit::singleline(&mut self.app_name)
                        .hint_text("hello")
                        .desired_width(320.0),
                );
                ui.end_row();
                ui.label("Title");
                ui.add(
                    egui::TextEdit::singleline(&mut self.app_title)
                        .hint_text("Hello Violet")
                        .desired_width(320.0),
                );
                ui.end_row();
                ui.label("Package");
                ui.horizontal(|ui| {
                    ui.add(egui::TextEdit::singleline(&mut self.app_file).desired_width(320.0));
                    if ui
                        .add_enabled(!self.busy, egui::Button::new("Browse…"))
                        .clicked()
                    {
                        if let Some(path) = rfd::FileDialog::new().pick_file() {
                            self.app_file = path.to_string_lossy().into_owned();
                        }
                    }
                });
                ui.end_row();
            });
        let valid = available
            && !self.app_name.is_empty()
            && !self.app_title.is_empty()
            && !self.app_file.is_empty();
        if ui
            .add_enabled(
                valid,
                egui::Button::new("Send and install").fill(Color32::from_rgb(83, 58, 142)),
            )
            .clicked()
        {
            self.start_install();
        }
    }
}

impl Drop for Desktop {
    fn drop(&mut self) {
        self.cancel.store(true, Ordering::Relaxed);
    }
}

impl eframe::App for Desktop {
    fn update(&mut self, ctx: &egui::Context, _: &mut eframe::Frame) {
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
        egui::SidePanel::left("navigation")
            .exact_width(205.0)
            .frame(egui::Frame::new().fill(PANEL).inner_margin(18.0))
            .show(ctx, |ui| {
                ui.label(RichText::new("violet").size(30.0).strong().color(ACCENT));
                ui.label(RichText::new("for Windows").color(MUTED));
                ui.add_space(20.0);
                for (page, label) in [
                    (Page::Connection, "Connection"),
                    (Page::Chat, "Conversation"),
                    (Page::History, "History"),
                    (Page::Apps, "Apps"),
                ] {
                    if ui.selectable_label(self.page == page, label).clicked() {
                        self.page = page;
                        if page == Page::History {
                            self.refresh_archives();
                        }
                    }
                }
                ui.add_space(10.0);
                if ui
                    .add_enabled(
                        self.emulator.is_none() && self.embedded_phone.is_none(),
                        egui::Button::new("Open phone emulator"),
                    )
                    .clicked()
                {
                    self.launch_emulator();
                }
                ui.with_layout(egui::Layout::bottom_up(egui::Align::LEFT), |ui| {
                    ui.label(
                        RichText::new("Community development build")
                            .small()
                            .color(MUTED),
                    );
                });
            });
        egui::TopBottomPanel::top("status")
            .frame(egui::Frame::new().fill(PANEL).inner_margin(14.0))
            .show(ctx, |ui| {
                ui.horizontal(|ui| {
                    ui.label(
                        RichText::new(if self.online { "●" } else { "○" }).color(if self.online {
                            GREEN
                        } else {
                            MUTED
                        }),
                    );
                    ui.label(&self.status);
                    if self.busy {
                        ui.spinner();
                        if ui.button("Stop").clicked() {
                            self.cancel.store(true, Ordering::Relaxed);
                        }
                    }
                });
                if let Some(error) = &self.error {
                    ui.label(RichText::new(error).color(Color32::LIGHT_RED));
                }
            });
        if let Some(phone) = self.embedded_phone.as_mut() {
            egui::SidePanel::right("embedded_phone")
                .resizable(true)
                .default_width(330.0)
                .min_width(230.0)
                .frame(egui::Frame::new().fill(PANEL).inner_margin(14.0))
                .show(ctx, |ui| phone.show(ui));
            ctx.request_repaint_after(Duration::from_millis(80));
        }
        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(BACKGROUND).inner_margin(30.0))
            .show(ctx, |ui| match self.page {
                Page::Connection => self.connection(ui),
                Page::Chat => self.chat(ui),
                Page::History => self.history(ui),
                Page::Apps => self.apps(ui),
            });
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

fn main() -> eframe::Result {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let root = if args.len() >= 2 && args[0] == "--profile" {
        PathBuf::from(&args[1])
    } else {
        Store::default_path().expect("Local application data directory unavailable")
    };
    let emulator_session =
        (args.len() == 4 && args[2] == "--emulator-session").then(|| PathBuf::from(&args[3]));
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
        "Violet for Windows",
        options,
        Box::new(move |cc| Ok(Box::new(Desktop::new(cc, root, emulator_session)))),
    )
}
