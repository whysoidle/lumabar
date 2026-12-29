//! Persistent JSON configuration & BetterDisplay settings importer (zero external dependencies).

use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::path::PathBuf;
use std::process::Command;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DisplayModeSpec {
    pub width: u32,
    pub height: u32,
    pub refresh_rate: u32,
    pub hidpi: bool,
    pub bits_per_sample: u32,
}

impl DisplayModeSpec {
    pub fn label(&self) -> String {
        let dpi = if self.hidpi { " HiDPI" } else { "" };
        if self.refresh_rate > 0 {
            format!("{}×{} @ {}Hz{}", self.width, self.height, self.refresh_rate, dpi)
        } else {
            format!("{}×{}{}", self.width, self.height, dpi)
        }
    }

    pub fn matches(&self, width: u32, height: u32, refresh_rate: u32, hidpi: bool) -> bool {
        self.width == width
            && self.height == height
            && self.hidpi == hidpi
            && (self.refresh_rate == 0
                || refresh_rate == 0
                || self.refresh_rate.abs_diff(refresh_rate) <= 1)
    }
}

#[derive(Clone, Debug)]
pub struct DisplayProfile {
    pub uuid: String,
    pub name: String,
    pub wallpaper_path: Option<String>,
    pub wallpaper_enabled: bool,
    pub wallpaper_volume: f32,
    pub wallpaper_rate: f32,
    /// 0 = Fill (AspectFill), 1 = Fit (Aspect)
    pub wallpaper_fill: u8,
    pub ddc_enabled: bool,
    /// Combined brightness: 0.0..1.0 hardware/DDC; -0.5..0.0 sub-zero software night dimming
    pub brightness: f32,
    pub contrast_ddc: Option<f32>,
    pub volume_ddc: Option<f32>,
    pub ddc_gain_r: Option<f32>,
    pub ddc_gain_g: Option<f32>,
    pub ddc_gain_b: Option<f32>,
    pub lut_contrast: f32,
    pub lut_gain: f32,
    pub lut_gamma: f32,
    pub lut_temperature: f32,
    pub lut_brightness: f32,
    pub dim_on_lock: bool,
    pub protect_mode: bool,
    pub protected_mode: Option<DisplayModeSpec>,
    pub favorite_modes: Vec<DisplayModeSpec>,
}

impl DisplayProfile {
    pub fn default_for(uuid: &str, name: &str, is_builtin: bool) -> Self {
        Self {
            uuid: uuid.to_string(),
            name: name.to_string(),
            wallpaper_path: None,
            wallpaper_enabled: true,
            wallpaper_volume: 0.0,
            wallpaper_rate: 1.0,
            wallpaper_fill: 0,
            ddc_enabled: !is_builtin,
            brightness: if is_builtin { 0.75 } else { 1.0 },
            contrast_ddc: None,
            volume_ddc: None,
            ddc_gain_r: None,
            ddc_gain_g: None,
            ddc_gain_b: None,
            lut_contrast: 0.0,
            lut_gain: 0.0,
            lut_gamma: 0.0,
            lut_temperature: 0.0,
            lut_brightness: 1.0,
            dim_on_lock: false,
            protect_mode: false,
            protected_mode: None,
            favorite_modes: Vec::new(),
        }
    }

    pub fn has_lut_adjustments(&self) -> bool {
        self.lut_contrast.abs() > 0.001
            || self.lut_gain.abs() > 0.001
            || self.lut_gamma.abs() > 0.001
            || self.lut_temperature.abs() > 0.001
            || (self.lut_brightness - 1.0).abs() > 0.001
            || self.brightness < -0.001
    }
}

#[derive(Clone, Debug)]
pub struct AppConfig {
    pub pause_on_fullscreen: bool,
    pub pause_on_battery: bool,
    pub pause_on_lock: bool,
    pub intercept_media_keys: bool,
    pub show_osd: bool,
    pub sync_brightness: bool,
    pub wallpapers_paused: bool,
    pub betterdisplay_imported: bool,
    pub displays: BTreeMap<String, DisplayProfile>,
}

impl Default for AppConfig {
    fn default() -> Self {
        Self {
            pause_on_fullscreen: true,
            pause_on_battery: true,
            pause_on_lock: true,
            intercept_media_keys: true,
            show_osd: true,
            sync_brightness: false,
            wallpapers_paused: false,
            betterdisplay_imported: false,
            displays: BTreeMap::new(),
        }
    }
}

impl AppConfig {
    pub fn config_path() -> PathBuf {
        let home = env::var("HOME").unwrap_or_else(|_| "/tmp".to_string());
        PathBuf::from(home)
            .join("Library")
            .join("Application Support")
            .join("LumaBar")
            .join("config.json")
    }

    pub fn load_or_create() -> Self {
        let path = Self::config_path();
        if let Ok(content) = fs::read_to_string(&path) {
            if let Ok(cfg) = Self::from_json(&content) {
                return cfg;
            }
        }
        let mut cfg = Self::default();
        if cfg.import_betterdisplay().is_ok() {
            cfg.betterdisplay_imported = true;
        }
        let _ = cfg.save();
        cfg
    }

    pub fn save(&self) -> Result<(), String> {
        let path = Self::config_path();
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("mkdir failed: {e}"))?;
        }
        let json = self.to_json();
        let tmp = path.with_extension("json.tmp");
        fs::write(&tmp, &json).map_err(|e| format!("write failed: {e}"))?;
        fs::rename(&tmp, &path).map_err(|e| format!("rename failed: {e}"))?;
        Ok(())
    }

    pub fn get_or_create_display(
        &mut self,
        uuid: &str,
        name: &str,
        is_builtin: bool,
    ) -> &mut DisplayProfile {
        let entry = self
            .displays
            .entry(uuid.to_string())
            .or_insert_with(|| DisplayProfile::default_for(uuid, name, is_builtin));
        if !name.is_empty() && entry.name.is_empty() {
            entry.name = name.to_string();
        }
        entry
    }

    /// Reads `~/Library/Preferences/pro.betterdisplay.BetterDisplay.plist` via `plutil -convert json`
    /// and merges active display settings (DDC, Color LUT, Favorite Modes, Mode Protection, Dim on Lock, OSD).
    pub fn import_betterdisplay(&mut self) -> Result<usize, String> {
        let home = env::var("HOME").map_err(|_| "HOME not set".to_string())?;
        let plist_path = PathBuf::from(home)
            .join("Library")
            .join("Preferences")
            .join("pro.betterdisplay.BetterDisplay.plist");
        if !plist_path.exists() {
            return Err("Настройки BetterDisplay не найдены".to_string());
        }

        let output = Command::new("plutil")
            .args(["-convert", "xml1", "-o", "-"])
            .arg(&plist_path)
            .output()
            .map_err(|e| format!("Не удалось запустить plutil: {e}"))?;
        if !output.status.success() {
            return Err("Не удалось прочитать plist BetterDisplay".to_string());
        }

        let raw = String::from_utf8_lossy(&output.stdout);
        let obj = parse_xml1_plist_dict(&raw)?;

        if let Some(v) = obj.get("osdShowBasic").and_then(JsonValue::as_bool) {
            self.show_osd = v || obj
                .get("osdShowCustom")
                .and_then(JsonValue::as_bool)
                .unwrap_or(false);
        }

        let tag_ids_str = obj
            .get("displayTagIDs")
            .and_then(JsonValue::as_str)
            .unwrap_or("[]");
        let tag_ids_val = JsonValue::parse(tag_ids_str).unwrap_or(JsonValue::Array(Vec::new()));
        let mut imported_count = 0usize;

        if let Some(tags) = tag_ids_val.as_array() {
            for tag_v in tags {
                let Some(tag_num) = tag_v.as_i64() else {
                    continue;
                };
                let suffix = format!("@Display:{tag_num}");
                let name = obj
                    .get(&format!("name{suffix}"))
                    .and_then(JsonValue::as_str)
                    .unwrap_or("Display")
                    .to_string();
                let is_builtin = obj
                    .get(&format!("builtIn{suffix}"))
                    .and_then(JsonValue::as_bool)
                    .unwrap_or(false);

                // Extract stable systemUUID from storedIdentifiers JSON string
                let uuid = obj
                    .get(&format!("storedIdentifiers{suffix}"))
                    .and_then(JsonValue::as_str)
                    .and_then(|s| JsonValue::parse(s).ok())
                    .and_then(|arr| {
                        arr.as_array()
                            .and_then(|a| a.first())
                            .and_then(JsonValue::as_object)
                            .and_then(|m| m.get("systemUUID"))
                            .and_then(JsonValue::as_str)
                            .map(str::to_string)
                    });
                let Some(uuid) = uuid else {
                    continue;
                };
                if uuid.is_empty() {
                    continue;
                }

                let existing = self.displays.get(&uuid).cloned();
                let mut profile =
                    existing.unwrap_or_else(|| DisplayProfile::default_for(&uuid, &name, is_builtin));
                profile.name = name;

                if let Some(allow_ddc) = obj
                    .get(&format!("allowDDC{suffix}"))
                    .and_then(JsonValue::as_bool)
                {
                    profile.ddc_enabled = allow_ddc;
                } else {
                    profile.ddc_enabled = !is_builtin;
                }

                if let Some(dim) = obj
                    .get(&format!("dimBrightnessOnLock{suffix}"))
                    .and_then(JsonValue::as_bool)
                {
                    profile.dim_on_lock = dim;
                }

                // Brightness
                let brightness = obj
                    .get(&format!("value@hardwareBrightness-DDCController{suffix}"))
                    .or_else(|| obj.get(&format!("value@hardwareBrightness-AppleController{suffix}")))
                    .or_else(|| obj.get(&format!("value@combinedBrightness-CombinedController{suffix}")))
                    .and_then(JsonValue::as_f64);
                if let Some(b) = brightness {
                    profile.brightness = (b as f32).clamp(0.0, 1.0);
                }

                if let Some(c) = obj
                    .get(&format!("value@hardwareContrast-DDCController{suffix}"))
                    .and_then(JsonValue::as_f64)
                {
                    profile.contrast_ddc = Some((c as f32).clamp(0.0, 1.0));
                }
                if let Some(v) = obj
                    .get(&format!("value@volume-DDCController{suffix}"))
                    .and_then(JsonValue::as_f64)
                {
                    profile.volume_ddc = Some((v as f32).clamp(0.0, 1.0));
                }

                // Software Color LUT (Contrast / Gain / Gamma)
                if let Some(v) = obj
                    .get(&format!("value@contrast-ColorController{suffix}"))
                    .and_then(JsonValue::as_f64)
                {
                    profile.lut_contrast = (v as f32).clamp(-0.5, 0.5);
                }
                if let Some(v) = obj
                    .get(&format!("value@gain-ColorController{suffix}"))
                    .and_then(JsonValue::as_f64)
                {
                    profile.lut_gain = (v as f32).clamp(-0.5, 0.5);
                }
                if let Some(v) = obj
                    .get(&format!("value@gamma-ColorController{suffix}"))
                    .and_then(JsonValue::as_f64)
                {
                    profile.lut_gamma = (v as f32).clamp(-0.5, 0.5);
                }
                if let Some(v) = obj
                    .get(&format!("value@temperature-ColorController{suffix}"))
                    .and_then(JsonValue::as_f64)
                {
                    profile.lut_temperature = (v as f32).clamp(-0.5, 0.5);
                }
                if let Some(v) = obj
                    .get(&format!("neutralValueOverride@redHardwareGain-DDCController{suffix}"))
                    .and_then(JsonValue::as_f64)
                {
                    profile.ddc_gain_r = Some((v as f32).clamp(0.0, 1.0));
                }
                if let Some(v) = obj
                    .get(&format!("neutralValueOverride@greenHardwareGain-DDCController{suffix}"))
                    .and_then(JsonValue::as_f64)
                {
                    profile.ddc_gain_g = Some((v as f32).clamp(0.0, 1.0));
                }
                if let Some(v) = obj
                    .get(&format!("neutralValueOverride@blueHardwareGain-DDCController{suffix}"))
                    .and_then(JsonValue::as_f64)
                {
                    profile.ddc_gain_b = Some((v as f32).clamp(0.0, 1.0));
                }
                if let Some(v) = obj
                    .get(&format!("value@softwareBrightness-ColorController{suffix}"))
                    .and_then(JsonValue::as_f64)
                {
                    profile.lut_brightness = (v as f32).clamp(0.2, 1.0);
                }

                // Resolution favorites
                if let Some(fav_str) = obj
                    .get(&format!("resolutionFavorites{suffix}"))
                    .and_then(JsonValue::as_str)
                {
                    if let Ok(JsonValue::Array(arr)) = JsonValue::parse(fav_str) {
                        let mut favs = Vec::new();
                        for item in arr {
                            if let Some(m) = item.as_object() {
                                let w = m.get("width").and_then(JsonValue::as_i64).unwrap_or(0) as u32;
                                let h = m.get("height").and_then(JsonValue::as_i64).unwrap_or(0) as u32;
                                let hz = m.get("refreshRate").and_then(JsonValue::as_i64).unwrap_or(0) as u32;
                                let hidpi = m.get("hiDPI").and_then(JsonValue::as_bool).unwrap_or(false);
                                let bps = m.get("bitsPerSample").and_then(JsonValue::as_i64).unwrap_or(10) as u32;
                                if w > 0 && h > 0 {
                                    favs.push(DisplayModeSpec {
                                        width: w,
                                        height: h,
                                        refresh_rate: hz,
                                        hidpi,
                                        bits_per_sample: bps,
                                    });
                                }
                            }
                        }
                        if !favs.is_empty() {
                            profile.favorite_modes = favs;
                        }
                    }
                }

                // Mode & Refresh Rate Protection
                let has_protect = obj.contains_key(&format!("protectResolutionMode{suffix}"))
                    || obj.contains_key(&format!("protectRefreshRateMode{suffix}"));
                if has_protect {
                    profile.protect_mode = true;
                    if profile.protected_mode.is_none() {
                        let dw = obj
                            .get(&format!("defaultWidth{suffix}"))
                            .and_then(JsonValue::as_i64)
                            .unwrap_or(0) as u32;
                        let dh = obj
                            .get(&format!("defaultHeight{suffix}"))
                            .and_then(JsonValue::as_i64)
                            .unwrap_or(0) as u32;
                        let dhz = obj
                            .get(&format!("defaultRefreshRate{suffix}"))
                            .and_then(JsonValue::as_i64)
                            .unwrap_or(0) as u32;
                        let dhidpi = obj
                            .get(&format!("defaultIsHiDPI{suffix}"))
                            .and_then(JsonValue::as_bool)
                            .unwrap_or(false);
                        let dbps = obj
                            .get(&format!("defaultBitsPerSample{suffix}"))
                            .and_then(JsonValue::as_i64)
                            .unwrap_or(10) as u32;
                        if dw > 0 && dh > 0 {
                            profile.protected_mode = Some(DisplayModeSpec {
                                width: dw,
                                height: dh,
                                refresh_rate: dhz,
                                hidpi: dhidpi,
                                bits_per_sample: dbps,
                            });
                        } else if let Some(first_fav) = profile.favorite_modes.first() {
                            profile.protected_mode = Some(first_fav.clone());
                        }
                    }
                }

                self.displays.insert(uuid, profile);
                imported_count += 1;
            }
        }

        self.betterdisplay_imported = true;
        Ok(imported_count)
    }

    pub fn to_json(&self) -> String {
        let mut out = String::with_capacity(2048);
        out.push_str("{\n");
        push_kv_bool(&mut out, "pause_on_fullscreen", self.pause_on_fullscreen, 2, true);
        push_kv_bool(&mut out, "pause_on_battery", self.pause_on_battery, 2, true);
        push_kv_bool(&mut out, "pause_on_lock", self.pause_on_lock, 2, true);
        push_kv_bool(&mut out, "intercept_media_keys", self.intercept_media_keys, 2, true);
        push_kv_bool(&mut out, "show_osd", self.show_osd, 2, true);
        push_kv_bool(&mut out, "sync_brightness", self.sync_brightness, 2, true);
        push_kv_bool(&mut out, "wallpapers_paused", self.wallpapers_paused, 2, true);
        push_kv_bool(
            &mut out,
            "betterdisplay_imported",
            self.betterdisplay_imported,
            2,
            true,
        );
        out.push_str("  \"displays\": {\n");
        let total = self.displays.len();
        for (idx, (uuid, d)) in self.displays.iter().enumerate() {
            let comma = if idx + 1 < total { "," } else { "" };
            out.push_str("    ");
            push_json_str(&mut out, uuid);
            out.push_str(": {\n");
            push_kv_str(&mut out, "name", &d.name, 6, true);
            match &d.wallpaper_path {
                Some(p) => push_kv_str(&mut out, "wallpaper_path", p, 6, true),
                None => out.push_str("      \"wallpaper_path\": null,\n"),
            }
            push_kv_bool(&mut out, "wallpaper_enabled", d.wallpaper_enabled, 6, true);
            push_kv_f32(&mut out, "wallpaper_volume", d.wallpaper_volume, 6, true);
            push_kv_f32(&mut out, "wallpaper_rate", d.wallpaper_rate, 6, true);
            push_kv_u32(&mut out, "wallpaper_fill", d.wallpaper_fill as u32, 6, true);
            push_kv_bool(&mut out, "ddc_enabled", d.ddc_enabled, 6, true);
            push_kv_f32(&mut out, "brightness", d.brightness, 6, true);
            match d.contrast_ddc {
                Some(v) => push_kv_f32(&mut out, "contrast_ddc", v, 6, true),
                None => out.push_str("      \"contrast_ddc\": null,\n"),
            }
            match d.volume_ddc {
                Some(v) => push_kv_f32(&mut out, "volume_ddc", v, 6, true),
                None => out.push_str("      \"volume_ddc\": null,\n"),
            }
            match d.ddc_gain_r {
                Some(v) => push_kv_f32(&mut out, "ddc_gain_r", v, 6, true),
                None => out.push_str("      \"ddc_gain_r\": null,\n"),
            }
            match d.ddc_gain_g {
                Some(v) => push_kv_f32(&mut out, "ddc_gain_g", v, 6, true),
                None => out.push_str("      \"ddc_gain_g\": null,\n"),
            }
            match d.ddc_gain_b {
                Some(v) => push_kv_f32(&mut out, "ddc_gain_b", v, 6, true),
                None => out.push_str("      \"ddc_gain_b\": null,\n"),
            }
            push_kv_f32(&mut out, "lut_contrast", d.lut_contrast, 6, true);
            push_kv_f32(&mut out, "lut_gain", d.lut_gain, 6, true);
            push_kv_f32(&mut out, "lut_gamma", d.lut_gamma, 6, true);
            push_kv_f32(&mut out, "lut_temperature", d.lut_temperature, 6, true);
            push_kv_f32(&mut out, "lut_brightness", d.lut_brightness, 6, true);
            push_kv_bool(&mut out, "dim_on_lock", d.dim_on_lock, 6, true);
            push_kv_bool(&mut out, "protect_mode", d.protect_mode, 6, true);
            out.push_str("      \"protected_mode\": ");
            match &d.protected_mode {
                Some(m) => push_mode_json(&mut out, m),
                None => out.push_str("null"),
            }
            out.push_str(",\n");
            out.push_str("      \"favorite_modes\": [");
            for (mi, m) in d.favorite_modes.iter().enumerate() {
                if mi > 0 {
                    out.push_str(", ");
                }
                push_mode_json(&mut out, m);
            }
            out.push_str("]\n");
            out.push_str(&format!("    }}{comma}\n"));
        }
        out.push_str("  }\n}\n");
        out
    }

    pub fn from_json(text: &str) -> Result<Self, String> {
        let root = JsonValue::parse(text)?;
        let obj = root
            .as_object()
            .ok_or_else(|| "Root config is not a JSON object".to_string())?;
        let mut cfg = Self::default();
        if let Some(v) = obj.get("pause_on_fullscreen").and_then(JsonValue::as_bool) {
            cfg.pause_on_fullscreen = v;
        }
        if let Some(v) = obj.get("pause_on_battery").and_then(JsonValue::as_bool) {
            cfg.pause_on_battery = v;
        }
        if let Some(v) = obj.get("pause_on_lock").and_then(JsonValue::as_bool) {
            cfg.pause_on_lock = v;
        }
        if let Some(v) = obj.get("intercept_media_keys").and_then(JsonValue::as_bool) {
            cfg.intercept_media_keys = v;
        }
        if let Some(v) = obj.get("show_osd").and_then(JsonValue::as_bool) {
            cfg.show_osd = v;
        }
        if let Some(v) = obj.get("sync_brightness").and_then(JsonValue::as_bool) {
            cfg.sync_brightness = v;
        }
        if let Some(v) = obj.get("wallpapers_paused").and_then(JsonValue::as_bool) {
            cfg.wallpapers_paused = v;
        }
        if let Some(v) = obj.get("betterdisplay_imported").and_then(JsonValue::as_bool) {
            cfg.betterdisplay_imported = v;
        }
        if let Some(disp_map) = obj.get("displays").and_then(JsonValue::as_object) {
            for (uuid, val) in disp_map {
                let Some(dm) = val.as_object() else { continue };
                let name = dm
                    .get("name")
                    .and_then(JsonValue::as_str)
                    .unwrap_or("Display")
                    .to_string();
                let mut d = DisplayProfile::default_for(uuid, &name, false);
                d.wallpaper_path = dm
                    .get("wallpaper_path")
                    .and_then(JsonValue::as_str)
                    .map(str::to_string);
                if let Some(v) = dm.get("wallpaper_enabled").and_then(JsonValue::as_bool) {
                    d.wallpaper_enabled = v;
                }
                if let Some(v) = dm.get("wallpaper_volume").and_then(JsonValue::as_f64) {
                    d.wallpaper_volume = (v as f32).clamp(0.0, 1.0);
                }
                if let Some(v) = dm.get("wallpaper_rate").and_then(JsonValue::as_f64) {
                    d.wallpaper_rate = (v as f32).clamp(0.25, 2.0);
                }
                if let Some(v) = dm.get("wallpaper_fill").and_then(JsonValue::as_i64) {
                    d.wallpaper_fill = if v == 1 { 1 } else { 0 };
                }
                if let Some(v) = dm.get("ddc_enabled").and_then(JsonValue::as_bool) {
                    d.ddc_enabled = v;
                }
                if let Some(v) = dm.get("brightness").and_then(JsonValue::as_f64) {
                    d.brightness = (v as f32).clamp(-0.5, 1.0);
                }
                d.contrast_ddc = dm
                    .get("contrast_ddc")
                    .and_then(JsonValue::as_f64)
                    .map(|v| (v as f32).clamp(0.0, 1.0));
                d.volume_ddc = dm
                    .get("volume_ddc")
                    .and_then(JsonValue::as_f64)
                    .map(|v| (v as f32).clamp(0.0, 1.0));
                d.ddc_gain_r = dm
                    .get("ddc_gain_r")
                    .and_then(JsonValue::as_f64)
                    .map(|v| (v as f32).clamp(0.0, 1.0));
                d.ddc_gain_g = dm
                    .get("ddc_gain_g")
                    .and_then(JsonValue::as_f64)
                    .map(|v| (v as f32).clamp(0.0, 1.0));
                d.ddc_gain_b = dm
                    .get("ddc_gain_b")
                    .and_then(JsonValue::as_f64)
                    .map(|v| (v as f32).clamp(0.0, 1.0));
                if let Some(v) = dm.get("lut_contrast").and_then(JsonValue::as_f64) {
                    d.lut_contrast = (v as f32).clamp(-0.5, 0.5);
                }
                if let Some(v) = dm.get("lut_gain").and_then(JsonValue::as_f64) {
                    d.lut_gain = (v as f32).clamp(-0.5, 0.5);
                }
                if let Some(v) = dm.get("lut_gamma").and_then(JsonValue::as_f64) {
                    d.lut_gamma = (v as f32).clamp(-0.5, 0.5);
                }
                if let Some(v) = dm.get("lut_temperature").and_then(JsonValue::as_f64) {
                    d.lut_temperature = (v as f32).clamp(-0.5, 0.5);
                }
                if let Some(v) = dm.get("lut_brightness").and_then(JsonValue::as_f64) {
                    d.lut_brightness = (v as f32).clamp(0.2, 1.0);
                }
                if let Some(v) = dm.get("dim_on_lock").and_then(JsonValue::as_bool) {
                    d.dim_on_lock = v;
                }
                if let Some(v) = dm.get("protect_mode").and_then(JsonValue::as_bool) {
                    d.protect_mode = v;
                }
                d.protected_mode = dm.get("protected_mode").and_then(parse_mode_json);
                if let Some(arr) = dm.get("favorite_modes").and_then(JsonValue::as_array) {
                    d.favorite_modes = arr.iter().filter_map(parse_mode_json).collect();
                }
                cfg.displays.insert(uuid.clone(), d);
            }
        }
        Ok(cfg)
    }
}

fn parse_mode_json(v: &JsonValue) -> Option<DisplayModeSpec> {
    let m = v.as_object()?;
    let width = m.get("width")?.as_i64()? as u32;
    let height = m.get("height")?.as_i64()? as u32;
    let refresh_rate = m.get("refresh_rate").and_then(JsonValue::as_i64).unwrap_or(0) as u32;
    let hidpi = m.get("hidpi").and_then(JsonValue::as_bool).unwrap_or(false);
    let bits_per_sample = m
        .get("bits_per_sample")
        .and_then(JsonValue::as_i64)
        .unwrap_or(10) as u32;
    if width == 0 || height == 0 {
        return None;
    }
    Some(DisplayModeSpec {
        width,
        height,
        refresh_rate,
        hidpi,
        bits_per_sample,
    })
}

fn push_mode_json(out: &mut String, m: &DisplayModeSpec) {
    out.push_str(&format!(
        "{{\"width\": {}, \"height\": {}, \"refresh_rate\": {}, \"hidpi\": {}, \"bits_per_sample\": {}}}",
        m.width, m.height, m.refresh_rate, m.hidpi, m.bits_per_sample
    ));
}

fn push_json_str(out: &mut String, s: &str) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

fn push_kv_bool(out: &mut String, key: &str, val: bool, indent: usize, comma: bool) {
    for _ in 0..indent {
        out.push(' ');
    }
    push_json_str(out, key);
    out.push_str(": ");
    out.push_str(if val { "true" } else { "false" });
    if comma {
        out.push(',');
    }
    out.push('\n');
}

fn push_kv_u32(out: &mut String, key: &str, val: u32, indent: usize, comma: bool) {
    for _ in 0..indent {
        out.push(' ');
    }
    push_json_str(out, key);
    out.push_str(&format!(": {val}"));
    if comma {
        out.push(',');
    }
    out.push('\n');
}

fn push_kv_f32(out: &mut String, key: &str, val: f32, indent: usize, comma: bool) {
    for _ in 0..indent {
        out.push(' ');
    }
    push_json_str(out, key);
    let clean = if val.is_finite() { val } else { 0.0 };
    out.push_str(&format!(": {:.4}", clean));
    if comma {
        out.push(',');
    }
    out.push('\n');
}

fn push_kv_str(out: &mut String, key: &str, val: &str, indent: usize, comma: bool) {
    for _ in 0..indent {
        out.push(' ');
    }
    push_json_str(out, key);
    out.push_str(": ");
    push_json_str(out, val);
    if comma {
        out.push(',');
    }
    out.push('\n');
}

// ============================================================================
// Minimal zero-dependency RFC 8259 JSON parser
// ============================================================================

#[derive(Debug, Clone)]
pub enum JsonValue {
    Null,
    Bool(bool),
    Number(f64),
    String(String),
    Array(Vec<JsonValue>),
    Object(BTreeMap<String, JsonValue>),
}

impl JsonValue {
    pub fn parse(input: &str) -> Result<Self, String> {
        let mut p = JsonParser {
            bytes: input.as_bytes(),
            pos: 0,
        };
        let v = p.parse_value()?;
        p.skip_ws();
        Ok(v)
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            JsonValue::Bool(b) => Some(*b),
            _ => None,
        }
    }

    pub fn as_f64(&self) -> Option<f64> {
        match self {
            JsonValue::Number(n) => Some(*n),
            _ => None,
        }
    }

    pub fn as_i64(&self) -> Option<i64> {
        match self {
            JsonValue::Number(n) => Some(n.round() as i64),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            JsonValue::String(s) => Some(s.as_str()),
            _ => None,
        }
    }

    pub fn as_array(&self) -> Option<&[JsonValue]> {
        match self {
            JsonValue::Array(a) => Some(a.as_slice()),
            _ => None,
        }
    }

    pub fn as_object(&self) -> Option<&BTreeMap<String, JsonValue>> {
        match self {
            JsonValue::Object(m) => Some(m),
            _ => None,
        }
    }
}

struct JsonParser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> JsonParser<'a> {
    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() {
            match self.bytes[self.pos] {
                b' ' | b'\t' | b'\r' | b'\n' => self.pos += 1,
                _ => break,
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn parse_value(&mut self) -> Result<JsonValue, String> {
        self.skip_ws();
        match self.peek() {
            Some(b'{') => self.parse_object(),
            Some(b'[') => self.parse_array(),
            Some(b'"') => self.parse_string().map(JsonValue::String),
            Some(b't') => self.expect_bytes(b"true").map(|_| JsonValue::Bool(true)),
            Some(b'f') => self.expect_bytes(b"false").map(|_| JsonValue::Bool(false)),
            Some(b'n') => self.expect_bytes(b"null").map(|_| JsonValue::Null),
            Some(b'-' | b'0'..=b'9') => self.parse_number(),
            other => Err(format!("Unexpected JSON byte {:?} at {}", other, self.pos)),
        }
    }

    fn expect_bytes(&mut self, expected: &[u8]) -> Result<(), String> {
        if self.bytes[self.pos..].starts_with(expected) {
            self.pos += expected.len();
            Ok(())
        } else {
            Err(format!("Invalid JSON token at {}", self.pos))
        }
    }

    fn parse_object(&mut self) -> Result<JsonValue, String> {
        self.pos += 1; // '{'
        let mut map = BTreeMap::new();
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(JsonValue::Object(map));
        }
        loop {
            self.skip_ws();
            let key = self.parse_string()?;
            self.skip_ws();
            if self.peek() != Some(b':') {
                return Err(format!("Expected ':' at {}", self.pos));
            }
            self.pos += 1;
            let val = self.parse_value()?;
            map.insert(key, val);
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b'}') => {
                    self.pos += 1;
                    break;
                }
                _ => return Err(format!("Expected ',' or '}}' at {}", self.pos)),
            }
        }
        Ok(JsonValue::Object(map))
    }

    fn parse_array(&mut self) -> Result<JsonValue, String> {
        self.pos += 1; // '['
        let mut arr = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(JsonValue::Array(arr));
        }
        loop {
            let val = self.parse_value()?;
            arr.push(val);
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b']') => {
                    self.pos += 1;
                    break;
                }
                _ => return Err(format!("Expected ',' or ']' at {}", self.pos)),
            }
        }
        Ok(JsonValue::Array(arr))
    }

    fn parse_string(&mut self) -> Result<String, String> {
        if self.peek() != Some(b'"') {
            return Err(format!("Expected '\"' at {}", self.pos));
        }
        self.pos += 1;
        let mut out = String::new();
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            if b == b'"' {
                self.pos += 1;
                return Ok(out);
            }
            if b == b'\\' {
                self.pos += 1;
                let esc = *self
                    .bytes
                    .get(self.pos)
                    .ok_or_else(|| "Unexpected EOF in escape".to_string())?;
                self.pos += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\u{0008}'),
                    b'f' => out.push('\u{000C}'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        let code = self.parse_hex4()?;
                        if (0xD800..=0xDBFF).contains(&code)
                            && self.bytes.get(self.pos..self.pos + 2) == Some(b"\\u")
                        {
                            self.pos += 2;
                            let low = self.parse_hex4()?;
                            let combined =
                                0x10000 + (((code as u32 - 0xD800) << 10) | (low as u32 - 0xDC00));
                            if let Some(ch) = char::from_u32(combined) {
                                out.push(ch);
                            }
                        } else if let Some(ch) = char::from_u32(code as u32) {
                            out.push(ch);
                        }
                    }
                    _ => out.push(esc as char),
                }
            } else {
                // Read full UTF-8 char slice up to next quote or backslash
                let start = self.pos;
                while self.pos < self.bytes.len()
                    && self.bytes[self.pos] != b'"'
                    && self.bytes[self.pos] != b'\\'
                {
                    self.pos += 1;
                }
                let s = std::str::from_utf8(&self.bytes[start..self.pos])
                    .map_err(|_| "Invalid UTF-8 in JSON string".to_string())?;
                out.push_str(s);
            }
        }
        Err("Unterminated JSON string".to_string())
    }

    fn parse_hex4(&mut self) -> Result<u16, String> {
        if self.pos + 4 > self.bytes.len() {
            return Err("Truncated \\u escape".to_string());
        }
        let hex = std::str::from_utf8(&self.bytes[self.pos..self.pos + 4])
            .map_err(|_| "Invalid \\u escape".to_string())?;
        self.pos += 4;
        u16::from_str_radix(hex, 16).map_err(|_| format!("Invalid hex {hex}"))
    }

    fn parse_number(&mut self) -> Result<JsonValue, String> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        while let Some(b'0'..=b'9') = self.peek() {
            self.pos += 1;
        }
        if self.peek() == Some(b'.') {
            self.pos += 1;
            while let Some(b'0'..=b'9') = self.peek() {
                self.pos += 1;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            while let Some(b'0'..=b'9') = self.peek() {
                self.pos += 1;
            }
        }
        let s = std::str::from_utf8(&self.bytes[start..self.pos])
            .map_err(|_| "Invalid number".to_string())?;
        let num = s
            .parse::<f64>()
            .map_err(|_| format!("Failed to parse JSON number {s}"))?;
        Ok(JsonValue::Number(num))
    }
}

/// Parses the top-level `<dict>...</dict>` of an Apple XML1 plist (handles `<date>` and `<data>` safely).
fn parse_xml1_plist_dict(xml: &str) -> Result<BTreeMap<String, JsonValue>, String> {
    let start = xml
        .find("<dict>")
        .ok_or_else(|| "XML1 plist: <dict> не найден".to_string())?
        + "<dict>".len();
    let end = xml
        .rfind("</dict>")
        .ok_or_else(|| "XML1 plist: </dict> не найден".to_string())?;
    let body = &xml[start..end];

    let mut map = BTreeMap::new();
    let mut pos = 0usize;
    let bytes = body.as_bytes();

    while pos < bytes.len() {
        let Some(krel) = body[pos..].find("<key>") else {
            break;
        };
        let kstart = pos + krel + "<key>".len();
        let Some(kend_rel) = body[kstart..].find("</key>") else {
            break;
        };
        let key = xml_unescape(&body[kstart..kstart + kend_rel]);
        pos = kstart + kend_rel + "</key>".len();

        // Skip whitespace to next value tag
        while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
            pos += 1;
        }
        if pos >= bytes.len() {
            break;
        }

        let rest = &body[pos..];
        let (val, consumed) = if rest.starts_with("<true/>") {
            (JsonValue::Bool(true), "<true/>".len())
        } else if rest.starts_with("<false/>") {
            (JsonValue::Bool(false), "<false/>".len())
        } else if let Some((inner, len)) = take_xml_tag(rest, "string") {
            (JsonValue::String(xml_unescape(inner)), len)
        } else if let Some((inner, len)) = take_xml_tag(rest, "integer") {
            let n = inner.trim().parse::<f64>().unwrap_or(0.0);
            (JsonValue::Number(n), len)
        } else if let Some((inner, len)) = take_xml_tag(rest, "real") {
            let n = inner.trim().parse::<f64>().unwrap_or(0.0);
            (JsonValue::Number(n), len)
        } else if let Some((inner, len)) = take_xml_tag(rest, "date") {
            (JsonValue::String(inner.trim().to_string()), len)
        } else if let Some((inner, len)) = take_xml_tag(rest, "data") {
            (JsonValue::String(inner.trim().to_string()), len)
        } else if let Some((_, len)) = take_xml_tag(rest, "array") {
            (JsonValue::Null, len)
        } else if let Some((_, len)) = take_xml_tag(rest, "dict") {
            (JsonValue::Null, len)
        } else if rest.starts_with("<string/>") {
            (JsonValue::String(String::new()), "<string/>".len())
        } else {
            // Advance past unknown self-closing tag
            let skip = rest.find('>').map(|i| i + 1).unwrap_or(rest.len());
            (JsonValue::Null, skip)
        };

        pos += consumed;
        map.insert(key, val);
    }

    Ok(map)
}

fn take_xml_tag<'a>(s: &'a str, tag: &str) -> Option<(&'a str, usize)> {
    let open = format!("<{tag}>");
    if !s.starts_with(&open) {
        return None;
    }
    let close = format!("</{tag}>");
    let after_open = &s[open.len()..];
    let end = after_open.find(&close)?;
    Some((&after_open[..end], open.len() + end + close.len()))
}

fn xml_unescape(s: &str) -> String {
    if !s.contains('&') {
        return s.to_string();
    }
    s.replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_json_roundtrip() {
        let mut cfg = AppConfig::default();
        let d = cfg.get_or_create_display("BF164D27-TEST", "Mi Monitor", false);
        d.wallpaper_path = Some("/Users/test/Videos/Живые \"обои\".mp4".to_string());
        d.lut_contrast = 0.0943;
        d.lut_gain = 0.1005;
        d.dim_on_lock = true;
        d.protect_mode = true;
        d.favorite_modes.push(DisplayModeSpec {
            width: 2560,
            height: 1440,
            refresh_rate: 120,
            hidpi: true,
            bits_per_sample: 10,
        });
        d.protected_mode = Some(DisplayModeSpec {
            width: 2560,
            height: 1440,
            refresh_rate: 180,
            hidpi: false,
            bits_per_sample: 10,
        });

        let json = cfg.to_json();
        let parsed = AppConfig::from_json(&json).expect("roundtrip parse failed");
        let p = parsed.displays.get("BF164D27-TEST").expect("display missing");
        assert_eq!(p.name, "Mi Monitor");
        assert_eq!(
            p.wallpaper_path.as_deref(),
            Some("/Users/test/Videos/Живые \"обои\".mp4")
        );
        assert!((p.lut_contrast - 0.0943).abs() < 0.001);
        assert!((p.lut_gain - 0.1005).abs() < 0.001);
        assert!(p.dim_on_lock);
        assert!(p.protect_mode);
        assert_eq!(p.favorite_modes.len(), 1);
        assert_eq!(p.favorite_modes[0].refresh_rate, 120);
        assert!(p.favorite_modes[0].hidpi);
        assert_eq!(p.protected_mode.as_ref().unwrap().refresh_rate, 180);
    }
}

