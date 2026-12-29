//! C-ABI bridge exposing `LumaEngine` to the native macOS AppKit / AVFoundation layer (`src/macos_ui.m`).

use std::ffi::{CStr, CString, c_char};
use std::ptr;
use std::sync::{Mutex, OnceLock};

use crate::engine::{DisplayStateView, LumaEngine};
use crate::i18n::tr;

#[repr(C)]
pub struct CDisplayMode {
    pub mode_id: i32,
    pub width: u32,
    pub height: u32,
    pub refresh_rate: u32,
    pub hidpi: bool,
    pub is_current: bool,
    pub label: *mut c_char,
}

#[repr(C)]
pub struct CFavoriteMode {
    pub width: u32,
    pub height: u32,
    pub refresh_rate: u32,
    pub hidpi: bool,
    pub label: *mut c_char,
}

#[repr(C)]
pub struct CDisplayState {
    pub display_id: u32,
    pub uuid: *mut c_char,
    pub name: *mut c_char,
    pub is_builtin: bool,
    pub is_main: bool,
    pub ddc_available: bool,
    pub ddc_enabled: bool,
    pub supports_hdr: bool,
    pub hdr_enabled: bool,
    pub rotation: i32,
    pub brightness: f32,
    pub contrast_ddc: f32,
    pub volume_ddc: f32,
    pub ddc_gain_r: f32,
    pub ddc_gain_g: f32,
    pub ddc_gain_b: f32,
    pub lut_contrast: f32,
    pub lut_gain: f32,
    pub lut_gamma: f32,
    pub lut_temperature: f32,
    pub dim_on_lock: bool,
    pub protect_mode: bool,
    pub wallpaper_enabled: bool,
    pub wallpaper_path: *mut c_char,
    pub wallpaper_volume: f32,
    pub wallpaper_rate: f32,
    pub wallpaper_fill: u8,
    pub current_mode_label: *mut c_char,
    pub current_mode_id: i32,
    pub current_is_hidpi: bool,
    pub has_hidpi_modes: bool,
    pub has_lodpi_modes: bool,
    pub current_mode_is_favorite: bool,
    pub mode_count: usize,
    pub modes: *mut CDisplayMode,
    pub favorite_count: usize,
    pub favorites: *mut CFavoriteMode,
}

#[repr(C)]
pub struct CEngineSnapshot {
    pub display_count: usize,
    pub displays: *mut CDisplayState,
    pub pause_on_fullscreen: bool,
    pub pause_on_battery: bool,
    pub pause_on_lock: bool,
    pub intercept_media_keys: bool,
    pub show_osd: bool,
    pub sync_brightness: bool,
    pub wallpapers_paused: bool,
    pub is_on_battery: bool,
    pub screen_locked: bool,
}

#[repr(C)]
pub struct CActionResult {
    pub ok: bool,
    pub message: *mut c_char,
}

#[repr(C)]
pub struct CStepResult {
    pub ok: bool,
    pub value: f32,
    pub display_name: *mut c_char,
    pub show_osd: bool,
}

static ENGINE: OnceLock<Mutex<LumaEngine>> = OnceLock::new();

fn engine() -> &'static Mutex<LumaEngine> {
    ENGINE.get_or_init(|| Mutex::new(LumaEngine::new()))
}

fn to_c_string(s: &str) -> *mut c_char {
    if !s.as_bytes().contains(&0) {
        if let Ok(cs) = CString::new(s) {
            return cs.into_raw();
        }
    }
    let clean: String = s.chars().filter(|&c| c != '\0').collect();
    CString::new(clean)
        .unwrap_or_else(|_| CString::new("").unwrap())
        .into_raw()
}

fn opt_to_c_string(s: &Option<String>) -> *mut c_char {
    match s {
        Some(v) => to_c_string(v),
        None => ptr::null_mut(),
    }
}

unsafe fn free_c_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

fn convert_display(v: &DisplayStateView) -> CDisplayState {
    let phys = &v.physical;
    let prof = &v.profile;

    let modes_vec: Vec<CDisplayMode> = phys
        .modes
        .iter()
        .map(|m| CDisplayMode {
            mode_id: m.mode_id,
            width: m.width,
            height: m.height,
            refresh_rate: m.refresh_rate,
            hidpi: m.hidpi,
            is_current: m.is_current,
            label: to_c_string(&m.label()),
        })
        .collect();
    let mode_count = modes_vec.len();
    let modes = if mode_count > 0 {
        Box::into_raw(modes_vec.into_boxed_slice()) as *mut CDisplayMode
    } else {
        ptr::null_mut()
    };

    let fav_vec: Vec<CFavoriteMode> = prof
        .favorite_modes
        .iter()
        .map(|f| CFavoriteMode {
            width: f.width,
            height: f.height,
            refresh_rate: f.refresh_rate,
            hidpi: f.hidpi,
            label: to_c_string(&f.label()),
        })
        .collect();
    let favorite_count = fav_vec.len();
    let favorites = if favorite_count > 0 {
        Box::into_raw(fav_vec.into_boxed_slice()) as *mut CFavoriteMode
    } else {
        ptr::null_mut()
    };

    let cur_spec = phys.current_mode.to_spec();
    let cur_is_fav = prof.favorite_modes.iter().any(|f| {
        f.matches(
            cur_spec.width,
            cur_spec.height,
            cur_spec.refresh_rate,
            cur_spec.hidpi,
        )
    });
    let has_hidpi_modes = phys.modes.iter().any(|m| m.hidpi);
    let has_lodpi_modes = phys.modes.iter().any(|m| !m.hidpi);

    CDisplayState {
        display_id: phys.display_id,
        uuid: to_c_string(&phys.uuid),
        name: to_c_string(&phys.name),
        is_builtin: phys.is_builtin,
        is_main: phys.is_main,
        ddc_available: phys.ddc_available,
        ddc_enabled: prof.ddc_enabled,
        supports_hdr: phys.supports_hdr,
        hdr_enabled: phys.hdr_enabled,
        rotation: phys.rotation,
        brightness: prof.brightness,
        contrast_ddc: prof.contrast_ddc.unwrap_or(-1.0),
        volume_ddc: prof.volume_ddc.unwrap_or(-1.0),
        ddc_gain_r: prof.ddc_gain_r.unwrap_or(-1.0),
        ddc_gain_g: prof.ddc_gain_g.unwrap_or(-1.0),
        ddc_gain_b: prof.ddc_gain_b.unwrap_or(-1.0),
        lut_contrast: prof.lut_contrast,
        lut_gain: prof.lut_gain,
        lut_gamma: prof.lut_gamma,
        lut_temperature: prof.lut_temperature,
        dim_on_lock: prof.dim_on_lock,
        protect_mode: prof.protect_mode,
        wallpaper_enabled: prof.wallpaper_enabled,
        wallpaper_path: opt_to_c_string(&prof.wallpaper_path),
        wallpaper_volume: prof.wallpaper_volume,
        wallpaper_rate: prof.wallpaper_rate,
        wallpaper_fill: prof.wallpaper_fill,
        current_mode_label: to_c_string(&phys.current_mode.label()),
        current_mode_id: phys.current_mode.mode_id,
        current_is_hidpi: phys.current_mode.hidpi,
        has_hidpi_modes,
        has_lodpi_modes,
        current_mode_is_favorite: cur_is_fav,
        mode_count,
        modes,
        favorite_count,
        favorites,
    }
}

fn action_ok(msg: &str) -> CActionResult {
    CActionResult {
        ok: true,
        message: to_c_string(msg),
    }
}

fn action_err(msg: &str) -> CActionResult {
    CActionResult {
        ok: false,
        message: to_c_string(msg),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_get_snapshot() -> *mut CEngineSnapshot {
    let snap = {
        let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
        eng.snapshot()
    };

    let vec: Vec<CDisplayState> = snap.displays.iter().map(convert_display).collect();
    let display_count = vec.len();
    let displays = if display_count > 0 {
        Box::into_raw(vec.into_boxed_slice()) as *mut CDisplayState
    } else {
        ptr::null_mut()
    };

    Box::into_raw(Box::new(CEngineSnapshot {
        display_count,
        displays,
        pause_on_fullscreen: snap.pause_on_fullscreen,
        pause_on_battery: snap.pause_on_battery,
        pause_on_lock: snap.pause_on_lock,
        intercept_media_keys: snap.intercept_media_keys,
        show_osd: snap.show_osd,
        sync_brightness: snap.sync_brightness,
        wallpapers_paused: snap.wallpapers_paused,
        is_on_battery: snap.is_on_battery,
        screen_locked: snap.screen_locked,
    }))
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_free_snapshot(snap: *mut CEngineSnapshot) {
    if snap.is_null() {
        return;
    }
    unsafe {
        let s = Box::from_raw(snap);
        if !s.displays.is_null() && s.display_count > 0 {
            let slice_ptr = ptr::slice_from_raw_parts_mut(s.displays, s.display_count);
            let boxed = Box::from_raw(slice_ptr);
            for d in boxed.iter() {
                free_c_string(d.uuid);
                free_c_string(d.name);
                free_c_string(d.wallpaper_path);
                free_c_string(d.current_mode_label);
                if !d.modes.is_null() && d.mode_count > 0 {
                    let mptr = ptr::slice_from_raw_parts_mut(d.modes, d.mode_count);
                    let mbox = Box::from_raw(mptr);
                    for m in mbox.iter() {
                        free_c_string(m.label);
                    }
                }
                if !d.favorites.is_null() && d.favorite_count > 0 {
                    let fptr = ptr::slice_from_raw_parts_mut(d.favorites, d.favorite_count);
                    let fbox = Box::from_raw(fptr);
                    for f in fbox.iter() {
                        free_c_string(f.label);
                    }
                }
            }
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_refresh_displays(apply_saved: bool) {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    eng.refresh_displays(apply_saved);
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_probe_ddc() {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    eng.probe_ddc_values();
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_brightness(display_id: u32, value: f32) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_brightness(display_id, value) {
        Ok(_) => action_ok("OK"),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_ddc_contrast(display_id: u32, value: f32) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_ddc_contrast(display_id, value) {
        Ok(_) => action_ok("OK"),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_ddc_volume(display_id: u32, value: f32) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_ddc_volume(display_id, value) {
        Ok(_) => action_ok("OK"),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_ddc_rgb_gain(
    display_id: u32,
    r: f32,
    g: f32,
    b: f32,
) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_ddc_rgb_gain(display_id, r, g, b) {
        Ok(_) => action_ok("OK"),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_ddc_input(display_id: u32, input_code: u16) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_ddc_input(display_id, input_code) {
        Ok(_) => action_ok(tr("Вход переключён", "Input switched")),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_ddc_power_standby(display_id: u32) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_ddc_power_standby(display_id) {
        Ok(_) => action_ok(tr("Команда сна отправлена монитору", "Standby command sent")),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_hdr(display_id: u32, enabled: bool) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_hdr(display_id, enabled) {
        Ok(_) => action_ok(if enabled {
            tr("HDR включён", "HDR enabled")
        } else {
            tr("HDR выключен", "HDR disabled")
        }),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_rotation(display_id: u32, degrees: i32) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_rotation(display_id, degrees) {
        Ok(_) => action_ok(&format!("{}: {}°", tr("Поворот", "Rotation"), degrees)),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_make_main_display(display_id: u32) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.make_main(display_id) {
        Ok(_) => action_ok(tr("Дисплей назначен основным", "Set as main display")),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_color_lut(
    display_id: u32,
    contrast: f32,
    gain: f32,
    gamma: f32,
    temperature: f32,
) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_color_lut(display_id, contrast, gain, gamma, temperature) {
        Ok(_) => action_ok("OK"),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_apply_preset(display_id: u32, preset_id: u32) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.apply_preset(display_id, preset_id) {
        Ok(msg) => action_ok(&msg),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_mode_by_id(display_id: u32, mode_id: i32) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_display_mode_by_id(display_id, mode_id) {
        Ok(label) => action_ok(&format!("{}: {label}", tr("Режим", "Mode"))),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_mode_spec(
    display_id: u32,
    width: u32,
    height: u32,
    refresh_rate: u32,
    hidpi: bool,
) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_display_mode_spec(display_id, width, height, refresh_rate, hidpi) {
        Ok(label) => action_ok(&format!("{}: {label}", tr("Режим", "Mode"))),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_hidpi(display_id: u32, enable_hidpi: bool) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_hidpi(display_id, enable_hidpi) {
        Ok(label) => action_ok(&format!("{}: {label}", tr("Режим", "Mode"))),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_toggle_favorite_current_mode(display_id: u32) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.toggle_favorite_current_mode(display_id) {
        Ok(added) => action_ok(if added {
            tr("Добавлено в избранное", "Added to favorites")
        } else {
            tr("Удалено из избранного", "Removed from favorites")
        }),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_display_flags(
    display_id: u32,
    dim_on_lock: bool,
    protect_mode: bool,
    ddc_enabled: bool,
) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_display_flags(display_id, dim_on_lock, protect_mode, ddc_enabled) {
        Ok(_) => action_ok("OK"),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_wallpaper(display_id: u32, path: *const c_char) -> CActionResult {
    let opt = if path.is_null() {
        None
    } else {
        let s = unsafe { CStr::from_ptr(path) }
            .to_string_lossy()
            .into_owned();
        if s.is_empty() { None } else { Some(s) }
    };
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_wallpaper(display_id, opt) {
        Ok(_) => action_ok(tr("Обои обновлены", "Wallpaper updated")),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_wallpaper_options(
    display_id: u32,
    enabled: bool,
    fill: u8,
    rate: f32,
    volume: f32,
) -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.set_wallpaper_options(display_id, enabled, fill, rate, volume) {
        Ok(_) => action_ok("OK"),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_set_global_options(
    pause_fullscreen: bool,
    pause_battery: bool,
    pause_lock: bool,
    intercept_keys: bool,
    show_osd: bool,
    sync_brightness: bool,
    manual_paused: bool,
) {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    eng.set_global_options(
        pause_fullscreen,
        pause_battery,
        pause_lock,
        intercept_keys,
        show_osd,
        sync_brightness,
        manual_paused,
    );
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_on_screen_locked(locked: bool) {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    eng.set_screen_locked(locked);
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_step_brightness(display_id: u32, delta: f32) -> CStepResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    let r = eng.step_brightness(display_id, delta);
    CStepResult {
        ok: r.ok,
        value: r.value,
        display_name: to_c_string(&r.display_name),
        show_osd: r.show_osd,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_step_ddc_volume(display_id: u32, delta: f32) -> CStepResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    let r = eng.step_ddc_volume(display_id, delta);
    CStepResult {
        ok: r.ok,
        value: r.value,
        display_name: to_c_string(&r.display_name),
        show_osd: r.show_osd,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_import_betterdisplay() -> CActionResult {
    let mut eng = engine().lock().unwrap_or_else(|e| e.into_inner());
    match eng.import_betterdisplay() {
        Ok(msg) => action_ok(&msg),
        Err(e) => action_err(&e),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn lumabar_free_string(s: *mut c_char) {
    unsafe {
        free_c_string(s);
    }
}

unsafe extern "C" {
    pub fn lumabar_run_app();
}
