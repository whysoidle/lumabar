mod bridge;
mod config;
mod display_sys;
mod engine;
mod i18n;

use std::env;

use engine::LumaEngine;
use i18n::{is_russian, tr};

const VERSION: &str = env!("CARGO_PKG_VERSION");
const BUILD: &str = env!("LUMABAR_BUILD");

fn print_help() {
    if is_russian() {
        println!(
            "LumaBar v{VERSION} (build {BUILD}) — мини-служба живых обоев и управления дисплеями для macOS\n\
             \n\
             Использование:\n\
               lumabar                       Запустить иконку в macOS Menu Bar (по умолчанию)\n\
               lumabar --status              Показать подключённые дисплеи, DDC, LUT, режимы и обои\n\
               lumabar --import-betterdisplay Импортировать настройки из BetterDisplay plist\n\
               lumabar --wallpaper <PATH>    Назначить видеофайл живых обоев на все активные экраны\n\
               lumabar --version             Показать версию\n\
               lumabar --help                Показать эту справку"
        );
    } else {
        println!(
            "LumaBar v{VERSION} (build {BUILD}) — lightweight macOS Menu Bar live wallpaper & display service\n\
             \n\
             Usage:\n\
               lumabar                       Launch macOS Menu Bar icon (default)\n\
               lumabar --status              Print connected displays, DDC, LUT, modes, and wallpapers\n\
               lumabar --import-betterdisplay Import settings from BetterDisplay plist\n\
               lumabar --wallpaper <PATH>    Set live wallpaper video on all active displays\n\
               lumabar --version             Show version\n\
               lumabar --help                Show this help"
        );
    }
}

fn print_status(eng: &mut LumaEngine) {
    let snap = eng.snapshot();
    println!(
        "LumaBar v{VERSION} (build {BUILD})  |  {}: {}  |  {}: {}",
        tr("Питание", "Power"),
        if snap.is_on_battery {
            tr("Батарея", "Battery")
        } else {
            tr("Сеть (AC)", "AC Power")
        },
        tr("Конфиг", "Config"),
        config::AppConfig::config_path().display()
    );
    println!(
        "{}: fullscreen={}  {}={}  {}={}  |  OSD={}  {}={}",
        tr("Автопауза обоев", "Wallpaper auto-pause"),
        snap.pause_on_fullscreen,
        tr("батарея", "battery"),
        snap.pause_on_battery,
        tr("блокировка", "lock"),
        snap.pause_on_lock,
        snap.show_osd,
        tr("медиа-клавиши", "media-keys"),
        snap.intercept_media_keys
    );
    println!();

    for d in &snap.displays {
        let phys = &d.physical;
        let prof = &d.profile;
        let kind = if phys.is_builtin {
            tr("Встроенный", "Built-in")
        } else {
            tr("Внешний", "External")
        };
        let ddc = if phys.is_builtin {
            "Apple"
        } else if phys.ddc_available {
            if prof.ddc_enabled {
                "DDC/CI OK"
            } else {
                tr("DDC выкл", "DDC off")
            }
        } else {
            "Software LUT"
        };
        println!(
            "• {} [{}] (id={}, uuid={})",
            phys.name, kind, phys.display_id, phys.uuid
        );
        println!(
            "    {}: {}  |  {}: {}  |  {}: {}%",
            tr("Режим", "Mode"),
            phys.current_mode.label(),
            tr("Управление", "Control"),
            ddc,
            tr("Яркость", "Brightness"),
            (prof.brightness * 100.0).round() as i32
        );
        if prof.has_lut_adjustments() {
            println!(
                "    Color LUT: contrast={:+.1}%, gain={:+.1}%, gamma={:+.1}%",
                prof.lut_contrast * 100.0,
                prof.lut_gain * 100.0,
                prof.lut_gamma * 100.0
            );
        }
        if !prof.favorite_modes.is_empty() {
            let favs: Vec<String> = prof.favorite_modes.iter().map(|m| m.label()).collect();
            println!(
                "    {}: {}  ({}={})",
                tr("Избранные режимы", "Favorite modes"),
                favs.join(", "),
                tr("защита", "protect"),
                prof.protect_mode
            );
        }
        println!(
            "    {}: {}  |  {}: {}",
            tr("Затемнение при блокировке", "Dim on lock"),
            prof.dim_on_lock,
            tr("Живые обои", "Live wallpaper"),
            prof.wallpaper_path
                .as_deref()
                .unwrap_or(tr("не выбраны", "none"))
        );
    }

    // Also print saved (currently disconnected) profiles from config
    let connected_uuids: Vec<&str> = snap
        .displays
        .iter()
        .map(|d| d.physical.uuid.as_str())
        .collect();
    let offline: Vec<_> = eng
        .config
        .displays
        .values()
        .filter(|p| !connected_uuids.contains(&p.uuid.as_str()))
        .collect();
    if !offline.is_empty() {
        println!("\n{}:", tr("Сохранённые (сейчас отключены)", "Saved (currently disconnected)"));
        for prof in offline {
            let favs: Vec<String> = prof.favorite_modes.iter().map(|m| m.label()).collect();
            println!(
                "  ○ {} (uuid={}) | LUT c={:+.1}% g={:+.1}% | dimLock={} | protect={} | fav=[{}]",
                prof.name,
                prof.uuid,
                prof.lut_contrast * 100.0,
                prof.lut_gain * 100.0,
                prof.dim_on_lock,
                prof.protect_mode,
                favs.join(", ")
            );
        }
    }
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--help" | "-h" => {
                print_help();
                return;
            }
            "--version" | "-V" => {
                println!("lumabar {VERSION} (build {BUILD})");
                return;
            }
            "--status" => {
                let mut eng = LumaEngine::new();
                print_status(&mut eng);
                return;
            }
            "--import-betterdisplay" => {
                let mut eng = LumaEngine::new();
                match eng.import_betterdisplay() {
                    Ok(msg) => {
                        println!("{msg}");
                        print_status(&mut eng);
                    }
                    Err(e) => {
                        eprintln!("Ошибка импорта: {e}");
                        std::process::exit(1);
                    }
                }
                return;
            }
            "--wallpaper" => {
                if let Some(path) = args.get(i + 1) {
                    let mut eng = LumaEngine::new();
                    let ids: Vec<u32> = eng.displays.iter().map(|d| d.display_id).collect();
                    for id in ids {
                        let _ = eng.set_wallpaper(id, Some(path.clone()));
                    }
                    println!("Обои установлены: {path}");
                    return;
                } else {
                    eprintln!("Укажите путь к видеофайлу: lumabar --wallpaper /path/to/video.mp4");
                    std::process::exit(1);
                }
            }
            _ => {}
        }
        i += 1;
    }

    unsafe {
        bridge::lumabar_run_app();
    }
}
