//! Locomo Music for VioletOS — built from scratch in Rust.
//! Smooth momentum-scrolling Stations & Playlists, persistent local MP3 storage in
//! /data/music/tracks/, dual-path Mac sync (fast LAN Wi-Fi + remote Chariot relay),
//! and Mac-powered song generation.
mod library;
mod player;
mod synth;
mod style;
mod sync;
mod ui;
mod faceplate;
mod kit;
mod marks;
mod marks_data;
mod tapes;
mod tapes_data;

use library::{Track, STATIONS};
use std::collections::HashSet;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::mpsc;
use std::time::{Duration, Instant};
use sync::{LinkMode, SyncCmd, SyncEvent};
use faceplate::Action;
use ui::{Picker, PlaylistKind, UiState, View};
use violet::{
    device::{FOCUS_LOST, LIFECYCLE, TOUCH_DOWN, TOUCH_MOVE, TOUCH_UP},
    keyboard::{Key, Keyboard},
    Fonts, Screen,
};

fn output_name(output: i32) -> &'static str {
    match output {
        2 => "Bluetooth",
        1 => "Headphones",
        _ => "Speaker",
    }
}

fn audio_state() -> (u32, Option<&'static str>) {
    let fields = violet::device::fields(&violet::device::sys("audio"));
    let level = fields.get("volume").and_then(|v| v.parse::<u32>().ok()).unwrap_or(12).min(15);
    let output = fields.get("bluetooth").map(|active| {
        let wired = fields.get("headphones").is_some_and(|v| v == "1");
        output_name(if active == "1" { 2 } else { wired as i32 })
    });
    (level, output)
}

fn set_volume(cmd: &str) -> Option<u32> {
    violet::device::fields(&violet::device::sys(cmd))
        .get("volume")
        .and_then(|v| v.parse::<u32>().ok())
        .map(|v| v.min(15))
}

fn compute_filtered(tracks: &[Track], view: &View, query: &str) -> Vec<usize> {
    let q = query.trim().to_lowercase();
    if matches!(view, View::Playlist(PlaylistKind::Favorites)) {
        return tapes::favorite_indices(tracks)
            .into_iter()
            .filter(|&i| {
                if q.is_empty() {
                    return true;
                }
                let tr = &tracks[i];
                tr.title.to_lowercase().contains(&q) || tr.station.to_lowercase().contains(&q)
            })
            .collect();
    }
    tracks
        .iter()
        .enumerate()
        .filter_map(|(i, tr)| {
            let matches_view = match view {
                View::Playlist(PlaylistKind::Tape(genre, name)) => tapes::genre_of(tr) == genre && tapes::tape_of(tr) == *name,
                View::Playlist(PlaylistKind::Genre(genre)) => tapes::genre_of(tr) == genre,
                View::Playlist(PlaylistKind::Favorites) => tr.favorite,
                View::Playlist(PlaylistKind::AllSongs) => true,
                View::Playlist(PlaylistKind::Station(si)) => {
                    STATIONS.get(*si).is_some_and(|&name| tr.station == name)
                }
                _ => false,
            };
            if !matches_view {
                return None;
            }
            if !q.is_empty()
                && !tr.title.to_lowercase().contains(&q)
                && !tr.station.to_lowercase().contains(&q)
            {
                return None;
            }
            Some(i)
        })
        .collect()
}

fn max_scroll_for(view: &View, filtered_len: usize, gen_picker: Option<Picker>, has_mini: bool, has_kb: bool) -> f32 {
    let bottom = ui::list_bottom(has_mini, has_kb);
    match view {
        View::Stations => {
            let avail = (bottom - ui::CONTENT_TOP).max(1);
            (ui::stations_content_height() - avail).max(0) as f32
        }
        View::Playlist(_) => {
            let avail = (bottom - ui::PL_LIST_TOP).max(1);
            let total = (filtered_len as i32) * ui::PL_ROW_H + 24;
            (total - avail).max(0) as f32
        }
        View::Generate if gen_picker.is_some() => {
            let count = if gen_picker == Some(Picker::Station) { STATIONS.len() } else { ui::LENGTHS.len() };
            let avail = (bottom - ui::CONTENT_TOP).max(1);
            ((count as i32) * 98 + 32 - avail).max(0) as f32
        }
        _ => 0.0,
    }
}

fn main() {
    println!("music: Locomo Music starting");
    library::ensure_dirs();

    let mut screen = Screen::open().expect("no screen");
    let events = violet::events().expect("no events");
    let fonts = Fonts::load();
    let mut frame = screen.canvas();
    // the genres' marks, made before they are scrolled into view (marks.rs `warm`)
    marks::warm(kit::module() + violet::faceplate::tokens::space::S4);

    // the days that name the tapes are the days of the city Settings has chosen
    tapes::set_city(violet::sys("get time.city").trim().parse().unwrap_or(0));
    let mut prefs = library::load_prefs();
    let mut tracks = library::load_index();
    let mut local_ids: HashSet<String> = library::scan_local_ids();
    synth::include(&mut tracks,&mut local_ids);
    // (9 Dec, faceplate 8157a77) until a heart is touched, Favourites holds the design's own picks
    library::seed_favourites(&mut tracks);
    println!("music: loaded {} indexed tracks ({} local on phone)", tracks.len(), local_ids.len());

    let (sync_tx, sync_rx) = sync::spawn();
    let mut player = player::Player::new().ok();

    let mut face = faceplate::Music::new();
    // The look Music had before Faceplate is kept, but no key leads to it any more (the
    // reference has none): VIOLET_MUSIC_LOOK=locomo starts in it.
    face.native = std::env::var("VIOLET_MUSIC_LOOK").map_or(true, |look| look != "locomo");
    // For pictures of the player (tools/faceplate_scenes_music.py): VIOLET_MUSIC_HOLD=3750
    // winds a track that starts to that many milliseconds and holds what the screen shows
    // there, the sound stopped, so the same moment can be drawn every time.
    let hold_ms: Option<u64> = std::env::var("VIOLET_MUSIC_HOLD").ok().and_then(|ms| ms.parse().ok());
    let mut held: Option<(u64, [f32; player::BANDS], f32, Instant)> = None;
    // A screen is drawn here first when it arrives over the one before it (os/pane.js).
    let mut stage = violet::Canvas::new(frame.w, frame.h);
    let mut shown_view: Option<View> = None;
    // A screen that arrives or leaves: where the moving one stands (device px from its place),
    // from the right or from below, arriving or leaving, and the screen it came from. The
    // picture it moves over (or the one leaving) is kept in `shot`, one buffer for every slide.
    struct Slide {
        pos: violet::faceplate::spring::Glide,
        from_right: bool,
        opening: bool,
        from: View,
    }
    let mut sliding: Option<Slide> = None;
    let mut shot: Vec<u32> = Vec::new();
    // The player pulled down, or a page drawn back by its edge: the screen in view is drawn
    // here, and the one under it into `stage` once, while the finger carries it.
    let mut pane_cv: Option<violet::Canvas> = None;
    let mut carry_shown = false;
    // where the live grain of the accent key stood when the screen was last drawn (round 25)
    let mut grain = violet::faceplate::parts::grain_step();
    let mut view = View::Stations;
    let mut prev_view = View::Stations;
    // the screens under the one in view, for the back key (the genres, a genre, a tape)
    let mut trail: Vec<View> = Vec::new();
    let mut scroll = 0.0f32;
    let mut velocity = 0.0f32;
    let mut picker_scroll = 0.0f32;

    // Touch drag tracking
    let mut dragging = false;
    let mut drag_moved = false;
    let mut touch_start = (0i32, 0i32);
    let mut last_y = 0i32;
    let mut last_move = Instant::now();
    let mut vol_dragging = false;

    // Playback queue
    let mut queue: Vec<String> = Vec::new();
    let mut current_id: Option<String> = None;
    let mut downloading_id: Option<String> = None;
    let mut link = LinkMode::Offline;
    let mut sync_msg = String::new();
    let mut sync_msg_until: Option<Instant> = None;
    let mut mac_status = String::new();
    let mut auto_synced_favs = false;

    // Search & Generate state
    let mut search_active = false;
    let mut query = String::new();
    let mut keyboard: Option<Keyboard> = None;
    let mut gen_mode: usize = 0;
    let mut gen_station: usize = 10; // Cool Jazz
    let mut gen_length: usize = 0;
    let mut gen_count: u32 = 5;
    let mut gen_picker: Option<Picker> = None;

    let (mut volume, mut output) = audio_state();
    let mut vinyl_angle = 0.0f32;
    let mut eq_phase = 0u32;
    let mut focused = true;
    // the name this application is installed under (music, or locomo), and whether it has
    // told the system a sound level that it must take back
    let own_name = std::env::args().next().and_then(|p| p.rsplit('/').next().map(String::from)).filter(|n| !n.is_empty()).unwrap_or_else(|| "music".into());
    let mut sounding = false;
    let mut dirty = true;
    let mut last_draw = Instant::now() - Duration::from_secs(1);
    let mut momentum_at = Instant::now();
    // whether the last pass drew its frame (one that waits is drawn when it is due)
    let mut drew = true;
    // an event was handled since the last frame was drawn
    let mut touched = true;

    let mut filtered = compute_filtered(&tracks, &view, &query);

    let play_track = |explicit: bool,
                      id: String,
                      tracks: &mut [Track],
                      local_ids: &HashSet<String>,
                      player: &mut Option<player::Player>,
                      current_id: &mut Option<String>,
                      downloading_id: &mut Option<String>,
                      sync_tx: &mpsc::Sender<SyncCmd>,
                      sync_msg: &mut String,
                      sync_msg_until: &mut Option<Instant>| {
        if explicit {
            if let Some(p) = player.as_mut() { p.allow_play(); }
        }
        *current_id = Some(id.clone());
        if let Some(tr) = tracks.iter_mut().find(|t| t.id == id) {
            tr.played = true;
        }
        if synth::song(&id).is_none(){let _ = sync_tx.send(SyncCmd::MarkPlayed(id.clone()));}
        *sync_msg_until = None;
        if local_ids.contains(&id) {
            *downloading_id = None;
            sync_msg.clear();
            if let Some(p) = player.as_mut() {
                p.play_file(id.clone(), library::track_path(&id));
            }
            println!("music: playing local {id}");
        } else {
            *downloading_id = Some(id.clone());
            *sync_msg = "Downloading to Violet…".into();
            if let Some(p) = player.as_mut() {
                p.stop();
            }
            let _ = sync_tx.send(SyncCmd::DownloadAndPlay(id));
        }
    };

    let pick_next = |queue: &[String], current_id: &Option<String>, shuffle: bool, repeat: u8, dir: isize| -> Option<String> {
        if queue.is_empty() {
            return None;
        }
        if repeat == 2 && dir > 0 {
            if let Some(cur) = current_id {
                return Some(cur.clone());
            }
        }
        if shuffle && queue.len() > 1 {
            let seed = Instant::now().elapsed().subsec_nanos() as usize
                ^ (std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap_or_default()
                    .subsec_nanos() as usize);
            let mut idx = seed % queue.len();
            if Some(&queue[idx]) == current_id.as_ref() {
                idx = (idx + 1) % queue.len();
            }
            return Some(queue[idx].clone());
        }
        let cur_idx = current_id
            .as_ref()
            .and_then(|c| queue.iter().position(|q| q == c))
            .unwrap_or(0) as isize;
        let next_idx = cur_idx + dir;
        if next_idx < 0 {
            Some(queue[queue.len() - 1].clone())
        } else if next_idx >= queue.len() as isize {
            if repeat >= 1 || dir > 0 {
                Some(queue[0].clone())
            } else {
                None
            }
        } else {
            Some(queue[next_idx as usize].clone())
        }
    };

    // Where the track is shown to be: a clock locked to the frames while it plays (the
    // player's position steps with each chunk it writes; perf-9), and its last report.
    let mut play_clock = violet::frame::Readout::default();
    let mut play_raw: Option<u64> = None;
    let mut play_ms: u64 = 0;
    // What the Faceplate screens are shown: the library, what plays, how it sounds now.
    macro_rules! scene {
        () => {{
            let playing = player.as_ref().is_some_and(|p| p.is_playing());
            let (pos_ms, bands, level) = (
                player.as_ref().map_or(0, |p| if p.is_playing() { play_ms } else { p.position_ms() }),
                player.as_ref().map_or([0.0; player::BANDS], |p| p.bands()),
                player.as_ref().map_or(0., player::Player::level),
            );
            let (playing, pos_ms, bands, level) = match held {
                Some((at, bands, level, _)) => (true, at, bands, level),
                None => (playing, pos_ms, bands, level),
            };
            faceplate::Scene {
                view: &view,
                tracks: &tracks,
                filtered: &filtered,
                local_ids: &local_ids,
                current: current_id.as_ref().and_then(|cid| tracks.iter().find(|t| &t.id == cid)),
                downloading_id: downloading_id.as_deref(),
                playing,
                pos_ms,
                bands,
                level,
                volume,
                output,
                link: &link,
                sync_msg: &sync_msg,
                mac_status: &mac_status,
                gen_mode,
                gen_station,
                gen_length,
                gen_count,
                gen_picker,
            }
        }};
    }
    // What a touch on them asks for.
    macro_rules! carry_out {
        ($action:expr) => {
            match $action {
                Action::OpenGenre(genre) => {
                    trail.push(view.clone());
                    view = View::Playlist(PlaylistKind::Genre(genre));
                    query.clear();
                    filtered = compute_filtered(&tracks, &view, &query);
                    face.deeper();
                }
                Action::OpenTape(genre, name) => {
                    trail.push(view.clone());
                    view = View::Playlist(PlaylistKind::Tape(genre, name));
                    query.clear();
                    filtered = compute_filtered(&tracks, &view, &query);
                    face.deeper();
                }
                Action::OpenFavorites => {
                    trail.push(view.clone());
                    view = View::Playlist(PlaylistKind::Favorites);
                    query.clear();
                    filtered = compute_filtered(&tracks, &view, &query);
                    face.deeper();
                }
                Action::OpenGenerate(station_opt) => {
                    if let Some(st) = station_opt {
                        if let Some(idx) = STATIONS.iter().position(|&s| s == st) {
                            gen_station = idx;
                        }
                    }
                    trail.push(view.clone());
                    gen_picker = None;
                    view = View::Generate;
                    face.deeper();
                }
                Action::Back => {
                    gen_picker = None;
                    view = trail.pop().unwrap_or(View::Stations);
                    filtered = compute_filtered(&tracks, &view, &query);
                    face.back();
                }
                Action::PlayRow(n) => {
                    if let Some(&i) = filtered.get(n) {
                        // a tape plays through, then the next tape of its genre (Round 23)
                        queue = match &view {
                            View::Playlist(PlaylistKind::Tape(genre, _)) => tapes::genre_queue(&tracks, genre),
                            _ => filtered.iter().map(|&j| tracks[j].id.clone()).collect(),
                        };
                        let id = tracks[i].id.clone();
                        held = None;
                        play_track(true, id, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                        if let (Some(at), Some(p)) = (hold_ms, player.as_ref()) {
                            p.seek(at + 200);
                        }
                        prev_view = view.clone();
                        view = View::NowPlaying;
                        face.rest();
                    }
                }
                Action::PlayTrack(id) => {
                    // (Studio, music.js `playId`) a title found plays, then the rest of its genre
                    if let Some(t) = tracks.iter().find(|t| t.id == id) {
                        queue = tapes::genre_queue(&tracks, tapes::genre_of(t));
                        held = None;
                        play_track(true, id, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                        prev_view = view.clone();
                        view = View::NowPlaying;
                        face.rest();
                    }
                }
                Action::ToggleFavorite(id) => {
                    if library::toggle_favorite(&mut tracks, &id).is_some() {
                        library::save_index(&tracks);
                        library::keep_favourites();
                        let list_view = if view == View::NowPlaying { &prev_view } else { &view };
                        filtered = compute_filtered(&tracks, list_view, &query);
                    }
                    let _ = sync_tx.send(SyncCmd::ToggleFavorite(id));
                }
                Action::ToggleCurrentFavorite => {
                    if let Some(cid) = current_id.clone() {
                        if library::toggle_favorite(&mut tracks, &cid).is_some() {
                            library::save_index(&tracks);
                            library::keep_favourites();
                            let list_view = if view == View::NowPlaying { &prev_view } else { &view };
                            filtered = compute_filtered(&tracks, list_view, &query);
                        }
                        let _ = sync_tx.send(SyncCmd::ToggleFavorite(cid));
                    }
                }
                Action::SyncFavorites => {
                    let fav_ids = tapes::uncached_favorite_ids(&tracks, &local_ids);
                    if !fav_ids.is_empty() {
                        sync_msg = format!("Saving {} favorites…", fav_ids.len());
                        sync_msg_until = None;
                        let _ = sync_tx.send(SyncCmd::SyncFavorites(fav_ids));
                    }
                }
                Action::RefreshLibrary => {
                    sync_msg = "Refreshing…".into();
                    sync_msg_until = None;
                    let _ = sync_tx.send(SyncCmd::RefreshLibrary);
                }
                Action::GenMode(m) => {
                    gen_mode = m.min(2);
                }
                Action::GenOpenStationPicker => {
                    gen_picker = Some(Picker::Station);
                    face.enter();
                }
                Action::GenOpenLengthPicker => {
                    gen_picker = Some(Picker::Length);
                    face.enter();
                }
                Action::GenClosePicker => {
                    gen_picker = None;
                    face.enter();
                }
                Action::GenSelectStation(i) => {
                    if i < STATIONS.len() {
                        gen_station = i;
                    }
                    gen_picker = None;
                    face.enter();
                }
                Action::GenSelectLength(i) => {
                    if i < ui::LENGTHS.len() {
                        gen_length = i;
                    }
                    gen_picker = None;
                    face.enter();
                }
                Action::GenCount(c) => {
                    gen_count = c.clamp(1, 100);
                }
                Action::GenStart => {
                    let count = if gen_mode == 1 { gen_count } else { 1 };
                    let _ = sync_tx.send(SyncCmd::Generate {
                        station: STATIONS[gen_station].into(),
                        length: ui::LENGTHS[gen_length],
                        count,
                        overnight: gen_mode == 2,
                    });
                }
                Action::GenStop => {
                    let action = if gen_mode == 2 { "disarm" } else { "stop" };
                    let _ = sync_tx.send(SyncCmd::Control(action.into()));
                }
                Action::ChooseOutput => {
                    let _ = violet::sys("set ui.settings output");
                    if violet::faceplate::request_open("settings").is_err() {
                        let _ = violet::sys("set ui.settings -");
                    }
                }
                Action::OpenPlayer => {
                    prev_view = view.clone();
                    view = View::NowPlaying;
                    face.rest();
                }
                Action::ClosePlayer => {
                    view = prev_view.clone();
                    filtered = compute_filtered(&tracks, &view, &query);
                    face.rest();
                }
                Action::Toggle => {
                    if held.take().is_none() {
                        if let Some(p) = player.as_mut() {
                            if p.playing_id.is_some() {
                                p.toggle();
                            } else if let Some(cid) = current_id.clone() {
                                play_track(true, cid, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                            }
                        }
                    }
                }
                Action::Step(d) => {
                    held = None;
                    // back within the first three seconds is the track before; later, this one from its start
                    if d < 0 && player.as_ref().is_some_and(|p| p.position_ms() > 3000) {
                        if let Some(p) = player.as_ref() {
                            p.seek(0);
                        }
                    } else if let Some(id) = pick_next(&queue, &current_id, false, 0, d) {
                        play_track(true, id, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                    }
                }
                Action::Seek(ms) => {
                    held = None;
                    if let Some(p) = player.as_ref() {
                        p.seek(ms);
                    }
                }
                Action::Volume(level) => {
                    if let Some(v) = set_volume(&format!("volume {level}")) {
                        volume = v;
                    }
                }
                Action::Ask(request) => {
                    let _ = violet::faceplate::ask_agent(&request);
                }
            }
        };
    }

    loop {
        // 0. What moves by itself on the Faceplate screens: a list that runs on, a grille thrown aside.
        if face.native {
            for action in face.tick() {
                carry_out!(action);
                dirty = true;
            }
            // where the track is shown at this frame (on the panel's grid, diag-perf M1)
            match player.as_ref().filter(|p| p.is_playing()) {
                Some(p) => {
                    let raw = p.position_ms();
                    if play_raw != Some(raw) {
                        play_raw = Some(raw);
                        // (shown 60 ms behind what was written: the writes come in bursts of
                        // 12 to 24 ms and are seen at the next frame, so a late one never holds
                        // the scale still)
                        play_clock.report(raw as f64 / 1000.0, Instant::now(), 1.0, 0.06);
                    }
                    play_ms = (play_clock.frame(violet::frame::time()) * 1000.0) as u64;
                }
                None => {
                    let raw = player.as_ref().map_or(0, |p| p.position_ms());
                    play_raw = None;
                    play_clock.reset(raw as f64 / 1000.0);
                    play_ms = raw;
                }
            }
            dirty |= face.stale() || face.animating() || held.is_some_and(|(.., since)| since.elapsed() < Duration::from_millis(2500));
        }

        // 1. Drain sync events from background worker
        while let Ok(ev) = sync_rx.try_recv() {
            match ev {
                SyncEvent::Link(m) => {
                    link = m;
                    dirty = true;
                }
                SyncEvent::LibraryUpdated(new_tracks) => {
                    let synced_n = new_tracks.len();
                    println!("music: synced {} tracks from Mac", synced_n);
                    // the Mac's library replaces Locomo's tracks; Music's own mixtapes stay, with
                    // their favourites and plays, and are kept in library.json with the rest (the
                    // one place the Mac's library is written: sync.rs leaves it to this)
                    local_ids = library::scan_local_ids();
                    synth::take_in(&mut tracks, new_tracks, &mut local_ids);
                    library::save_index(&tracks);
                    let list_view = if view == View::NowPlaying { &prev_view } else { &view };
                    filtered = compute_filtered(&tracks, list_view, &query);
                    if synced_n > 0 {
                        sync_msg = format!("Synced {synced_n} tracks");
                        sync_msg_until = Some(Instant::now() + Duration::from_secs(4));
                    } else if sync_msg == "Refreshing…" {
                        sync_msg.clear();
                        sync_msg_until = None;
                    }
                    // Locomo auto-sync on LAN connect is disabled out of the gate until bounded
                    // cache quotas & streaming-first playback are implemented.
                    let _ = (&mut auto_synced_favs, link);
                    dirty = true;
                }
                SyncEvent::TrackCached { id, play_now } => {
                    local_ids.insert(id.clone());
                    if play_now && downloading_id.as_deref() == Some(id.as_str()) {
                        downloading_id = None;
                        sync_msg.clear();
                        sync_msg_until = None;
                        if let Some(p) = player.as_mut() {
                            p.play_file(id.clone(), library::track_path(&id));
                        }
                        println!("music: playing newly cached {id}");
                    }
                    dirty = true;
                }
                SyncEvent::DownloadFailed { id, error } => {
                    if downloading_id.as_deref() == Some(id.as_str()) {
                        downloading_id = None;
                        sync_msg = error;
                        sync_msg_until = Some(Instant::now() + Duration::from_secs(4));
                    }
                    dirty = true;
                }
                SyncEvent::SyncProgress(msg) => {
                    let ongoing = msg.is_empty() || msg.ends_with('…') || msg.ends_with("...");
                    sync_msg_until = if ongoing {
                        None
                    } else {
                        Some(Instant::now() + Duration::from_secs(4))
                    };
                    sync_msg = msg;
                    dirty = true;
                }
                SyncEvent::MacStatus(msg) => {
                    mac_status = msg;
                    dirty = true;
                }
                SyncEvent::FavoriteUpdated { id, favorite } => {
                    if let Some(tr) = tracks.iter_mut().find(|t| t.id == id) {
                        tr.favorite = favorite;
                        library::save_index(&tracks);
                        let list_view = if view == View::NowPlaying { &prev_view } else { &view };
                        filtered = compute_filtered(&tracks, list_view, &query);
                    }
                    dirty = true;
                }
                SyncEvent::GeneratedTrack(tr) => {
                    local_ids.insert(tr.id.clone());
                    if !tracks.iter().any(|t| t.id == tr.id) {
                        tracks.insert(0, tr.clone());
                        library::save_index(&tracks);
                        let list_view = if view == View::NowPlaying { &prev_view } else { &view };
                        filtered = compute_filtered(&tracks, list_view, &query);
                    }
                    queue = vec![tr.id.clone()];
                    play_track(false,
                        tr.id,
                        &mut tracks,
                        &local_ids,
                        &mut player,
                        &mut current_id,
                        &mut downloading_id,
                        &sync_tx,
                        &mut sync_msg,
                        &mut sync_msg_until,
                    );
                    dirty = true;
                }
            }
        }

        // 2. Check if current track finished -> auto-advance queue!
        if let Some(p) = player.as_mut() {
            while let Ok(done_id) = p.finished.try_recv() {
                if current_id.as_deref() == Some(done_id.as_str()) {
                    let (shuffle, repeat) = if face.native { (false, 0) } else { (prefs.shuffle, prefs.repeat) };
                    // the last tape of a genre played through: the player stops there (os/apps/music.js `step`)
                    let at_end = face.native && queue.last() == current_id.as_ref();
                    if let Some(next_id) = pick_next(&queue, &current_id, shuffle, repeat, 1).filter(|_| !at_end) {
                        play_track(false,
                            next_id,
                            &mut tracks,
                            &local_ids,
                            &mut player,
                            &mut current_id,
                            &mut downloading_id,
                            &sync_tx,
                            &mut sync_msg,
                            &mut sync_msg_until,
                        );
                    } else if let Some(p2) = player.as_mut() {
                        p2.stop();
                    }
                    dirty = true;
                    break;
                }
            }
        }

        // 3. Scroll momentum physics (the old screens'): by the time gone, not by the pass, so
        // it runs the same at any frame rate (perf-9: it decayed per pass of the loop)
        let has_mini = view != View::NowPlaying
            && keyboard.is_none()
            && (current_id.is_some() || downloading_id.is_some());
        let max_sc = max_scroll_for(&view, filtered.len(), gen_picker, has_mini, keyboard.is_some());
        let passes = (momentum_at.elapsed().as_secs_f32() * 60.0).clamp(0.0, 4.0);
        momentum_at = Instant::now();
        if !dragging && velocity.abs() > 0.4 {
            let target = if view == View::Generate && gen_picker.is_some() {
                &mut picker_scroll
            } else {
                &mut scroll
            };
            *target = (*target + velocity * passes).clamp(0.0, max_sc);
            velocity *= 0.88f32.powf(passes);
            if *target <= 0.0 || *target >= max_sc {
                velocity = 0.0;
            }
            dirty = true;
        } else if !dragging {
            velocity = 0.0;
        }

        // 4. Event wait (16ms when animating/scrolling, 80ms when playing, 250ms idle)
        let is_playing = player.as_ref().is_some_and(|p| p.is_playing());
        // (a frame said due here is drawn this pass: `due` says "now" once a frame)
        let mut grid_due = false;
        let wait = if !focused {
            // behind another application: thirty times a second while it plays, for Home's tile
            Duration::from_millis(if is_playing { 33 } else { 500 })
        } else if face.native && (face.animating() || face.live_due() || sliding.is_some() || ((is_playing || held.is_some()) && view == View::NowPlaying) || (dirty && !drew)) {
            // what moves, the player's reels and scale included, on the panel's grid (perf-9:
            // a fixed 16 ms beat against it, frames came 16 ms plus the drawing apart)
            let due = violet::frame::due();
            grid_due = due.is_zero();
            due
        } else if dragging || velocity.abs() > 0.4 {
            Duration::from_millis(16)
        } else if is_playing && (view == View::NowPlaying || matches!(view, View::Playlist(_))) {
            Duration::from_millis(75)
        } else {
            Duration::from_millis(200)
        };

        // Clear transient completed sync messages after a short stay
        if sync_msg_until.is_some_and(|until| Instant::now() >= until) {
            sync_msg.clear();
            sync_msg_until = None;
            dirty = true;
        }

        // the keyboard of the search field wants its own time (delete repeats while held)
        let wait = if face.native { face.wait().map_or(wait, |w| w.min(wait)) } else { wait };
        // while in front, the live grain of the accent key steps on the clock, eight times a second
        let wait = if face.native && focused { violet::faceplate::parts::grain_wait().map_or(wait, |g| g.min(wait)) } else { wait };
        let wait = sync_msg_until.map_or(wait, |until| wait.min(until.saturating_duration_since(Instant::now())));

        // Process all pending events so touch moves stay silky smooth
        let mut first_ev = match events.recv_timeout(wait) {
            Ok(e) => Some(e),
            Err(mpsc::RecvTimeoutError::Timeout) => None,
            Err(_) => return,
        };
        while let Some(e) = first_ev.take().or_else(|| events.try_recv().ok()) {
            touched = true;
            if e.kind == violet::device::MEDIA {
                use violet::device::{MEDIA_LOST, MEDIA_VOLUME, MEDIA_PLAY, MEDIA_PAUSE, MEDIA_NEXT, MEDIA_PREVIOUS};
                match e.code {
                    MEDIA_LOST => {
                        if let Some(p) = player.as_mut() { p.interrupt(e.value); }
                        held = None;
                        println!("music: headphones disconnected, paused");
                    }
                    MEDIA_VOLUME => volume = e.value.clamp(0, 15) as u32,
                    violet::device::MEDIA_OUTPUT => output = Some(output_name(e.value)),
                    MEDIA_PLAY if !player.as_ref().is_some_and(|p| p.is_playing()) => {
                        carry_out!(Action::Toggle);
                    }
                    MEDIA_PAUSE => {
                        if let Some(p) = player.as_ref() { p.paused.store(true, Relaxed); }
                    }
                    MEDIA_NEXT | MEDIA_PREVIOUS => {
                        let dir = if e.code == MEDIA_NEXT { 1 } else { -1 };
                        carry_out!(Action::Step(dir));
                    }
                    _ => {}
                }
                dirty = true;
                continue;
            }
            if e.focus_gained() {
                focused = true;
                (volume, output) = audio_state();
                // a setting may have changed while another application was in front
                violet::faceplate::refresh();
                dirty = true;
                continue;
            }
            if e.kind == LIFECYCLE && e.value == FOCUS_LOST {
                focused = false;
                // (a key held as Music went is at rest when it is seen again)
                face.leave();
                continue;
            }

            // With the caret in the search field, a keyboard that is plugged in writes into it.
            if face.native && face.key_event(&e) {
                dirty = true;
                continue;
            }

            // The Faceplate screens answer their own touches and say what was asked for.
            if face.native && matches!(e.kind, TOUCH_DOWN | TOUCH_MOVE | TOUCH_UP) {
                let asked = {
                    let scene = scene!();
                    face.stamp = e.t_us;
                    face.touch(e.kind, e.x, e.y, &scene)
                };
                for action in asked {
                    carry_out!(action);
                }
                dirty = true;
                continue;
            }

            if e.kind == TOUCH_DOWN {
                touch_start = (e.x, e.y);
                last_y = e.y;
                last_move = Instant::now();
                drag_moved = false;
                velocity = 0.0;
                vol_dragging = view == View::NowPlaying && ui::NP_VOL_BAR.contains(e.x, e.y);
                if vol_dragging {
                    let frac = ((e.x - ui::NP_VOL_BAR.x0) as f32 / ui::NP_VOL_BAR.width() as f32).clamp(0.0, 1.0);
                    let lvl = (frac * 15.0).round() as u32;
                    if let Some(v) = set_volume(&format!("volume {lvl}")) {
                        volume = v;
                        dirty = true;
                    }
                } else {
                    let scrollable = matches!(view, View::Stations | View::Playlist(_))
                        || (view == View::Generate && gen_picker.is_some());
                    let in_list = match view {
                        View::Stations => e.y >= ui::CONTENT_TOP && e.y < ui::list_bottom(has_mini, false),
                        View::Playlist(_) => e.y >= ui::PL_LIST_TOP && e.y < ui::list_bottom(has_mini, keyboard.is_some()),
                        View::Generate if gen_picker.is_some() => e.y >= ui::CONTENT_TOP && e.y < ui::list_bottom(has_mini, false),
                        _ => false,
                    };
                    dragging = scrollable && in_list;
                }
            } else if e.kind == TOUCH_MOVE {
                if vol_dragging {
                    let frac = ((e.x - ui::NP_VOL_BAR.x0) as f32 / ui::NP_VOL_BAR.width() as f32).clamp(0.0, 1.0);
                    let lvl = (frac * 15.0).round() as u32;
                    if lvl != volume {
                        if let Some(v) = set_volume(&format!("volume {lvl}")) {
                            volume = v;
                            dirty = true;
                        }
                    }
                } else if dragging {
                    let dy = last_y - e.y;
                    let dx_total = (e.x - touch_start.0).abs();
                    let dy_total = (e.y - touch_start.1).abs();
                    if dx_total.max(dy_total) > 28 {
                        drag_moved = true;
                    }
                    if drag_moved && dy != 0 {
                        let target = if view == View::Generate && gen_picker.is_some() {
                            &mut picker_scroll
                        } else {
                            &mut scroll
                        };
                        *target = (*target + dy as f32).clamp(0.0, max_sc);
                        let dt = last_move.elapsed().as_secs_f32().max(0.008);
                        velocity = (dy as f32 / (dt * 60.0)).clamp(-85.0, 85.0);
                        last_y = e.y;
                        last_move = Instant::now();
                        dirty = true;
                    }
                }
            } else if e.kind == TOUCH_UP {
                let was_tap = !drag_moved && !vol_dragging;
                dragging = false;
                vol_dragging = false;
                if !was_tap {
                    continue;
                }
                let (x, y) = touch_start;
                // the key that leaves this application in the older look leads back to Faceplate's
                if !face.native && view == View::Stations && ui::HOME_BTN.contains(x,y){face.native=true;dirty=true;continue}

                // Keyboard intercepts taps first
                if let Some(kb) = keyboard.as_mut() {
                    if ui::SEARCH_DONE.contains(x, y) || kb.key_at(x, y) == Some(Key::Go) {
                        keyboard = None;
                        dirty = true;
                        continue;
                    } else if let Some(key) = kb.key_at(x, y) {
                        kb.press(key, &mut query, 60);
                        filtered = compute_filtered(&tracks, &view, &query);
                        scroll = 0.0;
                        dirty = true;
                        continue;
                    }
                }

                // Bottom navigation bar (when not in Now Playing and no keyboard)
                if view != View::NowPlaying && keyboard.is_none() {
                    if let Some(tab) = ui::NAV_TABS.iter().position(|r| r.contains(x, y)) {
                        match tab {
                            0 => {
                                view = View::Stations;
                                search_active = false;
                                query.clear();
                                scroll = 0.0;
                            }
                            1 => {
                                view = View::Generate;
                                gen_picker = None;
                            }
                            2 => {
                                prev_view = view.clone();
                                view = View::NowPlaying;
                            }
                            _ => {}
                        }
                        dirty = true;
                        continue;
                    }
                }

                // Persistent Mini-Player bar
                if has_mini && ui::MINI_BAR.contains(x, y) {
                    if ui::MINI_HEART.contains(x, y) {
                        if let Some(cid) = current_id.clone() {
                            if let Some(tr) = tracks.iter_mut().find(|t| t.id == cid) {
                                tr.favorite = !tr.favorite;
                                library::save_index(&tracks);
                                filtered = compute_filtered(&tracks, &view, &query);
                            }
                            let _ = sync_tx.send(SyncCmd::ToggleFavorite(cid));
                        }
                    } else if ui::MINI_PLAY.contains(x, y) {
                        if let Some(p) = player.as_mut() {
                            if p.playing_id.is_some() {
                                p.toggle();
                            } else if let Some(cid) = current_id.clone() {
                                play_track(true, cid, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                            }
                        }
                    } else if ui::MINI_NEXT.contains(x, y) {
                        if let Some(nid) = pick_next(&queue, &current_id, prefs.shuffle, prefs.repeat, 1) {
                            play_track(true, nid, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                        }
                    } else {
                        prev_view = view.clone();
                        view = View::NowPlaying;
                    }
                    dirty = true;
                    continue;
                }

                // Theme toggle (top right across all views)
                if ui::THEME_BTN.contains(x, y) {
                    prefs.dark = !prefs.dark;
                    library::save_prefs(&prefs);
                    dirty = true;
                    continue;
                }

                // Per-view taps
                match view.clone() {
                    View::Stations => {
                        let sc = scroll.round() as i32;
                        if ui::HOME_BTN.contains(x, y) {
                            violet::home();
                        } else if ui::SEARCH_BTN.contains(x, y) {
                            view = View::Playlist(PlaylistKind::AllSongs);
                            search_active = true;
                            query.clear();
                            keyboard = Some(Keyboard::address());
                            filtered = compute_filtered(&tracks, &view, &query);
                            scroll = 0.0;
                        } else if ui::fav_hero_play_rect(sc).contains(x, y) {
                            let favs: Vec<String> = tracks.iter().filter(|t| t.favorite).map(|t| t.id.clone()).collect();
                            if let Some(first) = favs.first().cloned() {
                                queue = favs;
                                play_track(true, first, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                            }
                        } else if ui::fav_hero_sync_rect(sc).contains(x, y) {
                            let favs: Vec<String> = tracks.iter().filter(|t| t.favorite).map(|t| t.id.clone()).collect();
                            let _ = sync_tx.send(SyncCmd::SyncFavorites(favs));
                        } else if ui::fav_hero_rect(sc).contains(x, y) {
                            view = View::Playlist(PlaylistKind::Favorites);
                            search_active = false;
                            query.clear();
                            filtered = compute_filtered(&tracks, &view, &query);
                            scroll = 0.0;
                        } else if ui::all_songs_rect(sc).contains(x, y) {
                            view = View::Playlist(PlaylistKind::AllSongs);
                            search_active = false;
                            query.clear();
                            filtered = compute_filtered(&tracks, &view, &query);
                            scroll = 0.0;
                        } else {
                            for i in 0..STATIONS.len() {
                                if ui::station_card_rect(i, sc).contains(x, y) {
                                    view = View::Playlist(PlaylistKind::Station(i));
                                    search_active = false;
                                    query.clear();
                                    filtered = compute_filtered(&tracks, &view, &query);
                                    scroll = 0.0;
                                    break;
                                }
                            }
                        }
                    }
                    View::Playlist(kind) => {
                        let sc = scroll.round() as i32;
                        if ui::HOME_BTN.contains(x, y) {
                            view = View::Stations;
                            search_active = false;
                            query.clear();
                            keyboard = None;
                            scroll = 0.0;
                        } else if ui::SEARCH_BTN.contains(x, y) {
                            search_active = !search_active;
                            if search_active {
                                keyboard = Some(Keyboard::address());
                            } else {
                                keyboard = None;
                                query.clear();
                                filtered = compute_filtered(&tracks, &view, &query);
                            }
                        } else if search_active && ui::SEARCH_BAR.contains(x, y) {
                            keyboard = Some(Keyboard::address());
                        } else if !search_active && ui::PL_PLAY_BTN.contains(x, y) {
                            let ids: Vec<String> = filtered.iter().map(|&i| tracks[i].id.clone()).collect();
                            if let Some(first) = ids.first().cloned() {
                                queue = ids;
                                play_track(true, first, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                            }
                        } else if !search_active && ui::PL_SHUFFLE_BTN.contains(x, y) {
                            prefs.shuffle = !prefs.shuffle;
                            library::save_prefs(&prefs);
                            if prefs.shuffle && !filtered.is_empty() {
                                let ids: Vec<String> = filtered.iter().map(|&i| tracks[i].id.clone()).collect();
                                queue = ids;
                                if let Some(nid) = pick_next(&queue, &current_id, true, prefs.repeat, 1) {
                                    play_track(true, nid, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                                }
                            }
                        } else if !search_active && ui::PL_ACTION_BTN.contains(x, y) {
                            match kind {
                                PlaylistKind::Favorites => {
                                    let favs: Vec<String> = tracks.iter().filter(|t| t.favorite).map(|t| t.id.clone()).collect();
                                    let _ = sync_tx.send(SyncCmd::SyncFavorites(favs));
                                }
                                PlaylistKind::Station(si) => {
                                    gen_station = si;
                                    gen_picker = None;
                                    view = View::Generate;
                                }
                                PlaylistKind::Tape(..) | PlaylistKind::Genre(_) | PlaylistKind::AllSongs => {
                                    sync_msg = "Refreshing library…".into();
                                    let _ = sync_tx.send(SyncCmd::RefreshLibrary);
                                }
                            }
                        } else if y >= ui::PL_LIST_TOP && y < ui::list_bottom(has_mini, keyboard.is_some()) {
                            let idx = ((y - ui::PL_LIST_TOP + sc) / ui::PL_ROW_H) as usize;
                            if idx < filtered.len() {
                                let r = ui::playlist_row_rect(idx, sc);
                                let ti = filtered[idx];
                                let tid = tracks[ti].id.clone();
                                if ui::playlist_heart_rect(r).contains(x, y) {
                                    tracks[ti].favorite = !tracks[ti].favorite;
                                    library::save_index(&tracks);
                                    filtered = compute_filtered(&tracks, &view, &query);
                                    let _ = sync_tx.send(SyncCmd::ToggleFavorite(tid));
                                } else {
                                    queue = filtered.iter().map(|&i| tracks[i].id.clone()).collect();
                                    play_track(true, tid, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                                }
                            }
                        }
                    }
                    View::Generate => {
                        if let Some(picker) = gen_picker {
                            if ui::HOME_BTN.contains(x, y) {
                                gen_picker = None;
                            } else if y >= ui::CONTENT_TOP && y < ui::list_bottom(has_mini, false) {
                                let idx = ((y - ui::CONTENT_TOP - 16 + picker_scroll.round() as i32) / 98) as usize;
                                if picker == Picker::Station && idx < STATIONS.len() {
                                    gen_station = idx;
                                    gen_picker = None;
                                } else if picker == Picker::Length && idx < ui::LENGTHS.len() {
                                    gen_length = idx;
                                    gen_picker = None;
                                }
                            }
                        } else if ui::HOME_BTN.contains(x, y) {
                            violet::home();
                        } else if let Some(m) = ui::GEN_MODES.iter().position(|r| r.contains(x, y)) {
                            gen_mode = m;
                        } else if gen_mode != 2 && ui::GEN_STATION.contains(x, y) {
                            gen_picker = Some(Picker::Station);
                            picker_scroll = (gen_station as f32 * 98.0 - 200.0).max(0.0);
                        } else if gen_mode != 2 && ui::GEN_LENGTH.contains(x, y) {
                            gen_picker = Some(Picker::Length);
                            picker_scroll = 0.0;
                        } else if gen_mode == 1 && ui::GEN_COUNT.iter().any(|r| r.contains(x, y)) {
                            if let Some(ci) = ui::GEN_COUNT.iter().position(|r| r.contains(x, y)) {
                                gen_count = (gen_count as i32 + [-10, -1, 1, 10][ci]).clamp(1, 100) as u32;
                            }
                        } else if ui::GEN_SUBMIT.contains(x, y) {
                            let count = if gen_mode == 1 { gen_count } else { 1 };
                            let _ = sync_tx.send(SyncCmd::Generate {
                                station: STATIONS[gen_station].into(),
                                length: ui::LENGTHS[gen_length],
                                count,
                                overnight: gen_mode == 2,
                            });
                        } else if gen_mode != 0 && ui::GEN_STOP.contains(x, y) {
                            let action = if gen_mode == 1 { "stop" } else { "disarm" };
                            let _ = sync_tx.send(SyncCmd::Control(action.into()));
                        }
                    }
                    View::NowPlaying => {
                        if ui::NP_COLLAPSE.contains(x, y) {
                            view = prev_view.clone();
                        } else if ui::NP_HEART.contains(x, y) {
                            if let Some(cid) = current_id.clone() {
                                if let Some(tr) = tracks.iter_mut().find(|t| t.id == cid) {
                                    tr.favorite = !tr.favorite;
                                    library::save_index(&tracks);
                                    filtered = compute_filtered(&tracks, &view, &query);
                                }
                                let _ = sync_tx.send(SyncCmd::ToggleFavorite(cid));
                            }
                        } else if ui::NP_PLAY.contains(x, y) {
                            if let Some(p) = player.as_mut() {
                                if p.playing_id.is_some() {
                                    p.toggle();
                                } else if let Some(cid) = current_id.clone() {
                                    play_track(true, cid, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                                }
                            }
                        } else if ui::NP_PREV.contains(x, y) {
                            let pos = player.as_ref().map(|p| p.position_ms()).unwrap_or(0);
                            if pos > 3000 {
                                if let Some(cid) = current_id.clone() {
                                    play_track(true, cid, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                                }
                            } else if let Some(pid) = pick_next(&queue, &current_id, prefs.shuffle, prefs.repeat, -1) {
                                play_track(true, pid, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                            }
                        } else if ui::NP_NEXT.contains(x, y) {
                            if let Some(nid) = pick_next(&queue, &current_id, prefs.shuffle, prefs.repeat, 1) {
                                play_track(true, nid, &mut tracks, &local_ids, &mut player, &mut current_id, &mut downloading_id, &sync_tx, &mut sync_msg, &mut sync_msg_until);
                            }
                        } else if ui::NP_SHUFFLE.contains(x, y) {
                            prefs.shuffle = !prefs.shuffle;
                            library::save_prefs(&prefs);
                        } else if ui::NP_REPEAT.contains(x, y) {
                            prefs.repeat = (prefs.repeat + 1) % 3;
                            library::save_prefs(&prefs);
                        } else if ui::NP_VOL_MINUS.contains(x, y) {
                            if let Some(v) = set_volume("volume down") {
                                volume = v;
                            }
                        } else if ui::NP_VOL_PLUS.contains(x, y) {
                            if let Some(v) = set_volume("volume up") {
                                volume = v;
                            }
                        }
                    }
                }
                dirty = true;
            }
        }

        if !focused {
            // Home's tile for Music moves with the sound (HANDOFF round 15)
            let level = player.as_ref().filter(|p| p.is_playing()).map(|_| faceplate::level_now(player.as_ref()));
            if level.is_some() || sounding {
                violet::faceplate::tell_sound(&own_name, level);
            }
            sounding = level.is_some();
            continue;
        }
        if sounding {
            violet::faceplate::tell_sound(&own_name, None);
            sounding = false;
        }

        let is_playing = player.as_ref().is_some_and(|p| p.is_playing());
        let faceplate_drawn = face.native;
        // the accent key is drawn again when the live grain has stepped on
        if faceplate_drawn && focused && violet::faceplate::parts::grain_step() != grain {
            grain = violet::faceplate::parts::grain_step();
            dirty = true;
        }
        // a picture of the player is asked for: at the moment named, what is shown holds and the sound stops
        if let (Some(at), None) = (hold_ms, held.as_ref()) {
            if let Some(p) = player.as_ref().filter(|p| is_playing && p.position_ms() >= at) {
                held = Some((at, p.bands(), p.level(), Instant::now()));
                p.paused.store(true, Relaxed);
                dirty = true;
            }
        }
        let player_interval = if faceplate_drawn && view == View::NowPlaying { 0 } else { 80 };
        let animate_only = !dirty && faceplate_drawn && view == View::NowPlaying && is_playing && sliding.is_none() && !face.animating();
        if is_playing && last_draw.elapsed() >= Duration::from_millis(player_interval) {
            // (the old screens' record and meter turn with the track's own time, not by the
            // frames drawn: one radian a second, a step of the meter every 80 ms; perf-9)
            let at_ms = player.as_ref().map_or(0, |p| p.position_ms());
            vinyl_angle = (at_ms as f32 / 1000.0) % std::f32::consts::TAU;
            eq_phase = (at_ms / 80) as u32;
            if view == View::NowPlaying || matches!(view, View::Playlist(_)) || current_id.is_some() {
                dirty = true;
            }
        }

        // what the screen in view shows has changed (a slide alone does not change it: the
        // arriving screen is drawn once, and again only while something on it is live)
        let page_dirty = dirty;
        dirty |= sliding.is_some();
        // the Faceplate screens draw what changed by itself when the panel's next frame is due
        // (asked once a pass), not after a fixed 16 ms
        let due_now = dirty && face.native && (grid_due || violet::frame::due().is_zero());
        drew = false;
        if dirty && (dragging || velocity.abs() > 0.4 || sliding.is_some() || face.animating() || due_now || (!face.native && last_draw.elapsed() >= Duration::from_millis(33))) {
            drew = true;
            if faceplate_drawn {
                // going deeper arrives from the right, the player from the bottom; leaving retraces it
                let depth = |v: &View| match v {
                    View::Stations => 0,
                    View::Playlist(PlaylistKind::Genre(_)) => 1,
                    View::Playlist(_) => 2,
                    View::Generate => 3,
                    View::NowPlaying => 4,
                };
                let mut fresh = false;
                if let Some(before) = shown_view.as_ref().filter(|before| **before != view) {
                    let from_right = !(view == View::NowPlaying || *before == View::NowPlaying);
                    let opening = depth(&view) > depth(before);
                    let far = if from_right { frame.w } else { frame.h } as f32;
                    // the player thrown shut, or a page drawn back and let go, leaves from where
                    // the finger left it at the hand's speed (device px, a second)
                    let (speed, carried_to) = face.take_thrown();
                    let (speed, carried_to) = (speed * violet::faceplate::SCALE, carried_to * violet::faceplate::SCALE);
                    // (the frame's instant on the panel's grid, as it is advanced: diag-perf M1)
                    let now = violet::frame::time();
                    match sliding.as_mut().filter(|sl| sl.from == view && sl.from_right == from_right) {
                        // sent back while it still moves: the same movement turns, with the
                        // speed it has; the screen that was drawn live becomes the picture
                        Some(sl) => {
                            shot.copy_from_slice(&stage.px);
                            sl.opening = !sl.opening;
                            sl.from = before.clone();
                            sl.pos.to(if sl.opening { 0. } else { far }, sl.opening, 0., now);
                        }
                        None => {
                            // the picture of what was shown: the screen alone if a finger carried it
                            let was = match pane_cv.as_ref().filter(|_| carry_shown) {
                                Some(pane) => &pane.px,
                                None => &frame.px,
                            };
                            shot.resize(was.len(), 0);
                            shot.copy_from_slice(was);
                            let mut pos = violet::faceplate::spring::Glide::at(if opening { far } else { carried_to.clamp(0., far) });
                            pos.release(if opening { 0. } else { far }, opening, if opening { 0. } else { speed }, now);
                            sliding = Some(Slide { pos, from_right, opening, from: before.clone() });
                        }
                    }
                    carry_shown = false;
                    fresh = true;
                }
                shown_view = Some(view.clone());
                let scene = scene!();
                let carried = face.carried().filter(|_| sliding.is_none());
                match &mut sliding {
                    Some(sl) => {
                        if fresh || page_dirty {
                            face.draw(&mut stage, &scene);
                        }
                        // (at the frame's instant on the panel's grid: a page moving 4000 px a
                        // second moved 12 px more or less with the wake's jitter, diag-perf M1)
                        sl.pos.advance(violet::frame::time());
                        if sl.opening {
                            kit::slide(&mut frame, &shot, &stage.px, sl.pos.value.round() as i32, sl.from_right)
                        } else {
                            kit::slide(&mut frame, &stage.px, &shot, sl.pos.value.round() as i32, sl.from_right)
                        }
                        if !sl.pos.moving() {
                            frame.px.copy_from_slice(&stage.px);
                            sliding = None;
                        }
                        screen.show_all(&frame);
                    }
                    // the player pulled down by its top, or a page drawn back by its edge: the
                    // screen in view over the one under it, where the finger has it
                    None if carried.is_some() => {
                        let (off, from_right) = carried.unwrap_or_default();
                        let pane = pane_cv.get_or_insert_with(|| violet::Canvas::new(frame.w, frame.h));
                        face.draw(pane, &scene);
                        if !carry_shown {
                            let under = if from_right { trail.last().cloned().unwrap_or(View::Stations) } else { prev_view.clone() };
                            let mut below = scene!();
                            below.view = &under;
                            face.draw_under(&mut stage, &below, from_right);
                            carry_shown = true;
                        }
                        kit::slide(&mut frame, &stage.px, &pane.px, (off * violet::faceplate::SCALE).round() as i32, from_right);
                        screen.show_all(&frame);
                    }
                    // (Studio) only the drawings' boil, the ring, the pictures of what plays have a new frame
                    None if !touched && face.live_only(&scene) => {
                        carry_shown = false;
                        face.live_frame(&mut frame, &scene, &mut screen)
                    }
                    None if animate_only => {
                        carry_shown = false;
                        face.playback_frame(&mut frame, &scene, &mut screen)
                    }
                    None => {
                        carry_shown = false;
                        if !touched && face.film_only() {
                            // (the offer's film alone, at its own 12 a second: not a movement
                            // for the meter)
                            violet::frame::paced();
                        }
                        face.draw(&mut frame, &scene);
                        screen.show_all(&frame);
                    }
                }
            } else {
                shown_view = None;
                let cur_track = current_id.as_ref().and_then(|cid| tracks.iter().find(|t| &t.id == cid));
                let pos_ms = player.as_ref().map(|p| p.position_ms()).unwrap_or(0);
                let bands = player.as_ref().map(|p| p.bands()).unwrap_or([0.0; player::BANDS]);
                let state = UiState {
                    view: &view,
                    theme: style::Theme::get(prefs.dark),
                    tracks: &tracks,
                    local_ids: &local_ids,
                    filtered: &filtered,
                    scroll,
                    max_scroll: max_sc,
                    link: &link,
                    sync_msg: &sync_msg,
                    mac_status: &mac_status,
                    current_track: cur_track,
                    downloading_id: downloading_id.as_deref(),
                    is_playing,
                    pos_ms,
                    bands,
                    vinyl_angle,
                    eq_phase,
                    shuffle: prefs.shuffle,
                    repeat: prefs.repeat,
                    volume,
                    search_active,
                    query: &query,
                    keyboard: keyboard.as_ref(),
                    gen_mode,
                    gen_station,
                    gen_length,
                    gen_count,
                    gen_picker,
                    picker_scroll,
                };
                ui::draw(&mut frame, &fonts, &state);
                screen.show_all(&frame);
            }
            dirty = false;
            touched = false;
            last_draw = Instant::now();
        }
    }
}
