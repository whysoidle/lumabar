//! Core LumaBar engine: manages display state, coalesced async DDC/CI worker,
//! Color LUT + Temperature + Sub-zero Night Dimming, HDR, Rotation, Main Display,
//! Brightness Sync, Presets, HiDPI toggle, mode protection, lock-screen dimming, and wallpapers.

use std::collections::HashMap;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;

use crate::config::{AppConfig, DisplayModeSpec, DisplayProfile};
use crate::display_sys::{
    self, CGDirectDisplayID, PhysicalDisplay, VCP_BRIGHTNESS, VCP_CONTRAST, VCP_GAIN_BLUE,
    VCP_GAIN_GREEN, VCP_GAIN_RED, VCP_INPUT_SOURCE, VCP_POWER_MODE, VCP_VOLUME,
};
use crate::i18n::tr;

#[derive(Clone, Debug)]
struct DdcWriteJob {
    display_name: String,
    vendor: u32,
    model: u32,
    external_count: usize,
    vcp: u8,
    value: u16,
}

struct DdcQueue {
    pending: Mutex<HashMap<(CGDirectDisplayID, u8), DdcWriteJob>>,
    cv: Condvar,
}

impl DdcQueue {
    fn spawn() -> Arc<Self> {
        let q = Arc::new(Self {
            pending: Mutex::new(HashMap::new()),
            cv: Condvar::new(),
        });
        let worker_q = Arc::clone(&q);
        thread::spawn(move || {
            loop {
                let jobs: Vec<DdcWriteJob> = {
                    let mut map = worker_q.pending.lock().unwrap_or_else(|e| e.into_inner());
                    while map.is_empty() {
                        map = worker_q.cv.wait(map).unwrap_or_else(|e| e.into_inner());
                    }
                    map.drain().map(|(_, job)| job).collect()
                };
                for job in jobs {
                    let _ = display_sys::ddc_write_vcp(
                        &job.display_name,
                        job.vendor,
                        job.model,
                        job.external_count,
                        job.vcp,
                        job.value,
                    );
                }
            }
        });
        q
    }

    fn enqueue(&self, display_id: CGDirectDisplayID, job: DdcWriteJob) {
        let mut map = self.pending.lock().unwrap_or_else(|e| e.into_inner());
        map.insert((display_id, job.vcp), job);
        self.cv.notify_one();
    }
}

#[derive(Clone, Debug)]
pub struct DisplayStateView {
    pub physical: PhysicalDisplay,
    pub profile: DisplayProfile,
}

#[derive(Clone, Debug)]
pub struct EngineSnapshot {
    pub displays: Vec<DisplayStateView>,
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

#[derive(Clone, Debug)]
pub struct StepAdjustResult {
    pub ok: bool,
    pub value: f32,
    pub display_name: String,
    pub show_osd: bool,
}

pub struct LumaEngine {
    pub config: AppConfig,
    pub displays: Vec<PhysicalDisplay>,
    ddc_queue: Arc<DdcQueue>,
    screen_locked: bool,
    pre_lock_brightness: HashMap<String, f32>,
    last_mode_by_dpi: HashMap<(String, bool), DisplayModeSpec>,
}

fn subzero_lut_multiplier(combined_brightness: f32) -> f32 {
    if combined_brightness >= 0.0 {
        1.0
    } else {
        // -0.5 -> 0.22, 0.0 -> 1.0
        (1.0 + combined_brightness * 1.56).clamp(0.22, 1.0)
    }
}

impl LumaEngine {
    pub fn new() -> Self {
        let config = AppConfig::load_or_create();
        let ddc_queue = DdcQueue::spawn();
        let mut engine = Self {
            config,
            displays: Vec::new(),
            ddc_queue,
            screen_locked: false,
            pre_lock_brightness: HashMap::new(),
            last_mode_by_dpi: HashMap::new(),
        };
        engine.refresh_displays(true);
        engine
    }

    fn external_display_count(&self) -> usize {
        self.displays.iter().filter(|d| !d.is_builtin).count()
    }

    pub fn find_display(&self, display_id: CGDirectDisplayID) -> Option<&PhysicalDisplay> {
        self.displays.iter().find(|d| d.display_id == display_id)
    }

    pub fn refresh_displays(&mut self, apply_saved_state: bool) {
        self.displays = display_sys::enumerate_displays();
        let mut config_dirty = false;

        for idx in 0..self.displays.len() {
            let d = self.displays[idx].clone();
            let existed = self.config.displays.contains_key(&d.uuid);
            let profile = self
                .config
                .get_or_create_display(&d.uuid, &d.name, d.is_builtin)
                .clone();
            if !existed {
                config_dirty = true;
            }

            if d.is_builtin {
                if let Some(b) = display_sys::get_builtin_brightness(d.display_id) {
                    if let Some(p) = self.config.displays.get_mut(&d.uuid) {
                        if p.brightness >= 0.0 || b > 0.01 {
                            p.brightness = b;
                        }
                    }
                }
            }

            if apply_saved_state && !self.screen_locked {
                if profile.has_lut_adjustments() {
                    let soft = if profile.brightness < 0.0 {
                        subzero_lut_multiplier(profile.brightness)
                    } else {
                        profile.lut_brightness
                    };
                    let _ = display_sys::apply_color_lut(
                        d.display_id,
                        profile.lut_contrast,
                        profile.lut_gain,
                        profile.lut_gamma,
                        profile.lut_temperature,
                        soft,
                    );
                }

                if profile.protect_mode {
                    if let Some(ref spec) = profile.protected_mode {
                        let cur = &d.current_mode;
                        if !spec.matches(cur.width, cur.height, cur.refresh_rate, cur.hidpi) {
                            if display_sys::set_display_mode_spec(d.display_id, spec).is_ok() {
                                let (new_cur, new_modes) =
                                    display_sys::enumerate_display_modes(d.display_id);
                                self.displays[idx].current_mode = new_cur;
                                self.displays[idx].modes = new_modes;
                            }
                        }
                    }
                }
            }
        }

        if config_dirty {
            let _ = self.config.save();
        }
    }

    pub fn probe_ddc_values(&mut self) {
        let ext_count = self.external_display_count();
        let mut changed = false;
        for d in &self.displays {
            if d.is_builtin || !d.ddc_available {
                continue;
            }
            let ddc_on = self
                .config
                .displays
                .get(&d.uuid)
                .map(|p| p.ddc_enabled)
                .unwrap_or(true);
            if !ddc_on {
                continue;
            }
            if let Ok(v) =
                display_sys::ddc_read_vcp(&d.name, d.vendor, d.model, ext_count, VCP_BRIGHTNESS)
            {
                if let Some(p) = self.config.displays.get_mut(&d.uuid) {
                    if p.brightness >= 0.0 {
                        p.brightness = v.normalized();
                        changed = true;
                    }
                }
            }
            if let Ok(v) =
                display_sys::ddc_read_vcp(&d.name, d.vendor, d.model, ext_count, VCP_CONTRAST)
            {
                if let Some(p) = self.config.displays.get_mut(&d.uuid) {
                    p.contrast_ddc = Some(v.normalized());
                    changed = true;
                }
            }
            if let Ok(v) =
                display_sys::ddc_read_vcp(&d.name, d.vendor, d.model, ext_count, VCP_VOLUME)
            {
                if let Some(p) = self.config.displays.get_mut(&d.uuid) {
                    p.volume_ddc = Some(v.normalized());
                    changed = true;
                }
            }
            if let Ok(v) =
                display_sys::ddc_read_vcp(&d.name, d.vendor, d.model, ext_count, VCP_GAIN_RED)
            {
                if let Some(p) = self.config.displays.get_mut(&d.uuid) {
                    p.ddc_gain_r = Some(v.normalized());
                    changed = true;
                }
            }
            if let Ok(v) =
                display_sys::ddc_read_vcp(&d.name, d.vendor, d.model, ext_count, VCP_GAIN_GREEN)
            {
                if let Some(p) = self.config.displays.get_mut(&d.uuid) {
                    p.ddc_gain_g = Some(v.normalized());
                    changed = true;
                }
            }
            if let Ok(v) =
                display_sys::ddc_read_vcp(&d.name, d.vendor, d.model, ext_count, VCP_GAIN_BLUE)
            {
                if let Some(p) = self.config.displays.get_mut(&d.uuid) {
                    p.ddc_gain_b = Some(v.normalized());
                    changed = true;
                }
            }
        }
        if changed {
            let _ = self.config.save();
        }
    }

    pub fn snapshot(&mut self) -> EngineSnapshot {
        for d in &self.displays {
            if d.is_builtin {
                if let Some(b) = display_sys::get_builtin_brightness(d.display_id) {
                    if let Some(p) = self.config.displays.get_mut(&d.uuid) {
                        if p.brightness >= 0.0 || b > 0.01 {
                            p.brightness = b;
                        }
                    }
                }
            }
        }

        let views: Vec<DisplayStateView> = self
            .displays
            .iter()
            .map(|d| {
                let profile = self
                    .config
                    .displays
                    .get(&d.uuid)
                    .cloned()
                    .unwrap_or_else(|| DisplayProfile::default_for(&d.uuid, &d.name, d.is_builtin));
                DisplayStateView {
                    physical: d.clone(),
                    profile,
                }
            })
            .collect();

        EngineSnapshot {
            displays: views,
            pause_on_fullscreen: self.config.pause_on_fullscreen,
            pause_on_battery: self.config.pause_on_battery,
            pause_on_lock: self.config.pause_on_lock,
            intercept_media_keys: self.config.intercept_media_keys,
            show_osd: self.config.show_osd,
            sync_brightness: self.config.sync_brightness,
            wallpapers_paused: self.config.wallpapers_paused,
            is_on_battery: display_sys::is_on_battery(),
            screen_locked: self.screen_locked,
        }
    }

    fn apply_brightness_single(&mut self, display_id: CGDirectDisplayID, value: f32) -> Result<f32, String> {
        let clamped = value.clamp(-0.5, 1.0);
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;
        let ext_count = self.external_display_count();

        let (ddc_enabled, lut_c, lut_g, lut_gm, lut_t) = {
            let p = self
                .config
                .get_or_create_display(&d.uuid, &d.name, d.is_builtin);
            p.brightness = clamped;
            (
                p.ddc_enabled,
                p.lut_contrast,
                p.lut_gain,
                p.lut_gamma,
                p.lut_temperature,
            )
        };

        let hw = clamped.clamp(0.0, 1.0);
        let soft_mult = if !d.is_builtin && !(d.ddc_available && ddc_enabled) {
            // Pure software dimming when DDC is unavailable/off
            if clamped >= 0.0 {
                (0.25 + clamped * 0.75).clamp(0.25, 1.0)
            } else {
                (0.25 + clamped * 0.20).clamp(0.15, 0.25)
            }
        } else {
            subzero_lut_multiplier(clamped)
        };

        if d.is_builtin {
            display_sys::set_builtin_brightness(d.display_id, hw);
        } else if d.ddc_available && ddc_enabled {
            let v100 = (hw * 100.0).round() as u16;
            self.ddc_queue.enqueue(
                d.display_id,
                DdcWriteJob {
                    display_name: d.name.clone(),
                    vendor: d.vendor,
                    model: d.model,
                    external_count: ext_count,
                    vcp: VCP_BRIGHTNESS,
                    value: v100,
                },
            );
        }

        if let Some(p) = self.config.displays.get_mut(&d.uuid) {
            p.lut_brightness = soft_mult;
        }
        let _ = display_sys::apply_color_lut(
            d.display_id,
            lut_c,
            lut_g,
            lut_gm,
            lut_t,
            soft_mult,
        );

        Ok(clamped)
    }

    pub fn set_brightness(&mut self, display_id: CGDirectDisplayID, value: f32) -> Result<f32, String> {
        let clamped = self.apply_brightness_single(display_id, value)?;
        if self.config.sync_brightness {
            let other_ids: Vec<CGDirectDisplayID> = self
                .displays
                .iter()
                .map(|d| d.display_id)
                .filter(|&id| id != display_id)
                .collect();
            for oid in other_ids {
                let _ = self.apply_brightness_single(oid, clamped);
            }
        }
        let _ = self.config.save();
        Ok(clamped)
    }

    pub fn set_ddc_contrast(&mut self, display_id: CGDirectDisplayID, value: f32) -> Result<f32, String> {
        let clamped = value.clamp(0.0, 1.0);
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;
        let ext_count = self.external_display_count();

        let p = self
            .config
            .get_or_create_display(&d.uuid, &d.name, d.is_builtin);
        p.contrast_ddc = Some(clamped);

        if !d.is_builtin && d.ddc_available && p.ddc_enabled {
            self.ddc_queue.enqueue(
                d.display_id,
                DdcWriteJob {
                    display_name: d.name.clone(),
                    vendor: d.vendor,
                    model: d.model,
                    external_count: ext_count,
                    vcp: VCP_CONTRAST,
                    value: (clamped * 100.0).round() as u16,
                },
            );
        }
        let _ = self.config.save();
        Ok(clamped)
    }

    pub fn set_ddc_volume(&mut self, display_id: CGDirectDisplayID, value: f32) -> Result<f32, String> {
        let clamped = value.clamp(0.0, 1.0);
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;
        let ext_count = self.external_display_count();

        let p = self
            .config
            .get_or_create_display(&d.uuid, &d.name, d.is_builtin);
        p.volume_ddc = Some(clamped);

        if !d.is_builtin && d.ddc_available && p.ddc_enabled {
            self.ddc_queue.enqueue(
                d.display_id,
                DdcWriteJob {
                    display_name: d.name.clone(),
                    vendor: d.vendor,
                    model: d.model,
                    external_count: ext_count,
                    vcp: VCP_VOLUME,
                    value: (clamped * 100.0).round() as u16,
                },
            );
        }
        let _ = self.config.save();
        Ok(clamped)
    }

    pub fn set_ddc_rgb_gain(
        &mut self,
        display_id: CGDirectDisplayID,
        r: f32,
        g: f32,
        b: f32,
    ) -> Result<(), String> {
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;
        let ext_count = self.external_display_count();
        let rc = r.clamp(0.0, 1.0);
        let gc = g.clamp(0.0, 1.0);
        let bc = b.clamp(0.0, 1.0);

        let ddc_on = {
            let p = self
                .config
                .get_or_create_display(&d.uuid, &d.name, d.is_builtin);
            p.ddc_gain_r = Some(rc);
            p.ddc_gain_g = Some(gc);
            p.ddc_gain_b = Some(bc);
            p.ddc_enabled
        };

        if !d.is_builtin && d.ddc_available && ddc_on {
            for (vcp, val) in [
                (VCP_GAIN_RED, rc),
                (VCP_GAIN_GREEN, gc),
                (VCP_GAIN_BLUE, bc),
            ] {
                self.ddc_queue.enqueue(
                    d.display_id,
                    DdcWriteJob {
                        display_name: d.name.clone(),
                        vendor: d.vendor,
                        model: d.model,
                        external_count: ext_count,
                        vcp,
                        value: (val * 100.0).round() as u16,
                    },
                );
            }
        }
        let _ = self.config.save();
        Ok(())
    }

    pub fn set_ddc_input(&mut self, display_id: CGDirectDisplayID, input_code: u16) -> Result<(), String> {
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;
        if d.is_builtin || !d.ddc_available {
            return Err(tr(
                "DDC/CI недоступен для этого дисплея",
                "DDC/CI is unavailable for this display",
            )
            .to_string());
        }
        let ext_count = self.external_display_count();
        self.ddc_queue.enqueue(
            d.display_id,
            DdcWriteJob {
                display_name: d.name,
                vendor: d.vendor,
                model: d.model,
                external_count: ext_count,
                vcp: VCP_INPUT_SOURCE,
                value: input_code,
            },
        );
        Ok(())
    }

    pub fn set_ddc_power_standby(&mut self, display_id: CGDirectDisplayID) -> Result<(), String> {
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;
        if d.is_builtin || !d.ddc_available {
            return Err(tr(
                "DDC/CI недоступен для этого дисплея",
                "DDC/CI is unavailable for this display",
            )
            .to_string());
        }
        let ext_count = self.external_display_count();
        self.ddc_queue.enqueue(
            d.display_id,
            DdcWriteJob {
                display_name: d.name,
                vendor: d.vendor,
                model: d.model,
                external_count: ext_count,
                vcp: VCP_POWER_MODE,
                value: 0x04, // DPMS Standby
            },
        );
        Ok(())
    }

    pub fn set_hdr(&mut self, display_id: CGDirectDisplayID, enabled: bool) -> Result<(), String> {
        display_sys::set_hdr_enabled(display_id, enabled)?;
        if let Some(d) = self.displays.iter_mut().find(|x| x.display_id == display_id) {
            d.hdr_enabled = display_sys::display_is_hdr_enabled(display_id);
        }
        Ok(())
    }

    pub fn set_rotation(&mut self, display_id: CGDirectDisplayID, degrees: i32) -> Result<(), String> {
        display_sys::set_display_rotation(display_id, degrees)?;
        self.refresh_displays(false);
        Ok(())
    }

    pub fn make_main(&mut self, display_id: CGDirectDisplayID) -> Result<(), String> {
        display_sys::make_main_display(display_id)?;
        self.refresh_displays(false);
        Ok(())
    }

    pub fn set_color_lut(
        &mut self,
        display_id: CGDirectDisplayID,
        contrast: f32,
        gain: f32,
        gamma: f32,
        temperature: f32,
    ) -> Result<(), String> {
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;
        let soft_b = {
            let p = self
                .config
                .get_or_create_display(&d.uuid, &d.name, d.is_builtin);
            p.lut_contrast = contrast.clamp(-0.5, 0.5);
            p.lut_gain = gain.clamp(-0.5, 0.5);
            p.lut_gamma = gamma.clamp(-0.5, 0.5);
            p.lut_temperature = temperature.clamp(-0.5, 0.5);
            p.lut_brightness
        };
        display_sys::apply_color_lut(
            d.display_id,
            contrast.clamp(-0.5, 0.5),
            gain.clamp(-0.5, 0.5),
            gamma.clamp(-0.5, 0.5),
            temperature.clamp(-0.5, 0.5),
            soft_b,
        )?;
        let _ = self.config.save();
        Ok(())
    }

    /// Quick display presets: 0 = Day, 1 = Evening, 2 = Gaming
    pub fn apply_preset(&mut self, display_id: CGDirectDisplayID, preset_id: u32) -> Result<String, String> {
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;

        match preset_id {
            0 => {
                // Day: crisp 85%, neutral LUT
                self.set_color_lut(display_id, 0.0, 0.0, 0.0, 0.0)?;
                self.set_brightness(display_id, 0.85)?;
                Ok(tr("Пресет: День", "Preset: Day").to_string())
            }
            1 => {
                // Evening: warm 40% brightness + cozy warmth
                self.set_color_lut(display_id, 0.0, 0.0, -0.04, 0.24)?;
                self.set_brightness(display_id, 0.40)?;
                Ok(tr("Пресет: Вечер", "Preset: Evening").to_string())
            }
            2 => {
                // Gaming: 100% brightness, punchy contrast/gain (matching Mi Monitor profile), max refresh rate!
                self.set_color_lut(display_id, 0.094, 0.10, 0.0, 0.0)?;
                self.set_brightness(display_id, 1.0)?;
                if let Some(best_hz) = d
                    .modes
                    .iter()
                    .filter(|m| m.width == d.current_mode.width && m.height == d.current_mode.height)
                    .max_by_key(|m| m.refresh_rate)
                {
                    if best_hz.mode_id != d.current_mode.mode_id {
                        let _ = self.set_display_mode_by_id(display_id, best_hz.mode_id);
                    }
                }
                Ok(tr("Пресет: Игры (макс. Hz)", "Preset: Gaming (max Hz)").to_string())
            }
            _ => Err("Unknown preset".to_string()),
        }
    }

    pub fn set_display_mode_by_id(
        &mut self,
        display_id: CGDirectDisplayID,
        mode_id: i32,
    ) -> Result<String, String> {
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;
        display_sys::set_display_mode_by_id(display_id, mode_id)?;
        let (new_cur, new_modes) = display_sys::enumerate_display_modes(display_id);
        let label = new_cur.label();

        if let Some(p) = self.config.displays.get_mut(&d.uuid) {
            if p.protect_mode {
                p.protected_mode = Some(new_cur.to_spec());
            }
        }
        if let Some(phys) = self.displays.iter_mut().find(|x| x.display_id == display_id) {
            phys.current_mode = new_cur;
            phys.modes = new_modes;
        }
        let _ = self.config.save();
        Ok(label)
    }

    pub fn set_display_mode_spec(
        &mut self,
        display_id: CGDirectDisplayID,
        width: u32,
        height: u32,
        refresh_rate: u32,
        hidpi: bool,
    ) -> Result<String, String> {
        let spec = DisplayModeSpec {
            width,
            height,
            refresh_rate,
            hidpi,
            bits_per_sample: 10,
        };
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;
        display_sys::set_display_mode_spec(display_id, &spec)?;
        let (new_cur, new_modes) = display_sys::enumerate_display_modes(display_id);
        let label = new_cur.label();

        if let Some(p) = self.config.displays.get_mut(&d.uuid) {
            if p.protect_mode {
                p.protected_mode = Some(new_cur.to_spec());
            }
        }
        if let Some(phys) = self.displays.iter_mut().find(|x| x.display_id == display_id) {
            phys.current_mode = new_cur;
            phys.modes = new_modes;
        }
        let _ = self.config.save();
        Ok(label)
    }

    pub fn set_hidpi(
        &mut self,
        display_id: CGDirectDisplayID,
        enable_hidpi: bool,
    ) -> Result<String, String> {
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;

        if d.current_mode.hidpi == enable_hidpi {
            return Ok(d.current_mode.label());
        }

        let cur_spec = d.current_mode.to_spec();
        self.last_mode_by_dpi
            .insert((d.uuid.clone(), d.current_mode.hidpi), cur_spec);

        let candidates: Vec<&crate::display_sys::DisplayModeInfo> = d
            .modes
            .iter()
            .filter(|m| m.hidpi == enable_hidpi)
            .collect();

        if candidates.is_empty() {
            return Err(if enable_hidpi {
                tr(
                    "На этом мониторе нет доступных HiDPI-режимов",
                    "No HiDPI modes available on this display",
                )
            } else {
                tr(
                    "На этом мониторе нет доступных LoDPI-режимов",
                    "No LoDPI modes available on this display",
                )
            }
            .to_string());
        }

        let mut best = candidates
            .iter()
            .filter(|m| m.width == d.current_mode.width && m.height == d.current_mode.height)
            .max_by_key(|m| m.refresh_rate)
            .copied();

        if best.is_none() {
            if let Some(prev) = self.last_mode_by_dpi.get(&(d.uuid.clone(), enable_hidpi)) {
                best = candidates
                    .iter()
                    .find(|m| prev.matches(m.width, m.height, m.refresh_rate, m.hidpi))
                    .copied();
            }
        }

        if best.is_none() {
            if let Some(prof) = self.config.displays.get(&d.uuid) {
                for fav in &prof.favorite_modes {
                    if fav.hidpi == enable_hidpi {
                        if let Some(m) = candidates
                            .iter()
                            .find(|m| fav.matches(m.width, m.height, m.refresh_rate, m.hidpi))
                            .copied()
                        {
                            best = Some(m);
                            break;
                        }
                    }
                }
            }
        }

        if best.is_none() {
            let cur_aspect = d.current_mode.width as f64 / (d.current_mode.height.max(1) as f64);
            let cur_w = d.current_mode.width as i64;
            best = candidates
                .iter()
                .min_by(|a, b| {
                    let a_ar = (a.width as f64 / (a.height.max(1) as f64) - cur_aspect).abs();
                    let b_ar = (b.width as f64 / (b.height.max(1) as f64) - cur_aspect).abs();
                    let a_same_ar = a_ar < 0.03;
                    let b_same_ar = b_ar < 0.03;
                    b_same_ar
                        .cmp(&a_same_ar)
                        .then_with(|| (a.width as i64 - cur_w).abs().cmp(&(b.width as i64 - cur_w).abs()))
                        .then_with(|| b.refresh_rate.cmp(&a.refresh_rate))
                })
                .copied();
        }

        let target = best.ok_or_else(|| {
            tr("Подходящий режим не найден", "No matching display mode found").to_string()
        })?;

        self.set_display_mode_by_id(display_id, target.mode_id)
    }

    pub fn toggle_favorite_current_mode(
        &mut self,
        display_id: CGDirectDisplayID,
    ) -> Result<bool, String> {
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;
        let spec = d.current_mode.to_spec();
        let p = self
            .config
            .get_or_create_display(&d.uuid, &d.name, d.is_builtin);
        if let Some(pos) = p
            .favorite_modes
            .iter()
            .position(|m| m.matches(spec.width, spec.height, spec.refresh_rate, spec.hidpi))
        {
            p.favorite_modes.remove(pos);
            let _ = self.config.save();
            Ok(false)
        } else {
            p.favorite_modes.push(spec);
            let _ = self.config.save();
            Ok(true)
        }
    }

    pub fn set_display_flags(
        &mut self,
        display_id: CGDirectDisplayID,
        dim_on_lock: bool,
        protect_mode: bool,
        ddc_enabled: bool,
    ) -> Result<(), String> {
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;
        let p = self
            .config
            .get_or_create_display(&d.uuid, &d.name, d.is_builtin);
        p.dim_on_lock = dim_on_lock;
        p.protect_mode = protect_mode;
        p.ddc_enabled = ddc_enabled;
        if protect_mode {
            p.protected_mode = Some(d.current_mode.to_spec());
        }
        let _ = self.config.save();
        Ok(())
    }

    pub fn set_wallpaper(
        &mut self,
        display_id: CGDirectDisplayID,
        path: Option<String>,
    ) -> Result<(), String> {
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;
        let p = self
            .config
            .get_or_create_display(&d.uuid, &d.name, d.is_builtin);
        p.wallpaper_path = path.filter(|s| !s.trim().is_empty());
        if p.wallpaper_path.is_some() {
            p.wallpaper_enabled = true;
        }
        let _ = self.config.save();
        Ok(())
    }

    pub fn set_wallpaper_options(
        &mut self,
        display_id: CGDirectDisplayID,
        enabled: bool,
        fill: u8,
        rate: f32,
        volume: f32,
    ) -> Result<(), String> {
        let d = self
            .find_display(display_id)
            .cloned()
            .ok_or_else(|| tr("Дисплей не найден", "Display not found").to_string())?;
        let p = self
            .config
            .get_or_create_display(&d.uuid, &d.name, d.is_builtin);
        p.wallpaper_enabled = enabled;
        p.wallpaper_fill = if fill == 1 { 1 } else { 0 };
        p.wallpaper_rate = rate.clamp(0.25, 2.0);
        p.wallpaper_volume = volume.clamp(0.0, 1.0);
        let _ = self.config.save();
        Ok(())
    }

    pub fn set_global_options(
        &mut self,
        pause_on_fullscreen: bool,
        pause_on_battery: bool,
        pause_on_lock: bool,
        intercept_media_keys: bool,
        show_osd: bool,
        sync_brightness: bool,
        wallpapers_paused: bool,
    ) {
        self.config.pause_on_fullscreen = pause_on_fullscreen;
        self.config.pause_on_battery = pause_on_battery;
        self.config.pause_on_lock = pause_on_lock;
        self.config.intercept_media_keys = intercept_media_keys;
        self.config.show_osd = show_osd;
        self.config.sync_brightness = sync_brightness;
        self.config.wallpapers_paused = wallpapers_paused;
        let _ = self.config.save();
    }

    pub fn set_screen_locked(&mut self, locked: bool) {
        if self.screen_locked == locked {
            return;
        }
        self.screen_locked = locked;
        let ext_count = self.external_display_count();

        for d in self.displays.clone() {
            if d.is_builtin {
                continue;
            }
            let Some(p) = self.config.displays.get(&d.uuid).cloned() else {
                continue;
            };
            if !p.dim_on_lock {
                continue;
            }

            if locked {
                self.pre_lock_brightness
                    .insert(d.uuid.clone(), p.brightness);
                if d.ddc_available && p.ddc_enabled {
                    self.ddc_queue.enqueue(
                        d.display_id,
                        DdcWriteJob {
                            display_name: d.name.clone(),
                            vendor: d.vendor,
                            model: d.model,
                            external_count: ext_count,
                            vcp: VCP_BRIGHTNESS,
                            value: 0,
                        },
                    );
                }
                let _ = display_sys::apply_color_lut(
                    d.display_id,
                    p.lut_contrast,
                    p.lut_gain,
                    p.lut_gamma,
                    p.lut_temperature,
                    0.0,
                );
            } else {
                let restore_b = self
                    .pre_lock_brightness
                    .remove(&d.uuid)
                    .unwrap_or(p.brightness);
                if d.ddc_available && p.ddc_enabled {
                    self.ddc_queue.enqueue(
                        d.display_id,
                        DdcWriteJob {
                            display_name: d.name.clone(),
                            vendor: d.vendor,
                            model: d.model,
                            external_count: ext_count,
                            vcp: VCP_BRIGHTNESS,
                            value: (restore_b.clamp(0.0, 1.0) * 100.0).round() as u16,
                        },
                    );
                }
                let _ = display_sys::apply_color_lut(
                    d.display_id,
                    p.lut_contrast,
                    p.lut_gain,
                    p.lut_gamma,
                    p.lut_temperature,
                    p.lut_brightness,
                );
            }
        }
    }

    pub fn step_brightness(&mut self, display_id: CGDirectDisplayID, delta: f32) -> StepAdjustResult {
        let Some(d) = self.find_display(display_id).cloned() else {
            return StepAdjustResult {
                ok: false,
                value: 0.0,
                display_name: String::new(),
                show_osd: false,
            };
        };
        let cur = self
            .config
            .displays
            .get(&d.uuid)
            .map(|p| p.brightness)
            .unwrap_or_else(|| {
                if d.is_builtin {
                    display_sys::get_builtin_brightness(display_id).unwrap_or(0.5)
                } else {
                    0.75
                }
            });
        let next = (cur + delta).clamp(-0.5, 1.0);
        let ok = self.set_brightness(display_id, next).is_ok();
        StepAdjustResult {
            ok,
            value: next.clamp(0.0, 1.0),
            display_name: d.name,
            show_osd: self.config.show_osd,
        }
    }

    pub fn step_ddc_volume(&mut self, display_id: CGDirectDisplayID, delta: f32) -> StepAdjustResult {
        let Some(d) = self.find_display(display_id).cloned() else {
            return StepAdjustResult {
                ok: false,
                value: 0.0,
                display_name: String::new(),
                show_osd: false,
            };
        };
        if d.is_builtin || !d.ddc_available {
            return StepAdjustResult {
                ok: false,
                value: 0.0,
                display_name: d.name,
                show_osd: false,
            };
        }
        let cur = self
            .config
            .displays
            .get(&d.uuid)
            .and_then(|p| p.volume_ddc)
            .unwrap_or(0.5);
        let next = (cur + delta).clamp(0.0, 1.0);
        let ok = self.set_ddc_volume(display_id, next).is_ok();
        StepAdjustResult {
            ok,
            value: next,
            display_name: d.name,
            show_osd: self.config.show_osd,
        }
    }

    pub fn import_betterdisplay(&mut self) -> Result<String, String> {
        let count = self.config.import_betterdisplay()?;
        let _ = self.config.save();
        self.refresh_displays(true);
        Ok(if crate::i18n::is_russian() {
            format!("Импортированы настройки BetterDisplay ({count} диспл.)")
        } else {
            format!("Imported BetterDisplay settings ({count} displays)")
        })
    }
}
